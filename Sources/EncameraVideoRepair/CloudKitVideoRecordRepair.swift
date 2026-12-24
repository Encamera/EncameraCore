//
//  CloudKitVideoRecordRepair.swift
//  EncameraVideoRepair
//

import CloudKit
import EncameraCore
import Foundation

/// Repairs a chunked video in CloudKit by saving a corrected header on its
/// `EncMedia` record, for every device at once.
///
/// The whole video is downloaded and opened, one chunk at a time, before anything
/// is saved. When all chunks come from one run, the header is all that is saved.
/// Otherwise the chunks of the smaller runs are saved again first and the header
/// last.
///
/// A run's file ID can only be worked out from two of its chunks, or from the
/// header. So a repair that stops part-way must never leave a run with one chunk:
/// each run's last two chunks are saved in one atomic batch. That keeps a stopped
/// repair repairable. Two devices repairing one video settle on the same file ID, so they do
/// not undo each other's work.
///
/// Talks to the database adapter directly rather than through
/// `CloudKitMediaStore`, which has no reason to know about repairs.
public final class CloudKitVideoRecordRepair {

    private let adapter: CloudKitDatabaseAdapter
    private let refreshLocalState: (_ recordName: String) async -> Void
    private let mediaZoneID = CKRecordZone.ID(zoneName: CloudKitSchema.zoneName)
    private let chunkZoneID = CKRecordZone.ID(zoneName: ChunkedBlobSchema.zoneName)

    /// How often to start over when another device changes the record meanwhile.
    private static let maxAttempts = 3

    /// - Parameter coordinator: the coordinator that serves the video. After a
    ///   repair its cached copy is dropped and it syncs, because it keeps the header
    ///   it last saw in memory and would go on using the wrong one.
    public convenience init(coordinator: CloudKitSyncCoordinator,
                            adapter: CloudKitDatabaseAdapter = CKDatabaseAdapter(database: CloudKitContainer.shared.privateDB)) {
        self.init(adapter: adapter) { recordName in
            // The repair is done by now. If this fails, the next sync catches up.
            try? await coordinator.evictLocalCopy(recordName: recordName)
            try? await coordinator.sync()
        }
    }

    init(adapter: CloudKitDatabaseAdapter, refreshLocalState: @escaping (_ recordName: String) async -> Void) {
        self.adapter = adapter
        self.refreshLocalState = refreshLocalState
    }

    /// Repairs the video whose `EncMedia` record is named `recordName` if its header
    /// does not match its chunks.
    ///
    /// - Parameters:
    ///   - keys: the keys held on this device, the likeliest first.
    ///   - progress: 0...1, mostly the download.
    /// - Throws: a `VideoRepairError`, a `CloudKitMediaStoreError`, or
    ///   `CancellationError`.
    public func repairRecord(named recordName: String,
                             keys: [PrivateKey],
                             progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> VideoRepairOutcome {
        for _ in 0..<Self.maxAttempts {
            do {
                let outcome = try await repairOnce(recordName: recordName, keys: keys, progress: progress)
                // Healthy on the server means this device's copy is what is stale.
                if outcome == .repaired || outcome == .alreadyHealthy { await refreshLocalState(recordName) }
                return outcome
            } catch is HeaderChangedMeanwhile {
                continue
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as VideoRepairError {
                throw error
            } catch {
                let mapped = mapCKError(error)
                if case .cancelled = mapped { throw CancellationError() }
                throw mapped
            }
        }
        throw VideoRepairError.changedByAnotherDevice
    }

    /// Whether the record's video looks repairable, from its header and first chunk.
    /// False for a record that is not a chunked video, and when either cannot be
    /// fetched.
    public func looksRepairable(recordName: String, keys: [PrivateKey]) async -> Bool {
        guard let record = try? await fetchMediaRecord(recordName),
              let header = try? Self.header(of: record), header.chunkCount > 0,
              let firstChunk = try? await ServerChunkProvider(adapter: adapter, mediaRecordName: recordName, zoneID: chunkZoneID)
                .ciphertextChunk(at: 0)
        else { return false }
        return await HeaderMismatchDiagnosis.looksRepairable(header: header, firstChunk: firstChunk, keys: keys)
    }

    // MARK: - Steps

    /// The record's header is no longer the one the repair started from.
    private struct HeaderChangedMeanwhile: Error {}

    private func repairOnce(recordName: String, keys: [PrivateKey],
                            progress: @escaping @Sendable (Double) -> Void) async throws -> VideoRepairOutcome {
        let original = try Self.header(of: try await fetchMediaRecord(recordName))
        let chunks = ServerChunkProvider(adapter: adapter, mediaRecordName: recordName, zoneID: chunkZoneID)
        let diagnosis = try await HeaderMismatchDiagnosis.diagnose(header: original, chunks: chunks, keys: keys) {
            progress($0 * 0.9)
        }
        let corrected: CorrectedVideo
        switch diagnosis {
        case .healthy: return .alreadyHealthy
        case .unknown: return .noKeyFits
        case .damaged(_, _, let unreadableChunks): return .damaged(unreadableChunks: unreadableChunks)
        case .repairable(let key, let runs): corrected = try CorrectedVideo(correcting: original, key: key, runs: runs)
        }
        guard corrected.metadataOpens else { throw VideoRepairError.repairedCopyUnreadable }

        for run in corrected.chunksToReencryptByRun {
            for batch in Self.saveBatches(of: run) {
                try Task.checkCancellation()
                var ciphertexts: [Int: Data] = [:]
                for index in batch {
                    let ciphertext = try await corrected.ciphertext(ofChunk: index, original: chunks.ciphertextChunk(at: index))
                    guard await corrected.opens(ciphertext, asChunk: index) else { throw VideoRepairError.repairedCopyUnreadable }
                    ciphertexts[index] = ciphertext
                }
                guard try Self.header(of: try await fetchMediaRecord(recordName)) == original else { throw HeaderChangedMeanwhile() }
                try await saveChunks(ciphertexts, mediaRecordName: recordName)
            }
        }
        try Task.checkCancellation()
        try await saveHeader(corrected.header, replacing: original, recordName: recordName)

        let saved = try Self.header(of: try await fetchMediaRecord(recordName))
        guard saved == corrected.header else { throw HeaderChangedMeanwhile() }
        guard await corrected.opens(try await chunks.ciphertextChunk(at: 0), asChunk: 0) else {
            throw VideoRepairError.repairedCopyUnreadable
        }
        progress(1)
        return .repaired
    }

    /// Saves the header only while the record still holds `original`. A conflict is
    /// fetched again once: another field may have changed, not the header.
    private func saveHeader(_ header: SeekableEncryptedHeader, replacing original: SeekableEncryptedHeader,
                            recordName: String) async throws {
        let maxSaves = 2
        for save in 1...maxSaves {
            let record = try await fetchMediaRecord(recordName)
            guard try Self.header(of: record) == original else { throw HeaderChangedMeanwhile() }
            record[CloudKitSchema.EncMedia.encHeader] = header.encoded() as CKRecordValue
            do {
                _ = try await adapter.save(records: [record], savePolicy: .ifServerRecordUnchanged,
                                           perRecordProgress: { _, _ in })
                return
            } catch {
                guard save < maxSaves, case .conflict = mapCKError(error) else { throw error }
            }
        }
    }

    /// One chunk at a time, except the run's last two, which go together.
    static func saveBatches(of run: [Int]) -> [[Int]] {
        guard run.count > 2 else { return [run] }
        return run.dropLast(2).map { [$0] } + [Array(run.suffix(2))]
    }

    /// Saves the chunks in one operation. The chunk zone is a custom zone, where a
    /// save is atomic by default: all of them are written or none.
    private func saveChunks(_ ciphertexts: [Int: Data], mediaRecordName: String) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("video-repair-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = try ciphertexts.keys.sorted().map { index -> CKRecord in
            let file = directory.appendingPathComponent("c\(index)")
            try ciphertexts[index]!.write(to: file)
            let name = ChunkedBlobSchema.chunkRecordName(mediaRecordName: mediaRecordName, index: index)
            let record = CKRecord(recordType: ChunkedBlobSchema.Chunk.recordType,
                                  recordID: CKRecord.ID(recordName: name, zoneID: chunkZoneID))
            record[ChunkedBlobSchema.Chunk.mediaRecordName] = mediaRecordName as CKRecordValue
            record[ChunkedBlobSchema.Chunk.chunkIndex] = Int64(index) as CKRecordValue
            record[ChunkedBlobSchema.Chunk.encChunk] = CKAsset(fileURL: file)
            record[ChunkedBlobSchema.Chunk.schemaVersion] = ChunkedBlobSchema.currentSchemaVersion as CKRecordValue
            return record
        }
        let saved = try await adapter.save(records: records, savePolicy: .allKeys, perRecordProgress: { _, _ in })
        guard saved.count == records.count else {
            throw ChunkedBlobError.saveVerificationFailed(expected: records.count, saved: saved.count)
        }
    }

    // MARK: - The media record

    /// The record with its header field only. Saving it sends nothing else.
    private func fetchMediaRecord(_ recordName: String) async throws -> CKRecord {
        let recordID = CKRecord.ID(recordName: recordName, zoneID: mediaZoneID)
        let fetched = try await adapter.fetch(recordIDs: [recordID], desiredKeys: [CloudKitSchema.EncMedia.encHeader],
                                              perRecordProgress: { _, _ in })
        guard let record = fetched[recordID] else { throw CloudKitMediaStoreError.notFound }
        return record
    }

    private static func header(of record: CKRecord) throws -> SeekableEncryptedHeader {
        guard let bytes = record[CloudKitSchema.EncMedia.encHeader] as? Data else { throw VideoRepairError.notAChunkedVideo }
        return try SeekableEncryptedHeader.decode(bytes)
    }
}

/// Reads chunks from the server every time. The app's chunk cache is no use here:
/// it is keyed by the header's file ID, which is the value in doubt.
private final class ServerChunkProvider: SeekableChunkProviding, @unchecked Sendable {
    private let adapter: CloudKitDatabaseAdapter
    private let mediaRecordName: String
    private let zoneID: CKRecordZone.ID

    init(adapter: CloudKitDatabaseAdapter, mediaRecordName: String, zoneID: CKRecordZone.ID) {
        self.adapter = adapter
        self.mediaRecordName = mediaRecordName
        self.zoneID = zoneID
    }

    func ciphertextChunk(at index: Int) async throws -> Data {
        let name = ChunkedBlobSchema.chunkRecordName(mediaRecordName: mediaRecordName, index: index)
        let recordID = CKRecord.ID(recordName: name, zoneID: zoneID)
        let fetched = try await adapter.fetch(recordIDs: [recordID], desiredKeys: [ChunkedBlobSchema.Chunk.encChunk],
                                              qualityOfService: .userInitiated, perRecordProgress: { _, _ in })
        guard let record = fetched[recordID] else { throw ChunkedBlobError.chunkNotFound(name) }
        guard let file = (record[ChunkedBlobSchema.Chunk.encChunk] as? CKAsset)?.fileURL else {
            throw ChunkedBlobError.chunkAssetMissing(name)
        }
        defer { CKDatabaseAdapter.discardSnapshot(at: file) }
        return try Data(contentsOf: file)
    }
}
