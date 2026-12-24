//
//  HeaderMismatchDiagnosis.swift
//  EncameraVideoRepair
//
//  Finds ENC3 videos whose header names a file ID their chunks were not encrypted
//  with. Two devices that re-encrypted the same legacy video at the same time, on
//  versions that drew a random file ID for each re-encryption, could leave one
//  device's header over the other's chunks. Every chunk is bound to its file ID, so
//  such a video opens with no key, although its data is intact.
//
//  This target is a one-off for those videos. It uses EncameraCore's ENC3 reader and
//  types; EncameraCore does not know it exists.
//

import EncameraCore
import Foundation

/// The chunks of a video that were encrypted together, under one file ID.
public struct EncryptionRun: Equatable, Sendable {
    public let fileID: Data
    /// In ascending order. Each one authenticated under `fileID`.
    public let chunkIndices: [Int]
}

/// What is wrong with an ENC3 video that does not open.
public enum HeaderMismatchDiagnosis {
    /// A key opens the first chunk under the header as it is.
    case healthy
    /// Every chunk is intact, under a file ID other than the header's or under
    /// several. `runs` covers every chunk, the largest run first.
    case repairable(key: PrivateKey, runs: [EncryptionRun])
    /// `key` is the video's key, but the chunks in `unreadableChunks` open under no
    /// file ID.
    case damaged(key: PrivateKey, runs: [EncryptionRun], unreadableChunks: [Int])
    /// None of the keys fits, or the header's sizes contradict each other.
    case unknown

    /// Diagnoses a video from its header and chunks. Reads one chunk of a healthy
    /// video, and every chunk of one that is not. Changes nothing.
    ///
    /// - Parameters:
    ///   - keys: the keys held on this device, the likeliest first.
    ///   - progress: the fraction of the chunks examined, 0...1. Not called for a
    ///     healthy video.
    /// - Throws: what `chunks` throws, or `CancellationError`.
    public static func diagnose(header: SeekableEncryptedHeader,
                                chunks: SeekableChunkProviding,
                                keys: [PrivateKey],
                                progress: @Sendable (Double) -> Void = { _ in }) async throws -> HeaderMismatchDiagnosis {
        let chunkCount = header.chunkCount
        guard chunkCount > 0, chunkCount == header.geometry.chunkCount else { return .unknown }

        let firstChunk = try await chunks.ciphertextChunk(at: 0)
        for key in keys where await opens(firstChunk, at: 0, fileID: header.fileID, header: header, key: key) {
            return .healthy
        }
        guard let key = try await findKeyByContent(among: keys, firstChunk: firstChunk, chunks: chunks,
                                                   chunkCount: chunkCount) else {
            return .unknown
        }

        // The header's own ID stays a candidate: some of the chunks may be its own.
        var chunksByFileID: [Data: [Int]] = [header.fileID: []]
        var unsolved: [(index: Int, equation: ChunkTagEquation)] = []
        var unreadable: [Int] = []
        for index in 0..<chunkCount {
            try Task.checkCancellation()
            let ciphertext = index == 0 ? firstChunk : try await chunks.ciphertextChunk(at: index)
            if let fileID = await fileIDOpening(ciphertext, at: index, candidates: Array(chunksByFileID.keys),
                                                header: header, key: key) {
                chunksByFileID[fileID, default: []].append(index)
            } else if let equation = ChunkTagEquation(ciphertext: [UInt8](ciphertext), index: index,
                                                      header: header, keyBytes: key.keyBytes) {
                var isSolved = false
                for (position, other) in unsolved.enumerated() {
                    guard let fileID = ChunkTagEquation.solveForSharedFileID(other.equation, equation),
                          await opens(ciphertext, at: index, fileID: fileID, header: header, key: key) else { continue }
                    let otherCiphertext = try await chunks.ciphertextChunk(at: other.index)
                    guard await opens(otherCiphertext, at: other.index, fileID: fileID, header: header, key: key) else { continue }
                    chunksByFileID[fileID] = [other.index, index]
                    unsolved.remove(at: position)
                    isSolved = true
                    break
                }
                if !isSolved { unsolved.append((index, equation)) }
            } else {
                unreadable.append(index)
            }
            progress(Double(index + 1) / Double(chunkCount))
        }

        // Every device has to settle on the same first run, hence the tie-break.
        let runs = chunksByFileID.filter { !$0.value.isEmpty }
            .map { EncryptionRun(fileID: $0.key, chunkIndices: $0.value.sorted()) }
            .sorted {
                $0.chunkIndices.count != $1.chunkIndices.count
                    ? $0.chunkIndices.count > $1.chunkIndices.count
                    : $0.fileID.lexicographicallyPrecedes($1.fileID)
            }
        unreadable += unsolved.map(\.index)
        guard unreadable.isEmpty else { return .damaged(key: key, runs: runs, unreadableChunks: unreadable.sorted()) }
        return .repairable(key: key, runs: runs)
    }

    /// Whether the video looks like one this target repairs, judged from its header
    /// and first chunk alone: no key opens the chunk under the header, but one of
    /// them decrypts it to real content. Cheap enough to run whenever a video fails
    /// to open; only `diagnose` decides.
    public static func looksRepairable(header: SeekableEncryptedHeader, firstChunk: Data, keys: [PrivateKey]) async -> Bool {
        guard header.chunkCount > 0, header.chunkCount == header.geometry.chunkCount else { return false }
        for key in keys where await opens(firstChunk, at: 0, fileID: header.fileID, header: header, key: key) {
            return false
        }
        let ciphertext = [UInt8](firstChunk)
        return keys.contains {
            ChunkContentProbe.holdsContent(ciphertext: ciphertext, keyBytes: $0.keyBytes, isFirstChunk: true)
        }
    }

    // MARK: - Keys

    /// How many chunks to look at before concluding that no key fits. A chunk of
    /// well-compressed video can pass for noise under its own key, so one is not
    /// enough.
    private static let probedChunkCount = 8

    private static func findKeyByContent(among keys: [PrivateKey],
                                         firstChunk: Data,
                                         chunks: SeekableChunkProviding,
                                         chunkCount: Int) async throws -> PrivateKey? {
        let step = max(1, chunkCount / probedChunkCount)
        for index in stride(from: 0, to: chunkCount, by: step).prefix(probedChunkCount) {
            try Task.checkCancellation()
            let ciphertext = [UInt8](index == 0 ? firstChunk : try await chunks.ciphertextChunk(at: index))
            if let key = keys.first(where: {
                ChunkContentProbe.holdsContent(ciphertext: ciphertext, keyBytes: $0.keyBytes, isFirstChunk: index == 0)
            }) {
                return key
            }
        }
        return nil
    }

    // MARK: - Proof

    private static func fileIDOpening(_ ciphertext: Data, at index: Int, candidates: [Data],
                                      header: SeekableEncryptedHeader, key: PrivateKey) async -> Data? {
        for fileID in candidates where await opens(ciphertext, at: index, fileID: fileID, header: header, key: key) {
            return fileID
        }
        return nil
    }

    /// Whether the chunk authenticates under `fileID`, by the reader playback uses.
    private static func opens(_ ciphertext: Data, at index: Int, fileID: Data,
                              header: SeekableEncryptedHeader, key: PrivateKey) async -> Bool {
        let reader = SeekableEncryptedReader(keyBytes: key.keyBytes,
                                             header: header.replacingFileID(with: fileID),
                                             provider: FetchedChunkProvider(ciphertext: ciphertext))
        return (try? await reader.plaintextChunk(at: index)) != nil
    }
}

/// Serves one chunk that was already fetched, whatever index is asked for.
struct FetchedChunkProvider: SeekableChunkProviding {
    let ciphertext: Data

    func ciphertextChunk(at index: Int) async throws -> Data { ciphertext }
}

extension SeekableEncryptedHeader {
    /// The same header naming `fileID`. The metadata section is sealed under the old
    /// ID and no longer opens; that does not matter for reading chunks.
    func replacingFileID(with fileID: Data) -> SeekableEncryptedHeader {
        SeekableEncryptedHeader(chunkSize: chunkSize,
                                plaintextLength: plaintextLength,
                                chunkCount: chunkCount,
                                fileID: fileID,
                                mutablePlaintext: mutablePlaintext,
                                encryptedMetadata: encryptedMetadata)
    }
}
