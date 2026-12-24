//
//  SecretFilesManager.swift
//  Encamera
//
//  Created by Alexander Freas on 28.04.22.
//

import Foundation
import Sodium
import Combine


public enum SecretFilesError: ErrorDescribable {
    case keyError
    case encryptError
    case decryptError(String)
    case sourceFileAccessError(String)
    case destinationFileAccessError
    case createThumbnailError
    case createVideoThumbnailError
    case fileTypeError
    case createPreviewError
    case iCloudFileNotAvailable

    public var displayDescription: String {
        switch self {
        case .keyError:
            return "An error occurred with the encryption key."
        case .encryptError:
            return "Failed to encrypt the file."
        case .decryptError(let message):
            return "Failed to decrypt the file. \(message)"
        case .sourceFileAccessError(let filePath):
            return "Unable to access the source file at path: \(filePath)."
        case .destinationFileAccessError:
            return "Unable to access the destination file."
        case .createThumbnailError:
            return "Failed to create a thumbnail for the file."
        case .createVideoThumbnailError:
            return "Failed to create a video thumbnail."
        case .fileTypeError:
            return "The file type is not supported."
        case .createPreviewError:
            return "Failed to create a preview for the file."
        case .iCloudFileNotAvailable:
            let monitor = NetworkMonitor.shared
            if !monitor.isConnected {
                return L10n.ICloudError.notAvailableNoConnection
            } else if monitor.isOnCellular {
                return L10n.ICloudError.notAvailableCellular
            } else {
                return L10n.ICloudError.notAvailableWiFi
            }
        }
    }
}


protocol SecretFileHandling {

    associatedtype SourceMediaType: MediaDescribing

    var progress: AnyPublisher<Double, Never> { get }
    var sourceMedia: SourceMediaType { get }
    var keyBytes: Array<UInt8> { get }
    var sodium: Sodium { get }

}

private protocol SecretFileHandlerInt: SecretFileHandling, DebugPrintable {
    var progressSubject: PassthroughSubject<Double, Never> { get }
}

/// Result of checking for V2 format and reading the appropriate header
private struct DecryptionSetup {
    let streamHeader: [UInt8]
    let blockSize: UInt32
    let isV2: Bool
}

extension SecretFileHandlerInt {

    var progress: AnyPublisher<Double, Never> {
        progressSubject.eraseToAnyPublisher()
    }

    var sodium: Sodium {
        Sodium()
    }
    
    /// Checks whether the source media's underlying file is available on disk.
    /// Returns `true` when the file is a URL-backed iCloud item that hasn't been downloaded yet.
    private func isSourceFileUnavailableFromICloud() -> Bool {
        guard case .url(let sourceURL) = sourceMedia.source else {
            return false
        }
        return iCloudFileStatusUtil.needsDownload(url: sourceURL)
    }

    /// Checks for V2 format and reads the stream header appropriately
    /// Returns the stream header bytes and block size, ready for decryption
    private func setupDecryption<M: MediaDescribing>(fileHandler: FileLikeHandler<M>) throws -> DecryptionSetup {
        debugPrint("SecretFileHandler: Setting up decryption")
        
        guard let magicData = try fileHandler.read(upToCount: EncryptedFileFormat.magicSize),
              magicData.count == EncryptedFileFormat.magicSize else {
            if isSourceFileUnavailableFromICloud() {
                throw SecretFilesError.iCloudFileNotAvailable
            }
            throw SecretFilesError.decryptError("Could not read file header")
        }
        
        let magicBytes = Array(magicData)
        debugPrint("SecretFileHandler: First 4 bytes: \(magicBytes.map { String(format: "%02X", $0) }.joined(separator: " "))")
        
        if magicBytes == EncryptedFileFormat.magic {
            debugPrint("SecretFileHandler: V2 file detected, skipping metadata header")
            
            guard let versionData = try fileHandler.read(upToCount: EncryptedFileFormat.versionSize),
                  versionData.count == EncryptedFileFormat.versionSize else {
                throw SecretFilesError.decryptError("Could not read V2 version")
            }
            
            guard let flagsData = try fileHandler.read(upToCount: EncryptedFileFormat.flagsSize),
                  flagsData.count == EncryptedFileFormat.flagsSize else {
                throw SecretFilesError.decryptError("Could not read V2 flags")
            }
            
            guard let lengthData = try fileHandler.read(upToCount: EncryptedFileFormat.metadataLengthSize),
                  lengthData.count == EncryptedFileFormat.metadataLengthSize else {
                throw SecretFilesError.decryptError("Could not read V2 metadata length")
            }
            let metadataLength = lengthData.withUnsafeBytes { $0.load(as: UInt32.self) }
            debugPrint("SecretFileHandler: V2 metadata length: \(metadataLength) bytes")
            
            // Validate metadata length to prevent excessive memory allocation from malicious files
            guard metadataLength <= EncryptedFileFormat.maxMetadataSize else {
                throw SecretFilesError.decryptError("Invalid metadata length: \(metadataLength) exceeds maximum allowed size")
            }
            
            guard let metadataData = try fileHandler.read(upToCount: Int(metadataLength)),
                  metadataData.count == Int(metadataLength) else {
                throw SecretFilesError.decryptError("Could not skip V2 metadata")
            }
            
            debugPrint("SecretFileHandler: V2 metadata skipped, reading stream header")
            
            guard let headerData = try fileHandler.read(upToCount: 24),
                  headerData.count == 24 else {
                throw SecretFilesError.decryptError("Could not read stream header after V2 metadata")
            }
            var headerBuffer = [UInt8](repeating: 0, count: 24)
            headerData.copyBytes(to: &headerBuffer, count: 24)
            
            // Read block size (8 bytes, but we only use first 4)
            guard let blockSizeData = try fileHandler.read(upToCount: 8),
                  blockSizeData.count == 8 else {
                throw SecretFilesError.decryptError("Could not read block size")
            }
            let blockSize: UInt32 = blockSizeData.withUnsafeBytes { $0.load(as: UInt32.self) }
            debugPrint("SecretFileHandler: V2 block size: \(blockSize)")
            
            return DecryptionSetup(streamHeader: headerBuffer, blockSize: blockSize, isV2: true)
            
        } else {
            debugPrint("SecretFileHandler: V1 file detected")
            
            // V1 file - the 4 bytes we read are the first 4 bytes of the 24-byte stream header
            guard let remainingHeaderData = try fileHandler.read(upToCount: 20),
                  remainingHeaderData.count == 20 else {
                throw SecretFilesError.decryptError("Could not read remaining V1 header bytes")
            }
            
            var headerBuffer = [UInt8](repeating: 0, count: 24)
            for (i, byte) in magicBytes.enumerated() {
                headerBuffer[i] = byte
            }
            remainingHeaderData.copyBytes(to: &headerBuffer[4], count: 20)
            
            debugPrint("SecretFileHandler: V1 header reconstructed")
            
            // Read block size (8 bytes, but we only use first 4)
            guard let blockSizeData = try fileHandler.read(upToCount: 8),
                  blockSizeData.count == 8 else {
                throw SecretFilesError.decryptError("Could not read V1 block size")
            }
            let blockSize: UInt32 = blockSizeData.withUnsafeBytes { $0.load(as: UInt32.self) }
            debugPrint("SecretFileHandler: V1 block size: \(blockSize)")
            
            return DecryptionSetup(streamHeader: headerBuffer, blockSize: blockSize, isV2: false)
        }
    }

    /// Streams an ENC3 file's plaintext, chunk by chunk. The seekable format is
    /// per-chunk AEAD — nothing the secretstream machinery below can read — so it
    /// gets its own path; the sniff in `decryptFile` routes here.
    private func seekableDecryptStream(url: URL) throws -> AsyncThrowingStream<Data, Error> {
        let reader = try SeekableEncryptedReader.forFile(url, keyBytes: keyBytes)
        let progressSubject = self.progressSubject
        return AsyncThrowingStream { continuation in
            let readTask = Task {
                do {
                    let count = reader.geometry.chunkCount
                    for index in 0..<count {
                        try Task.checkCancellation()
                        let plain: Data
                        do {
                            plain = try await reader.plaintextChunk(at: index)
                        } catch {
                            if !(error is CancellationError) {
                                self.printDebug("decryptFile FAILED id=\(self.sourceMedia.id) mediaType=\(self.sourceMedia.mediaType) format=seekable chunk \(index) of \(count) raw=\(error) source=[\(FileFingerprint.describe(url))]")
                            }
                            throw error
                        }
                        continuation.yield(plain)
                        progressSubject.send(Double(index + 1) / Double(max(1, count)))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { termination in
                if case .cancelled = termination { readTask.cancel() }
            }
        }
    }

    func decryptFile() async throws -> AsyncThrowingStream<Data, Error> {
        do {
            if case .url(let sourceURL) = sourceMedia.source,
               SeekableEncryptedHeader.isSeekableFormat(fileURL: sourceURL) {
                return try seekableDecryptStream(url: sourceURL)
            }

            let fileHandler: FileLikeHandler<SourceMediaType>
            do {
                fileHandler = try FileLikeHandler(media: sourceMedia, mode: .reading)
            } catch {
                if isSourceFileUnavailableFromICloud() {
                    throw SecretFilesError.iCloudFileNotAvailable
                }
                throw error
            }
            
            let setup = try setupDecryption(fileHandler: fileHandler)
            debugPrint("SecretFileHandler: Decryption setup complete, isV2: \(setup.isV2), blockSize: \(setup.blockSize)")

            guard let streamDec = sodium.secretStream.xchacha20poly1305.initPull(secretKey: keyBytes, header: setup.streamHeader) else {
                debugPrint("SecretFileHandler: Failed to init stream pull - key error")
                throw SecretFilesError.keyError
            }

            let processor = ChunkedFilesProcessor(sourceFileHandle: fileHandler, blockSize: Int(setup.blockSize))
            let mediaDescription = "id=\(sourceMedia.id) mediaType=\(sourceMedia.mediaType) isV2=\(setup.isV2) blockSize=\(setup.blockSize)"
            var sourceURL: URL?
            if case .url(let url) = sourceMedia.source { sourceURL = url }
            let fingerprintURL = sourceURL
            return AsyncThrowingStream<Data, Error> { continuation in

                let readTask = Task {
                    var blockIndex = 0
                    var cipherBytesRead = 0
                    var plaintextBytes = 0
                    var lastTag: SecretStream.XChaCha20Poly1305.Tag?
                    do {
                        for try await (bytes, _) in processor.processFile(progressUpdate: { progress in
                            progressSubject.send(progress)
                        }) {

                            try Task.checkCancellation()
                            try autoreleasepool {

                                guard let (message, tag) = streamDec.pull(cipherText: bytes) else {
                                    let detail = "block \(blockIndex) failed authentication (\(bytes.count) cipher bytes, \(cipherBytesRead) cipher bytes and \(plaintextBytes) plaintext bytes before it)"
                                    self.printDebug("decryptFile FAILED \(mediaDescription) \(detail) source=[\(FileFingerprint.describe(fingerprintURL))]")
                                    throw SecretFilesError.decryptError("Could not decrypt message: \(detail)")
                                }
                                continuation.yield(Data(message))
                                blockIndex += 1
                                cipherBytesRead += bytes.count
                                plaintextBytes += message.count
                                lastTag = tag
                            }
                        }
                        // A secretstream file ends with a FINAL-tagged block. One that
                        // stops before it has lost its tail: every block read
                        // authenticated, but the plaintext is incomplete.
                        if lastTag != .FINAL {
                            self.printDebug("decryptFile WARNING truncated \(mediaDescription) blocks=\(blockIndex) plaintextBytes=\(plaintextBytes) lastTag=\(lastTag.map { "\($0)" } ?? "none") — stream ended without a FINAL tag source=[\(FileFingerprint.describe(fingerprintURL))]")
                        }
                        continuation.finish()
                    } catch is CancellationError {
                        continuation.finish(throwing: CancellationError())
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { termination in
                    switch termination {
                    case .cancelled:
                        readTask.cancel()
                    default:
                        break
                    }
                }
            }
        } catch let error as SecretFilesError {
            throw error
        } catch {
            throw SecretFilesError.decryptError("Could not access source file: \(error)")
        }
    }



}

class SecretFileHandler<T: MediaDescribing>: SecretFileHandlerInt {


    let sourceMedia: T
    let targetURL: URL?
    let keyBytes: Array<UInt8>
    fileprivate var progressSubject = PassthroughSubject<Double, Never>()

    init(keyBytes: Array<UInt8>, source: T, targetURL: URL? = nil) {
        self.keyBytes = keyBytes
        self.sourceMedia = source
        self.targetURL = targetURL
    }

    private let defaultBlockSize: Int = 20480

    @discardableResult func encrypt() async throws -> EncryptedMedia {

        guard let streamEnc = sodium.secretStream.xchacha20poly1305.initPush(secretKey: keyBytes) else {
            debugPrint("Could not create stream with key")
            throw SecretFilesError.encryptError
        }
        guard let destinationURL = targetURL else {
            throw SecretFilesError.sourceFileAccessError("No destination URL provided")
        }
        guard let destinationMedia = EncryptedMedia(source: destinationURL, type: .video) else {
            throw SecretFilesError.sourceFileAccessError("Could not create encrypted media at destination")
        }
        do {
            let destinationHandler = try FileLikeHandler(media: destinationMedia, mode: .writing)
            let sourceHandler = try FileLikeHandler(media: sourceMedia, mode: .reading)

            try destinationHandler.prepareIfDoesNotExist()
            let header = streamEnc.header()
            try destinationHandler.write(contentsOf: Data(header))

            var writeBlockSizeOperation: (([UInt8]) throws -> Void)?
            writeBlockSizeOperation = { cipherText in

                let cipherTextLength = withUnsafeBytes(of: cipherText.count) {
                    Array($0)
                }
                try destinationHandler.write(contentsOf: Data(cipherTextLength))
                writeBlockSizeOperation = nil
            }

            let processor = ChunkedFilesProcessor(sourceFileHandle: sourceHandler, blockSize: defaultBlockSize)

            return try await withTaskCancellationHandler {
                for try await (bytes, isFinal) in processor.processFile(progressUpdate: { progress in
                    self.progressSubject.send(progress)
                }) {

                    try Task.checkCancellation()
                    try autoreleasepool {
                        let message = streamEnc.push(message: bytes, tag: isFinal ? .FINAL : .MESSAGE)!
                        try writeBlockSizeOperation?(message)
                        try destinationHandler.write(contentsOf: Data(message))
                    }
                }

                guard let media = EncryptedMedia(source: destinationURL) else {
                    throw SecretFilesError.sourceFileAccessError("Could not create media")
                }
                return media
            } onCancel: {
                try? FileManager.default.removeItem(at: destinationURL)
            }

        } catch {
            debugPrint("Error encrypting \(error)")
            throw SecretFilesError.sourceFileAccessError("Could not access source file")
        }
    }


    public func decryptInMemory() async throws -> CleartextMedia {

        var accumulatedData = Data()

        do {
            for try await chunk in try await decryptFile() {
                accumulatedData.append(chunk)
            }

            return CleartextMedia(source: accumulatedData, mediaType: self.sourceMedia.mediaType, id: self.sourceMedia.id)
        } catch let error as SecretFilesError {
            throw error
        } catch {
            throw SecretFilesError.decryptError("Could not decrypt file: \(error)")
        }


    }


    /// Decrypts the file to `targetURL`.
    ///
    /// - Parameter onPlaintext: called with each piece of plaintext in order, once
    ///   it is written, so a caller that needs a digest of the whole file does not
    ///   read it again.
    public func decryptToURL(onPlaintext: ((Data) -> Void)? = nil) async throws -> CleartextMedia {
        guard let destinationURL = self.targetURL else {
            throw SecretFilesError.sourceFileAccessError("Target URL not set")
        }

        let destinationMedia = CleartextMedia(source: destinationURL)
        let destinationHandler = try FileLikeHandler(media: destinationMedia, mode: .writing)
        try destinationHandler.prepareIfDoesNotExist()

        return try await withTaskCancellationHandler {
            do {
                for try await data in try await decryptFile() {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        try destinationHandler.write(contentsOf: data)
                        onPlaintext?(data)
                    }
                }
                try destinationHandler.closeReader()
            } catch {
                // The destination exists from `prepareIfDoesNotExist`; left
                // behind, a later open would take it for a decrypted copy.
                try? FileManager.default.removeItem(at: destinationURL)
                throw error
            }

            return CleartextMedia(source: destinationURL)
        } onCancel: {
            do {
                try FileManager.default.removeItem(at: destinationURL)
            } catch {
                print("Could not remove item", error)
            }
        }
    }
}
