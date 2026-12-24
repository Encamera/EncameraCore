//
//  CloudKitRecordRepairTests.swift
//  EncameraVideoRepairTests
//

import CloudKit
import XCTest
@testable import EncameraCore
@testable import EncameraVideoRepair

final class CloudKitRecordRepairTests: VideoRepairTestCase {

    private let recordName = MediaRecordName.componentRecordName(mediaID: "1D95DA71-C92A-435B-88DF-EE775189F86D", type: .video)
    private let albumID = "album"
    private var database: RecordDatabase!

    override func setUpWithError() throws {
        try super.setUpWithError()
        database = try RecordDatabase()
    }

    private func makeRepair(refreshLocalState: @escaping (String) async -> Void = { _ in }) -> CloudKitVideoRecordRepair {
        CloudKitVideoRecordRepair(adapter: database, refreshLocalState: refreshLocalState)
    }

    private func storeVideo(header: SeekableEncryptedHeader, chunks: [Data]) throws {
        let record = CKRecord(recordType: CloudKitSchema.EncMedia.recordType,
                              recordID: CKRecord.ID(recordName: recordName, zoneID: CKRecordZone.ID(zoneName: CloudKitSchema.zoneName)))
        record[CloudKitSchema.EncMedia.albumID] = albumID as CKRecordValue
        record[CloudKitSchema.EncMedia.mediaID] = MediaRecordName.mediaID(from: recordName) as CKRecordValue
        record[CloudKitSchema.EncMedia.mediaType] = Int64(MediaType.video.rawValue) as CKRecordValue
        record[CloudKitSchema.EncMedia.createdAt] = Date(timeIntervalSince1970: 1_600_000_000) as CKRecordValue
        record[CloudKitSchema.EncMedia.sizeBytes] = Int64(12_345) as CKRecordValue
        record[CloudKitSchema.EncMedia.keyFingerprint] = key.keyFingerprint as CKRecordValue
        record[CloudKitSchema.EncMedia.chunkCount] = Int64(header.chunkCount) as CKRecordValue
        record[CloudKitSchema.EncMedia.plaintextLength] = Int64(header.plaintextLength) as CKRecordValue
        record[CloudKitSchema.EncMedia.encHeader] = header.encoded() as CKRecordValue
        database.store(record)
        for (index, chunk) in chunks.enumerated() { try storeChunk(chunk, at: index) }
    }

    private func storeChunk(_ chunk: Data, at index: Int) throws {
        let file = directory.appendingPathComponent(UUID().uuidString)
        try chunk.write(to: file)
        let record = CKRecord(recordType: ChunkedBlobSchema.Chunk.recordType,
                              recordID: CKRecord.ID(recordName: chunkName(index),
                                                    zoneID: CKRecordZone.ID(zoneName: ChunkedBlobSchema.zoneName)))
        record[ChunkedBlobSchema.Chunk.encChunk] = CKAsset(fileURL: file)
        database.store(record)
    }

    private func chunkName(_ index: Int) -> String {
        ChunkedBlobSchema.chunkRecordName(mediaRecordName: recordName, index: index)
    }

    private func serverHeader() throws -> SeekableEncryptedHeader {
        let bytes = database.record(named: recordName)?[CloudKitSchema.EncMedia.encHeader] as? Data
        return try SeekableEncryptedHeader.decode(try XCTUnwrap(bytes))
    }

    private func serverChunks() throws -> [Data] {
        try (0..<serverHeader().chunkCount).map { index in
            let asset = database.record(named: chunkName(index))?[ChunkedBlobSchema.Chunk.encChunk] as? CKAsset
            return try Data(contentsOf: try XCTUnwrap(asset?.fileURL))
        }
    }

    private func decryptServerVideo() async throws -> Data {
        let reader = SeekableEncryptedReader(keyBytes: key.keyBytes, header: try serverHeader(),
                                             provider: RecordingChunkProvider(try serverChunks()))
        return try await reader.plaintext(range: 0..<reader.header.plaintextLength)
    }

    func testLooksRepairableReadsOnlyTheHeaderAndFirstChunk() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        try storeVideo(header: committed.header, chunks: uploaded.chunks)
        var fetched: [String] = []
        database.willFetch = { fetched.append($0) }
        let mismatched = await makeRepair().looksRepairable(recordName: recordName, keys: [key])
        XCTAssertTrue(mismatched)
        XCTAssertEqual(fetched, [recordName, chunkName(0)])
        let wrongKey = await makeRepair().looksRepairable(recordName: recordName, keys: [otherKey])
        let missing = await makeRepair().looksRepairable(recordName: "missing#1", keys: [key])
        XCTAssertFalse(wrongKey)
        XCTAssertFalse(missing)
    }

    // MARK: - One run

    func testRepairSavesOnlyTheHeader() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        try storeVideo(header: committed.header, chunks: uploaded.chunks)

        let outcome = try await makeRepair().repairRecord(named: recordName, keys: [otherKey, key])

        XCTAssertEqual(outcome, .repaired)
        XCTAssertEqual(database.savedRecordNames, [recordName])
        XCTAssertEqual(database.lastSavedKeys, [CloudKitSchema.EncMedia.encHeader])
        let record = try XCTUnwrap(database.record(named: recordName))
        XCTAssertEqual(record[CloudKitSchema.EncMedia.albumID] as? String, albumID)
        XCTAssertEqual(record[CloudKitSchema.EncMedia.sizeBytes] as? Int64, 12_345)
        XCTAssertEqual(record[CloudKitSchema.EncMedia.keyFingerprint] as? String, key.keyFingerprint)
    }

    func testVideoReadsBackAsTheOriginalAfterRepair() async throws {
        let video = makeVideo()
        let metadata = Data("metadata".utf8)
        let (committed, uploaded) = (try encrypt(video, metadata: metadata), try encrypt(video, metadata: metadata))
        try storeVideo(header: committed.header, chunks: uploaded.chunks)

        _ = try await makeRepair().repairRecord(named: recordName, keys: [key])

        let decrypted = try await decryptServerVideo()
        XCTAssertEqual(decrypted, video)
        let header = try serverHeader()
        XCTAssertEqual(header.openMetadata(keyBytes: key.keyBytes), metadata)
        XCTAssertEqual(header.mutablePlaintext.readLE(at: 0) as UInt32, key.stampPrefix)
        let again = try await makeRepair().repairRecord(named: recordName, keys: [key])
        XCTAssertEqual(again, .alreadyHealthy)
    }

    // MARK: - Two runs

    func testChunksFromTwoRunsAreRepaired() async throws {
        let video = makeVideo()
        let (committed, first, second) = (try encrypt(video), try encrypt(video), try encrypt(video))
        try storeVideo(header: committed.header, chunks: Array(first.chunks[0..<4] + second.chunks[4..<6]))

        let outcome = try await makeRepair().repairRecord(named: recordName, keys: [key])

        XCTAssertEqual(outcome, .repaired)
        XCTAssertEqual(database.savedRecordNames, [chunkName(4), chunkName(5), recordName], "the header is saved last")
        let decrypted = try await decryptServerVideo()
        XCTAssertEqual(decrypted, video)
    }

    func testInterruptionBetweenChunksAndHeaderCanBeRepairedAgain() async throws {
        struct Interrupted: Error {}
        let video = makeVideo()
        let (committed, first, second) = (try encrypt(video), try encrypt(video), try encrypt(video))
        try storeVideo(header: committed.header, chunks: Array(first.chunks[0..<4] + second.chunks[4..<6]))
        for interruptedRecord in [chunkName(5), recordName] {
            database.willSave = { if $0.recordID.recordName == interruptedRecord { throw Interrupted() } }
            do {
                _ = try await makeRepair().repairRecord(named: recordName, keys: [key])
                XCTFail("precondition: the repair is interrupted")
            } catch {}
        }
        database.willSave = nil

        let outcome = try await makeRepair().repairRecord(named: recordName, keys: [key])

        XCTAssertEqual(outcome, .repaired)
        let decrypted = try await decryptServerVideo()
        XCTAssertEqual(decrypted, video)
    }

    func testAStoppedRepairNeverLeavesARunWithOneChunk() async throws {
        struct Interrupted: Error {}
        // Runs of 4 and 3, so the smaller one, and so what is re-encrypted, is known.
        let video = makeVideo(byteCount: 6 * Self.chunkSize + 99)
        let (committed, first, second) = (try encrypt(video), try encrypt(video), try encrypt(video))
        try storeVideo(header: committed.header, chunks: Array(first.chunks[0..<4] + second.chunks[4..<7]))
        database.willSave = { if $0.recordID.recordName == self.chunkName(6) { throw Interrupted() } }
        do {
            _ = try await makeRepair().repairRecord(named: recordName, keys: [key])
            XCTFail("precondition: the repair is interrupted")
        } catch {}
        XCTAssertEqual(database.savedRecordNames, [chunkName(4)], "the last two chunks of the run stay together")
        database.willSave = nil

        let outcome = try await makeRepair().repairRecord(named: recordName, keys: [key])

        XCTAssertEqual(outcome, .repaired)
        let decrypted = try await decryptServerVideo()
        XCTAssertEqual(decrypted, video)
    }

    func testSaveBatchesKeepEachRunsLastTwoChunksTogether() {
        XCTAssertEqual(CloudKitVideoRecordRepair.saveBatches(of: [4]), [[4]])
        XCTAssertEqual(CloudKitVideoRecordRepair.saveBatches(of: [4, 5]), [[4, 5]])
        XCTAssertEqual(CloudKitVideoRecordRepair.saveBatches(of: [1, 2, 3, 4]), [[1], [2], [3, 4]])
    }

    // MARK: - Other devices

    /// Another device replaces the header while this one is about to save its own.
    func testHeaderChangedByAnotherDeviceIsNotOverwritten() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        try storeVideo(header: committed.header, chunks: uploaded.chunks)
        var fetches = 0
        database.willFetch = { [recordName, database] name in
            guard name == recordName else { return }
            fetches += 1
            guard fetches == 2 else { return }
            let record = CKRecord(recordType: CloudKitSchema.EncMedia.recordType,
                                  recordID: CKRecord.ID(recordName: recordName,
                                                        zoneID: CKRecordZone.ID(zoneName: CloudKitSchema.zoneName)))
            record[CloudKitSchema.EncMedia.encHeader] = uploaded.header.encoded() as CKRecordValue
            database?.store(record)
        }

        let outcome = try await makeRepair().repairRecord(named: recordName, keys: [key])

        XCTAssertEqual(outcome, .alreadyHealthy)
        XCTAssertEqual(database.savedRecordNames, [])
        XCTAssertEqual(try serverHeader(), uploaded.header)
    }

    func testAConflictOnAnotherFieldIsRetriedOnce() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        try storeVideo(header: committed.header, chunks: uploaded.chunks)
        var conflicts = 0
        database.willSave = { _ in
            guard conflicts == 0 else { return }
            conflicts += 1
            throw CKError(.serverRecordChanged)
        }
        let outcome = try await makeRepair().repairRecord(named: recordName, keys: [key])
        XCTAssertEqual(outcome, .repaired)
        XCTAssertEqual(conflicts, 1)
    }

    func testTwoDevicesRepairingTogetherLeaveAReadableVideo() async throws {
        let video = makeVideo()
        // A split at 1 or 5 would leave one chunk of a run, which is never repairable.
        for split in 2..<5 {
            database = try RecordDatabase()
            let (committed, first, second) = (try encrypt(video), try encrypt(video), try encrypt(video))
            try storeVideo(header: committed.header, chunks: Array(first.chunks[0..<split] + second.chunks[split..<6]))
            let (one, other) = (makeRepair(), makeRepair())
            async let a = one.repairRecord(named: recordName, keys: [key])
            async let b = other.repairRecord(named: recordName, keys: [key])
            let outcomes = try await [a, b]
            XCTAssertTrue(outcomes.allSatisfy { $0 == .repaired || $0 == .alreadyHealthy }, "\(outcomes)")
            let decrypted = try await decryptServerVideo()
            XCTAssertEqual(decrypted, video, "split at \(split)")
        }
    }

    // MARK: - Nothing to repair

    func testDamagedChunkLeavesTheRecordUntouched() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        var chunks = uploaded.chunks
        chunks[3] = corrupted(chunks[3])
        try storeVideo(header: committed.header, chunks: chunks)
        let outcome = try await makeRepair().repairRecord(named: recordName, keys: [key])
        XCTAssertEqual(outcome, .damaged(unreadableChunks: [3]))
        XCTAssertEqual(database.savedRecordNames, [])
    }

    func testAKeyThatDoesNotFitLeavesTheRecordUntouched() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        try storeVideo(header: committed.header, chunks: uploaded.chunks)
        let outcome = try await makeRepair().repairRecord(named: recordName, keys: [otherKey])
        XCTAssertEqual(outcome, .noKeyFits)
        XCTAssertEqual(database.savedRecordNames, [])
    }

    func testCancellationSavesNothing() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        try storeVideo(header: committed.header, chunks: uploaded.chunks)
        let repair = makeRepair()
        database.willFetch = { [name = chunkName(3)] in
            if $0 == name { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let task = Task { [recordName, key] in try await repair.repairRecord(named: recordName, keys: [key]) }
        do {
            _ = try await task.value
            XCTFail("a cancelled repair must throw")
        } catch is CancellationError {}
        XCTAssertEqual(database.savedRecordNames, [])
    }

    func testAMissingRecordIsReported() async throws {
        do {
            _ = try await makeRepair().repairRecord(named: recordName, keys: [key])
            XCTFail("expected notFound")
        } catch CloudKitMediaStoreError.notFound {}
    }

    // MARK: - Playback

    /// The coordinator keeps the header it last saw, so without a refresh playback
    /// would go on using the wrong one until the next sync.
    func testPlaybackAfterRepairUsesTheNewHeader() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        try storeVideo(header: committed.header, chunks: uploaded.chunks)
        let defaults = makeIsolatedDefaults()
        let container = CloudKitContainer(accountStatusProvider: StubAccountStatusProvider(status: .available),
                                          zoneProvisioner: StubZoneProvisioner(),
                                          zoneLister: StubZoneLister(),
                                          subscriptionProvisioner: StubSubscriptionProvisioner(),
                                          defaults: defaults)
        let chunkStore = CloudKitChunkedBlobStore(container: container, adapter: database,
                                                  zoneProvisioner: StubZoneProvisioner(), defaults: defaults)
        let store = CloudKitMediaStore(container: container, adapter: database, defaults: defaults, chunkStore: chunkStore)
        let coordinator = CloudKitSyncCoordinator.forTesting(
            albumID: albumID, store: store,
            cache: CloudKitBlobCache(baseDir: directory.appendingPathComponent("cache"), maxBytes: 100 << 20),
            indexStore: MediaIndexStore(keyBytes: key.keyBytes, indexURL: directory.appendingPathComponent("album.encindex")),
            bus: FileOperationBus(),
            uploadQueue: CloudKitUploadQueue(baseDir: directory.appendingPathComponent("queue")),
            deleteQueue: CloudKitMediaDeleteQueue(suiteName: makeIsolatedSuiteName()),
            chunkStore: chunkStore)
        try await coordinator.sync()
        let before = try await coordinator.chunkedBlobInfo(recordName: recordName)
        XCTAssertEqual(before?.encHeader, committed.header.encoded(), "precondition: the wrong header is in memory")
        _ = try await coordinator.ensureBlobLocal(recordName: recordName, albumID: albumID) { _ in }

        let outcome = try await CloudKitVideoRecordRepair(coordinator: coordinator, adapter: database)
            .repairRecord(named: recordName, keys: [key])

        XCTAssertEqual(outcome, .repaired)
        let after = try await coordinator.chunkedBlobInfo(recordName: recordName)
        XCTAssertEqual(after?.encHeader, try serverHeader().encoded())
        let file = try await coordinator.ensureBlobLocal(recordName: recordName, albumID: albumID) { _ in }
        let reader = try SeekableEncryptedReader.forFile(file, keyBytes: key.keyBytes)
        let played = try await reader.plaintext(range: 0..<video.count)
        XCTAssertEqual(played, video)
    }
}
