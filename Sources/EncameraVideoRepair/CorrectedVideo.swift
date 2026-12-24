//
//  CorrectedVideo.swift
//  EncameraVideoRepair
//

import Clibsodium
import EncameraCore
import Foundation

/// What a repairable video's header and chunks have to become: one header naming
/// the file ID of the largest run, and every chunk encrypted under that ID.
struct CorrectedVideo {
    let header: SeekableEncryptedHeader
    private let key: PrivateKey
    /// The file ID each chunk was encrypted with, where that is not the header's.
    private let otherFileIDs: [Int: Data]

    /// The chunks that have to be encrypted again, grouped by the run they came
    /// from, in index order. The others stay as they are.
    var chunksToReencryptByRun: [[Int]] {
        Dictionary(grouping: otherFileIDs.keys, by: { otherFileIDs[$0]! })
            .values.map { $0.sorted() }
            .sorted { $0[0] < $1[0] }
    }

    /// - Parameter runs: what the diagnosis found, the largest run first.
    /// - Throws: `VideoRepairError.metadataUnreadable`.
    init(correcting original: SeekableEncryptedHeader, key: PrivateKey, runs: [EncryptionRun]) throws {
        let fileID = runs[0].fileID
        var stampSlot = original.mutablePlaintext
        stampSlot.replaceSubrange(stampSlot.startIndex..<(stampSlot.startIndex + SeekableEncryptedHeader.keyStampSize),
                                  with: Swift.withUnsafeBytes(of: key.stampPrefix.littleEndian) { Data($0) })

        // The metadata section is sealed under a file ID as well: normally that of
        // the header it came with, or a run's when that header's ID was altered.
        var sealedMetadata = Data()
        if !original.encryptedMetadata.isEmpty {
            let metadata = ([original.fileID] + runs.map(\.fileID)).lazy
                .compactMap { original.replacingFileID(with: $0).openMetadata(keyBytes: key.keyBytes) }
                .first
            guard let metadata else { throw VideoRepairError.metadataUnreadable }
            sealedMetadata = try Self.seal(metadata, keyBytes: key.keyBytes,
                                           additionalData: Self.metadataAdditionalData(fileID: fileID, header: original))
        }

        header = SeekableEncryptedHeader(chunkSize: original.chunkSize,
                                         plaintextLength: original.plaintextLength,
                                         chunkCount: original.chunkCount,
                                         fileID: fileID,
                                         mutablePlaintext: stampSlot,
                                         encryptedMetadata: sealedMetadata)
        self.key = key
        otherFileIDs = runs.dropFirst().reduce(into: [:]) { result, run in
            for index in run.chunkIndices { result[index] = run.fileID }
        }
    }

    /// The chunk as it has to be stored: `original` itself, or the same content
    /// encrypted under the corrected header's file ID with a new nonce.
    func ciphertext(ofChunk index: Int, original: Data) async throws -> Data {
        guard let fileID = otherFileIDs[index] else { return original }
        let reader = SeekableEncryptedReader(keyBytes: key.keyBytes, header: header.replacingFileID(with: fileID),
                                             provider: FetchedChunkProvider(ciphertext: original))
        let plaintext = try await reader.plaintextChunk(at: index)
        return try Self.seal(plaintext, keyBytes: key.keyBytes,
                             additionalData: Self.chunkAdditionalData(index: index, header: header))
    }

    /// Whether `ciphertext` opens as chunk `index` under the corrected header.
    func opens(_ ciphertext: Data, asChunk index: Int) async -> Bool {
        let reader = SeekableEncryptedReader(keyBytes: key.keyBytes, header: header,
                                             provider: FetchedChunkProvider(ciphertext: ciphertext))
        return (try? await reader.plaintextChunk(at: index)) != nil
    }

    /// Whether the corrected header's metadata opens, or there is none.
    var metadataOpens: Bool {
        header.encryptedMetadata.isEmpty || header.openMetadata(keyBytes: key.keyBytes) != nil
    }

    // MARK: - Sealing

    // Copies of the ENC3 writer's additional data, which EncameraCore keeps to
    // itself. Everything sealed here is read back through `SeekableEncryptedReader`
    // before it replaces anything, so a copy that is wrong cannot do harm.

    private static func chunkAdditionalData(index: Int, header: SeekableEncryptedHeader) -> [UInt8] {
        SeekableEncryptedHeader.magic + [UInt8](header.fileID)
            + bigEndianBytes(index) + bigEndianBytes(header.chunkCount) + bigEndianBytes(header.plaintextLength)
    }

    private static func metadataAdditionalData(fileID: Data, header: SeekableEncryptedHeader) -> [UInt8] {
        Array("ENC3META".utf8) + [UInt8](fileID) + bigEndianBytes(header.plaintextLength)
    }

    private static func bigEndianBytes(_ value: Int) -> [UInt8] {
        Swift.withUnsafeBytes(of: UInt64(value).bigEndian) { Array($0) }
    }

    /// Nonce, ciphertext and tag, with a random nonce.
    private static func seal(_ plaintext: Data, keyBytes: [UInt8], additionalData: [UInt8]) throws -> Data {
        var nonce = [UInt8](repeating: 0, count: SeekableChunkGeometry.nonceBytes)
        randombytes_buf(&nonce, nonce.count)
        var sealed = [UInt8](repeating: 0, count: plaintext.count + SeekableChunkGeometry.tagBytes)
        let status = crypto_aead_xchacha20poly1305_ietf_encrypt(&sealed, nil, [UInt8](plaintext), UInt64(plaintext.count),
                                                                additionalData, UInt64(additionalData.count),
                                                                nil, nonce, keyBytes)
        guard status == 0 else { throw VideoRepairError.encryptionFailed }
        return Data(nonce) + Data(sealed)
    }
}
