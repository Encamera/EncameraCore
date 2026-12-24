//
//  LocalVideoFileRepair.swift
//  EncameraVideoRepair
//

import EncameraCore
import Foundation

/// Repairs a video file in a local album. The file may be the only copy of the
/// video, so a corrected copy is written beside it and proven to open before it
/// takes the file's place. At every moment the file's path holds the original or a
/// copy that opens.
public struct LocalVideoFileRepair {

    /// The free space on the volume of a file, or nil when it cannot be read.
    private let availableBytes: (URL) -> Int64?
    /// Runs on the corrected copy before it is checked. Tests damage it here.
    private let didWriteCopy: ((URL) throws -> Void)?

    public init() {
        self.init(availableBytes: Self.availableBytes(onVolumeOf:), didWriteCopy: nil)
    }

    init(availableBytes: @escaping (URL) -> Int64?, didWriteCopy: ((URL) throws -> Void)? = nil) {
        self.availableBytes = availableBytes
        self.didWriteCopy = didWriteCopy
    }

    /// Repairs the ENC3 file at `url` if its header does not match its chunks.
    ///
    /// - Parameters:
    ///   - keys: the keys held on this device, the likeliest first.
    ///   - progress: 0...1 over the diagnosis, the copy and its check.
    /// - Throws: a `VideoRepairError`, a file error, or `CancellationError`. The
    ///   file is as it was whenever this throws.
    public func repairFile(at url: URL,
                           keys: [PrivateKey],
                           progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> VideoRepairOutcome {
        removeLeftoverCopies(of: url)
        let original = try SeekableEncryptedHeader.read(fromFileAt: url).header
        let fileSize = Int64(original.geometry.totalCiphertextLength)
        // A fresh URL: resource values are cached on the instance.
        guard URL(fileURLWithPath: url.path).fileSizeBytes() == fileSize else { throw VideoRepairError.fileSizeMismatch }
        let originalChunks = FileChunkProvider(fileURL: url, geometry: original.geometry)

        let diagnosis = try await HeaderMismatchDiagnosis.diagnose(header: original, chunks: originalChunks, keys: keys) {
            progress($0 / 3)
        }
        let corrected: CorrectedVideo
        switch diagnosis {
        case .healthy: return .alreadyHealthy
        case .unknown: return .noKeyFits
        case .damaged(_, _, let unreadableChunks): return .damaged(unreadableChunks: unreadableChunks)
        case .repairable(let key, let runs): corrected = try CorrectedVideo(correcting: original, key: key, runs: runs)
        }

        if let available = availableBytes(url), available < fileSize {
            throw VideoRepairError.notEnoughSpace(requiredBytes: fileSize)
        }
        let copy = url.deletingLastPathComponent()
            .appendingPathComponent(Self.copyNamePrefix(for: url) + UUID().uuidString)
        do {
            try await write(corrected, from: originalChunks, to: copy) { progress((1 + $0) / 3) }
            try didWriteCopy?(copy)
            try await check(copy, against: corrected) { progress((2 + $0) / 3) }
            try copyFileAttributes(from: url, to: copy)
            try Task.checkCancellation()
            _ = try FileManager.default.replaceItemAt(url, withItemAt: copy, options: .usingNewMetadataOnly)
        } catch {
            try? FileManager.default.removeItem(at: copy)
            throw error
        }
        return .repaired
    }

    /// Whether the file looks repairable, from its header and first chunk. False for
    /// anything that is not ENC3 or cannot be read.
    public func looksRepairable(fileAt url: URL, keys: [PrivateKey]) async -> Bool {
        guard SeekableEncryptedHeader.isSeekableFormat(fileURL: url),
              let header = try? SeekableEncryptedHeader.read(fromFileAt: url).header, header.chunkCount > 0,
              let firstChunk = try? await FileChunkProvider(fileURL: url, geometry: header.geometry).ciphertextChunk(at: 0)
        else { return false }
        return await HeaderMismatchDiagnosis.looksRepairable(header: header, firstChunk: firstChunk, keys: keys)
    }

    // MARK: - Steps

    private func write(_ corrected: CorrectedVideo, from chunks: FileChunkProvider, to copy: URL,
                       progress: (Double) -> Void) async throws {
        guard FileManager.default.createFile(atPath: copy.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: copy)
        defer { try? handle.close() }
        try handle.write(contentsOf: corrected.header.encoded())
        for index in 0..<corrected.header.chunkCount {
            try Task.checkCancellation()
            let chunk = try await corrected.ciphertext(ofChunk: index, original: chunks.ciphertextChunk(at: index))
            try handle.write(contentsOf: chunk)
            progress(Double(index + 1) / Double(corrected.header.chunkCount))
        }
        try handle.synchronize()
    }

    /// Reads the copy back from disk and opens all of it.
    private func check(_ copy: URL, against corrected: CorrectedVideo, progress: (Double) -> Void) async throws {
        let written = try SeekableEncryptedHeader.read(fromFileAt: copy).header
        guard written == corrected.header, corrected.metadataOpens,
              copy.fileSizeBytes() == Int64(written.geometry.totalCiphertextLength) else {
            throw VideoRepairError.repairedCopyUnreadable
        }
        let chunks = FileChunkProvider(fileURL: copy, geometry: written.geometry)
        for index in 0..<written.chunkCount {
            try Task.checkCancellation()
            guard await corrected.opens(try chunks.ciphertextChunk(at: index), asChunk: index) else {
                throw VideoRepairError.repairedCopyUnreadable
            }
            progress(Double(index + 1) / Double(written.chunkCount))
        }
    }

    /// Dates, permissions and extended attributes, so the repair does not reorder
    /// the album or lose the file's key hint.
    private func copyFileAttributes(from original: URL, to copy: URL) throws {
        guard copyfile(original.path, copy.path, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: original.path)
        try FileManager.default.setAttributes(attributes.filter { [.creationDate, .modificationDate].contains($0.key) },
                                              ofItemAtPath: copy.path)
    }

    // MARK: - Copies

    /// Hidden, and without a media extension, so no album listing takes it for a video.
    private static func copyNamePrefix(for url: URL) -> String { ".\(url.lastPathComponent).repair-" }

    /// Removes copies a repair of this file left when the app was killed.
    private func removeLeftoverCopies(of url: URL) {
        let directory = url.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(Self.copyNamePrefix(for: url)) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private static func availableBytes(onVolumeOf url: URL) -> Int64? {
        // A fresh URL: resource values are cached on the instance.
        let directory = URL(fileURLWithPath: url.deletingLastPathComponent().path)
        return (try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }
}
