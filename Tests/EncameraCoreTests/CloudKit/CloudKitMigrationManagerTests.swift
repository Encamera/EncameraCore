//
//  CloudKitMigrationManagerTests.swift
//  EncameraCoreTests
//
//  Planning coverage for the local -> CloudKit migration engine: every component
//  becomes a stable, deterministically-named work item; re-planning is idempotent
//  and preserves progress; `.cloudKit` albums are rejected (local-only safety).
//

import XCTest
import CloudKit
import Combine
@testable import EncameraCore

@MainActor
final class CloudKitMigrationManagerTests: XCTestCase {

    private func randomKey() -> [UInt8] { (0..<32).map { _ in UInt8.random(in: 0...255) } }

    private func makeAlbum(storage: StorageType = .local) -> Album {
        let key = PrivateKey(keyBytes: randomKey(), creationDate: Date())
        return Album(name: "mig-\(UUID().uuidString)", storageOption: storage, creationDate: Date(), key: key,
                     albumID: storage == .cloudKit ? UUID().uuidString : nil)
    }

    private func makeManager(for album: Album) -> (CloudKitMigrationManager, MockAlbumManager) {
        let keyManager = DemoKeyManager()
        keyManager.currentKey = album.key
        let albumManager = MockAlbumManager(keyManager: keyManager)
        let store = MockCloudKitMediaStore()
        return (CloudKitMigrationManager(albumManager: albumManager, storeFactory: { _ in store }), albumManager)
    }

    private func tinyPNG() -> Data {
        TestImageData.png()
    }

    private func makePhoto(id: String = UUID().uuidString) throws -> InteractableMedia<CleartextMedia> {
        try InteractableMedia(underlyingMedia: [
            CleartextMedia(source: .data(tinyPNG()), mediaType: .photo, id: id)
        ])
    }

    /// Lays down `count` real encrypted photos in a fresh local album and returns it.
    private func seedLocalAlbum(count: Int, albumManager: AlbumManaging, album: Album) async throws -> [String] {
        let model = album.storageOption.modelForType.init(album: album)
        try model.initializeDirectories()
        let backend = DiskMediaBackend()
        await backend.configure(for: album, albumManager: albumManager)
        var ids: [String] = []
        for _ in 0..<count {
            let id = UUID().uuidString
            _ = try await backend.save(media: try makePhoto(id: id), metadata: nil, progress: { _ in })
            ids.append(id)
        }
        return ids
    }

    private func makeExecutableManager(for album: Album) -> (CloudKitMigrationManager, MockAlbumManager, MockCloudKitMediaStore) {
        let keyManager = DemoKeyManager()
        keyManager.currentKey = album.key
        let albumManager = MockAlbumManager(keyManager: keyManager)
        let store = MockCloudKitMediaStore()
        let manager = CloudKitMigrationManager(albumManager: albumManager, storeFactory: { _ in store })
        return (manager, albumManager, store)
    }

    private func sourceEncURL(album: Album, id: String) -> URL {
        album.storageOption.modelForType.init(album: album).driveURLForMedia(withID: id, type: .photo)
    }

    private func cleanup(_ album: Album) {
        let model = album.storageOption.modelForType.init(album: album)
        try? FileManager.default.removeItem(at: model.baseURL)
        try? FileManager.default.removeItem(at: MigrationPlanStore.planURL(for: album))
        if let markerID = CloudKitAlbumMarker.albumID(matching: album) {
            try? CloudKitAlbumMarker.remove(albumID: markerID)
        }
        try? MediaIndexStore.clearAllIndexes()
    }

    // MARK: - merge (pure)

    func testMergePreservesProgressResetsFailedKeepsDeletedAndAbsentInProgress() {
        let a = MigrationItem(mediaID: "a", recordName: "a#0", mediaType: .photo, createdAt: Date(), sizeBytes: 10, state: .verified)
        let b = MigrationItem(mediaID: "b", recordName: "b#0", mediaType: .photo, createdAt: Date(), sizeBytes: 10, state: .failed, lastError: "boom")
        let c = MigrationItem(mediaID: "c", recordName: "c#0", mediaType: .photo, createdAt: Date(), sizeBytes: 10, state: .sourceDeleted)
        let d = MigrationItem(mediaID: "d", recordName: "d#0", mediaType: .photo, createdAt: Date(), sizeBytes: 10, state: .uploading)

        let freshA = MigrationItem(mediaID: "a", recordName: "a#0", mediaType: .photo, createdAt: Date(), sizeBytes: 99)
        let freshB = MigrationItem(mediaID: "b", recordName: "b#0", mediaType: .photo, createdAt: Date(), sizeBytes: 99)
        let freshE = MigrationItem(mediaID: "e", recordName: "e#0", mediaType: .photo, createdAt: Date(), sizeBytes: 99)

        let merged = CloudKitMigrationManager.merge(existing: [a, b, c, d], enumerated: [freshA, freshB, freshE],
                                                    reopensReturnedSources: true)
        let byRecord = Dictionary(uniqueKeysWithValues: merged.map { ($0.recordName, $0) })

        XCTAssertEqual(byRecord["a#0"]?.state, .verified, "in-progress/verified items keep their state")
        XCTAssertEqual(byRecord["a#0"]?.sizeBytes, 10, "preserved items keep their prior fields")
        XCTAssertEqual(byRecord["b#0"]?.state, .pending, "a failed item is reset to pending so it retries")
        XCTAssertEqual(byRecord["b#0"]?.sizeBytes, 99, "and refreshed with the current size")
        XCTAssertEqual(byRecord["e#0"]?.state, .pending, "a newly-seen file becomes a pending item")
        XCTAssertEqual(byRecord["c#0"]?.state, .sourceDeleted, "a completed item absent from disk is preserved")
        XCTAssertEqual(byRecord["d#0"]?.state, .uploading,
                       "an in-progress item absent from disk is preserved, not dropped, so its CloudKit progress isn't lost")
        XCTAssertEqual(merged.count, 5)
    }

    private func mergeItem(_ id: String, size: Int64 = 10, state: MigrationItemState = .pending) -> MigrationItem {
        MigrationItem(mediaID: id, recordName: "\(id)#0", mediaType: .photo, createdAt: Date(), sizeBytes: size, state: state)
    }

    func testMergeReopensSourceDeletedItemWhoseFileIsEnumeratedAgain() {
        var prior = mergeItem("a", state: .sourceDeleted)
        let request = MigrationPriorityRequest(reason: .viewed, requestedAt: Date(timeIntervalSince1970: 100))
        prior.priorityRequest = request
        prior.deferralReason = .missingKey

        let merged = CloudKitMigrationManager.merge(existing: [prior], enumerated: [mergeItem("a", size: 99)],
                                                    reopensReturnedSources: true)

        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.state, .pending, "a file that came back is moved and verified again")
        XCTAssertEqual(merged.first?.sizeBytes, 99, "with the size of the file now in the folder")
        XCTAssertEqual(merged.first?.priorityRequest, request)
        XCTAssertEqual(merged.first?.deferralReason, .missingKey)
    }

    func testMergeReopensSkippedItemWhoseFileIsEnumeratedAgain() {
        var prior = mergeItem("a", state: .skipped)
        prior.lastError = "source ciphertext missing"

        let merged = CloudKitMigrationManager.merge(existing: [prior], enumerated: [mergeItem("a", size: 99)],
                                                    reopensReturnedSources: true)

        XCTAssertEqual(merged.first?.state, .pending)
        XCTAssertNil(merged.first?.lastError, "the reopened item starts clean")
    }

    func testMergeKeepsSourceDeletedItemEnumerationCannotSee() {
        let merged = CloudKitMigrationManager.merge(existing: [mergeItem("a", state: .sourceDeleted),
                                                               mergeItem("b", state: .skipped)],
                                                    enumerated: [mergeItem("c")],
                                                    reopensReturnedSources: true)
        let byRecord = Dictionary(uniqueKeysWithValues: merged.map { ($0.recordName, $0) })

        XCTAssertEqual(byRecord["a#0"]?.state, .sourceDeleted)
        XCTAssertEqual(byRecord["b#0"]?.state, .skipped)
        XCTAssertEqual(byRecord["c#0"]?.state, .pending)
    }

    func testMergeKeepsInFlightItemsWhoseFileIsEnumeratedAgain() {
        let states: [MigrationItemState] = [.uploading, .uploaded, .verified, .removalPending]
        let existing = states.map { mergeItem($0.rawValue, state: $0) }

        let merged = CloudKitMigrationManager.merge(existing: existing,
                                                    enumerated: states.map { mergeItem($0.rawValue, size: 99) },
                                                    reopensReturnedSources: true)

        XCTAssertEqual(merged.map(\.state), states)
        XCTAssertTrue(merged.allSatisfy { $0.sizeBytes == 10 }, "in-flight items keep their prior fields")
    }

    func testMergeForMoveBackKeepsDoneItemsTheIndexStillLists() {
        let merged = CloudKitMigrationManager.merge(existing: [mergeItem("a", state: .sourceDeleted),
                                                               mergeItem("b", state: .skipped)],
                                                    enumerated: [mergeItem("a"), mergeItem("b")],
                                                    reopensReturnedSources: false)

        XCTAssertEqual(merged.map(\.state), [.sourceDeleted, .skipped],
                       "a move back's index can still list a record the move deleted")
    }

    // MARK: - Local-only safety

    func testPlanRejectsCloudKitAlbum() async throws {
        let album = makeAlbum(storage: .cloudKit)
        let (manager, _) = makeManager(for: album)
        do {
            _ = try await manager.plan(album: album)
            XCTFail("a .cloudKit album must not be planned for migration")
        } catch MigrationError.invalidSourceStorage(let storage) {
            XCTAssertEqual(storage, .cloudKit)
        }
    }

    // MARK: - Planning

    func testPlanCreatesPendingItemPerComponent() async throws {
        let album = makeAlbum()
        let (manager, albumManager) = makeManager(for: album)
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 3, albumManager: albumManager, album: album)
        let plan = try await manager.plan(album: album)

        XCTAssertEqual(plan.items.count, 3)
        XCTAssertEqual(Set(plan.items.map(\.mediaID)), Set(ids))
        XCTAssertTrue(plan.items.allSatisfy { $0.state == .pending })
        XCTAssertTrue(plan.items.allSatisfy { $0.sizeBytes > 0 }, "size is read from the on-disk ciphertext")
        XCTAssertTrue(plan.items.allSatisfy { $0.recordName == "\($0.mediaID)#\(MediaType.photo.rawValue)" })
        XCTAssertEqual(plan.source.storage, .local)
        XCTAssertEqual(manager.progress.totalCount, 3)
    }

    func testStableMediaIDsAndRecordNamesAcrossReplan() async throws {
        let album = makeAlbum()
        let (manager, albumManager) = makeManager(for: album)
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        let first = try await manager.plan(album: album)
        let second = try await manager.plan(album: album)

        XCTAssertEqual(Set(first.items.map(\.mediaID)), Set(ids),
                       "the plans being compared must cover every seeded component")
        XCTAssertEqual(first.items.map(\.recordName).sorted(), second.items.map(\.recordName).sorted())
        XCTAssertEqual(first.items.map(\.mediaID).sorted(), second.items.map(\.mediaID).sorted())
    }

    func testReplanPreservesProgressedItems() async throws {
        let album = makeAlbum()
        let (manager, albumManager) = makeManager(for: album)
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        _ = try await manager.plan(album: album)

        let store = MigrationPlanStore(album: album)
        let loaded = await store.load()
        var persisted = try XCTUnwrap(loaded)
        let verifiedRecord = persisted.items[0].recordName
        persisted.items[0].state = .verified
        try await store.save(persisted)

        let replanned = try await manager.plan(album: album)
        let item = try XCTUnwrap(replanned.items.first { $0.recordName == verifiedRecord })
        XCTAssertEqual(item.state, .verified, "re-planning must not undo work already done")
    }

    func testPlanPersistsEncryptedToDisk() async throws {
        let album = makeAlbum()
        let (manager, albumManager) = makeManager(for: album)
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        _ = try await manager.plan(album: album)

        XCTAssertTrue(FileManager.default.fileExists(atPath: MigrationPlanStore.planURL(for: album).path))
        let reloaded = await MigrationPlanStore(album: album).load()
        XCTAssertEqual(reloaded?.items.count, 1)

        let raw = try Data(contentsOf: MigrationPlanStore.planURL(for: album))
        XCTAssertFalse(raw.isEmpty)
        XCTAssertNil(try? JSONSerialization.jsonObject(with: raw),
                     "the checkpoint must not be readable as plaintext JSON")
        XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains(album.name),
                       "the album name must not be recoverable from the checkpoint on disk")
    }

    // MARK: - Execution

    func testHappyPathUploadsVerifiesAndDeletesSource() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 3, albumManager: albumManager, album: album)
        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        XCTAssertEqual(manager.progress.fractionComplete, 1.0, accuracy: 0.0001)
        XCTAssertEqual(store.uploadCalls.count, 3, "each component uploads exactly once")
        XCTAssertEqual(albumManager.finalizeCallCount, 1, "the album flips to CloudKit exactly once")
        XCTAssertFalse(FileManager.default.fileExists(atPath: MigrationPlanStore.planURL(for: album).path), "the checkpoint is removed on completion")

        for id in ids {
            XCTAssertFalse(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                           "the local original is deleted after a verified upload")
        }
    }

    /// The album record is flagged before the first upload, so other devices leave
    /// the half-filled album alone, and cleared when the move finalizes, so they
    /// adopt it.
    func testFinalizeToCloudKitClearsTheMigrationInProgressFlag() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }
        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        let saves = store.savedAlbumCalls
        let albumID = try XCTUnwrap(saves.first?.albumID)
        XCTAssertEqual(saves.first?.migrationInProgress, true,
                       "the record is flagged when the move creates it, before any item uploads")
        let firstUpload = try XCTUnwrap(store.callOrder.firstIndex { if case .upload = $0 { return true }; return false })
        let firstAlbumSave = try XCTUnwrap(store.callOrder.firstIndex(of: .saveAlbum(albumID: albumID)))
        XCTAssertLessThan(firstAlbumSave, firstUpload)
        XCTAssertEqual(saves.last?.migrationInProgress, false, "finalize clears the flag")
        let finalRecord = try await store.fetchAlbum(albumID: albumID)
        XCTAssertEqual(finalRecord?.migrationInProgress, false, "the finalized album reads as unflagged")
        XCTAssertEqual(albumManager.finalizeCallCount, 1)
    }

    /// A finalize whose flag clear fails keeps the checkpoint, so a resume clears it.
    func testAFailedFlagClearKeepsTheCheckpointForRetry() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }
        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        store.onUploadStarted = { store.saveAlbumError = CloudKitMediaStoreError.retry(after: 1) }

        await manager.start(album: album)

        guard case .failed = manager.state else { return XCTFail("expected .failed, got \(manager.state)") }
        XCTAssertEqual(albumManager.finalizeCallCount, 0, "the album does not flip while the record is still flagged")
        XCTAssertTrue(FileManager.default.fileExists(atPath: MigrationPlanStore.planURL(for: album).path),
                      "the checkpoint is kept for the retry")

        store.saveAlbumError = nil
        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        XCTAssertEqual(store.savedAlbumCalls.last?.migrationInProgress, false)
    }

    /// A move that fails on every resume saves the flagged record once, so its
    /// modification date ages and the flag can read as abandoned elsewhere.
    func testAResumeOfAFailingMoveDoesNotResaveTheFlaggedRecord() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }
        let ids = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        try Data(repeating: 0xAB, count: 64).write(to: sourceEncURL(album: album, id: ids[0]))

        await manager.start(album: album)
        guard case .failed = manager.state else { return XCTFail("expected .failed, got \(manager.state)") }
        let albumID = try XCTUnwrap(store.savedAlbumCalls.first?.albumID)
        let flaggedAt = try await store.fetchAlbum(albumID: albumID)?.recordModificationDate

        await manager.start(album: album, trigger: .automaticResume)

        guard case .failed = manager.state else { return XCTFail("expected .failed, got \(manager.state)") }
        XCTAssertEqual(store.savedAlbumCalls.map(\.migrationInProgress), [true],
                       "the resume finds the record already flagged and leaves it unsaved")
        let record = try await store.fetchAlbum(albumID: albumID)
        XCTAssertEqual(record?.migrationInProgress, true)
        XCTAssertEqual(record?.recordModificationDate, flaggedAt)
    }

    /// When the record cannot be read, the run saves it rather than assume it exists:
    /// every upload needs its parent on the server.
    func testAnUnreadableAlbumRecordIsSavedFlagged() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        store.fetchAlbumError = CloudKitMediaStoreError.retry(after: 1)
        defer { cleanup(album) }
        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        XCTAssertEqual(store.savedAlbumCalls.map(\.migrationInProgress), [true, false])
    }

    func testSourceNotDeletedWhenVerifyFails() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = false   // fetchMetadata stays empty -> verify fails
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        await manager.start(album: album)

        XCTAssertEqual(store.uploadCalls.count, 2, "items upload...")
        let loaded = await MigrationPlanStore(album: album).load()
        let plan = try XCTUnwrap(loaded)
        XCTAssertTrue(plan.items.allSatisfy { $0.state != .sourceDeleted }, "...but none are deleted without verification")
        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                          "the local original survives a failed verification")
        }
        if case .failed = manager.state {} else { XCTFail("expected a failed run, got \(manager.state)") }
    }

    func testMigrationPreservesPreviewsInGlobalThumbnailDirectory() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        let model = album.storageOption.modelForType.init(album: album)
        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: model.previewURLForMedia(withID: id).path),
                          "precondition: seeding produced a preview")
        }

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: model.previewURLForMedia(withID: id).path),
                          "the preview survives the move — the migrated album reads it from the same global path")
            try? FileManager.default.removeItem(at: model.previewURLForMedia(withID: id))
        }
    }

    func testMigrationCreatesMissingPreviewAndUploadsItAsTheThumbnail() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        let model = album.storageOption.modelForType.init(album: album)
        for id in ids {
            try FileManager.default.removeItem(at: model.previewURLForMedia(withID: id))
            DiskFileAccess.removeCachedPreview(forMediaID: id)
        }

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        for id in ids {
            let previewURL = model.previewURLForMedia(withID: id)
            defer { try? FileManager.default.removeItem(at: previewURL) }
            XCTAssertEqual(store.uploadCarriedThumbnail[MediaRecordName.componentRecordName(mediaID: id, type: .photo)], true,
                           "an item with no preview on disk is uploaded with one made from its file")
            XCTAssertTrue(FileManager.default.fileExists(atPath: previewURL.path))
            let decrypted = try await SecretFileHandler(keyBytes: album.key.keyBytes,
                                                        source: EncryptedMedia(source: .url(previewURL), mediaType: .preview, id: id))
                .decryptInMemory()
            XCTAssertNoThrow(try PreviewModel(source: decrypted), "the preview opens under the item's key")
        }
    }

    func testReRunAfterCompletionDoesNotReUpload() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        await manager.start(album: album)
        XCTAssertEqual(store.uploadCalls.count, 2)
        XCTAssertEqual(albumManager.finalizeCallCount, 1)

        await manager.start(album: album)
        XCTAssertEqual(store.uploadCalls.count, 2, "completed items are never re-uploaded")
        XCTAssertEqual(albumManager.finalizeCallCount, 1, "the album is not re-finalized")
    }

    func testResumingAnAlreadyUploadedItemVerifiesWithoutReUploading() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        let id = try XCTUnwrap(ids.first)
        let planned = try await manager.plan(album: album)
        let item = try XCTUnwrap(planned.items.first)

        store.metadataToReturn = [CloudKitMediaMetadata(
            recordName: item.recordName, albumID: try XCTUnwrap(planned.destination.cloudKitAlbumID), mediaID: item.mediaID, mediaType: item.mediaType,
            createdAt: item.createdAt, sizeBytes: item.sizeBytes, creationDeviceID: "mock",
            schemaVersion: 1, recordChangeTag: "tag"
        )]
        let planStore = MigrationPlanStore(album: album)
        let loaded = await planStore.load()
        var persisted = try XCTUnwrap(loaded)
        persisted.items[0].state = .uploaded
        try await planStore.save(persisted)

        await manager.start(album: album)

        XCTAssertTrue(store.uploadCalls.isEmpty, "an already-uploaded item is verified, not re-uploaded")
        XCTAssertEqual(manager.state, .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path))
    }

    /// An album checkpoint whose one item is in `state`, with its record in the
    /// destination album and since moved to another album from another device.
    private func runAlbumResumedWithItsRecordMovedToAnotherAlbum(state: MigrationItemState,
                                                                  file: StaticString = #filePath,
                                                                  line: UInt = #line) async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        defer { cleanup(album) }
        let ids = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        let id = try XCTUnwrap(ids.first)
        let planned = try await manager.plan(album: album)
        let item = try XCTUnwrap(planned.items.first)
        store.metadataToReturn = [CloudKitMediaMetadata(
            recordName: item.recordName, albumID: try XCTUnwrap(planned.destination.cloudKitAlbumID),
            mediaID: item.mediaID, mediaType: item.mediaType, createdAt: item.createdAt,
            sizeBytes: item.sizeBytes, creationDeviceID: "mock", schemaVersion: 1, recordChangeTag: "tag")]
        _ = try await store.reassignAlbum(recordNames: [item.recordName], toAlbumID: "another-album")
        let planStore = MigrationPlanStore(album: album)
        let loaded = await planStore.load()
        var persisted = try XCTUnwrap(loaded)
        persisted.items[0].state = state
        try await planStore.save(persisted)

        await manager.start(album: album)

        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                      "a record now in another album is not this move's copy, so the local original stays",
                      file: file, line: line)
        XCTAssertTrue(store.uploadCalls.isEmpty, "the other album's record is never saved over", file: file, line: line)
        let owner = try await store.confirmAlbum(recordName: item.recordName)
        XCTAssertEqual(owner, "another-album", file: file, line: line)
        XCTAssertEqual(manager.state, .completed, "the item is skipped, which is terminal", file: file, line: line)
    }

    func testResumingAnUploadedItemWhoseRecordWasMovedToAnotherAlbumKeepsTheLocalOriginal() async throws {
        try await runAlbumResumedWithItsRecordMovedToAnotherAlbum(state: .uploaded)
    }

    func testResumingAStaleVerifiedItemWhoseRecordWasMovedToAnotherAlbumKeepsTheLocalOriginal() async throws {
        try await runAlbumResumedWithItsRecordMovedToAnotherAlbum(state: .verified)
    }

    // MARK: - Parent reference ordering

    func testAlbumRecordIsSavedBeforeAnyUpload() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        store.enforceParentAlbumExists = true
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        await manager.start(album: album)

        let firstUpload = try XCTUnwrap(store.callOrder.firstIndex { if case .upload = $0 { return true }; return false })
        let savesBeforeUploads = store.callOrder[..<firstUpload].filter { if case .saveAlbum = $0 { return true }; return false }
        XCTAssertEqual(savesBeforeUploads.count, 1, "the album record is created up front, before the item loop")
        XCTAssertEqual(store.savedAlbumCalls.map(\.migrationInProgress), [true, false],
                       "the only other save is finalize clearing the in-progress flag")
        XCTAssertEqual(manager.state, .completed,
                       "uploads succeed because the parent album record already exists on the server")
        XCTAssertEqual(store.uploadCalls.count, 2)
    }

    // MARK: - Key fingerprint

    func testMigratedMediaIsStampedWithTheAlbumKeyFingerprint() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        XCTAssertEqual(store.uploadedItems.count, 2)
        for upload in store.uploadedItems {
            XCTAssertEqual(upload.keyFingerprint, album.key.keyFingerprint,
                           "every migrated record must name the key that encrypted it")
        }
        XCTAssertEqual(store.savedAlbumCalls.first?.keyFingerprint, album.key.keyFingerprint,
                       "and the album record agrees with its media")
        let census = try await store.fetchFingerprintCensus()
        XCTAssertEqual(census, .counted(mediaCount: 2, fingerprints: [album.key.keyFingerprint: 2]),
                       "so the census can name the key for the whole migrated library")
    }

    func testSaveAlbumFailureFailsFastWithoutUploading() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.saveAlbumError = CloudKitMediaStoreError.zoneNotFound
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        await manager.start(album: album)

        XCTAssertTrue(store.uploadCalls.isEmpty, "no uploads are attempted without the parent album record")
        guard case .failed(.other) = manager.state else {
            return XCTFail("expected a failed run carrying the saveAlbum error, got \(manager.state)")
        }
        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                          "nothing is deleted when the run fails before uploading")
        }
    }

    func testSaveAlbumSchemaMissingSurfacesSchemaNotDeployedReason() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        let serverError = NSError(
            domain: CKError.errorDomain,
            code: CKError.Code.invalidArguments.rawValue,
            userInfo: ["ServerErrorDescription": "Cannot create new type EncAlbum in production schema"]
        )
        store.saveAlbumError = CloudKitMediaStoreError.partial(failed: ["albumhash": serverError])
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        await manager.start(album: album)

        XCTAssertTrue(store.uploadCalls.isEmpty, "no uploads are attempted without the parent album record")
        XCTAssertEqual(manager.state, .failed(.schemaNotDeployed))
        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                          "nothing is deleted when the run fails before uploading")
        }
    }

    // MARK: - Errors, pause, cancel

    func testRetryAfterBacksOffThenSucceeds() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        store.uploadErrorOnce = CloudKitMediaStoreError.retry(after: 0)
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        XCTAssertEqual(store.uploadCalls.count, 2, "one retried attempt then a success")
    }

    func testQuotaExceededHaltsThenResumeCompletes() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        store.uploadErrorOnce = CloudKitMediaStoreError.quotaExceeded
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        await manager.start(album: album)

        XCTAssertEqual(manager.state, .failed(.quota), "quota is non-retryable: the run halts, recoverable")
        let midLoaded = await MigrationPlanStore(album: album).load()
        let mid = try XCTUnwrap(midLoaded)
        XCTAssertFalse(mid.items.contains { $0.state == .sourceDeleted }, "nothing deleted while halted")
        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path))
        }

        await manager.resume(album: album)
        XCTAssertEqual(manager.state, .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: MigrationPlanStore.planURL(for: album).path), "the checkpoint is removed on completion")
        for id in ids {
            XCTAssertFalse(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path))
        }
    }

    func testQuotaWrappedInPartialFailureStillHaltsAsQuota() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        store.uploadErrorOnce = CloudKitMediaStoreError.partial(
            failed: ["some-record": CKErrorFactory.error(.quotaExceeded)]
        )
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        await manager.start(album: album)

        XCTAssertEqual(manager.state, .failed(.quota), "a partial-wrapped quota failure must halt as quota")
        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path))
        }
    }

    func testConflictWrappedInPartialFallsThroughToVerify() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        let plan = try await manager.plan(album: album)
        let item = try XCTUnwrap(plan.items.first)
        store.metadataToReturn = [CloudKitMediaMetadata(
            recordName: item.recordName,
            albumID: try XCTUnwrap(plan.destination.cloudKitAlbumID),
            mediaID: item.mediaID,
            mediaType: item.mediaType,
            createdAt: item.createdAt,
            sizeBytes: item.sizeBytes,
            creationDeviceID: "other-device",
            schemaVersion: CloudKitSchema.currentSchemaVersion,
            recordChangeTag: "tag-existing"
        )]
        store.uploadErrorOnce = CloudKitMediaStoreError.partial(
            failed: [item.recordName: CKErrorFactory.error(.serverRecordChanged)]
        )

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed, "an already-on-server record must verify and complete, not wedge as failed")
    }

    func testStaleVerifiedItemIsReVerifiedBeforeSourceDelete() async throws {
        let album = makeAlbum()
        let (manager, albumManager, _) = makeExecutableManager(for: album)
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        var plan = try await manager.plan(album: album)
        for index in plan.items.indices { plan.items[index].state = .verified }
        try await MigrationPlanStore(album: album).save(plan)

        await manager.start(album: album)

        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                          "a stale verification must never justify deleting the local original")
        }
        let reloadedPlan = await MigrationPlanStore(album: album).load()
        let reloaded = try XCTUnwrap(reloadedPlan)
        XCTAssertTrue(reloaded.items.allSatisfy { $0.state == .failed },
                      "an item that cannot re-verify is failed (resumable: re-plan resets failed to pending)")
        guard case .failed = manager.state else {
            return XCTFail("expected a visible .failed run, got \(manager.state)")
        }
    }

    func testStaleVerifiedItemIsReDrivenToCompletionInSamePass() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        var plan = try await manager.plan(album: album)
        for index in plan.items.indices { plan.items[index].state = .verified }
        try await MigrationPlanStore(album: album).save(plan)

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed, "the re-driven item must finish in this pass")
        XCTAssertEqual(store.uploadCalls.count, 1, "the vanished record is re-uploaded exactly once")
        for id in ids {
            XCTAssertFalse(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                           "the source is deleted only after the fresh upload re-verified")
        }
    }

    func testUnwrapPartialUnwrapsSingleAndHomogeneousErrors() {
        let single = CloudKitMigrationManager.unwrapPartial(
            .partial(failed: ["r1": CKErrorFactory.error(.quotaExceeded)])
        )
        guard case .quotaExceeded = single else { return XCTFail("single-record partial must unwrap, got \(single)") }

        let homogeneous = CloudKitMigrationManager.unwrapPartial(
            .partial(failed: ["r1": CKErrorFactory.error(.quotaExceeded),
                              "r2": CKErrorFactory.error(.quotaExceeded)])
        )
        guard case .quotaExceeded = homogeneous else { return XCTFail("homogeneous partial must unwrap, got \(homogeneous)") }

        let mixed = CloudKitMigrationManager.unwrapPartial(
            .partial(failed: ["r1": CKErrorFactory.error(.quotaExceeded),
                              "r2": CKErrorFactory.error(.serverRecordChanged)])
        )
        guard case .partial = mixed else { return XCTFail("heterogeneous partial must stay partial, got \(mixed)") }
    }

    /// Offline, the server's albums cannot be listed, and minting an id anyway would
    /// split the album from the one another device may already have moved it into.
    func testMigrationFailsClosedWhenTheDestinationAlbumCannotBeLookedUp() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.fetchAllAlbumsError = CloudKitMediaStoreError.underlying(NSError(domain: NSURLErrorDomain,
                                                                              code: NSURLErrorNotConnectedToInternet))
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        await manager.start(album: album)

        guard case .failed(.other) = manager.state else {
            return XCTFail("expected the run to fail closed, got \(manager.state)")
        }
        XCTAssertEqual(store.fetchAllAlbumsCount, 1, "the failure comes from the album lookup")
        let persisted = await MigrationPlanStore(album: album).load()
        XCTAssertNil(persisted, "no plan is written without a destination album")
        XCTAssertTrue(store.savedAlbumCalls.isEmpty, "no album record is written under a guessed id")
        XCTAssertTrue(store.uploadCalls.isEmpty, "no media is uploaded under a guessed id")
        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                          "nothing is deleted when the run fails before uploading")
        }
    }

    func testAccountUnavailableFailsRunWithoutUploading() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.accountAvailableValue = false
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        await manager.start(album: album)

        XCTAssertEqual(manager.state, .failed(.accountUnavailable))
        XCTAssertTrue(store.uploadCalls.isEmpty, "no uploads are attempted without an account")
    }

    func testCancelRevertsInFlightItemAndStaysUsable() async throws {
        let album = makeAlbum()
        let (manager, albumManager, _) = makeExecutableManager(for: album)
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        _ = try await manager.plan(album: album)

        let planStore = MigrationPlanStore(album: album)
        let loaded = await planStore.load()
        var persisted = try XCTUnwrap(loaded)
        persisted.items[0].state = .uploading
        try await planStore.save(persisted)

        await manager.cancel(album: album)

        XCTAssertEqual(manager.state, .idle)
        let revertedLoad = await planStore.load()
        let reverted = try XCTUnwrap(revertedLoad)
        XCTAssertEqual(reverted.items[0].state, .pending, "an in-flight item is reverted so a resume re-drives it")
        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                          "cancel never deletes a source file")
        }
    }

    func testCancelRollsTheMoveBackAndLeavesNothingToResume() async throws {
        let album = makeAlbum()
        let (manager, albumManager, _) = makeExecutableManager(for: album)
        albumManager.albumsOnDisk = [album]
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        _ = try await manager.plan(album: album)
        let pendingBeforeCancel = await manager.pendingPlans()
        XCTAssertEqual(pendingBeforeCancel.map(\.source.albumID), [album.id],
                       "an incomplete plan is resumable before it is cancelled")

        await manager.cancel(album: album)

        let persisted = await MigrationPlanStore(album: album).load()
        XCTAssertNil(persisted, "an explicit cancel rolls the move back and deletes its plan")
        let pendingAfterCancel = await manager.pendingPlans()
        XCTAssertTrue(pendingAfterCancel.isEmpty,
                      "a cancelled migration is never silently auto-resumed on the next launch")
    }

    func testCancelDuringPreflightIsHonoredBeforeAnyUpload() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        store.accountAvailableGate = { [weak manager] in
            await manager?.cancel(album: album)
        }
        await manager.start(album: album)

        XCTAssertTrue(store.uploadCalls.isEmpty, "no upload may start after an explicit cancel")
        XCTAssertEqual(manager.state, .idle)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: ids[0]).path),
                      "the local original is untouched")
        let plan = await MigrationPlanStore(album: album).load()
        XCTAssertNil(plan, "the cancel rolls the move back, so nothing is left to auto-resume")
    }

    func testCancelDuringPreflightOfEmptyAlbumDoesNotFinalize() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 0, albumManager: albumManager, album: album)
        store.accountAvailableGate = { [weak manager] in
            await manager?.cancel(album: album)
        }
        await manager.start(album: album)

        XCTAssertGreaterThanOrEqual(store.accountAvailableCalls, 1, "the run must have reached the preflight the cancel lands in")
        let persisted = await MigrationPlanStore(album: album).load()
        XCTAssertNil(persisted, "the cancel, not an unrelated abort, must be what stopped the run: it deletes the plan")
        XCTAssertEqual(albumManager.finalizeCallCount, 0,
                       "an explicit cancel must not flip the album to CloudKit")
        XCTAssertEqual(manager.state, .idle)
    }

    func testMissingSourceFileDoesNotWedgeMigration() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        _ = try await manager.plan(album: album)
        try FileManager.default.removeItem(at: sourceEncURL(album: album, id: ids[0]))

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed,
                       "a single missing file must not block the album short of completion")
        XCTAssertEqual(albumManager.finalizeCallCount, 1, "the album still flips to CloudKit")
        XCTAssertEqual(store.uploadCalls.count, 1, "only the file that still exists is uploaded")
    }

    func testEmptyAlbumMigrationFinalizesAndCompletes() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 0, albumManager: albumManager, album: album)
        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed, "an empty album must complete, not wedge as .idle")
        XCTAssertEqual(albumManager.finalizeCallCount, 1, "the empty album still flips to CloudKit")
        XCTAssertFalse(FileManager.default.fileExists(atPath: MigrationPlanStore.planURL(for: album).path), "no orphaned zero-item checkpoint is left behind")
        XCTAssertTrue(store.uploadCalls.isEmpty)
    }

    func testLocalAlbumMoveToCloudKitMarksMovedNotice() async throws {
        isolateCloudKitMoveNotices()
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        albumManager.albumsOnDisk = [album]
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        let plan = try await manager.plan(album: album)
        let cloudKitAlbumID = try XCTUnwrap(plan.destination.cloudKitAlbumID)
        XCTAssertNil(CloudKitMoveNotice.pending(albumID: cloudKitAlbumID), "precondition: nothing pending before the move")

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        XCTAssertEqual(CloudKitMoveNotice.pending(albumID: cloudKitAlbumID), .movedFromThisDevice)
    }

    func testLocalAlbumMoveToCloudKitClearsTheLocalAlbumsNotice() async throws {
        isolateCloudKitMoveNotices()
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        albumManager.albumsOnDisk = [album]
        defer { cleanup(album) }
        let localKey = try XCTUnwrap(CloudKitMoveNotice.key(for: album))
        CloudKitMoveNotice.markPending(albumID: localKey, kind: .movedToThisDevice)

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        _ = try await manager.plan(album: album)
        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        XCTAssertNil(CloudKitMoveNotice.pending(albumID: localKey),
                     "a local album of the same name made later must not inherit the notice")
    }

    func testFailedFinalizeMarksNoNotice() async throws {
        isolateCloudKitMoveNotices()
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        albumManager.albumsOnDisk = [album]
        albumManager.finalizeError = AlbumError.cloudKitMarkerWriteFailed
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        let plan = try await manager.plan(album: album)
        let cloudKitAlbumID = try XCTUnwrap(plan.destination.cloudKitAlbumID)
        await manager.start(album: album)

        guard case .failed = manager.state else {
            return XCTFail("finalize failure must fail the run, got \(manager.state)")
        }
        XCTAssertNil(CloudKitMoveNotice.pending(albumID: cloudKitAlbumID))
    }

    func testMoveNoticeKindFollowsTheSourceStorage() {
        XCTAssertEqual(CloudKitMigrationManager.moveNoticeKind(forSource: .local), .movedFromThisDevice)
        XCTAssertEqual(CloudKitMigrationManager.moveNoticeKind(forSource: .icloud), .upgradedFromICloudDrive)
        XCTAssertNil(CloudKitMigrationManager.moveNoticeKind(forSource: .cloudKit))
    }

    func testPlanDoesNotPublishTerminalCompleted() async throws {
        let album = makeAlbum()
        let (manager, albumManager, _) = makeExecutableManager(for: album)
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        _ = try await manager.plan(album: album)

        let planStore = MigrationPlanStore(album: album)
        let loaded = await planStore.load()
        var persisted = try XCTUnwrap(loaded)
        for index in persisted.items.indices { persisted.items[index].state = .sourceDeleted }
        try await planStore.save(persisted)
        // A sourceDeleted item's source file is gone; one still on disk would be reopened.
        for id in ids { try FileManager.default.removeItem(at: sourceEncURL(album: album, id: id)) }

        _ = try await manager.plan(album: album)
        XCTAssertEqual(manager.progress.verifiedCount, 1,
                       "precondition: the re-plan observed the all-terminal checkpoint")
        XCTAssertEqual(manager.state, .idle,
                       "plan() must leave terminal states to run()")
    }

    // MARK: - Estimate (pre-flight)

    func testEstimateReturnsCountsWithoutPersistingCheckpoint() async throws {
        let album = makeAlbum()
        let (manager, albumManager, _) = makeExecutableManager(for: album)
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        let estimate = await manager.estimate(album: album)

        XCTAssertEqual(estimate.itemCount, 2)
        XCTAssertGreaterThan(estimate.totalBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: MigrationPlanStore.planURL(for: album).path),
                       "previewing the estimate must not leave a checkpoint that could auto-resume")
    }

    func testEstimateIsZeroForCloudKitAlbum() async throws {
        let album = makeAlbum(storage: .cloudKit)
        let (manager, albumManager, _) = makeExecutableManager(for: album)
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)

        let estimate = await manager.estimate(album: album)
        XCTAssertEqual(estimate.itemCount, 0)
        XCTAssertEqual(estimate.totalBytes, 0)
    }

    // MARK: - Launch-time resume

    func testPendingPlansSurfacesIncompleteMigration() async throws {
        let album = makeAlbum()
        let (manager, albumManager, _) = makeExecutableManager(for: album)
        albumManager.albumsOnDisk = [album]
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        _ = try await manager.plan(album: album)

        let pending = await manager.pendingPlans()
        XCTAssertEqual(pending.map(\.source.albumID), [album.id])
    }

    func testPendingPlansEmptyWhenNoCheckpoint() async throws {
        let album = makeAlbum()
        let (manager, albumManager, _) = makeExecutableManager(for: album)
        albumManager.albumsOnDisk = [album]
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        _ = try await manager.plan(album: album)
        let pendingWithCheckpoint = await manager.pendingPlans()
        XCTAssertEqual(pendingWithCheckpoint.map(\.source.albumID), [album.id],
                       "precondition: the album is reachable by the enumeration while a checkpoint exists")

        await MigrationPlanStore(album: album).delete()

        let pending = await manager.pendingPlans()
        XCTAssertTrue(pending.isEmpty)
    }

    func testFinalizeFailureKeepsCheckpointSurfacedByPendingPlans() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        albumManager.albumsOnDisk = [album]
        albumManager.finalizeError = AlbumError.cloudKitMarkerWriteFailed
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        await manager.start(album: album)

        guard case .failed = manager.state else {
            return XCTFail("finalize failure must fail the run, got \(manager.state)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: MigrationPlanStore.planURL(for: album).path), "the checkpoint is kept for retry")

        let pending = await manager.pendingPlans()
        XCTAssertEqual(pending.map(\.source.albumID), [album.id],
                       "a finalize-pending checkpoint has no remaining per-item work, but it IS unfinished business")
    }

    func testFinalizeFailureCheckpointResumesToCompletion() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        albumManager.albumsOnDisk = [album]
        albumManager.finalizeError = AlbumError.cloudKitMarkerWriteFailed
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        await manager.start(album: album)
        albumManager.finalizeError = nil

        await manager.resume(album: album)

        XCTAssertEqual(manager.state, .completed)
        XCTAssertEqual(albumManager.finalizeCallCount, 2, "the resume retried finalize")
        XCTAssertFalse(FileManager.default.fileExists(atPath: MigrationPlanStore.planURL(for: album).path), "completion deletes the checkpoint")
        XCTAssertEqual(store.uploadCalls.count, 1, "the resume must not re-upload the already-verified item")
    }

    func testPendingPlansEmptyAfterCompletion() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        albumManager.albumsOnDisk = [album]
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        _ = try await manager.plan(album: album)
        let pendingBeforeRun = await manager.pendingPlans()
        XCTAssertEqual(pendingBeforeRun.map(\.source.albumID), [album.id],
                       "precondition: the checkpoint is resumable until a run finishes it")

        await manager.start(album: album)
        XCTAssertEqual(manager.state, .completed, "precondition: the migration actually completed")

        let pending = await manager.pendingPlans()
        XCTAssertTrue(pending.isEmpty, "a completed migration leaves no checkpoint to resume")
    }

    // MARK: - AlbumManager integration

    func testMoveAlbumToCloudKitIsRejectedInFavorOfMigration() async throws {
        let keyManager = DemoKeyManager()
        keyManager.currentKey = PrivateKey(keyBytes: randomKey(), creationDate: Date())
        let album = makeAlbum()
        let manager = AlbumManager(keyManager: keyManager, syncedDataStore: nil)
        do {
            _ = try await manager.moveAlbum(album: album, toStorage: .cloudKit)
            XCTFail("expected migrationRequiredForCloudKit")
        } catch AlbumError.migrationRequiredForCloudKit {
        } catch {
            XCTFail("expected migrationRequiredForCloudKit, got \(error)")
        }
    }

    /// Moving media into the cloud must never be treated as consent to sync the
    /// key that decrypts it. A full local -> CloudKit migration leaves the key
    /// sync setting exactly as the user left it.
    func testMigrationDoesNotTouchKeySyncSetting() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        let keyManager = albumManager.keyManager as! DemoKeyManager
        keyManager.isSyncEnabled = false

        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed, "precondition: the migration actually ran")
        XCTAssertFalse(keyManager.isSyncEnabled, "a migration must not enable key sync as a side effect")
    }

    func testFinalizeWritesDiscoveryMarkerAndRemovesSource() throws {
        // Finalize pushes the album record via the global store provider, and the
        // real provider constructs a live CKContainer — which aborts the bare
        // xctest process (no CloudKit entitlement). Bind the in-memory mock for the duration of this test.
        let priorMakeStore = CloudKitStoreProvider.makeStore
        CloudKitStoreProvider.makeStore = { _ in InMemoryCloudKitMediaStore() }
        defer { CloudKitStoreProvider.makeStore = priorMakeStore }

        let keyManager = DemoKeyManager()
        keyManager.currentKey = PrivateKey(keyBytes: randomKey(), creationDate: Date())
        let album = makeAlbum()
        let model = album.storageOption.modelForType.init(album: album)
        try model.initializeDirectories()
        let manager = AlbumManager(keyManager: keyManager, syncedDataStore: nil)

        let albumID = UUID().uuidString
        let result = try manager.finalizeMigrationToCloudKit(album: album, albumID: albumID)
        defer { try? CloudKitAlbumMarker.remove(albumID: albumID) }

        XCTAssertEqual(result.storageOption, .cloudKit)
        XCTAssertEqual(result.albumID, albumID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.baseURL.path), "the drained source dir is removed")
        let marker = try XCTUnwrap(CloudKitAlbumMarker.read(albumID: albumID), "the CloudKit discovery marker is written")
        XCTAssertEqual(Album.decryptedAlbumName(marker.encName, key: album.key), album.name)
    }

    /// The upgrade's completion oracle must not read a CloudKit marker with the
    /// album's name and key as "moved": the reconciler can adopt the destination's
    /// record mid-run. While the album's plan exists the move has not finished,
    /// whether or not the source is still listed.
    func testUpgradeCompletionOracleIsFalseWhileAPlanForTheAlbumExists() async throws {
        let priorMakeStore = CloudKitStoreProvider.makeStore
        CloudKitStoreProvider.makeStore = { _ in InMemoryCloudKitMediaStore() }
        defer { CloudKitStoreProvider.makeStore = priorMakeStore }
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        store.uploadErrorOnce = CloudKitMediaStoreError.quotaExceeded
        defer { cleanup(album) }
        let oracleKeys = DemoKeyManager(keys: [album.key])
        oracleKeys.currentKey = album.key
        let oracle = AlbumManager(keyManager: oracleKeys, syncedDataStore: nil)

        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        let adoptedID = UUID().uuidString
        try CloudKitAlbumMarker(album: Album.cloudKitTwin(of: album, albumID: adoptedID), isHidden: false)
            .write(albumID: adoptedID)
        defer { try? CloudKitAlbumMarker.remove(albumID: adoptedID) }
        XCTAssertEqual(CloudKitAlbumMarker.albumID(matching: album), adoptedID,
                       "precondition: a marker with the album's name and key exists")
        XCTAssertFalse(oracle.hasFinishedMoving(album: album), "the source still lists the album")

        await manager.start(album: album)
        XCTAssertEqual(manager.state, .failed(.quota), "precondition: the run halted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: MigrationPlanStore.planURL(for: album).path),
                      "precondition: the halted run kept its plan")
        XCTAssertFalse(oracle.hasFinishedMoving(album: album))

        // With the source out of the listing, the plan alone keeps the answer false.
        let sourceURL = album.storageOption.modelForType.init(album: album).baseURL
        let asideURL = sourceURL.deletingLastPathComponent().appendingPathComponent("aside-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: sourceURL, to: asideURL)
        XCTAssertFalse(oracle.fetchAlbumsFromSources(includingHidden: true).contains { $0.id == album.id },
                       "precondition: the source no longer lists the album")
        XCTAssertFalse(oracle.hasFinishedMoving(album: album), "a remaining plan is not a finished move")
        try FileManager.default.moveItem(at: asideURL, to: sourceURL)

        await manager.resume(album: album)
        XCTAssertEqual(manager.state, .completed)
        XCTAssertTrue(oracle.hasFinishedMoving(album: album), "no plan and no source: the move finished")
    }

    // MARK: - iCloud Drive deprecation is unconditional

    func testCreateICloudDriveAlbumThrowsInAllBuildConfigurations() throws {

        let keyManager = DemoKeyManager()
        keyManager.currentKey = PrivateKey(keyBytes: randomKey(), creationDate: Date())
        let manager = AlbumManager(keyManager: keyManager, syncedDataStore: nil)

        XCTAssertThrowsError(
            try manager.create(name: "drive-\(UUID().uuidString)", storageOption: .icloud)
        ) { error in
            guard case AlbumError.iCloudDriveDeprecated = error else {
                return XCTFail("expected iCloudDriveDeprecated, got \(error)")
            }
        }
    }

    func testMoveToICloudDriveThrowsInAllBuildConfigurations() async throws {

        let keyManager = DemoKeyManager()
        keyManager.currentKey = PrivateKey(keyBytes: randomKey(), creationDate: Date())
        let manager = AlbumManager(keyManager: keyManager, syncedDataStore: nil)

        let album = makeAlbum()
        let model = album.storageOption.modelForType.init(album: album)
        try model.initializeDirectories()
        defer { cleanup(album) }

        do {
            _ = try await manager.moveAlbum(album: album, toStorage: .icloud)
            XCTFail("expected iCloudDriveDeprecated")
        } catch AlbumError.iCloudDriveDeprecated {
        } catch {
            XCTFail("expected iCloudDriveDeprecated, got \(error)")
        }
    }

    /// The deprecation must not hand a `.icloud` default back to the picker-less
    /// quick-create paths, which would walk straight into the create backstop.
    func testPersistedICloudDefaultIsCoercedToLocal() throws {
        let keyManager = DemoKeyManager()
        keyManager.currentKey = PrivateKey(keyBytes: randomKey(), creationDate: Date())
        let manager = AlbumManager(keyManager: keyManager, syncedDataStore: nil)

        let prior = manager.defaultStorageForAlbum
        defer { manager.defaultStorageForAlbum = prior }

        manager.defaultStorageForAlbum = .icloud
        XCTAssertEqual(manager.defaultStorageForAlbum, .local)
    }

    /// Deprecation must stop iCloud Drive being OFFERED, never stop what is already
    /// there being SEEN. If enumeration were gated on `isStorageTypeOfferedForNewAlbums`
    /// (which reports `.icloud` unavailable unconditionally) instead of
    /// `isStorageTypeAvailable`, a user's existing Drive albums would silently vanish
    /// from the grid — unusable and unmigratable, since the migration prompt can only
    /// offer what it can find.
    func testICloudDriveAlbumsRemainEnumerableWhileDeprecated() async throws {
        XCTAssertNotEqual(DataStorageAvailabilityUtil.isStorageTypeOfferedForNewAlbums(type: .icloud), .available,
                          "precondition: iCloud Drive is never offered as a destination")

        try await withICloudDriveRoot {
            XCTAssertEqual(DataStorageAvailabilityUtil.isStorageTypeAvailable(type: .icloud), .available,
                           "but an existing container is still readable")

            let keyManager = DemoKeyManager()
            let key = PrivateKey(keyBytes: randomKey(), creationDate: Date())
            keyManager.currentKey = key
            let manager = AlbumManager(keyManager: keyManager, syncedDataStore: nil)

            let legacy = Album(name: "legacy-\(UUID().uuidString)", storageOption: .icloud,
                               creationDate: Date(), key: key)
            try iCloudStorageModel(album: legacy).initializeDirectories()
            defer { cleanup(legacy) }

            let found = manager.fetchAlbumsFromSources(includingHidden: true)
            let match = try XCTUnwrap(found.first { $0.name == legacy.name },
                                      "an existing iCloud Drive album must still appear in the grid")
            XCTAssertEqual(match.storageOption, .icloud,
                           "and must keep its real storage type, so the migration prompt can find it")
        }
    }

    // MARK: - iCloud Drive (legacy) source

    // These run the whole-album move of an iCloud Drive album, which only resumes
    // a whole-album plan an earlier build wrote. A user's start runs the album
    // step instead (`ICloudDriveAlbumMigrationTests.testUserStartRoutesToNewFlow`).

    /// Points `iCloudStorageModel` at a scratch directory for the duration of a test.
    /// Neither the simulator nor a unit-test host has a ubiquity container, so without
    /// this the `.icloud` source path cannot be executed at all — `rootURL` traps.
    /// Everything downstream of `albumManager.storageModel(for:)` is unchanged, and
    /// that single seam is what the engine drives the source through, so these tests
    /// exercise the real `.icloud` code path rather than a re-labelled local one.
    private func withICloudDriveRoot(_ body: () async throws -> Void) async rethrows {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("icloud-drive-\(UUID().uuidString)", isDirectory: true)
        iCloudStorageModel.testContainerRootOverride = root
        defer {
            iCloudStorageModel.testContainerRootOverride = nil
            try? FileManager.default.removeItem(at: root)
        }
        try await body()
    }

    /// Planning must enumerate a legacy iCloud Drive album exactly as it does a local
    /// one — the engine accepts `.icloud`, but until now only `.local` had ever been
    /// executed end to end.
    func testPlanFromICloudDriveSourceEnumeratesAllItems() async throws {
        try await withICloudDriveRoot {
            let album = makeAlbum(storage: .icloud)
            let (manager, albumManager) = makeManager(for: album)
            defer { cleanup(album) }

            let ids = try await seedLocalAlbum(count: 3, albumManager: albumManager, album: album)
            let plan = try await manager.plan(album: album)

            XCTAssertEqual(plan.source.storage, .icloud)
            XCTAssertEqual(plan.items.count, 3, "every component of an iCloud Drive album becomes a work item")
            XCTAssertEqual(Set(plan.items.map(\.mediaID)), Set(ids))
            XCTAssertTrue(plan.items.allSatisfy { $0.state == .pending })
            XCTAssertTrue(plan.items.allSatisfy { $0.sizeBytes > 0 },
                          "sizes are read from the iCloud Drive container, not assumed")
        }
    }

    /// The verification gate must hold for an iCloud Drive source too: if the record
    /// cannot be confirmed in CloudKit, the Drive original is never removed. This is
    /// the only copy of the user's data at that moment, so a source-agnostic delete
    /// would be silent data loss.
    func testICloudDriveSourceRemovedOnlyAfterVerification() async throws {
        try await withICloudDriveRoot {
            let album = makeAlbum(storage: .icloud)
            let (manager, albumManager, store) = makeExecutableManager(for: album)
            store.reflectUploadsInMetadata = false   // verification can never succeed
            defer { cleanup(album) }

            let ids = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
            await manager.startWholeAlbumMove(album: album)

            XCTAssertEqual(store.uploadCalls.count, 2, "items upload...")
            let loaded = await MigrationPlanStore(album: album).load()
            let plan = try XCTUnwrap(loaded)
            XCTAssertTrue(plan.items.allSatisfy { $0.state != .sourceDeleted },
                          "...but no item advances past verification")
            for id in ids {
                XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                              "the iCloud Drive original survives a failed verification")
            }
            XCTAssertEqual(albumManager.finalizeCallCount, 0, "and the album is not flipped to CloudKit")
            if case .failed = manager.state {} else { XCTFail("expected a failed run, got \(manager.state)") }

            store.reflectUploadsInMetadata = true
            await manager.startWholeAlbumMove(album: album)

            XCTAssertEqual(manager.state, .completed)
            for id in ids {
                XCTAssertFalse(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                               "once verified, the iCloud Drive original is removed")
            }
        }
    }

    /// A migration killed mid-flight resumes from its checkpoint on the next launch,
    /// mirroring the existing `.local` resume coverage.
    func testInterruptedICloudDriveMigrationResumes() async throws {
        try await withICloudDriveRoot {
            let album = makeAlbum(storage: .icloud)
            let (manager, albumManager, store) = makeExecutableManager(for: album)
            albumManager.albumsOnDisk = [album]
            store.reflectUploadsInMetadata = true
            defer { cleanup(album) }

            let ids = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
            let planned = try await manager.plan(album: album)
            XCTAssertEqual(planned.items.count, 2)

            let planStore = MigrationPlanStore(album: album)
            let loaded = await planStore.load()
            var persisted = try XCTUnwrap(loaded)
            persisted.items[0].state = .sourceDeleted
            try await planStore.save(persisted)
            try FileManager.default.removeItem(at: sourceEncURL(album: album, id: persisted.items[0].mediaID))

            let pending = await manager.pendingPlans()
            XCTAssertEqual(pending.map(\.source.albumID), [album.id],
                           "the interrupted iCloud Drive migration is surfaced for resume on launch")

            await manager.startWholeAlbumMove(album: album)

            XCTAssertEqual(manager.state, .completed)
            XCTAssertEqual(store.uploadCalls.count, 1,
                           "only the item that had not finished is uploaded on resume")
            XCTAssertEqual(albumManager.finalizeCallCount, 1)
            for id in ids {
                XCTAssertFalse(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: MigrationPlanStore.planURL(for: album).path), "the checkpoint is cleared on completion")
        }
    }

    // MARK: - Published phase

    /// Records every `progress` snapshot published while `body` runs. Everything here
    /// is main-actor isolated and the run is awaited, so the sink fires synchronously
    /// on each assignment and the recorded order is the published order.
    private func recordingProgress(
        of manager: CloudKitMigrationManager,
        during body: () async -> Void
    ) async -> [MigrationProgress] {
        var seen: [MigrationProgress] = []
        let subscription = manager.$progress.sink { seen.append($0) }
        await body()
        subscription.cancel()
        return seen
    }

    func testPhaseAdvancesUploadingVerifyingRemovingAcrossOneItem() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)

        let seen = await recordingProgress(of: manager) { await manager.start(album: album) }
        XCTAssertEqual(manager.state, .completed)

        let phases = seen.map(\.phase).reduce(into: [MigrationPhase?]()) { acc, phase in
            if acc.last != phase { acc.append(phase) }
        }

        XCTAssertEqual(phases.compactMap { $0 },
                       [.preparing, .uploading, .verifying, .removingLocalCopy],
                       "the published phase must walk the item's real transitions in order")
    }

    func testPhasePersistsAcrossTheBetweenItemProgressRepublish() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)

        let seen = await recordingProgress(of: manager) { await manager.start(album: album) }
        XCTAssertEqual(manager.state, .completed)

        let phases = seen.map(\.phase)
        let firstActive = try XCTUnwrap(phases.firstIndex(where: { $0 != nil }))
        let lastActive = try XCTUnwrap(phases.lastIndex(where: { $0 != nil }))

        XCTAssertFalse(phases[firstActive...lastActive].contains(nil),
                       "no nil phase may be published between the first and last active phase — that is the clobber this guards")
    }

    func testPhaseIsClearedOnCompletion() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        XCTAssertNil(manager.progress.phase, "a completed migration must not still claim a phase")
    }

    func testPhaseIsClearedOnCancel() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        store.onUploadStarted = { [weak manager] in
            await manager?.cancel(album: album)
        }

        let seen = await recordingProgress(of: manager) {
            await manager.start(album: album)
        }

        XCTAssertTrue(seen.contains { $0.phase != nil }, "precondition: the run published a phase before the cancel")
        XCTAssertEqual(manager.state, .idle)
        XCTAssertNil(manager.progress.phase, "a cancelled migration must not still claim a phase")
    }

    func testPhaseIsClearedWhenAQuotaFailureHaltsTheRun() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        store.uploadErrorOnce = CloudKitMediaStoreError.quotaExceeded
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        await manager.start(album: album)

        XCTAssertEqual(manager.state, .failed(.quota))
        XCTAssertNil(manager.progress.phase, "a halted migration must not still claim a phase")
    }

    func testRetryingPhaseIsPublishedDuringBackoff() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        store.uploadErrorOnce = CloudKitMediaStoreError.retry(after: 0)
        defer { cleanup(album) }

        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)

        let seen = await recordingProgress(of: manager) { await manager.start(album: album) }

        XCTAssertEqual(manager.state, .completed)
        XCTAssertEqual(store.uploadCalls.count, 2, "one retried attempt then a success")
        XCTAssertTrue(seen.contains { $0.phase == .retrying },
                      "a CloudKit-requested backoff must be visible as .retrying, not an unexplained stall")
        XCTAssertNil(manager.progress.phase)
    }

    /// The phase is in-memory only. `MigrationPlan` is a durable on-disk format, and a
    /// phase written into it would be a lie after a crash.
    func testMigrationPlanEncodingIsUnchangedByPhase() throws {
        let plan = try MigrationPlan(
            id: MigrationPlan.albumPlanID,
            source: MigrationEndpoint(albumName: "album", storage: .local),
            destination: MigrationEndpoint(albumName: "album", storage: .cloudKit),
            scope: .album,
            items: [MigrationItem(mediaID: "a", recordName: "a#0", mediaType: .photo, createdAt: Date(), sizeBytes: 10)],
            createdAt: Date()
        )

        let encoded = try JSONEncoder().encode(plan)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])

        XCTAssertEqual(Set(object.keys), ["id", "source", "destination", "scope", "items", "createdAt", "version"],
                       "the checkpoint's key set must not change — `phase` is never persisted")

        let itemObjects = try XCTUnwrap(object["items"] as? [[String: Any]])
        XCTAssertFalse(itemObjects.contains { $0.keys.contains("phase") },
                       "items must not carry a phase either")

        let decoded = try JSONDecoder().decode(MigrationPlan.self, from: encoded)
        XCTAssertEqual(decoded.items.count, 1)
        XCTAssertEqual(decoded.version, MigrationPlan.currentVersion)
    }
}

// MARK: - Whole album CloudKit -> local

extension CloudKitMigrationManagerTests {

    private struct ToLocalFixture {
        let manager: CloudKitMigrationManager
        let albumManager: MockAlbumManager
        let store: MockCloudKitMediaStore
        let album: Album
        let local: Album
        let ids: [String]

        var recordNames: [String] { ids.map { CloudKitFileAccess.componentRecordName(mediaID: $0, type: .photo) } }
        var plan: MigrationPlan { try! MigrationPlan.album(album, items: []) }

        func localURL(_ id: String) -> URL {
            LocalStorageModel(album: local).driveURLForMedia(withID: id, type: .photo)
        }
    }

    /// A CloudKit album whose `count` photo records the mock store reports through
    /// its change feed, so the engine's reconcile builds the index the plan comes from.
    private func makeToLocalFixture(count: Int, chunkStore: ChunkedBlobStoring? = nil,
                                    uploadQueue: CloudKitUploadQueue = .shared) throws -> ToLocalFixture {
        let album = makeAlbum(storage: .cloudKit)
        let local = Album.localTwin(of: album)
        let keyManager = DemoKeyManager()
        keyManager.currentKey = album.key
        let albumManager = MockAlbumManager(keyManager: keyManager)
        albumManager.albumsOnDisk = [album]
        let store = MockCloudKitMediaStore()
        let manager = CloudKitMigrationManager(albumManager: albumManager, storeFactory: { _ in store },
                                               chunkStore: chunkStore, uploadQueue: uploadQueue)
        let hash = try XCTUnwrap(album.albumID)
        let ids = (0..<count).map { _ in UUID().uuidString }
        store.changeSet = CloudKitChangeSet(
            changed: ids.map { id in
                CloudKitMediaMetadata(recordName: CloudKitFileAccess.componentRecordName(mediaID: id, type: .photo),
                                      albumID: hash, mediaID: id, mediaType: .photo, createdAt: Date(),
                                      sizeBytes: 10, creationDeviceID: "mock", schemaVersion: 1,
                                      recordChangeTag: "tag")
            },
            deleted: [], token: nil, moreComing: false)
        // The same records answer a lookup by name, as they would on the server.
        store.metadataToReturn = store.changeSet.changed
        store.blobContents = Data(repeating: 0xAA, count: 10)
        try CloudKitAlbumMarker(album: album, isHidden: false).write(albumID: hash)
        return ToLocalFixture(manager: manager, albumManager: albumManager, store: store,
                              album: album, local: local, ids: ids)
    }

    private func cleanup(_ fixture: ToLocalFixture) {
        cleanup(fixture.album)
        try? FileManager.default.removeItem(at: LocalStorageModel(album: fixture.local).baseURL)
        try? FileManager.default.removeItem(at: MigrationPlanStore.directoryURL(forSource: fixture.album))
        fixture.recordNames.forEach { CloudKitMediaDeleteQueue().forgetDeletion(of: $0) }
    }

    /// Writes a checkpoint for the fixture with the given per-item states, and the
    /// local copies an earlier run would have left for items past the download.
    private func saveCheckpoint(_ fixture: ToLocalFixture, states: [MigrationItemState],
                                localBytes: Data = Data(repeating: 0xAA, count: 10)) async throws {
        try LocalStorageModel(album: fixture.local).initializeDirectories()
        let items = zip(fixture.ids, states).map { id, state in
            MigrationItem(mediaID: id, recordName: CloudKitFileAccess.componentRecordName(mediaID: id, type: .photo),
                          mediaType: .photo, createdAt: Date(), sizeBytes: 10, state: state)
        }
        for item in items where item.state == .uploaded || item.state == .verified {
            try localBytes.write(to: fixture.localURL(item.mediaID))
        }
        try await MigrationPlanStore(album: fixture.album).save(try MigrationPlan.album(fixture.album, items: items))
    }

    private func planFileExists(_ fixture: ToLocalFixture) -> Bool {
        FileManager.default.fileExists(atPath: MigrationPlanStore.planURL(for: fixture.album).path)
    }

    func testAlbumMoveToLocalCopiesEveryItemThenRemovesTheRecordsAndFinalizes() async throws {
        let fixture = try makeToLocalFixture(count: 3)
        defer { cleanup(fixture) }

        let started = await fixture.manager.start(plan: fixture.plan)

        XCTAssertTrue(started)
        XCTAssertEqual(fixture.manager.state, .completed)
        for id in fixture.ids {
            XCTAssertEqual(try Data(contentsOf: fixture.localURL(id)), fixture.store.blobContents,
                           "every record's ciphertext lands byte-for-byte in the local layout")
        }
        XCTAssertEqual(fixture.store.deleteCalls.sorted(), fixture.recordNames.sorted())
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 1)
        XCTAssertFalse(planFileExists(fixture), "completion deletes the checkpoint")
    }

    func testAlbumMoveToLocalDeletesNoRecordBeforeTheLastItemVerifies() async throws {
        let fixture = try makeToLocalFixture(count: 3)
        defer { cleanup(fixture) }
        let fetchesAtFirstDelete = Box<Int?>(nil)
        let store = fixture.store
        store.onDelete = { _ in
            if fetchesAtFirstDelete.value == nil { fetchesAtFirstDelete.value = store.fetchBlobCount }
        }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertEqual(fetchesAtFirstDelete.value, 3,
                       "every item is downloaded and verified before the first record is deleted")
    }

    func testAlbumMoveToLocalRingStaysShortOfFullUntilEveryRecordIsRemoved() async throws {
        let fixture = try makeToLocalFixture(count: 3)
        defer { cleanup(fixture) }
        var snapshots: [MigrationProgress] = []
        let subscription = fixture.manager.$progress.sink { snapshots.append($0) }
        defer { subscription.cancel() }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        let live = snapshots.filter { $0.phase != nil }
        XCTAssertEqual(live.first?.fractionComplete, 0,
                       "the run opens on an empty ring, not the empty placeholder plan's 100%")
        let fractions = live.map(\.fractionComplete)
        XCTAssertEqual(fractions, fractions.sorted(), "the ring never moves backwards")

        let removing = live.filter { $0.phase == .removingRemoteCopy }
        XCTAssertFalse(removing.isEmpty)
        XCTAssertTrue(removing.filter { $0.removedCount < $0.removalTotal }.allSatisfy { $0.fractionComplete < 1 },
                      "the ring is not full while records are still being removed")
        XCTAssertEqual(removing.first?.fractionComplete ?? 0, 1 - MigrationPlan.sourceRemovalShare, accuracy: 0.0001)
        XCTAssertEqual(Set(removing.map(\.removalTotal)), [3])
        XCTAssertEqual(Set(removing.map(\.removedCount)), [0, 1, 2, 3],
                       "the removed count advances per record for \"Removing X of Y\"")
        XCTAssertEqual(removing.map(\.removingItemNumber).max(), 3, "the label never reads past \"3 of 3\"")
        XCTAssertEqual(snapshots.last?.fractionComplete ?? 0, 1, accuracy: 0.0001)
    }

    /// The ring follows an upload while it runs instead of jumping when the item
    /// verifies.
    func testTheRingMovesWhileAnItemUploadsToCloudKit() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        store.uploadProgressSteps = [0.25, 0.5, 0.75]
        defer { cleanup(album) }
        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        var snapshots: [MigrationProgress] = []
        let subscription = manager.$progress.sink { snapshots.append($0) }
        defer { subscription.cancel() }

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        let live = snapshots.filter { $0.phase != nil }
        let beforeFirstVerified = live.filter { $0.verifiedCount == 0 }.map(\.fractionComplete)
        XCTAssertGreaterThanOrEqual(Set(beforeFirstVerified.filter { $0 > 0 }).count, 2,
                                    "the first item's upload moves the ring before it verifies: \(beforeFirstVerified)")
        let fractions = live.map(\.fractionComplete)
        XCTAssertEqual(fractions, fractions.sorted(), "the ring never moves backwards")
        XCTAssertEqual(manager.progress.fractionComplete, 1, accuracy: 0.0001)
    }

    func testTheRingMovesWhileAnItemDownloadsToThisDevice() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        fixture.store.fetchBlobProgressSteps = [0.25, 0.5, 0.75]
        var snapshots: [MigrationProgress] = []
        let subscription = fixture.manager.$progress.sink { snapshots.append($0) }
        defer { subscription.cancel() }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        let live = snapshots.filter { $0.phase != nil }
        let beforeFirstVerified = live.filter { $0.verifiedCount == 0 }.map(\.fractionComplete)
        XCTAssertGreaterThanOrEqual(Set(beforeFirstVerified.filter { $0 > 0 }).count, 2,
                                    "the first item's download moves the ring before it verifies: \(beforeFirstVerified)")
        let fractions = live.map(\.fractionComplete)
        XCTAssertEqual(fractions, fractions.sorted(), "the ring never moves backwards")
    }

    func testANewRunOnTheSameManagerDoesNotStartFromTheLastRunsProgress() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        // Leave the first run part-way: one item verified, then a pause.
        try await saveCheckpoint(fixture, states: [.verified, .pending])
        fixture.store.onFirstProgress = { [weak manager = fixture.manager] in
            Task { @MainActor in manager?.pause() }
        }
        fixture.store.fetchBlobProgressSteps = [0.5]
        await fixture.manager.start(plan: fixture.plan)
        XCTAssertGreaterThan(fixture.manager.progress.fractionComplete, 0)

        var snapshots: [MigrationProgress] = []
        let subscription = fixture.manager.$progress.dropFirst().sink { snapshots.append($0) }
        defer { subscription.cancel() }
        fixture.store.onFirstProgress = nil
        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(snapshots.first, .idle, "a new run clears the last run's snapshot before anything else")
    }

    func testAlbumMoveToLocalCancelInTheFirstPassLeavesEveryRecord() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        let plan = fixture.plan
        fixture.store.fetchBlobProgressSteps = [0.5]
        fixture.store.onFirstProgress = { [weak manager = fixture.manager] in
            Task { @MainActor in await manager?.cancel(plan: plan) }
        }

        await fixture.manager.start(plan: plan)

        XCTAssertEqual(fixture.manager.state, .idle)
        XCTAssertTrue(fixture.store.deleteCalls.isEmpty, "a cancel before the removal pass leaves the album whole in CloudKit")
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 0)
        let persisted = await MigrationPlanStore(album: fixture.album).load()
        XCTAssertNil(persisted, "the cancel rolls the move back")
    }

    func testAlbumMoveToLocalIgnoresACancelOnceRecordsAreBeingRemoved() async throws {
        let fixture = try makeToLocalFixture(count: 3)
        defer { cleanup(fixture) }
        let plan = fixture.plan
        let cancelSent = Box(false)
        fixture.store.onDelete = { [weak manager = fixture.manager] _ in
            guard !cancelSent.value else { return }
            cancelSent.value = true
            Task { @MainActor in await manager?.cancel(plan: plan) }
        }

        await fixture.manager.start(plan: plan)

        XCTAssertTrue(cancelSent.value)
        XCTAssertEqual(fixture.manager.state, .completed,
                       "stopping part-way through the removal would leave the album half-deleted in CloudKit")
        XCTAssertEqual(fixture.store.deleteCalls.count, 3)
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 1)
    }

    func testAlbumMoveToLocalFetchesAnEvictedBlob() async throws {
        let fixture = try makeToLocalFixture(count: 1)
        defer { cleanup(fixture) }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertEqual(fixture.store.fetchBlobCount, 1, "a blob missing from the cache is fetched from CloudKit")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.localURL(fixture.ids[0]).path))
    }

    func testAlbumMoveToLocalFailedVerifyLeavesEveryRecordAndBlocksRemoval() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        // The first item's earlier download left an empty file, which cannot match
        // the cached ciphertext.
        try await saveCheckpoint(fixture, states: [.uploaded, .pending], localBytes: Data())

        await fixture.manager.start(plan: fixture.plan)

        guard case .failed = fixture.manager.state else {
            return XCTFail("expected a failed run, got \(fixture.manager.state)")
        }
        XCTAssertTrue(fixture.store.deleteCalls.isEmpty, "no record goes while any item is unverified")
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 0)
        let persisted = await MigrationPlanStore(album: fixture.album).load()
        XCTAssertEqual(persisted?.items.map(\.state), [.failed, .verified])
    }

    func testAlbumMoveToLocalResumedAfterAKillBetweenThePassesGoesStraightToRemoval() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        try await saveCheckpoint(fixture, states: [.verified, .verified])

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertEqual(fixture.store.fetchBlobCount, 0, "verified items are not downloaded again")
        XCTAssertEqual(fixture.store.deleteCalls.sorted(), fixture.recordNames.sorted())
        XCTAssertFalse(planFileExists(fixture))
    }

    func testAlbumMoveToLocalResumedAfterALocalCopyWentMissingDownloadsItAgainBeforeRemovingItsRecord() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        fixture.store.metadataToReturn = fixture.store.changeSet.changed
        try await saveCheckpoint(fixture, states: [.verified, .verified])
        try FileManager.default.removeItem(at: fixture.localURL(fixture.ids[0]))
        let sizesAtDelete = Box<[String: Int64]>([:])
        let recordNames = fixture.recordNames
        fixture.store.onDelete = { recordName in
            guard let index = recordNames.firstIndex(of: recordName) else { return }
            sizesAtDelete.value[recordName] = fixture.localURL(fixture.ids[index]).fileSizeBytes() ?? -1
        }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertEqual(sizesAtDelete.value[recordNames[0]], 10,
                       "a record is only removed once its item has a full local copy again")
        for id in fixture.ids {
            XCTAssertEqual(fixture.localURL(id).fileSizeBytes(), 10, "every item came home")
        }
    }

    /// Puts `bytes` in the shared blob cache as the record's cached ciphertext, the
    /// way a download cut short or a damaged cache file would leave it.
    private func seedCacheEntry(_ bytes: Data, recordName: String, albumID: String) async throws {
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent("short-cache-\(UUID().uuidString)")
        try bytes.write(to: staged)
        defer { try? FileManager.default.removeItem(at: staged) }
        _ = try await CloudKitBlobCache.shared.store(recordName: recordName, changeTag: "tag",
                                                     albumID: albumID, from: staged)
        addTeardownBlock { await CloudKitBlobCache.shared.evict(recordName: recordName) }
    }

    func testAlbumMoveToLocalFromATruncatedCachedBlobRemovesNoRecordAndBringsAFullCopyHomeOnResume() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        let truncated = fixture.recordNames[0]
        try await seedCacheEntry(Data(repeating: 0xAA, count: 3), recordName: truncated,
                                 albumID: try XCTUnwrap(fixture.album.albumID))

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertFalse(fixture.store.callOrder.contains { if case .delete = $0 { return true }; return false },
                       "no record goes while a copy made from a truncated cache entry stands in for one")
        guard case .failed = fixture.manager.state else {
            return XCTFail("expected a failed run, got \(fixture.manager.state)")
        }
        let cached = await CloudKitBlobCache.shared.cachedURL(recordName: truncated, changeTag: "tag")
        XCTAssertNil(cached, "the truncated cache entry must be evicted so the next attempt downloads the record")
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 0)

        let sizesAtFirstDelete = Box<[Int64]?>(nil)
        fixture.store.onDelete = { _ in
            guard sizesAtFirstDelete.value == nil else { return }
            sizesAtFirstDelete.value = fixture.ids.map { fixture.localURL($0).fileSizeBytes() ?? -1 }
        }
        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertEqual(sizesAtFirstDelete.value, [10, 10], "records go only once every item has a full copy")
        XCTAssertEqual(fixture.store.deleteCalls.sorted(), fixture.recordNames.sorted())
    }

    /// The removal pass re-checks every local copy before its record goes, including
    /// copies verified earlier in the same run. Here the local album disappears (as
    /// when a user deletes what looks like a duplicate) between the two passes.
    func testAlbumMoveToLocalRemovalPassKeepsTheRecordWhenALocalCopyVerifiedThisRunDisappears() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(fixture)
        }
        let localDirectory = LocalStorageModel(album: fixture.local).baseURL
        let removed = Box(false)
        CloudKitMigrationManager.boundaryHook = { boundary in
            guard !removed.value, case .removing(removed: 0, _) = boundary else { return }
            removed.value = true
            try? FileManager.default.removeItem(at: localDirectory)
        }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertTrue(removed.value, "precondition: the local copies went after every item verified this run")
        XCTAssertTrue(fixture.store.deleteCalls.isEmpty, "no record goes while its local copy is missing")
        guard case .failed = fixture.manager.state else {
            return XCTFail("expected a failed run, got \(fixture.manager.state)")
        }
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 0)
        let persisted = await MigrationPlanStore(album: fixture.album).load()
        XCTAssertEqual(persisted?.items.map(\.state), [.pending, .verified],
                       "the missing copy goes back to download; the rest wait for the resume")

        CloudKitMigrationManager.boundaryHook = nil
        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertEqual(fixture.store.deleteCalls.sorted(), fixture.recordNames.sorted())
        for id in fixture.ids {
            XCTAssertEqual(fixture.localURL(id).fileSizeBytes(), 10, "every item came home before its record went")
        }
    }

    func testAlbumMoveToLocalRemovalPassRedownloadsATruncatedCopyVerifiedThisRun() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(fixture)
        }
        let truncatedURL = fixture.localURL(fixture.ids[0])
        let truncated = Box(false)
        CloudKitMigrationManager.boundaryHook = { boundary in
            guard !truncated.value, case .removing(removed: 0, _) = boundary else { return }
            truncated.value = true
            try? Data(repeating: 0xAA, count: 3).write(to: truncatedURL)
        }
        let sizeAtDelete = Box<Int64?>(nil)
        let truncatedRecord = fixture.recordNames[0]
        fixture.store.onDelete = { recordName in
            guard recordName == truncatedRecord else { return }
            sizeAtDelete.value = truncatedURL.fileSizeBytes() ?? -1
        }
        var phases: [MigrationPhase] = []
        let subscription = fixture.manager.$progress.sink { if let phase = $0.phase { phases.append(phase) } }
        defer { subscription.cancel() }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertTrue(truncated.value, "precondition: the copy was cut short after it verified this run")
        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertEqual(sizeAtDelete.value, 10, "the record goes only once a full copy is back")
        XCTAssertEqual(fixture.store.deleteCalls.sorted(), fixture.recordNames.sorted())
        XCTAssertEqual(truncatedURL.fileSizeBytes(), 10)
        let firstRemoval = try XCTUnwrap(phases.firstIndex(of: .removingRemoteCopy))
        XCTAssertTrue(phases[firstRemoval...].contains(.downloading), "the truncated copy is downloaded again")
    }

    /// A cancelled move back is rolled back: its plan and local copies go, and the
    /// album list shows only the CloudKit album.
    func testAlbumMoveToLocalCancelLeavesNoVisibleLocalTwin() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        let plan = fixture.plan
        fixture.store.fetchBlobProgressSteps = [0.5]
        fixture.store.onFirstProgress = { [weak manager = fixture.manager] in
            Task { @MainActor in await manager?.cancel(plan: plan) }
        }
        let listingKeys = DemoKeyManager(keys: [fixture.album.key])
        listingKeys.currentKey = fixture.album.key
        let listing = AlbumManager(keyManager: listingKeys, syncedDataStore: nil)

        await fixture.manager.start(plan: plan)

        XCTAssertEqual(fixture.manager.state, .idle)
        let persisted = await MigrationPlanStore(album: fixture.album).load()
        XCTAssertNil(persisted, "the cancel rolls the move back")
        XCTAssertFalse(FileManager.default.fileExists(atPath: LocalStorageModel(album: fixture.local).baseURL.path),
                       "the local directory the run created goes with it")
        let listed = listing.fetchAlbumsFromSources(includingHidden: true)
        XCTAssertTrue(listed.contains { $0.id == fixture.album.id }, "the CloudKit album is still the album")
        XCTAssertFalse(listed.contains { $0.storageOption == .local && $0.name == fixture.album.name },
                       "a cancelled move back leaves no visible local album")
        XCTAssertFalse(listing.fetchAlbumsFromSources().contains { $0.id == fixture.local.id })
    }

    func testAlbumMoveToLocalFromAShortChunkedAssemblyRemovesNoRecordAndBringsTheFullVideoHomeOnResume() async throws {
        let chunkStore = InMemoryChunkedBlobStore()
        let fixture = try makeToLocalFixture(count: 0, chunkStore: chunkStore)
        defer { cleanup(fixture) }
        let albumID = try XCTUnwrap(fixture.album.albumID)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chunked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plaintextURL = dir.appendingPathComponent("plain.bin")
        let enc3 = dir.appendingPathComponent("video.enc3")
        try Data((0..<5_000).map { UInt8($0 % 251) }).write(to: plaintextURL)
        let header = try SeekableEncryptedWriter(keyBytes: fixture.album.key.keyBytes, chunkSize: 1_000)
            .encrypt(source: plaintextURL, destination: enc3)
        let ciphertext = try Data(contentsOf: enc3)
        let id = UUID().uuidString
        let recordName = MediaRecordName.componentRecordName(mediaID: id, type: .video)
        try await chunkStore.uploadChunks(enc3FileURL: enc3, mediaRecordName: recordName, progress: { _ in })
        // `sizeBytes` is the ENC2 original's, as a legacy video re-encrypted on its
        // way into CloudKit keeps; only the header gives the ciphertext's length.
        let record = CloudKitMediaMetadata(recordName: recordName, albumID: albumID, mediaID: id,
                                           mediaType: .video, createdAt: Date(),
                                           sizeBytes: Int64(ciphertext.count) - 700,
                                           creationDeviceID: "writer", schemaVersion: 1, keyFingerprint: "",
                                           recordChangeTag: "tag", chunkCount: header.chunkCount,
                                           plaintextLength: Int64(header.plaintextLength),
                                           encHeader: header.encoded())
        fixture.store.changeSet = CloudKitChangeSet(changed: [record], deleted: [], token: nil, moreComing: false)
        fixture.store.metadataToReturn = [record]
        // A chunked record carries no `encBlob` asset.
        fixture.store.fetchBlobError = CloudKitMediaStoreError.notFound
        // An assembly that stopped two chunks short of the header's geometry.
        try await seedCacheEntry(ciphertext.prefix(ciphertext.count - 2_100), recordName: recordName, albumID: albumID)
        let localURL = LocalStorageModel(album: fixture.local).driveURLForMedia(withID: id, type: .video)

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertFalse(fixture.store.callOrder.contains(.delete(recordName: recordName)),
                       "a copy of a short assembly must not be taken as proof the record can go")
        guard case .failed = fixture.manager.state else {
            return XCTFail("expected a failed run, got \(fixture.manager.state)")
        }
        let cached = await CloudKitBlobCache.shared.cachedURL(recordName: recordName, changeTag: "tag")
        XCTAssertNil(cached, "the short assembly must be evicted so the next attempt reassembles the chunks")

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed,
                       "a full reassembly verifies against the header, not the record's legacy sizeBytes")
        XCTAssertTrue(try Data(contentsOf: localURL) == ciphertext, "the full video comes home byte for byte")
        XCTAssertTrue(fixture.store.callOrder.contains(.delete(recordName: recordName)))
    }

    func testMoveToLocalMarksMovedToThisDeviceNoticeUnderTheLocalAlbum() async throws {
        isolateCloudKitMoveNotices()
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        let stored = CloudKitMoveNotice.defaults.dictionary(forKey: CloudKitMoveNotice.storageKey) as? [String: String]
        XCTAssertEqual(stored, [fixture.local.id: "movedToThisDevice"],
                       "the notice is kept under the local album, not the CloudKit album it left")
    }

    func testFailedMoveToLocalFinalizeMarksNoNotice() async throws {
        isolateCloudKitMoveNotices()
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        fixture.albumManager.finalizeToLocalError = AlbumError.albumNotFoundAtSourceLocation

        await fixture.manager.start(plan: fixture.plan)

        guard case .failed = fixture.manager.state else {
            return XCTFail("expected a failed run, got \(fixture.manager.state)")
        }
        XCTAssertNil(CloudKitMoveNotice.pending(albumID: fixture.local.id))
    }

    func testAlbumMoveToLocalFailedFinalizeKeepsThePlanForRetry() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        fixture.albumManager.finalizeToLocalError = AlbumError.albumNotFoundAtSourceLocation

        await fixture.manager.start(plan: fixture.plan)

        guard case .failed = fixture.manager.state else {
            return XCTFail("expected a failed run, got \(fixture.manager.state)")
        }
        XCTAssertTrue(planFileExists(fixture), "the checkpoint is kept so finalize is retried")
        let pending = await fixture.manager.pendingPlans()
        XCTAssertEqual(pending.map(\.id), [MigrationPlan.albumPlanID],
                       "a finalize-pending plan is surfaced for resume")

        fixture.albumManager.finalizeToLocalError = nil
        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertEqual(fixture.store.deleteCalls.count, 2, "the retry removes nothing twice")
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 2)
        XCTAssertFalse(planFileExists(fixture))
    }

    /// Every destructive step enumerates from the local index. If the reconcile
    /// that brings it current fails, the index may be stale or empty (a fresh
    /// device), so the move must stop before touching anything.
    func testAlbumMoveToLocalAbortsWhenReconcileFails() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        fixture.store.fetchChangesError = CloudKitMediaStoreError.underlying(NSError(domain: "test", code: 1))

        await fixture.manager.start(plan: fixture.plan)

        guard case .failed = fixture.manager.state else {
            return XCTFail("expected a failed run, got \(fixture.manager.state)")
        }
        XCTAssertGreaterThan(fixture.store.fetchChangesCount, 0,
                             "the abort must come from an attempted reconcile, not an earlier guard")
        XCTAssertTrue(fixture.store.deleteCalls.isEmpty, "no media record may be touched after a failed reconcile")
        XCTAssertTrue(fixture.store.deletedAlbumCalls.isEmpty, "the album record must not be deleted")
        XCTAssertEqual(fixture.store.fetchBlobCount, 0)
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 0)
    }

    /// The full round trip against ONE shared in-memory store: the engine lands a
    /// real album in "CloudKit", then drains it back. The phase order and count
    /// monotonicity are what the blocking overlay renders, so they are the contract.
    func testAlbumMoveToLocalReportsPhasesAndMonotonicCounts() async throws {
        let shared = InMemoryCloudKitMediaStore()
        let album = makeAlbum()
        let keyManager = DemoKeyManager()
        keyManager.currentKey = album.key
        let albumManager = MockAlbumManager(keyManager: keyManager)
        albumManager.albumsOnDisk = [album]
        let engine = CloudKitMigrationManager(albumManager: albumManager, storeFactory: { _ in shared })
        defer { cleanup(album) }

        let ids = try await seedLocalAlbum(count: 3, albumManager: albumManager, album: album)
        await engine.start(album: album)
        XCTAssertEqual(engine.state, .completed, "precondition: the forward migration must land the album in CloudKit")
        let cloudAlbum = try XCTUnwrap(engine.destinationAlbum)
        defer {
            try? FileManager.default.removeItem(at: CloudKitStorageModel(album: cloudAlbum).baseURL)
            try? FileManager.default.removeItem(at: MigrationPlanStore.directoryURL(forSource: cloudAlbum))
        }
        albumManager.albumsOnDisk = [cloudAlbum]

        var snapshots: [MigrationProgress] = []
        let subscription = engine.$progress.dropFirst().sink { snapshots.append($0) }
        defer { subscription.cancel() }
        await engine.start(plan: try MigrationPlan.album(cloudAlbum, items: []))

        XCTAssertEqual(engine.state, .completed)
        XCTAssertEqual(albumManager.finalizeToLocalCallCount, 1)
        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                          "every item is back in the local layout")
        }
        let phases = snapshots.compactMap(\.phase)
        XCTAssertEqual(phases.first, .preparing, "the move announces itself before the reconcile")
        XCTAssertEqual(phases.last, .removingRemoteCopy, "the last phase is the cloud-plane teardown")
        XCTAssertNil(snapshots.last?.phase, "the terminal snapshot carries no phase")
        let removalStart = try XCTUnwrap(phases.firstIndex(of: .removingRemoteCopy))
        XCTAssertFalse(phases[removalStart...].contains(.downloading), "no download happens once removal starts")
        let downloading = snapshots.filter { $0.phase == .downloading }
        XCTAssertFalse(downloading.isEmpty)
        XCTAssertTrue(downloading.allSatisfy { $0.totalCount == 3 },
                      "the total holds steady across the run; got \(downloading.map(\.totalCount))")
        let counts = snapshots.map(\.verifiedCount)
        XCTAssertEqual(counts, counts.sorted(), "verified counts never go backwards; got \(counts)")
    }
}

// MARK: - Destination album identity and transport

extension CloudKitMigrationManagerTests {

    /// A real `AlbumManager` over an isolated synced store, so finalize, enumeration
    /// and the hidden/cover settings are the production ones. The engine and the
    /// manager's own record pushes share `store`.
    private struct TransportHarness {
        let engine: CloudKitMigrationManager
        let albumManager: AlbumManager
        let syncedStore: AlbumsSyncedStore
        let key: PrivateKey
    }

    private func makeTransportHarness(store: CloudKitMediaStoring,
                                      key: PrivateKey? = nil,
                                      function: String = #function) -> TransportHarness {
        let key = key ?? PrivateKey(keyBytes: randomKey(), creationDate: Date())
        let keyManager = DemoKeyManager(keys: [key])
        keyManager.currentKey = key
        let dataStore = SyncedDataStore(keyManager: keyManager,
                                        defaults: makeIsolatedDefaults(function),
                                        cloudStore: MockKeyValueStore())
        let priorMakeStore = CloudKitStoreProvider.makeStore
        CloudKitStoreProvider.makeStore = { _ in store }
        addTeardownBlock {
            CloudKitStoreProvider.makeStore = priorMakeStore
        }
        let albumManager = AlbumManager(keyManager: keyManager, syncedDataStore: dataStore)
        return TransportHarness(engine: CloudKitMigrationManager(albumManager: albumManager, storeFactory: { _ in store }),
                                albumManager: albumManager,
                                syncedStore: AlbumsSyncedStore(store: dataStore),
                                key: key)
    }

    /// Removes everything a CloudKit album leaves on this device.
    private func cleanupCloudKitAlbum(albumID: String, key: PrivateKey, name: String) {
        let album = Album(name: name, storageOption: .cloudKit, creationDate: Date(), key: key, albumID: albumID)
        try? CloudKitAlbumMarker.remove(albumID: albumID)
        try? FileManager.default.removeItem(at: CloudKitStorageModel(album: album).baseURL)
        try? FileManager.default.removeItem(at: MigrationPlanStore.directoryURL(forSource: album))
        try? FileManager.default.removeItem(at: AlbumSizeSidecar.sidecarURL(for: album))
        try? FileManager.default.removeItem(at: AlbumCoverSidecar.sidecarURL(for: album))
    }

    private func record(for name: String, key: PrivateKey, albumID: String = UUID().uuidString,
                        createdAt: Date = Date()) -> CloudKitAlbumMetadata {
        CloudKitAlbumMetadata(albumID: albumID,
                              encName: Album(name: name, storageOption: .cloudKit, creationDate: createdAt,
                                             key: key).encryptedPathComponent,
                              createdAt: createdAt,
                              isHidden: false,
                              schemaVersion: CloudKitSchema.currentSchemaVersion,
                              keyFingerprint: key.keyFingerprint,
                              recordChangeTag: "tag")
    }

    func testTheDestinationAlbumIDIsResolvedOnceAndPersistedInThePlan() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        defer { cleanup(album) }
        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)

        let first = try await manager.plan(album: album)

        let albumID = try XCTUnwrap(first.destination.cloudKitAlbumID)
        XCTAssertNotNil(UUID(uuidString: albumID), "a new CloudKit album gets a minted UUID")
        XCTAssertEqual(first.destination.albumID, "\(albumID)_cloudKit",
                       "the endpoint names the destination album's id, which the plan paths and active set key on")
        let persisted = await MigrationPlanStore(album: album).load()
        XCTAssertEqual(persisted?.destination.cloudKitAlbumID, albumID, "the id is persisted with the plan")

        let second = try await manager.plan(album: album)
        XCTAssertEqual(second.destination.cloudKitAlbumID, albumID, "a re-plan reuses the persisted id")
        XCTAssertEqual(store.fetchAllAlbumsCount, 1, "the server is asked once; a re-plan never resolves again")
    }

    func testPlanRecordsThatTheMoveCreatedItsCloudKitAlbum() async throws {
        let album = makeAlbum()
        let (manager, albumManager, _) = makeExecutableManager(for: album)
        defer { cleanup(album) }
        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)

        let first = try await manager.plan(album: album)
        let second = try await manager.plan(album: album)

        XCTAssertTrue(first.destination.createdByMove, "a minted album is the move's own")
        XCTAssertTrue(second.destination.createdByMove, "a re-plan keeps it")
    }

    func testPlanRecordsAnAdoptedCloudKitAlbumAsNotCreatedByTheMove() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        defer { cleanup(album) }
        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        let serverAlbumID = UUID().uuidString
        store.seedAlbum(CloudKitAlbumMetadata(albumID: serverAlbumID, encName: album.encryptedPathComponent,
                                              createdAt: Date(), isHidden: false,
                                              schemaVersion: CloudKitSchema.currentSchemaVersion,
                                              keyFingerprint: "fp", recordChangeTag: "tag",
                                              coverMediaID: nil, migrationInProgress: false))

        let plan = try await manager.plan(album: album)

        XCTAssertEqual(plan.destination.cloudKitAlbumID, serverAlbumID, "precondition: the server's album is adopted")
        XCTAssertFalse(plan.destination.createdByMove)
    }

    func testACrashAfterTheAlbumRecordSaveResumesIntoTheSameAlbum() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }
        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        // The run stops after the album record is saved and before any media lands.
        store.uploadErrorOnce = CloudKitMediaStoreError.quotaExceeded

        await manager.start(album: album)
        XCTAssertEqual(manager.state, .failed(.quota), "precondition: the first run halted")
        XCTAssertEqual(store.savedAlbumCalls.count, 1, "precondition: the album record was saved")
        let landed = try await store.fetchMetadata(albumID: "", includeThumbnail: false)
        XCTAssertTrue(landed.isEmpty, "precondition: no media landed before the halt")

        let resumed = CloudKitMigrationManager(albumManager: albumManager, storeFactory: { _ in store })
        await resumed.start(album: album)

        XCTAssertEqual(resumed.state, .completed)
        XCTAssertEqual(store.fetchAllAlbumsCount, 1, "the resume reads the id from the plan instead of resolving again")
        let albums = try await store.fetchAllAlbums()
        XCTAssertEqual(albums.count, 1, "the resume lands in the album the first run created, not a second one")
        let albumID = try XCTUnwrap(albums.first?.albumID)
        XCTAssertEqual(Set(store.savedAlbumCalls.map(\.albumID)), [albumID])
        XCTAssertEqual(Set(store.uploadedItems.map(\.albumID)), [albumID])
        XCTAssertEqual(albumManager.finalizedAlbums.map(\.albumID), [albumID])
    }

    func testAMoveToCloudKitAdoptsTheServerAlbumWithTheSameNameAndKey() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }
        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        let otherKey = PrivateKey(keyBytes: randomKey(), creationDate: Date())
        store.seedAlbum(record(for: album.name, key: otherKey))
        store.seedAlbum(record(for: "someone else", key: album.key))
        let existing = record(for: album.name, key: album.key)
        store.seedAlbum(existing)

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        XCTAssertEqual(manager.destinationAlbum?.albumID, existing.albumID)
        XCTAssertEqual(Set(store.uploadedItems.map(\.albumID)), [existing.albumID],
                       "the media lands in the album another device already moved")
        XCTAssertEqual(albumManager.finalizedAlbums.map(\.albumID), [existing.albumID])
        let albums = try await store.fetchAllAlbums()
        XCTAssertEqual(albums.count, 3, "no album is minted beside the adopted one")
    }

    /// A second device on 3.0.0 creates a CloudKit "Default Album" under the synced
    /// key, and this device adopts it, so a CloudKit album with the iCloud Drive
    /// album's name and key is already listed when the upgrade runs. The legacy
    /// album moves into that album, its source is drained, and nothing lists it
    /// as an iCloud Drive album any more.
    func testUpgradeOfALegacyAlbumMergesIntoAnExistingSameNameSameKeyCloudKitAlbum() async throws {
        try await withSameNamedCloudKitAlbum(itemCount: 2) { album, existingID, manager, albumManager, store, oracle in
            await manager.startWholeAlbumMove(album: album)

            XCTAssertEqual(manager.state, .completed)
            XCTAssertEqual(store.uploadCalls.count, 2, "every legacy item is moved")
            XCTAssertEqual(Set(store.uploadedItems.map(\.albumID)), [existingID],
                           "the media lands in the existing CloudKit album")
            XCTAssertEqual(albumManager.finalizedAlbums.map(\.albumID), [existingID])
            XCTAssertEqual(store.fetchAllAlbumsCount, 0, "the existing album is resolved from this device's marker")
            XCTAssertEqual(CloudKitAlbumMarker.albumID(matching: album), existingID, "no second CloudKit album is created")
            self.assertLegacySourceIsDrained(album, existingID: existingID, oracle: oracle)
        }
    }

    /// The same merge for a legacy album with nothing in it: there is nothing to
    /// upload, but its empty iCloud Drive directory must still go, or the source
    /// keeps listing it and the upgrade is offered again.
    func testUpgradeOfAnEmptyLegacyAlbumIntoAnExistingSameNameCloudKitAlbumRemovesTheSource() async throws {
        try await withSameNamedCloudKitAlbum(itemCount: 0) { album, existingID, manager, albumManager, store, oracle in
            await manager.startWholeAlbumMove(album: album)

            XCTAssertTrue(store.uploadCalls.isEmpty)
            XCTAssertEqual(albumManager.finalizeCallCount, 0, "the existing CloudKit album is not re-finalized")
            XCTAssertEqual(CloudKitAlbumMarker.albumID(matching: album), existingID)
            self.assertLegacySourceIsDrained(album, existingID: existingID, oracle: oracle)
        }
    }

    /// Runs `body` with a legacy iCloud Drive "Default Album" holding `itemCount`
    /// photos and a CloudKit album with the same name and key already on this
    /// device. `oracle` is a real `AlbumManager` reading the same disk state.
    private func withSameNamedCloudKitAlbum(
        itemCount: Int,
        _ body: (Album, String, CloudKitMigrationManager, MockAlbumManager, MockCloudKitMediaStore, AlbumManager) async throws -> Void
    ) async throws {
        let priorMakeStore = CloudKitStoreProvider.makeStore
        CloudKitStoreProvider.makeStore = { _ in InMemoryCloudKitMediaStore() }
        defer { CloudKitStoreProvider.makeStore = priorMakeStore }
        try await withICloudDriveRoot {
            let key = PrivateKey(keyBytes: randomKey(), creationDate: Date())
            let album = Album(name: "Default Album", storageOption: .icloud, creationDate: Date(), key: key)
            let (manager, albumManager, store) = makeExecutableManager(for: album)
            store.reflectUploadsInMetadata = true
            defer { cleanup(album) }
            _ = try await seedLocalAlbum(count: itemCount, albumManager: albumManager, album: album)

            let existingID = UUID().uuidString
            try CloudKitAlbumMarker(album: Album.cloudKitTwin(of: album, albumID: existingID), isHidden: false)
                .write(albumID: existingID)
            defer { try? CloudKitAlbumMarker.remove(albumID: existingID) }

            let oracleKeys = DemoKeyManager(keys: [key])
            oracleKeys.currentKey = key
            let oracle = AlbumManager(keyManager: oracleKeys, syncedDataStore: nil)
            let listed = oracle.fetchAlbumsFromSources(includingHidden: true).filter { $0.name == album.name }
            XCTAssertEqual(Set(listed.map(\.storageOption)), [.icloud, .cloudKit],
                           "precondition: both the legacy album and the same-named CloudKit album are listed")
            XCTAssertFalse(oracle.hasFinishedMoving(album: album), "precondition: the legacy album has not moved")

            try await body(album, existingID, manager, albumManager, store, oracle)
        }
    }

    private func assertLegacySourceIsDrained(_ album: Album, existingID: String, oracle: AlbumManager,
                                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(FileManager.default.fileExists(atPath: iCloudStorageModel(album: album).baseURL.path),
                       "the iCloud Drive source directory is removed", file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: MigrationPlanStore.planURL(for: album).path),
                       "no checkpoint is left", file: file, line: line)
        let listed = oracle.fetchAlbumsFromSources(includingHidden: true).filter { $0.name == album.name }
        XCTAssertEqual(listed.map(\.albumID), [existingID], "only the CloudKit album is listed", file: file, line: line)
        XCTAssertFalse(listed.contains { $0.storageOption == .icloud },
                       "no legacy album is left for the upgrade to offer", file: file, line: line)
        XCTAssertTrue(oracle.hasFinishedMoving(album: album), file: file, line: line)
    }

    func testAMoveToCloudKitDoesNotAdoptAnAlbumQueuedForDeletion() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        defer { cleanup(album) }
        _ = try await seedLocalAlbum(count: 1, albumManager: albumManager, album: album)
        let doomed = record(for: album.name, key: album.key)
        store.seedAlbum(doomed)
        CloudKitAlbumDeleteQueue().enqueue(doomed.albumID)
        defer { CloudKitAlbumDeleteQueue().remove(doomed.albumID) }

        let plan = try await manager.plan(album: album)

        let albumID = try XCTUnwrap(plan.destination.cloudKitAlbumID)
        XCTAssertNotEqual(albumID, doomed.albumID, "its pending delete would cascade to the media moved into it")
    }

    func testAMediaRecordOwnedByAnotherAlbumIsSkippedNotReparented() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }
        let ids = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        let plan = try await manager.plan(album: album)
        let foreign = try XCTUnwrap(plan.items.first { $0.mediaID == ids[0] })
        store.metadataToReturn = [CloudKitMediaMetadata(
            recordName: foreign.recordName, albumID: "another-album", mediaID: foreign.mediaID,
            mediaType: foreign.mediaType, createdAt: foreign.createdAt, sizeBytes: foreign.sizeBytes,
            creationDeviceID: "other-device", schemaVersion: CloudKitSchema.currentSchemaVersion,
            recordChangeTag: "tag")]

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed, "a skipped item does not hold the move short of finishing")
        XCTAssertEqual(store.uploadCalls, [ids[1]], "the foreign-owned record is never saved over")
        let owner = try await store.confirmAlbum(recordName: foreign.recordName)
        XCTAssertEqual(owner, "another-album", "the record stays with its album")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: ids[0]).path),
                      "the skipped item's local original stays")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: ids[1]).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: albumManager.storageModel(for: album)!.baseURL.path),
                      "a directory still holding a file is not removed as drained")
        XCTAssertEqual(albumManager.finalizeCallCount, 1)
    }

    func testAMoveToLocalCreatesTheEncNameDirectoryDeletesTheAlbumRecordAndRemovesTheMarker() async throws {
        let store = MockCloudKitMediaStore()
        let harness = makeTransportHarness(store: store)
        let albumID = UUID().uuidString
        let cloudAlbum = Album(name: "back-\(UUID().uuidString)", storageOption: .cloudKit, creationDate: Date(),
                               key: harness.key, albumID: albumID)
        let encName = cloudAlbum.encryptedPathComponent
        let localURL = LocalStorageModel.albumsURL.appendingPathComponent(encName, isDirectory: true)
        defer {
            cleanupCloudKitAlbum(albumID: albumID, key: harness.key, name: cloudAlbum.name)
            try? FileManager.default.removeItem(at: localURL)
        }
        try CloudKitAlbumMarker(album: cloudAlbum, isHidden: false).write(albumID: albumID)
        try await AlbumSizeSidecar(album: cloudAlbum).replace(with: ["stale#0": 1])
        try await AlbumCoverSidecar(album: cloudAlbum).setCoverMediaID("cover")
        let id = UUID().uuidString
        store.changeSet = CloudKitChangeSet(
            changed: [CloudKitMediaMetadata(recordName: CloudKitFileAccess.componentRecordName(mediaID: id, type: .photo),
                                            albumID: albumID, mediaID: id, mediaType: .photo, createdAt: Date(),
                                            sizeBytes: 10, creationDeviceID: "mock", schemaVersion: 1,
                                            recordChangeTag: "tag")],
            deleted: [], token: nil, moreComing: false)
        store.metadataToReturn = store.changeSet.changed
        store.blobContents = Data(repeating: 0xAB, count: 10)

        await harness.engine.start(plan: try MigrationPlan.album(cloudAlbum, items: []))

        XCTAssertEqual(harness.engine.state, .completed)
        let itemURL = LocalStorageModel(album: Album.localTwin(of: cloudAlbum)).driveURLForMedia(withID: id, type: .photo)
        XCTAssertEqual(itemURL.deletingLastPathComponent().lastPathComponent, encName,
                       "the local directory is named by the album's encName, byte for byte")
        XCTAssertEqual(try Data(contentsOf: itemURL), store.blobContents, "the item lands in it")
        XCTAssertEqual(store.deletedAlbumCalls, [albumID], "the album record is deleted under its id")
        XCTAssertNil(CloudKitAlbumMarker.read(albumID: albumID), "album.json is gone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: CloudKitAlbumMarker.directoryURL(albumID: albumID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: AlbumSizeSidecar.sidecarURL(for: cloudAlbum).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: AlbumCoverSidecar.sidecarURL(for: cloudAlbum).path))
        let albums = harness.albumManager.fetchAlbumsFromSources(includingHidden: true)
        XCTAssertFalse(albums.contains { $0.albumID == albumID })
        let local = try XCTUnwrap(albums.first { $0.name == cloudAlbum.name })
        XCTAssertEqual(local.storageOption, .local)
        XCTAssertNil(local.albumID)
    }

    func testAMoveToLocalWithANameClashFailsBeforeAnyTransfer() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        // A hidden local album with the same name: the check counts hidden albums too.
        let clash = Album(name: fixture.album.name, storageOption: .local, creationDate: Date(), key: fixture.album.key)
        fixture.albumManager.hiddenAlbumsOnDisk = [clash]

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .failed(.other(L10n.albumExistsError)))
        XCTAssertEqual(fixture.store.fetchChangesCount, 0, "nothing is reconciled")
        XCTAssertEqual(fixture.store.fetchBlobCount, 0, "nothing is downloaded")
        XCTAssertTrue(fixture.store.deleteCalls.isEmpty)
        XCTAssertTrue(fixture.store.deletedAlbumCalls.isEmpty)
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: LocalStorageModel(album: fixture.local).baseURL.path),
                       "no local directory is created")
    }

    func testARoundTripBackToCloudKitResolvesAFreshIDAndLeavesNoOrphanRecord() async throws {
        let store = InMemoryCloudKitMediaStore()
        let harness = makeTransportHarness(store: store)
        let album = Album(name: "trip-\(UUID().uuidString)", storageOption: .local, creationDate: Date(), key: harness.key)
        defer { cleanup(album) }
        _ = try await seedLocalAlbum(count: 2, albumManager: harness.albumManager, album: album)

        await harness.engine.start(album: album)
        XCTAssertEqual(harness.engine.state, .completed, "precondition: the first move to CloudKit")
        let firstID = try XCTUnwrap(harness.engine.destinationAlbum?.albumID)
        defer { cleanupCloudKitAlbum(albumID: firstID, key: harness.key, name: album.name) }
        let cloudAlbum = try XCTUnwrap(harness.albumManager.fetchAlbumsFromSources(includingHidden: true)
            .first { $0.albumID == firstID })

        let back = CloudKitMigrationManager(albumManager: harness.albumManager, storeFactory: { _ in store })
        await back.start(plan: try MigrationPlan.album(cloudAlbum, items: []))
        XCTAssertEqual(back.state, .completed, "precondition: the move back to this device")
        let local = try XCTUnwrap(harness.albumManager.fetchAlbumsFromSources(includingHidden: true)
            .first { $0.name == album.name })
        XCTAssertEqual(local.storageOption, .local)

        let again = CloudKitMigrationManager(albumManager: harness.albumManager, storeFactory: { _ in store })
        await again.start(album: local)
        XCTAssertEqual(again.state, .completed)
        let secondID = try XCTUnwrap(again.destinationAlbum?.albumID)
        defer { cleanupCloudKitAlbum(albumID: secondID, key: harness.key, name: album.name) }

        XCTAssertNotEqual(secondID, firstID, "the first id went with the move back")
        let albums = try await store.fetchAllAlbums()
        XCTAssertEqual(albums.map(\.albumID), [secondID], "no record of the first album is left behind")
        XCTAssertEqual(store.liveRecordNames.count, 2)
        let firstMembers = try await store.fetchMetadata(albumID: firstID, includeThumbnail: false)
        let secondMembers = try await store.fetchMetadata(albumID: secondID, includeThumbnail: false)
        XCTAssertTrue(firstMembers.isEmpty)
        XCTAssertEqual(secondMembers.count, 2)
    }

    func testAHiddenLocalAlbumMovedToCloudKitKeepsItsFlagAndCoverAndLeavesNoNameKeyedEntry() async throws {
        let store = MockCloudKitMediaStore()
        store.reflectUploadsInMetadata = true
        let harness = makeTransportHarness(store: store)
        let album = Album(name: "hidden-\(UUID().uuidString)", storageOption: .local, creationDate: Date(), key: harness.key)
        defer { cleanup(album) }
        let ids = try await seedLocalAlbum(count: 1, albumManager: harness.albumManager, album: album)
        harness.albumManager.setIsAlbumHidden(true, album: album)
        harness.albumManager.setAlbumCoverImage(album: album,
                                                image: InteractableMedia<EncryptedMedia>(emptyWithType: .stillPhoto, id: ids[0]))
        XCTAssertEqual(try harness.syncedStore.fetchAlbum(name: album.name)?.isHidden, true, "precondition")

        await harness.engine.start(album: album)

        XCTAssertEqual(harness.engine.state, .completed)
        let cloudAlbum = try XCTUnwrap(harness.engine.destinationAlbum)
        let albumID = try XCTUnwrap(cloudAlbum.albumID)
        defer { cleanupCloudKitAlbum(albumID: albumID, key: harness.key, name: album.name) }
        let marker = try XCTUnwrap(CloudKitAlbumMarker.read(albumID: albumID))
        XCTAssertTrue(marker.isHidden)
        XCTAssertEqual(marker.coverMediaID, ids[0])
        XCTAssertTrue(harness.albumManager.isAlbumHidden(cloudAlbum))
        XCTAssertEqual(harness.albumManager.getAlbumCoverImageId(album: cloudAlbum), ids[0])
        let recordSave = try XCTUnwrap(store.savedAlbumCalls.first)
        XCTAssertTrue(recordSave.isHidden, "the record carries the hidden flag from the start")
        XCTAssertEqual(recordSave.coverMediaID, ids[0], "and the cover")
        XCTAssertNil(try harness.syncedStore.fetchAlbum(name: album.name),
                     "the local album's AlbumsSyncedStore entry is removed")
    }

    func testALocalAlbumWithItsCoverTurnedOffMovedToCloudKitCarriesItToTheRecord() async throws {
        let store = MockCloudKitMediaStore()
        store.reflectUploadsInMetadata = true
        let harness = makeTransportHarness(store: store)
        let album = Album(name: "nocover-\(UUID().uuidString)", storageOption: .local, creationDate: Date(), key: harness.key)
        defer { cleanup(album) }
        _ = try await seedLocalAlbum(count: 1, albumManager: harness.albumManager, album: album)
        harness.albumManager.removeAlbumCover(album: album)
        XCTAssertTrue(harness.albumManager.isAlbumCoverImageDisabled(album: album), "precondition")

        await harness.engine.start(album: album)

        XCTAssertEqual(harness.engine.state, .completed)
        let cloudAlbum = try XCTUnwrap(harness.engine.destinationAlbum)
        let albumID = try XCTUnwrap(cloudAlbum.albumID)
        defer { cleanupCloudKitAlbum(albumID: albumID, key: harness.key, name: album.name) }
        XCTAssertTrue(harness.albumManager.isAlbumCoverImageDisabled(album: cloudAlbum))
        let recordSave = try XCTUnwrap(store.savedAlbumCalls.first)
        XCTAssertEqual(recordSave.coverMediaID, CloudKitAlbumMarker.disabledCoverID,
                       "the record carries the turned-off cover from the start")
    }

    func testAMoveBackToLocalRestoresTheHiddenFlagAndCoverIntoTheSyncedStore() async throws {
        let store = MockCloudKitMediaStore()
        let harness = makeTransportHarness(store: store)
        let albumID = UUID().uuidString
        let cloudAlbum = Album(name: "restore-\(UUID().uuidString)", storageOption: .cloudKit, creationDate: Date(),
                               key: harness.key, albumID: albumID)
        let localURL = LocalStorageModel.albumsURL.appendingPathComponent(cloudAlbum.encryptedPathComponent,
                                                                          isDirectory: true)
        defer {
            cleanupCloudKitAlbum(albumID: albumID, key: harness.key, name: cloudAlbum.name)
            try? FileManager.default.removeItem(at: localURL)
            harness.syncedStore.deleteAlbum(name: cloudAlbum.name)
        }
        try CloudKitAlbumMarker(album: cloudAlbum, isHidden: true,
                                coverMediaID: CloudKitAlbumMarker.disabledCoverID).write(albumID: albumID)
        XCTAssertNil(try harness.syncedStore.fetchAlbum(name: cloudAlbum.name), "precondition")

        await harness.engine.start(plan: try MigrationPlan.album(cloudAlbum, items: []))

        XCTAssertEqual(harness.engine.state, .completed)
        let entry = try XCTUnwrap(try harness.syncedStore.fetchAlbum(name: cloudAlbum.name))
        XCTAssertTrue(entry.isHidden)
        XCTAssertEqual(entry.coverImageId, CloudKitAlbumMarker.disabledCoverID)
        let local = Album.localTwin(of: cloudAlbum)
        XCTAssertTrue(harness.albumManager.isAlbumHidden(local))
        XCTAssertTrue(harness.albumManager.isAlbumCoverImageDisabled(album: local))
    }
}

/// A reference cell for state a `@Sendable` mock-store hook writes and the test reads.
private final class Box<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}

// MARK: - Chunked uploads that resume across attempts

/// These run the real `CloudKitMediaStore` and `CloudKitChunkedBlobStore` over
/// `FakeAssetDatabase`, which keeps chunk bytes, because the property under test is
/// whether the ciphertext the server ends up holding decrypts. A store double that
/// only records calls cannot say that.
extension CloudKitMigrationManagerTests {

    private struct ChunkedServer {
        let database = FakeAssetDatabase()
        let defaults = makeIsolatedDefaults("chunked-server")

        func container() -> CloudKitContainer {
            CloudKitContainer(accountStatusProvider: StubAccountStatusProvider(status: .available),
                              zoneProvisioner: StubZoneProvisioner(),
                              zoneLister: StubZoneLister(),
                              subscriptionProvisioner: StubSubscriptionProvisioner(),
                              defaults: defaults)
        }

        func chunkStore() -> CloudKitChunkedBlobStore {
            CloudKitChunkedBlobStore(container: container(),
                                     adapter: database,
                                     zoneProvisioner: StubZoneProvisioner(),
                                     defaults: defaults)
        }

        func mediaStore() -> CloudKitMediaStore {
            CloudKitMediaStore(container: container(), adapter: database, defaults: defaults,
                               chunkStore: chunkStore())
        }

        func chunkRecordNames(of mediaRecordName: String) -> [String] {
            database.allRecords
                .filter { $0.recordType == ChunkedBlobSchema.Chunk.recordType
                    && ($0[ChunkedBlobSchema.Chunk.mediaRecordName] as? String) == mediaRecordName }
                .map(\.recordID.recordName)
        }

        func savedChunkNames() -> [String] {
            database.savedRecordBatches.flatMap { $0 }
                .filter { $0.recordType == ChunkedBlobSchema.Chunk.recordType }
                .map(\.recordID.recordName)
                .sorted()
        }

        /// Reads the record back the way a second device would: a fresh coordinator,
        /// an empty cache, and nothing learned from the upload.
        func readBack(recordName: String, albumID: String, key: [UInt8], into dir: URL) async throws -> Data {
            let coordinator = CloudKitSyncCoordinator.forTesting(albumID: albumID,
                store: mediaStore(),
                cache: CloudKitBlobCache(baseDir: dir.appendingPathComponent("cache-\(UUID().uuidString)"),
                                         maxBytes: 512 * 1024 * 1024),
                indexStore: MediaIndexStore(keyBytes: key,
                                            indexURL: dir.appendingPathComponent("index-\(UUID().uuidString).encindex")),
                bus: FileOperationBus(),
                uploadQueue: CloudKitUploadQueue(baseDir: dir.appendingPathComponent("queue-\(UUID().uuidString)")),
                deleteQueue: CloudKitMediaDeleteQueue(suiteName: makeIsolatedSuiteName("chunked-readback")),
                chunkStore: chunkStore()
            )
            let local = try await coordinator.ensureBlobLocal(recordName: recordName, albumID: albumID) { _ in }
            let encrypted = EncryptedMedia(source: .url(local), mediaType: .video, id: "readback")
            let handler = SecretFileHandler(keyBytes: key, source: encrypted,
                                            targetURL: dir.appendingPathComponent("readback-\(UUID().uuidString).mov"))
            let cleartext = try await handler.decryptToURL()
            return try Data(contentsOf: try XCTUnwrap(cleartext.url))
        }
    }

    private func makeChunkedManager(for album: Album, server: ChunkedServer) -> (CloudKitMigrationManager, MockAlbumManager) {
        let keyManager = DemoKeyManager()
        keyManager.currentKey = album.key
        let albumManager = MockAlbumManager(keyManager: keyManager)
        let store = server.mediaStore()
        return (CloudKitMigrationManager(albumManager: albumManager, storeFactory: { _ in store }), albumManager)
    }

    private func scratchDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chunk-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func randomPlaintext(bytes: Int) -> Data {
        var data = Data(count: bytes)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        precondition(status == errSecSuccess)
        return data
    }

    /// Writes a legacy ENC2 video large enough that the migration re-encrypts it
    /// into ENC3 chunks. Returns its media id and plaintext.
    private func seedLegacyChunkSizedVideo(in album: Album, scratch: URL) async throws -> (id: String, plaintext: Data) {
        let model = album.storageOption.modelForType.init(album: album)
        try model.initializeDirectories()
        let id = UUID().uuidString
        let plaintext = randomPlaintext(bytes: SeekableEncryptedFormat.threshold + 1024 * 1024)
        let plaintextURL = scratch.appendingPathComponent("\(id).mov")
        try plaintext.write(to: plaintextURL)
        let destination = model.driveURLForMedia(withID: id, type: .video)
        let handler = SecretFileHandlerV2(keyBytes: album.key.keyBytes,
                                          source: CleartextMedia(source: plaintextURL, mediaType: .video, id: id),
                                          targetURL: destination)
        _ = try await handler.encryptWithMetadata(EncryptedFileMetadata())
        try FileManager.default.removeItem(at: plaintextURL)
        XCTAssertFalse(SeekableEncryptedHeader.isSeekableFormat(fileURL: destination), "precondition: the source is legacy, not ENC3")
        return (id, plaintext)
    }

    private func withCloudKitStorageEnabled(_ body: () async throws -> Void) async rethrows {
        try await body()
    }

    /// The first attempt re-encrypts and gets part of its chunks onto the server,
    /// then the commit fails. The resume re-encrypts under a new file id; if it
    /// keeps the first attempt's chunks and commits its own header, the video on
    /// the server no longer decrypts, and the local original is gone.
    func testAResumedLegacyVideoMigrationStoresAVideoThatDecrypts() async throws {
        try await withCloudKitStorageEnabled {
            let album = makeAlbum()
            let server = ChunkedServer()
            let (manager, _) = makeChunkedManager(for: album, server: server)
            let scratch = try scratchDirectory()
            defer { cleanup(album); try? FileManager.default.removeItem(at: scratch) }

            let video = try await seedLegacyChunkSizedVideo(in: album, scratch: scratch)
            let recordName = MediaRecordName.componentRecordName(mediaID: video.id, type: .video)

            server.database.failNextSave(ofRecordType: CloudKitSchema.EncMedia.recordType,
                                         with: CKErrorFactory.error(.quotaExceeded))
            await manager.start(album: album)
            XCTAssertEqual(manager.state, .failed(.quota), "precondition: the first attempt stopped before its commit")
            let haltedAlbumID = await MigrationPlanStore(album: album).load()?.destination.cloudKitAlbumID
            let firstAttemptChunks = server.chunkRecordNames(of: recordName).sorted()
            XCTAssertGreaterThan(firstAttemptChunks.count, 4, "precondition: the first attempt wrote chunks")
            // Interrupted mid-chunks: only the first few of them reached the server.
            for name in firstAttemptChunks where !["#c0", "#c1", "#c2"].contains(where: name.hasSuffix) {
                server.database.removeRecord(named: name)
            }

            await manager.resume(album: album)

            XCTAssertEqual(manager.state, .completed)
            let loaded = await MigrationPlanStore(album: album).load()
            XCTAssertNil(loaded, "the move finished")
            let albumID = try XCTUnwrap(haltedAlbumID)
            do {
                let readBack = try await server.readBack(recordName: recordName, albumID: albumID,
                                                         key: album.key.keyBytes, into: scratch)
                XCTAssertTrue(readBack == video.plaintext,
                              "the video on the server must decrypt to the original, since the local original is gone")
            } catch {
                XCTFail("the video on the server does not decrypt, and the local original is gone: \(error)")
            }
        }
    }

    /// A record committed by an earlier attempt whose checkpoint never learned of
    /// it (the save landed, the reply did not) holds a header that matches its own
    /// chunks. Re-encrypting and rewriting those chunks under a new file id would
    /// corrupt it, so the rewrite must be refused and the existing record verified.
    func testALegacyVideoAlreadyCommittedByALostAttemptIsNotOverwritten() async throws {
        try await withCloudKitStorageEnabled {
            let album = makeAlbum()
            let server = ChunkedServer()
            server.database.rejectsFreshSaveOverExisting = [CloudKitSchema.EncMedia.recordType]
            let (manager, _) = makeChunkedManager(for: album, server: server)
            let scratch = try scratchDirectory()
            defer { cleanup(album); try? FileManager.default.removeItem(at: scratch) }

            let video = try await seedLegacyChunkSizedVideo(in: album, scratch: scratch)
            let recordName = MediaRecordName.componentRecordName(mediaID: video.id, type: .video)

            server.database.failNextSave(ofRecordType: CloudKitSchema.EncMedia.recordType,
                                         with: CKErrorFactory.error(.quotaExceeded),
                                         afterPersisting: true)
            await manager.start(album: album)
            XCTAssertEqual(manager.state, .failed(.quota), "precondition: the device never heard the commit landed")
            let haltedAlbumID = await MigrationPlanStore(album: album).load()?.destination.cloudKitAlbumID
            XCTAssertTrue(server.database.hasRecord(named: recordName), "precondition: the commit did land")
            server.database.resetObservations()

            await manager.resume(album: album)

            XCTAssertEqual(manager.state, .completed)
            XCTAssertEqual(server.savedChunkNames(), [], "a committed record's chunks are never rewritten")
            let albumID = try XCTUnwrap(haltedAlbumID)
            do {
                let readBack = try await server.readBack(recordName: recordName, albumID: albumID,
                                                         key: album.key.keyBytes, into: scratch)
                XCTAssertTrue(readBack == video.plaintext, "the committed video still decrypts")
            } catch {
                XCTFail("the committed video no longer decrypts: \(error)")
            }
        }
    }

    // MARK: - Two devices re-encrypting one legacy video

    /// What the other device's upload did, reported from the chunk upload hook.
    private final class OtherDeviceUpload: @unchecked Sendable {
        private let lock = NSLock()
        private var started = false
        private var failure: Error?
        private var committed = false

        /// True for the first caller only. The other device's own chunks go through
        /// the same hook, and must not start another upload.
        func startOnce() -> Bool {
            lock.withLock {
                defer { started = true }
                return !started
            }
        }

        func finish(_ result: Result<Void, Error>) {
            lock.withLock {
                switch result {
                case .success: committed = true
                case .failure(let error): failure = error
                }
            }
        }

        var didCommit: Bool { lock.withLock { committed } }
        var error: Error? { lock.withLock { failure } }
    }

    /// Migrates an album holding one large legacy video while another device
    /// re-encrypts, uploads and commits the same video. The other device's whole
    /// upload runs once this one has `chunksBeforeOtherDevice` chunks on the server,
    /// so this device has already passed every check for an existing record, and
    /// writes the rest of its chunks over the committed record's.
    private func migrateLegacyVideo(whileAnotherDeviceCommitsAfter chunksBeforeOtherDevice: Int,
                                    _ check: (_ manager: CloudKitMigrationManager,
                                              _ album: Album,
                                              _ server: ChunkedServer,
                                              _ video: (id: String, plaintext: Data),
                                              _ scratch: URL) async throws -> Void) async throws {
        let album = makeAlbum()
        let server = ChunkedServer()
        server.database.rejectsFreshSaveOverExisting = [CloudKitSchema.EncMedia.recordType]
        let (manager, _) = makeChunkedManager(for: album, server: server)
        let scratch = try scratchDirectory()
        defer {
            CloudKitStoreTestHooks.chunkUploadHook = nil
            cleanup(album)
            try? FileManager.default.removeItem(at: scratch)
        }
        let video = try await seedLegacyChunkSizedVideo(in: album, scratch: scratch)
        let original = album.storageOption.modelForType.init(album: album).driveURLForMedia(withID: video.id, type: .video)
        let key = album.key
        let otherDevice = OtherDeviceUpload()
        CloudKitStoreTestHooks.chunkUploadHook = { recordName, chunksOnServer in
            guard chunksOnServer == chunksBeforeOtherDevice, otherDevice.startOnce() else { return }
            do {
                let plan = await MigrationPlanStore(album: album).load()
                let albumID = try XCTUnwrap(plan?.destination.cloudKitAlbumID)
                let reencrypted = try await LocalToCloudKitStep.reencryptToSeekable(sourceENC2: original,
                                                                                    mediaID: video.id,
                                                                                    keyBytes: key.keyBytes)
                defer { MigrationReencryptScratch.release(reencrypted.scratchDirectory) }
                let descriptor = CloudKitMediaRecordDescriptor(albumID: albumID,
                                                               mediaID: video.id,
                                                               recordName: recordName,
                                                               mediaType: .video,
                                                               createdAt: Date(),
                                                               sizeBytes: Int64(original.fileSizeBytes() ?? 0),
                                                               keyFingerprint: key.keyFingerprint,
                                                               chunkCount: reencrypted.header.chunkCount,
                                                               plaintextLength: Int64(reencrypted.header.plaintextLength),
                                                               encMetadata: nil)
                _ = try await server.mediaStore().upload(CloudKitMediaUpload(descriptor: descriptor,
                                                                             encryptedFileURL: reencrypted.url,
                                                                             encryptedThumbURL: nil,
                                                                             existingChunks: .overwrite),
                                                         progress: { _ in })
                otherDevice.finish(.success(()))
            } catch {
                otherDevice.finish(.failure(error))
            }
        }

        await manager.start(album: album)

        XCTAssertNil(otherDevice.error, "precondition: the other device's upload works")
        XCTAssertTrue(otherDevice.didCommit, "precondition: the other device committed mid-upload")
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path), "precondition: the original is gone")
        try await check(manager, album, server, video, scratch)
    }

    private func assertServerVideoDecrypts(_ video: (id: String, plaintext: Data),
                                           album: Album,
                                           server: ChunkedServer,
                                           scratch: URL,
                                           file: StaticString = #filePath,
                                           line: UInt = #line) async throws {
        let recordName = MediaRecordName.componentRecordName(mediaID: video.id, type: .video)
        let metadata = try await server.mediaStore().fetchRecordMetadata(recordName: recordName)
        let albumID = try XCTUnwrap(metadata?.albumID, file: file, line: line)
        do {
            let readBack = try await server.readBack(recordName: recordName, albumID: albumID,
                                                     key: album.key.keyBytes, into: scratch)
            XCTAssertTrue(readBack == video.plaintext, "the video on the server is the original", file: file, line: line)
        } catch {
            XCTFail("the video on the server does not decrypt, and the original is gone: \(error)", file: file, line: line)
        }
    }

    /// The other device commits before this one has written a chunk, so the record
    /// holds the other device's header over this device's chunks.
    func testTwoDevicesReencryptingTheSameLegacyVideoLeaveAVideoThatDecrypts() async throws {
        try await migrateLegacyVideo(whileAnotherDeviceCommitsAfter: 0) { manager, album, server, video, scratch in
            XCTAssertEqual(manager.state, .completed)
            try await self.assertServerVideoDecrypts(video, album: album, server: server, scratch: scratch)
        }
    }

    /// The other device commits part-way through this one's chunks, so the record
    /// ends up with some chunks from each.
    func testInterleavedChunksOfTwoReencryptionsDecrypt() async throws {
        try await migrateLegacyVideo(whileAnotherDeviceCommitsAfter: 5) { manager, album, server, video, scratch in
            XCTAssertEqual(manager.state, .completed)
            try await self.assertServerVideoDecrypts(video, album: album, server: server, scratch: scratch)
        }
    }

    /// A record names its key, but a file copied out of CloudKit has only its own
    /// stamp to say which key it needs.
    func testReencryptedUploadCarriesTheKeyStamp() async throws {
        try await migrateLegacyVideo(tamper: { _, _ in }) { manager, album, server, video, _ in
            XCTAssertEqual(manager.state, .completed)
            let recordName = MediaRecordName.componentRecordName(mediaID: video.id, type: .video)
            let metadata = try await server.mediaStore().fetchRecordMetadata(recordName: recordName)
            let header = try SeekableEncryptedHeader.decode(try XCTUnwrap(metadata?.encHeader))
            let stamp: UInt32 = header.mutablePlaintext.readLE(at: 0)
            XCTAssertEqual(stamp, album.key.stampPrefix)
        }
    }

    // MARK: - Re-encryption verification

    /// The `migration-enc3-*` directories currently in the process's tmp.
    private func migrationScratchDirectories() -> Set<String> {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
        return Set(entries.filter { $0.hasPrefix(MigrationReencryptScratch.directoryPrefix) })
    }

    /// Runs a move of an album holding one large legacy video, with `tamper`
    /// applied to the re-encrypted file before it is verified. Returns what the
    /// test needs to judge the outcome.
    private func migrateLegacyVideo(tamper: @escaping (_ enc3: URL, _ original: URL) throws -> Void,
                                    _ check: (_ manager: CloudKitMigrationManager,
                                              _ album: Album,
                                              _ server: ChunkedServer,
                                              _ video: (id: String, plaintext: Data),
                                              _ scratch: URL) async throws -> Void) async throws {
        try await withCloudKitStorageEnabled {
            let album = makeAlbum()
            let server = ChunkedServer()
            let (manager, _) = makeChunkedManager(for: album, server: server)
            let scratch = try scratchDirectory()
            defer {
                LocalToCloudKitStep.afterReencryptWriteForTesting = nil
                cleanup(album)
                try? FileManager.default.removeItem(at: scratch)
            }

            let video = try await seedLegacyChunkSizedVideo(in: album, scratch: scratch)
            let original = album.storageOption.modelForType.init(album: album)
                .driveURLForMedia(withID: video.id, type: .video)
            LocalToCloudKitStep.afterReencryptWriteForTesting = { try tamper($0, original) }
            await manager.start(album: album)
            try await check(manager, album, server, video, scratch)
        }
    }

    private func assertItemFailedAndOriginalKept(manager: CloudKitMigrationManager,
                                                 album: Album,
                                                 server: ChunkedServer,
                                                 video: (id: String, plaintext: Data),
                                                 rejectedBecause reason: String,
                                                 file: StaticString = #filePath,
                                                 line: UInt = #line) async throws {
        let model = album.storageOption.modelForType.init(album: album)
        let original = model.driveURLForMedia(withID: video.id, type: .video)
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path),
                      "the ENC2 original must be kept when its ENC3 copy is bad", file: file, line: line)
        let recordName = MediaRecordName.componentRecordName(mediaID: video.id, type: .video)
        XCTAssertFalse(server.database.hasRecord(named: recordName),
                       "a bad ENC3 copy must never be uploaded", file: file, line: line)
        XCTAssertEqual(server.chunkRecordNames(of: recordName), [], file: file, line: line)
        let loaded = await MigrationPlanStore(album: album).load()
        let plan = try XCTUnwrap(loaded, file: file, line: line)
        let item = plan.items.first(where: { $0.mediaID == video.id })
        XCTAssertEqual(item?.state, .failed, "the item fails", file: file, line: line)
        XCTAssertTrue(item?.lastError?.contains(reason) == true,
                      "the re-encryption check rejected the copy before upload; lastError=\(item?.lastError ?? "nil")",
                      file: file, line: line)
        guard case .failed = manager.state else {
            return XCTFail("expected the run to end failed, got \(manager.state)", file: file, line: line)
        }
    }

    func testReencryptedENC3DecryptsToTheOriginalPlaintextBeforeTheSourceIsDeleted() async throws {
        var capturedENC3: Data?
        var originalExistedAtWrite = false
        try await migrateLegacyVideo(tamper: { enc3, original in
            capturedENC3 = try Data(contentsOf: enc3)
            originalExistedAtWrite = FileManager.default.fileExists(atPath: original.path)
        }) { manager, album, server, video, scratch in
            XCTAssertTrue(originalExistedAtWrite, "precondition: the original was still there when the ENC3 copy was made")
            XCTAssertEqual(manager.state, .completed)
            let model = album.storageOption.modelForType.init(album: album)
            XCTAssertFalse(FileManager.default.fileExists(atPath: model.driveURLForMedia(withID: video.id, type: .video).path),
                           "the original is deleted once its copy is verified")

            // The ENC3 file the move produced, read through the playback reader.
            let enc3URL = scratch.appendingPathComponent("captured.enc3")
            try XCTUnwrap(capturedENC3, "the move re-encrypted the video").write(to: enc3URL)
            let reader = try SeekableEncryptedReader.forFile(enc3URL, keyBytes: album.key.keyBytes)
            let decrypted = try await reader.plaintext(range: 0..<reader.geometry.plaintextLength)
            XCTAssertTrue(decrypted == video.plaintext, "the ENC3 copy decrypts to the original's plaintext")

            let recordName = MediaRecordName.componentRecordName(mediaID: video.id, type: .video)
            let albumID = try XCTUnwrap(server.database.allRecords
                .first { $0.recordID.recordName == recordName }
                .flatMap { $0[CloudKitSchema.EncMedia.albumID] as? String })
            let readBack = try await server.readBack(recordName: recordName, albumID: albumID,
                                                     key: album.key.keyBytes, into: scratch)
            XCTAssertTrue(readBack == video.plaintext, "the video on the server decrypts to the original")
        }
    }

    /// A chunk whose ciphertext changed after it was written does not
    /// authenticate; the reader playback uses would refuse to play it.
    func testCorruptENC3OutputFailsTheItemAndKeepsTheOriginal() async throws {
        var scratchDirectory: URL?
        try await migrateLegacyVideo(tamper: { enc3, _ in
            scratchDirectory = enc3.deletingLastPathComponent()
            let header = try SeekableEncryptedHeader.read(fromFileAt: enc3).header
            let geometry = header.geometry
            let offset = geometry.ciphertextOffset(ofChunk: geometry.chunkCount / 2) + 100
            let handle = try FileHandle(forUpdating: enc3)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            let byte = try XCTUnwrap(handle.read(upToCount: 1)).first ?? 0
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: Data([byte ^ 0xFF]))
        }) { manager, album, server, video, _ in
            try await assertItemFailedAndOriginalKept(manager: manager, album: album, server: server, video: video,
                                                      rejectedBecause: "chunkUnreadable")
        }
        let dir = try XCTUnwrap(scratchDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path),
                       "a rejected re-encryption removes its scratch directory")
    }

    /// A short ENC3 file: what a writer that misses a short source read, or a
    /// write cut off part way, leaves behind.
    func testTruncatedENC3OutputFailsTheItemAndKeepsTheOriginal() async throws {
        try await migrateLegacyVideo(tamper: { enc3, _ in
            let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: enc3.path)[.size] as? NSNumber).uint64Value
            let handle = try FileHandle(forUpdating: enc3)
            defer { try? handle.close() }
            try handle.truncate(atOffset: size - 1_000)
        }) { manager, album, server, video, _ in
            try await assertItemFailedAndOriginalKept(manager: manager, album: album, server: server, video: video,
                                                      rejectedBecause: "fileSizeMismatch")
        }
    }

    /// The scratch directory holds the decrypted video, so the whole directory
    /// goes once the upload is done, not only the files in it.
    func testReencryptRemovesItsScratchDirectory() async throws {
        let before = migrationScratchDirectories()
        var scratchDirectory: URL?
        var plaintextPresentDuringReencrypt = false
        try await migrateLegacyVideo(tamper: { enc3, _ in
            let dir = enc3.deletingLastPathComponent()
            scratchDirectory = dir
            plaintextPresentDuringReencrypt = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                .contains { $0.hasSuffix(".plain") }
        }) { manager, _, _, _, _ in
            XCTAssertEqual(manager.state, .completed)
        }
        let dir = try XCTUnwrap(scratchDirectory, "the move re-encrypted the video")
        XCTAssertTrue(dir.lastPathComponent.hasPrefix(MigrationReencryptScratch.directoryPrefix))
        XCTAssertTrue(plaintextPresentDuringReencrypt, "precondition: the scratch directory held the plaintext")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path), "the scratch directory is removed")
        XCTAssertEqual(migrationScratchDirectories().subtracting(before), [],
                       "no migration-enc3 directory is left behind")
    }

    /// An ENC3 source is uploaded byte for byte on every attempt, so a resume keeps
    /// every chunk already on the server and sends only the missing ones.
    func testAResumedENC3MigrationUploadsOnlyTheMissingChunks() async throws {
        try await withCloudKitStorageEnabled {
            let album = makeAlbum()
            let server = ChunkedServer()
            let (manager, _) = makeChunkedManager(for: album, server: server)
            let scratch = try scratchDirectory()
            defer { cleanup(album); try? FileManager.default.removeItem(at: scratch) }

            let model = album.storageOption.modelForType.init(album: album)
            try model.initializeDirectories()
            let id = UUID().uuidString
            let plaintext = randomPlaintext(bytes: 10_000)
            let plaintextURL = scratch.appendingPathComponent("\(id).mov")
            try plaintext.write(to: plaintextURL)
            _ = try SeekableEncryptedWriter(keyBytes: album.key.keyBytes, chunkSize: 1_000)
                .encrypt(source: plaintextURL, destination: model.driveURLForMedia(withID: id, type: .video), metadata: nil)
            let recordName = MediaRecordName.componentRecordName(mediaID: id, type: .video)

            server.database.failNextSave(ofRecordType: CloudKitSchema.EncMedia.recordType,
                                         with: CKErrorFactory.error(.quotaExceeded))
            await manager.start(album: album)
            XCTAssertEqual(manager.state, .failed(.quota), "precondition: the first attempt stopped before its commit")
            let haltedAlbumID = await MigrationPlanStore(album: album).load()?.destination.cloudKitAlbumID
            XCTAssertEqual(server.chunkRecordNames(of: recordName).count, 10)
            server.database.removeRecord(named: "\(recordName)#c4")
            server.database.removeRecord(named: "\(recordName)#c9")
            server.database.resetObservations()

            await manager.resume(album: album)

            XCTAssertEqual(manager.state, .completed)
            XCTAssertEqual(server.savedChunkNames(), ["\(recordName)#c4", "\(recordName)#c9"],
                           "an ENC3 resume keeps the chunks already on the server")
            let albumID = try XCTUnwrap(haltedAlbumID)
            let readBack = try await server.readBack(recordName: recordName, albumID: albumID,
                                                     key: album.key.keyBytes, into: scratch)
            XCTAssertTrue(readBack == plaintext)
        }
    }

    /// A move of selected items, starting clean, carries an ENC3 video across as
    /// the chunks of its existing ciphertext: every chunk and the record land in
    /// the destination album, the video on the server decrypts, and only then is
    /// the local file gone.
    func testAForwardItemMoveOfAChunkedVideoFromACleanStartStoresAVideoThatDecrypts() async throws {
        try await withCloudKitStorageEnabled {
            let source = makeAlbum()
            let destination = Album(name: "mig-\(UUID().uuidString)", storageOption: .cloudKit, creationDate: Date(),
                                    key: source.key, albumID: UUID().uuidString)
            let server = ChunkedServer()
            let (manager, albumManager) = makeChunkedManager(for: source, server: server)
            albumManager.albumsOnDisk = [source, destination]
            let scratch = try scratchDirectory()
            defer {
                cleanup(source)
                cleanup(destination)
                try? FileManager.default.removeItem(at: MigrationPlanStore.directoryURL(forSource: source))
                try? FileManager.default.removeItem(at: scratch)
            }

            let model = source.storageOption.modelForType.init(album: source)
            try model.initializeDirectories()
            let id = UUID().uuidString
            let plaintext = randomPlaintext(bytes: 10_000)
            let plaintextURL = scratch.appendingPathComponent("\(id).mov")
            try plaintext.write(to: plaintextURL)
            let sourceURL = model.driveURLForMedia(withID: id, type: .video)
            _ = try SeekableEncryptedWriter(keyBytes: source.key.keyBytes, chunkSize: 1_000)
                .encrypt(source: plaintextURL, destination: sourceURL, metadata: nil)
            let recordName = MediaRecordName.componentRecordName(mediaID: id, type: .video)
            let plan = try MigrationPlan.items(source: source, destination: destination, items: [
                MigrationItem(mediaID: id, recordName: recordName, mediaType: .video, createdAt: Date(),
                              sizeBytes: try XCTUnwrap(sourceURL.fileSizeBytes()))
            ])

            let started = await manager.start(plan: plan)

            XCTAssertTrue(started)
            XCTAssertEqual(manager.state, .completed)
            XCTAssertEqual(server.savedChunkNames(), (0..<10).map { "\(recordName)#c\($0)" }.sorted(),
                           "every chunk of the existing ciphertext is uploaded once")
            let record = try XCTUnwrap(server.database.allRecords.first { $0.recordID.recordName == recordName })
            XCTAssertEqual(record[CloudKitSchema.EncMedia.albumID] as? String, destination.albumID,
                           "the record lands in the destination album")
            XCTAssertFalse(FileManager.default.fileExists(atPath: sourceURL.path),
                           "the local file is removed once the record verifies")
            let destinationEntries = await MediaIndexStore(album: destination).current()?.entries ?? []
            XCTAssertTrue(destinationEntries.contains { $0.id == id && $0.hasVideoComponent },
                          "the destination album lists the video")
            let readBack = try await server.readBack(recordName: recordName, albumID: try XCTUnwrap(destination.albumID),
                                                     key: source.key.keyBytes, into: scratch)
            XCTAssertTrue(readBack == plaintext, "the video on the server decrypts to the original")
        }
    }
}

// MARK: - Members a move back to this device did not plan

extension CloudKitMigrationManagerTests {

    /// A record another device adds to the album while its records are being removed
    /// is brought home and removed too, and only then does the album record go.
    func testAlbumMoveToLocalMovesARecordAddedToTheServerAfterPlanning() async throws {
        let store = MockCloudKitMediaStore()
        let harness = makeTransportHarness(store: store)
        let albumID = UUID().uuidString
        let cloudAlbum = Album(name: "late-\(UUID().uuidString)", storageOption: .cloudKit, creationDate: Date(),
                               key: harness.key, albumID: albumID)
        let localModel = LocalStorageModel(album: Album.localTwin(of: cloudAlbum))
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanupCloudKitAlbum(albumID: albumID, key: harness.key, name: cloudAlbum.name)
            try? FileManager.default.removeItem(at: localModel.baseURL)
        }
        try CloudKitAlbumMarker(album: cloudAlbum, isHidden: false).write(albumID: albumID)
        store.addServerRecord(albumID: albumID)
        store.addServerRecord(albumID: albumID)
        store.blobContents = Data(repeating: 0xAB, count: 10)
        let lateID = UUID().uuidString
        let late = Box<String?>(nil)
        CloudKitMigrationManager.boundaryHook = { boundary in
            guard late.value == nil, case .removing(removed: 1, _) = boundary else { return }
            late.value = store.addServerRecord(albumID: albumID, mediaID: lateID)
        }

        await harness.engine.start(plan: try MigrationPlan.album(cloudAlbum, items: []))

        XCTAssertEqual(harness.engine.state, .completed)
        let lateRecord = try XCTUnwrap(late.value, "precondition: the record arrived during the removal pass")
        XCTAssertEqual(try Data(contentsOf: localModel.driveURLForMedia(withID: lateID, type: .photo)), store.blobContents,
                       "the late record is downloaded into the local album")
        XCTAssertTrue(store.deleteCalls.contains(lateRecord), "and its record is removed like the planned ones")
        XCTAssertEqual(store.deletedAlbumCalls, [albumID])
        let order = store.callOrder
        let lateDelete = try XCTUnwrap(order.firstIndex(of: .delete(recordName: lateRecord)))
        let albumDelete = try XCTUnwrap(order.firstIndex(of: .deleteAlbum(albumID: albumID)))
        XCTAssertLessThan(lateDelete, albumDelete,
                          "the album record goes only after the late record's local copy is safe")
    }

    /// An album that gains a member on every pass ends the run as a retryable
    /// failure before its record is deleted, with the newest member checkpointed.
    func testAlbumMoveToLocalKeepsTheAlbumRecordWhileUnplannedMembersKeepArriving() async throws {
        let fixture = try makeToLocalFixture(count: 1)
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(fixture)
        }
        let albumID = try XCTUnwrap(fixture.album.albumID)
        let store = fixture.store
        let arrivals = Box<[String]>([])
        CloudKitMigrationManager.boundaryHook = { boundary in
            guard case .removing(removed: 0, _) = boundary else { return }
            arrivals.value.append(store.addServerRecord(albumID: albumID))
        }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .failed(.other(L10n.CloudKitMigration.albumKeptGainingItems)))
        XCTAssertEqual(arrivals.value.count, CloudKitMigrationManager.maxMoveBackPasses,
                       "every pass found a new member")
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 0, "the album record is never deleted")
        XCTAssertTrue(store.deletedAlbumCalls.isEmpty)
        let newest = try XCTUnwrap(arrivals.value.last)
        XCTAssertFalse(store.deleteCalls.contains(newest), "the newest member's record is left alone")
        for recordName in arrivals.value.dropLast() {
            let mediaID = MediaRecordName.mediaID(from: recordName)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.localURL(mediaID).path),
                          "a member brought home earlier is in the local album before its record goes")
        }
        let loaded = await MigrationPlanStore(album: fixture.album).load()
        let persisted = try XCTUnwrap(loaded, "the checkpoint is kept for a resume")
        XCTAssertEqual(persisted.items.first { $0.recordName == newest }?.state, .pending,
                       "the newest member is checkpointed, so a resume brings it home")
    }

    /// A capture still waiting to upload into the album is copied home from its
    /// queue file, and its queue entry is cancelled rather than uploaded later into
    /// an album that no longer exists.
    func testAlbumMoveToLocalBringsHomeACaptureStillInTheUploadQueue() async throws {
        let queueDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudKitUploads-move-\(UUID().uuidString)", isDirectory: true)
        let queue = CloudKitUploadQueue(baseDir: queueDir)
        let fixture = try makeToLocalFixture(count: 1, uploadQueue: queue)
        defer {
            cleanup(fixture)
            try? FileManager.default.removeItem(at: queueDir)
        }
        let albumID = try XCTUnwrap(fixture.album.albumID)
        let captureID = UUID().uuidString
        let captureRecord = CloudKitFileAccess.componentRecordName(mediaID: captureID, type: .photo)
        let captureBytes = Data(repeating: 0xCD, count: 24)
        let captureFile = FileManager.default.temporaryDirectory.appendingPathComponent("\(captureID).enc")
        try captureBytes.write(to: captureFile)
        try await queue.enqueue(CloudKitMediaUpload(albumID: albumID, mediaID: captureID, mediaType: .photo,
                                                    createdAt: Date(), sizeBytes: Int64(captureBytes.count),
                                                    encryptedFileURL: captureFile, encryptedThumbURL: nil,
                                                    recordName: captureRecord, keyFingerprint: ""))

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertEqual(try Data(contentsOf: fixture.localURL(captureID)), captureBytes,
                       "the queued capture lands in the local album byte for byte")
        let stillQueued = await queue.all()
        XCTAssertTrue(stillQueued.isEmpty, "its queue entry is cancelled")
        XCTAssertTrue(fixture.store.uploadCalls.isEmpty, "nothing is uploaded into the album on its way out")
        XCTAssertEqual(fixture.albumManager.finalizeToLocalMovedRecordNames.last,
                       Set(fixture.recordNames + [captureRecord]))
    }

    /// A record the server holds but this device's index never got (the reconcile
    /// read a feed without it) is found by the check before finalize and moved.
    func testAlbumMoveToLocalRecoversARecordMissingFromTheLocalIndex() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(fixture)
        }
        let albumID = try XCTUnwrap(fixture.album.albumID)
        fixture.store.nextChangeSets = [fixture.store.changeSet]
        let missingID = UUID().uuidString
        let missing = fixture.store.addServerRecord(albumID: albumID, mediaID: missingID)
        let plannedAtFirstItem = Box<Int?>(nil)
        let manager = fixture.manager
        CloudKitMigrationManager.boundaryHook = { boundary in
            guard plannedAtFirstItem.value == nil, case .transferred = boundary else { return }
            plannedAtFirstItem.value = manager.progress.totalCount
        }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(plannedAtFirstItem.value, 2, "precondition: the plan was built without the record")
        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertEqual(try Data(contentsOf: fixture.localURL(missingID)), fixture.store.blobContents,
                       "the record missing from the index is brought home")
        XCTAssertTrue(fixture.store.deleteCalls.contains(missing))
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 1)
    }

    /// A saved album-scope plan gives its source and its destination a role, with no
    /// run in flight and without decrypting the plan; deleting the plan clears both.
    func testPlanRoleReportsBothEndsOfAPersistedMove() async throws {
        let album = makeAlbum(storage: .cloudKit)
        let local = Album.localTwin(of: album)
        let store = MigrationPlanStore(album: album)
        defer { try? FileManager.default.removeItem(at: MigrationPlanStore.directoryURL(forSource: album)) }
        XCTAssertEqual(MigrationPlanStore.planRole(forAlbumID: album.id), .none)

        try await store.save(try MigrationPlan.album(album, items: []))

        XCTAssertEqual(MigrationPlanStore.planRole(forAlbumID: album.id), .source(.toLocal, isRunning: false))
        XCTAssertEqual(MigrationPlanStore.planRole(forAlbumID: local.id), .destination(.toLocal, isRunning: false))
        XCTAssertFalse(MigrationPlanStore.planRole(forAlbumID: album.id).refusesNewMedia,
                       "a move that is not running refuses nothing")
        await store.delete()
        XCTAssertEqual(MigrationPlanStore.planRole(forAlbumID: album.id), .none)
        XCTAssertEqual(MigrationPlanStore.planRole(forAlbumID: local.id), .none)
    }

    /// Called directly, finalize refuses to delete an album record that still has a
    /// member the move did not remove, and leaves everything on this device as it was.
    func testFinalizeMigrationToLocalRefusesToDeleteANonEmptyAlbumRecord() async throws {
        let store = MockCloudKitMediaStore()
        let harness = makeTransportHarness(store: store)
        let albumID = UUID().uuidString
        let cloudAlbum = Album(name: "full-\(UUID().uuidString)", storageOption: .cloudKit, creationDate: Date(),
                               key: harness.key, albumID: albumID)
        defer {
            cleanupCloudKitAlbum(albumID: albumID, key: harness.key, name: cloudAlbum.name)
            try? FileManager.default.removeItem(at: MediaIndexStore.indexURL(for: cloudAlbum))
        }
        try CloudKitAlbumMarker(album: cloudAlbum, isHidden: false).write(albumID: albumID)
        try await AlbumSizeSidecar(album: cloudAlbum).replace(with: ["kept#0": 1])
        let remainingID = UUID().uuidString
        _ = try await MediaIndexStore(album: cloudAlbum).upsert([
            MediaIndexEntry(id: remainingID, hasPhotoComponent: true, hasVideoComponent: false,
                            dateEncrypted: nil, dateTaken: Date(), subtypeRawValue: 0)
        ])
        let cacheDir = CloudKitStorageModel(album: cloudAlbum).baseURL
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try Data([1]).write(to: cacheDir.appendingPathComponent("cached.bin"))
        let moved = store.addServerRecord(albumID: albumID)
        let remaining = store.addServerRecord(albumID: albumID, mediaID: remainingID)

        do {
            _ = try await harness.albumManager.finalizeMigrationToLocal(album: cloudAlbum, movedRecordNames: [moved])
            XCTFail("finalize must refuse while a member it did not move points at the album")
        } catch AlbumError.albumStillHasMembers {
        }

        XCTAssertTrue(store.deletedAlbumCalls.isEmpty, "the album record is not deleted")
        XCTAssertNotNil(CloudKitAlbumMarker.read(albumID: albumID), "album.json is kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: MediaIndexStore.indexURL(for: cloudAlbum).path),
                      "the index is kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent("cached.bin").path),
                      "the blob cache is kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: AlbumSizeSidecar.sidecarURL(for: cloudAlbum).path))

        _ = try await harness.albumManager.finalizeMigrationToLocal(album: cloudAlbum,
                                                                     movedRecordNames: [moved, remaining])
        XCTAssertEqual(store.deletedAlbumCalls, [albumID], "with every member moved, the record goes")
    }
}

// MARK: - Captures still waiting to upload when an album moves back to this device

extension CloudKitMigrationManagerTests {

    private struct QueuedCapture {
        let mediaID: String
        let recordName: String
        let bytes: Data
    }

    /// A capture as the camera leaves it in a CloudKit album: its ciphertext waits in
    /// the upload queue and `registerLocally` has put it in the album's index, so the
    /// move plans it like any record the server holds.
    private func registerQueuedCapture(in fixture: ToLocalFixture,
                                       queue: CloudKitUploadQueue,
                                       mediaID: String = UUID().uuidString,
                                       mediaType: MediaType = .photo,
                                       bytes: Data = Data(repeating: 0xCD, count: 24),
                                       chunkCount: Int = 0) async throws -> QueuedCapture {
        let albumID = try XCTUnwrap(fixture.album.albumID)
        let recordName = CloudKitFileAccess.componentRecordName(mediaID: mediaID, type: mediaType)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(mediaID).enc")
        try bytes.write(to: file)
        let upload = CloudKitMediaUpload(albumID: albumID, mediaID: mediaID, mediaType: mediaType,
                                         createdAt: Date(), sizeBytes: Int64(bytes.count),
                                         encryptedFileURL: file, encryptedThumbURL: nil,
                                         recordName: recordName, keyFingerprint: "",
                                         chunkCount: chunkCount)
        try await queue.enqueue(upload)
        try? FileManager.default.removeItem(at: file)
        let coordinator = CloudKitSyncCoordinator.forTesting(albumID: albumID, store: fixture.store,
                                                  cache: CloudKitBlobCache.shared,
                                                  indexStore: MediaIndexStore(album: fixture.album),
                                                  uploadQueue: queue)
        try await coordinator.registerLocally(upload)
        return QueuedCapture(mediaID: mediaID, recordName: recordName, bytes: bytes)
    }

    private func makeUploadQueue() -> (CloudKitUploadQueue, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudKitUploads-queued-\(UUID().uuidString)", isDirectory: true)
        return (CloudKitUploadQueue(baseDir: dir), dir)
    }

    /// With iCloud full a capture never uploads, so the server never has its record.
    /// The move moves it out of the upload queue into the local album, verified
    /// against the queue file, and finishes, with every item in the local album.
    func testMoveToLocalCompletesWithQueuedCaptures() async throws {
        let (queue, queueDir) = makeUploadQueue()
        let fixture = try makeToLocalFixture(count: 2, uploadQueue: queue)
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(fixture)
            try? FileManager.default.removeItem(at: queueDir)
        }
        let capture = try await registerQueuedCapture(in: fixture, queue: queue)
        let plannedAtFirstItem = Box<Int?>(nil)
        let manager = fixture.manager
        CloudKitMigrationManager.boundaryHook = { boundary in
            guard plannedAtFirstItem.value == nil, case .transferred = boundary else { return }
            plannedAtFirstItem.value = manager.progress.totalCount
        }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(plannedAtFirstItem.value, 3, "precondition: the capture is planned from the album's index")
        XCTAssertEqual(fixture.manager.state, .completed)
        for id in fixture.ids {
            XCTAssertEqual(try Data(contentsOf: fixture.localURL(id)), fixture.store.blobContents)
        }
        XCTAssertEqual(try Data(contentsOf: fixture.localURL(capture.mediaID)), capture.bytes,
                       "the queued capture lands in the local album byte for byte")
        let albumID = try XCTUnwrap(fixture.album.albumID)
        let stillQueued = await queue.all().filter { $0.albumID == albumID }
        XCTAssertTrue(stillQueued.isEmpty, "the album has nothing left in the upload queue")
        XCTAssertTrue(fixture.store.uploadCalls.isEmpty, "nothing is uploaded into the album on its way out")
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 1)
        XCTAssertEqual(fixture.albumManager.finalizeToLocalMovedRecordNames.last,
                       Set(fixture.recordNames + [capture.recordName]),
                       "finalize counts the capture as moved")
    }

    /// A queued capture whose upload lands after its local copy verified, but before
    /// the removal pass reaches it, is removed from the server like any other record,
    /// and its queue entry is still cancelled.
    func testMoveToLocalQueuedCaptureThatLandsMidRunIsRemovedFromServer() async throws {
        let (queue, queueDir) = makeUploadQueue()
        let fixture = try makeToLocalFixture(count: 2, uploadQueue: queue)
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(fixture)
            try? FileManager.default.removeItem(at: queueDir)
        }
        let capture = try await registerQueuedCapture(in: fixture, queue: queue)
        let albumID = try XCTUnwrap(fixture.album.albumID)
        let store = fixture.store
        let landed = Box(false)
        CloudKitMigrationManager.boundaryHook = { boundary in
            guard !landed.value, case .removing(removed: 0, _) = boundary else { return }
            landed.value = true
            _ = store.addServerRecord(albumID: albumID, mediaID: capture.mediaID,
                                      sizeBytes: Int64(capture.bytes.count))
        }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertTrue(landed.value, "precondition: the record landed before the removal pass")
        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertEqual(try Data(contentsOf: fixture.localURL(capture.mediaID)), capture.bytes)
        XCTAssertTrue(store.deleteCalls.contains(capture.recordName),
                      "the record that landed mid-run is deleted from the server")
        XCTAssertEqual(fixture.albumManager.finalizeToLocalMovedRecordNames.last,
                       Set(fixture.recordNames + [capture.recordName]))
        let stillQueued = await queue.all().filter { $0.albumID == albumID }
        XCTAssertTrue(stillQueued.isEmpty, "its queue entry is cancelled")
    }

    // MARK: Moving queued captures into the local album

    /// Pauses the run at its first item boundary, by which point the queued captures have been moved.
    private func pauseAtFirstItem(_ manager: CloudKitMigrationManager) {
        let paused = Box(false)
        CloudKitMigrationManager.boundaryHook = { [weak manager] boundary in
            guard !paused.value, case .transferred = boundary else { return }
            paused.value = true
            await MainActor.run { manager?.pause() }
        }
    }

    /// A photo's real ciphertext under the fixture album's key, which a rollback's
    /// upload proves its key on; the default capture bytes would not open.
    private func encryptedPhotoBytes(for fixture: ToLocalFixture) async throws -> Data {
        let scratch = Album(name: "scratch-\(UUID().uuidString)", storageOption: .local, creationDate: Date(),
                            key: fixture.album.key)
        defer { cleanup(scratch) }
        let id = try await seedLocalAlbum(count: 1, albumManager: fixture.albumManager, album: scratch)[0]
        return try Data(contentsOf: sourceEncURL(album: scratch, id: id))
    }

    private func cleanupRollbackPlan(of fixture: ToLocalFixture) {
        try? FileManager.default.removeItem(at: MigrationPlanStore.planURL(sourceAlbum: fixture.local,
                                                                           planID: CloudKitMigrationManager.rollbackPlanID))
        try? FileManager.default.removeItem(at: MigrationPlanStore.directoryURL(forSource: fixture.local))
    }

    /// A queued capture is moved home before any item is transferred: by
    /// the first item boundary it is in the local album and out of the upload queue,
    /// and it is never uploaded.
    func testMoveToLocalMovesQueuedCaptureIntoLocalAlbum() async throws {
        let (queue, queueDir) = makeUploadQueue()
        let fixture = try makeToLocalFixture(count: 2, uploadQueue: queue)
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(fixture)
            try? FileManager.default.removeItem(at: queueDir)
        }
        let capture = try await registerQueuedCapture(in: fixture, queue: queue)
        let queuedFile = await queue.pendingFileURL(recordName: capture.recordName)
        let queueFile = try XCTUnwrap(queuedFile)
        let atFirstItem = Box<(queued: Bool, home: Bool)?>(nil)
        let captureURL = fixture.localURL(capture.mediaID)
        CloudKitMigrationManager.boundaryHook = { boundary in
            guard atFirstItem.value == nil, case .transferred = boundary else { return }
            let queued = await queue.pendingItem(recordName: capture.recordName) != nil
            atFirstItem.value = (queued, FileManager.default.fileExists(atPath: captureURL.path))
        }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertEqual(atFirstItem.value?.queued, false, "the capture left the queue before the first item moved")
        XCTAssertEqual(atFirstItem.value?.home, true, "and was already in the local album")
        XCTAssertEqual(try Data(contentsOf: captureURL), capture.bytes, "the local copy matches the queue bytes")
        let stillQueued = await queue.pendingItem(recordName: capture.recordName)
        XCTAssertNil(stillQueued)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path), "the queue file is gone")
        XCTAssertFalse(fixture.store.uploadCalls.contains(capture.mediaID), "the moved capture is never uploaded")
    }

    /// A kill between checkpointing a moved capture and cancelling its queue entry
    /// leaves it `verified` and moved while still queued. The next run only cancels
    /// the entry; it does not copy the capture again.
    func testMoveToLocalResumesMovingAQueuedCaptureAfterKillBeforeCancel() async throws {
        let (queue, queueDir) = makeUploadQueue()
        let fixture = try makeToLocalFixture(count: 1, uploadQueue: queue)
        defer {
            cleanup(fixture)
            try? FileManager.default.removeItem(at: queueDir)
        }
        let capture = try await registerQueuedCapture(in: fixture, queue: queue)
        try LocalStorageModel(album: fixture.local).initializeDirectories()
        // As long as the queue file, but not its bytes: a second copy would replace it.
        let earlierCopy = Data(repeating: 0xEE, count: capture.bytes.count)
        try earlierCopy.write(to: fixture.localURL(capture.mediaID))
        var moved = MigrationItem(mediaID: capture.mediaID, recordName: capture.recordName, mediaType: .photo,
                                  createdAt: Date(), sizeBytes: Int64(capture.bytes.count), state: .verified)
        moved.verifiedSizeBytes = Int64(capture.bytes.count)
        moved.movedOutOfUploadQueue = MigrationMovedCapture(chunkCount: 0)
        let record = MigrationItem(mediaID: fixture.ids[0], recordName: fixture.recordNames[0], mediaType: .photo,
                                   createdAt: Date(), sizeBytes: 10)
        try await MigrationPlanStore(album: fixture.album).save(try MigrationPlan.album(fixture.album,
                                                                                        items: [record, moved]))

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        let stillQueued = await queue.pendingItem(recordName: capture.recordName)
        XCTAssertNil(stillQueued, "the leftover queue entry is cancelled")
        XCTAssertEqual(try Data(contentsOf: fixture.localURL(capture.mediaID)), earlierCopy,
                       "the capture is not copied again")
        XCTAssertTrue(fixture.store.uploadCalls.isEmpty)
    }

    /// Rolling back a move paused after the capture was moved uploads it from the
    /// local album, since nothing else holds it, and removes the local folder.
    func testCancelMoveToLocalReuploadsMovedCaptures() async throws {
        let (queue, queueDir) = makeUploadQueue()
        let fixture = try makeToLocalFixture(count: 2, uploadQueue: queue)
        fixture.store.reflectUploadsInMetadata = true
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(fixture)
            cleanupRollbackPlan(of: fixture)
            try? FileManager.default.removeItem(at: queueDir)
        }
        let capture = try await registerQueuedCapture(in: fixture, queue: queue,
                                                      bytes: try await encryptedPhotoBytes(for: fixture))
        pauseAtFirstItem(fixture.manager)
        await fixture.manager.start(plan: fixture.plan)
        XCTAssertEqual(fixture.manager.state, .paused)
        let paused = await MigrationPlanStore(album: fixture.album).load()
        XCTAssertNotNil(paused?.items.first { $0.recordName == capture.recordName }?.movedOutOfUploadQueue,
                        "precondition: the capture was moved")
        CloudKitMigrationManager.boundaryHook = nil

        let rolledBack = await fixture.manager.rollBack(plan: fixture.plan)

        XCTAssertTrue(rolledBack)
        XCTAssertEqual(fixture.store.uploadCalls, [capture.mediaID], "only the moved capture is uploaded")
        let onServer = try await fixture.store.fetchRecordMetadata(recordName: capture.recordName)
        XCTAssertNotNil(onServer, "the capture has a record in the iCloud album again")
        XCTAssertFalse(FileManager.default.fileExists(atPath: LocalStorageModel(album: fixture.local).baseURL.path))
        let checkpoint = await MigrationPlanStore(album: fixture.album).load()
        XCTAssertNil(checkpoint)
    }

    /// A cancel requested while the move runs rolls back inside the run, and still
    /// uploads the moved capture before the local folder goes.
    func testCancelDuringMoveToLocalReuploadsMovedCaptures() async throws {
        let (queue, queueDir) = makeUploadQueue()
        let fixture = try makeToLocalFixture(count: 2, uploadQueue: queue)
        fixture.store.reflectUploadsInMetadata = true
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(fixture)
            cleanupRollbackPlan(of: fixture)
            try? FileManager.default.removeItem(at: queueDir)
        }
        let capture = try await registerQueuedCapture(in: fixture, queue: queue,
                                                      bytes: try await encryptedPhotoBytes(for: fixture))
        let plan = fixture.plan
        let requested = Box(false)
        CloudKitMigrationManager.boundaryHook = { [weak manager = fixture.manager] boundary in
            guard !requested.value, case .transferred = boundary else { return }
            requested.value = true
            _ = await MainActor.run { manager?.requestCancel(plan: plan) }
        }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.store.uploadCalls, [capture.mediaID], "the moved capture is uploaded again")
        XCTAssertTrue(fixture.store.deleteCalls.isEmpty, "no record is deleted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: LocalStorageModel(album: fixture.local).baseURL.path))
        let checkpoint = await MigrationPlanStore(album: fixture.album).load()
        XCTAssertNil(checkpoint)
    }

    /// A rollback that cannot upload the moved capture (offline) keeps the plan and
    /// the local copy, which is the only one.
    func testCancelMoveToLocalOfflineKeepsMovedCaptures() async throws {
        let (queue, queueDir) = makeUploadQueue()
        let fixture = try makeToLocalFixture(count: 2, uploadQueue: queue)
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(fixture)
            cleanupRollbackPlan(of: fixture)
            try? FileManager.default.removeItem(at: queueDir)
        }
        let capture = try await registerQueuedCapture(in: fixture, queue: queue,
                                                      bytes: try await encryptedPhotoBytes(for: fixture))
        pauseAtFirstItem(fixture.manager)
        await fixture.manager.start(plan: fixture.plan)
        XCTAssertEqual(fixture.manager.state, .paused)
        CloudKitMigrationManager.boundaryHook = nil
        fixture.store.uploadFailures[capture.recordName] = CloudKitMediaStoreError.underlying(
            NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))

        let rolledBack = await fixture.manager.rollBack(plan: fixture.plan)

        XCTAssertFalse(rolledBack)
        let checkpoint = await MigrationPlanStore(album: fixture.album).load()
        XCTAssertNotNil(checkpoint, "the plan is kept")
        XCTAssertEqual(try Data(contentsOf: fixture.localURL(capture.mediaID)), capture.bytes,
                       "the local copy is kept")
    }

    /// A save of a moved capture already in flight can land after the move. Pass 2
    /// deletes the record it created.
    func testMovedCaptureWhoseSaveLandsIsRemovedInPassTwo() async throws {
        let (queue, queueDir) = makeUploadQueue()
        let fixture = try makeToLocalFixture(count: 2, uploadQueue: queue)
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(fixture)
            try? FileManager.default.removeItem(at: queueDir)
        }
        let capture = try await registerQueuedCapture(in: fixture, queue: queue)
        let albumID = try XCTUnwrap(fixture.album.albumID)
        let store = fixture.store
        let landed = Box(false)
        CloudKitMigrationManager.boundaryHook = { boundary in
            guard !landed.value, case .transferred = boundary else { return }
            landed.value = true
            _ = store.addServerRecord(albumID: albumID, mediaID: capture.mediaID,
                                      sizeBytes: Int64(capture.bytes.count))
        }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertTrue(landed.value)
        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertTrue(store.deleteCalls.contains(capture.recordName), "the record that landed is deleted")
        XCTAssertTrue(store.uploadCalls.isEmpty)
        XCTAssertEqual(try Data(contentsOf: fixture.localURL(capture.mediaID)), capture.bytes)
    }

    /// A rollback leaves a moved capture whose save landed after the move as it is
    /// on the server, and uploads nothing a second time.
    func testRollBackDoesNotReuploadAMovedCaptureWhoseSaveLanded() async throws {
        let (queue, queueDir) = makeUploadQueue()
        let fixture = try makeToLocalFixture(count: 2, uploadQueue: queue)
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(fixture)
            cleanupRollbackPlan(of: fixture)
            try? FileManager.default.removeItem(at: queueDir)
        }
        let capture = try await registerQueuedCapture(in: fixture, queue: queue)
        pauseAtFirstItem(fixture.manager)
        await fixture.manager.start(plan: fixture.plan)
        XCTAssertEqual(fixture.manager.state, .paused)
        CloudKitMigrationManager.boundaryHook = nil
        _ = fixture.store.addServerRecord(albumID: try XCTUnwrap(fixture.album.albumID), mediaID: capture.mediaID,
                                          sizeBytes: Int64(capture.bytes.count))

        let rolledBack = await fixture.manager.rollBack(plan: fixture.plan)

        XCTAssertTrue(rolledBack)
        XCTAssertTrue(fixture.store.uploadCalls.isEmpty, "the record that landed is not uploaded again")
        XCTAssertTrue(fixture.store.deleteCalls.isEmpty)
    }

    /// A chunked video whose upload committed chunks before the move took it out of
    /// the queue has those chunk records deleted in pass 2.
    func testMovedChunkedVideoReclaimsCommittedChunks() async throws {
        let (queue, queueDir) = makeUploadQueue()
        let chunkStore = InMemoryChunkedBlobStore()
        let fixture = try makeToLocalFixture(count: 1, chunkStore: chunkStore, uploadQueue: queue)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moved-chunked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            cleanup(fixture)
            try? FileManager.default.removeItem(at: queueDir)
            try? FileManager.default.removeItem(at: dir)
        }
        let plaintextURL = dir.appendingPathComponent("plain.bin")
        let enc3 = dir.appendingPathComponent("video.enc3")
        try Data((0..<5_000).map { UInt8($0 % 251) }).write(to: plaintextURL)
        let header = try SeekableEncryptedWriter(keyBytes: fixture.album.key.keyBytes, chunkSize: 1_000)
            .encrypt(source: plaintextURL, destination: enc3)
        let mediaID = UUID().uuidString
        let recordName = MediaRecordName.componentRecordName(mediaID: mediaID, type: .video)
        try await chunkStore.uploadChunks(enc3FileURL: enc3, mediaRecordName: recordName, progress: { _ in })
        let capture = try await registerQueuedCapture(in: fixture, queue: queue, mediaID: mediaID, mediaType: .video,
                                                      bytes: try Data(contentsOf: enc3),
                                                      chunkCount: header.chunkCount)
        XCTAssertGreaterThan(header.chunkCount, 0)

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        let localURL = LocalStorageModel(album: fixture.local).driveURLForMedia(withID: mediaID, type: .video)
        XCTAssertEqual(try Data(contentsOf: localURL), capture.bytes)
        for index in 0..<header.chunkCount {
            do {
                _ = try await chunkStore.fetchChunk(mediaRecordName: recordName, index: index)
                XCTFail("chunk \(index) was committed by the partial upload and must be deleted")
            } catch {}
        }
    }

    /// An item move of a single queued capture to a local album brings it home and
    /// never uploads it.
    func testItemMoveToLocalMovesQueuedCapture() async throws {
        let (queue, queueDir) = makeUploadQueue()
        let fixture = try makeToLocalFixture(count: 1, uploadQueue: queue)
        let destination = makeAlbum()
        fixture.albumManager.albumsOnDisk = [fixture.album, destination]
        try LocalStorageModel(album: destination).initializeDirectories()
        defer {
            cleanup(fixture)
            cleanup(destination)
            try? FileManager.default.removeItem(at: queueDir)
        }
        let capture = try await registerQueuedCapture(in: fixture, queue: queue)
        let plan = try MigrationPlan.items(source: fixture.album, destination: destination, items: [
            MigrationItem(mediaID: capture.mediaID, recordName: capture.recordName, mediaType: .photo,
                          createdAt: Date(), sizeBytes: Int64(capture.bytes.count))
        ])

        await fixture.manager.start(plan: plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        let destinationURL = LocalStorageModel(album: destination).driveURLForMedia(withID: capture.mediaID, type: .photo)
        XCTAssertEqual(try Data(contentsOf: destinationURL), capture.bytes)
        let stillQueued = await queue.pendingItem(recordName: capture.recordName)
        XCTAssertNil(stillQueued)
        XCTAssertTrue(fixture.store.uploadCalls.isEmpty)
    }
}

// MARK: - A whole album moving to CloudKit removes its originals last

extension CloudKitMigrationManagerTests {

    func testAlbumMoveToCloudKitKeepsEveryLocalOriginalUntilAllItemsVerify() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }
        let ids = try await seedLocalAlbum(count: 3, albumManager: albumManager, album: album)
        let plan = try await manager.plan(album: album)
        let lastRecord = try XCTUnwrap(plan.items.last?.recordName)
        store.uploadFailures[lastRecord] = CloudKitMediaStoreError.underlying(NSError(domain: "test", code: 1))

        await manager.start(album: album)

        guard case .failed = manager.state else { return XCTFail("expected a failed run, got \(manager.state)") }
        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                          "no original goes while any item has not verified")
        }
        let persistedPlan = await MigrationPlanStore(album: album).load()
        let persisted = try XCTUnwrap(persistedPlan)
        XCTAssertEqual(persisted.items.filter { $0.state == .verified }.count, 2)
        XCTAssertEqual(persisted.items.first { $0.recordName == lastRecord }?.state, .failed)
        XCTAssertFalse(persisted.items.contains { $0.state == .sourceDeleted })
    }

    func testAlbumMoveToCloudKitRemovesOriginalsOnlyAfterTheLastItemVerifies() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(album)
        }
        let ids = try await seedLocalAlbum(count: 3, albumManager: albumManager, album: album)
        let urls = ids.map { sourceEncURL(album: album, id: $0) }
        let presentAtFirstRemoval = Box<Int?>(nil)
        CloudKitMigrationManager.boundaryHook = { boundary in
            guard presentAtFirstRemoval.value == nil, case .removing(removed: 0, _) = boundary else { return }
            presentAtFirstRemoval.value = urls.filter { FileManager.default.fileExists(atPath: $0.path) }.count
        }
        var phases: [MigrationPhase] = []
        let subscription = manager.$progress.sink { if let phase = $0.phase { phases.append(phase) } }
        defer { subscription.cancel() }

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .completed)
        XCTAssertEqual(presentAtFirstRemoval.value, 3, "every original is still there when the removal pass starts")
        for url in urls { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
        let firstRemoval = try XCTUnwrap(phases.firstIndex(of: .removingLocalCopy))
        XCTAssertFalse(phases[firstRemoval...].contains(.uploading), "nothing uploads once removal has started")
    }

    func testAlbumMoveToCloudKitIgnoresCancelDuringRemovalPass() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(album)
        }
        let ids = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        let plan = try await manager.plan(album: album)
        let accepted = Box<Bool?>(nil)
        CloudKitMigrationManager.boundaryHook = { [weak manager] boundary in
            guard accepted.value == nil, case .removing(removed: 0, _) = boundary else { return }
            accepted.value = await MainActor.run { manager?.requestCancel(plan: plan) }
        }

        await manager.start(album: album)

        XCTAssertEqual(accepted.value, false, "a cancel is refused once originals are being removed")
        XCTAssertEqual(manager.state, .completed)
        for id in ids {
            XCTAssertFalse(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path))
        }
    }

    func testAlbumMoveToCloudKitResumedAfterKillInRemovalPassFinishes() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(album)
        }
        let ids = try await seedLocalAlbum(count: 3, albumManager: albumManager, album: album)
        CloudKitMigrationManager.boundaryHook = { [weak manager] boundary in
            guard case .removing(removed: 1, _) = boundary else { return }
            await MainActor.run { manager?.pause() }
        }

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .paused)
        let stoppedPlan = await MigrationPlanStore(album: album).load()
        let stopped = try XCTUnwrap(stoppedPlan)
        XCTAssertEqual(stopped.items.map(\.state).filter { $0 == .sourceDeleted }.count, 1)
        XCTAssertEqual(stopped.items.map(\.state).filter { $0 == .verified }.count, 2)

        CloudKitMigrationManager.boundaryHook = nil
        let uploadsBeforeResume = store.uploadCalls.count
        let lookupsBeforeResume = store.fetchRecordMetadataCount
        let resumed = CloudKitMigrationManager(albumManager: albumManager, storeFactory: { _ in store })
        await resumed.start(album: album)

        XCTAssertEqual(resumed.state, .completed)
        XCTAssertEqual(store.uploadCalls.count, uploadsBeforeResume, "the resume goes straight back to removing")
        XCTAssertGreaterThanOrEqual(store.fetchRecordMetadataCount - lookupsBeforeResume, 2,
                                    "each item verified by the earlier run is checked against the server again")
        for id in ids {
            XCTAssertFalse(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path))
        }
    }

    func testAlbumMoveToCloudKitFailsAnOriginalChangedSinceVerification() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(album)
        }
        let ids = try await seedLocalAlbum(count: 3, albumManager: albumManager, album: album)
        let plan = try await manager.plan(album: album)
        let changedItem = try XCTUnwrap(plan.items.first)
        let changedURL = sourceEncURL(album: album, id: changedItem.mediaID)
        let touched = Box(false)
        CloudKitMigrationManager.boundaryHook = { boundary in
            guard !touched.value, case .transferred(verified: 3) = boundary else { return }
            touched.value = true
            // A rewrite of the same length: only the modification date gives it away.
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)],
                                                   ofItemAtPath: changedURL.path)
        }

        await manager.start(album: album)

        XCTAssertTrue(touched.value, "precondition: the original changed after every item verified")
        guard case .failed = manager.state else { return XCTFail("expected a failed run, got \(manager.state)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: changedURL.path), "the changed original is kept")
        for id in ids where id != changedItem.mediaID {
            XCTAssertFalse(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                           "the rest of the pass goes ahead")
        }
        let persistedPlan = await MigrationPlanStore(album: album).load()
        let persisted = try XCTUnwrap(persistedPlan)
        let item = try XCTUnwrap(persisted.items.first { $0.recordName == changedItem.recordName })
        XCTAssertEqual(item.state, .failed)
        XCTAssertEqual(item.lastError, L10n.CloudKitMigration.itemChangedDuringMove)
        XCTAssertEqual(albumManager.finalizeCallCount, 0, "the album does not flip with an item left behind")
    }
}

// MARK: - A move back finalizes only once every record delete is confirmed

extension CloudKitMigrationManagerTests {

    func testAlbumMoveToLocalWithQueuedDeletesDoesNotFinalize() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        fixture.store.deleteError = CloudKitMediaStoreError.retry(after: 1)

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .failed(.other(L10n.CloudKitMigration.iCloudCleanupPending)))
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 0,
                       "the album record stays while its media deletes are only queued")
        XCTAssertTrue(fixture.store.deletedAlbumCalls.isEmpty)
        let persisted = await MigrationPlanStore(album: fixture.album).load()
        XCTAssertEqual(persisted?.items.map(\.state), [.removalPending, .removalPending],
                       "the plan survives with every queued delete recorded")
    }

    func testResumePromotesRemovalPendingOnceDeletesConfirm() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        fixture.store.deleteError = CloudKitMediaStoreError.retry(after: 1)
        await fixture.manager.start(plan: fixture.plan)
        let pending = await MigrationPlanStore(album: fixture.album).load()
        XCTAssertEqual(pending?.removalPendingCount, 2, "precondition: both deletes are only queued")

        fixture.store.deleteError = nil
        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .completed)
        XCTAssertEqual(fixture.albumManager.finalizeToLocalCallCount, 1)
        XCTAssertEqual(fixture.albumManager.finalizeToLocalMovedRecordNames.last, Set(fixture.recordNames))
        for id in fixture.ids {
            XCTAssertEqual(fixture.localURL(id).fileSizeBytes(), 10, "the local copies were kept throughout")
        }
    }
}

// MARK: - A cancel, or a move the other way, rolls an unfinished move back

extension CloudKitMigrationManagerTests {

    func testAlbumMoveToCloudKitCancelledBeforeRemovalRollsBackAndLeavesAlbumLocalAndWhole() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(album)
        }
        let ids = try await seedLocalAlbum(count: 3, albumManager: albumManager, album: album)
        let plan = try await manager.plan(album: album)
        let albumID = try XCTUnwrap(plan.destination.cloudKitAlbumID)
        CloudKitMigrationManager.boundaryHook = { [weak manager] boundary in
            guard case .transferred(verified: 2) = boundary else { return }
            _ = await MainActor.run { manager?.requestCancel(plan: plan) }
        }

        await manager.start(album: album)

        XCTAssertEqual(manager.state, .idle)
        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path),
                          "every original is still on this device")
        }
        let checkpoint = await MigrationPlanStore(album: album).load()
        XCTAssertNil(checkpoint, "no plan is left behind")
        XCTAssertEqual(Set(store.deleteCalls), Set(plan.items.prefix(2).map(\.recordName)),
                       "exactly the uploaded records are deleted")
        XCTAssertEqual(store.deletedAlbumCalls, [albumID], "the album the move created goes too")
        XCTAssertEqual(MigrationPlanStore.planRole(forAlbumID: album.id), .none)
    }

    func testCancelledMoveToCloudKitKeepsAnAdoptedAlbumRecordAndClearsItsFlag() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(album)
        }
        _ = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: album)
        let serverAlbumID = UUID().uuidString
        store.seedAlbum(CloudKitAlbumMetadata(albumID: serverAlbumID, encName: album.encryptedPathComponent,
                                              createdAt: Date(), isHidden: false,
                                              schemaVersion: CloudKitSchema.currentSchemaVersion,
                                              keyFingerprint: "fp", recordChangeTag: "tag",
                                              coverMediaID: nil, migrationInProgress: false))
        let plan = try await manager.plan(album: album)
        XCTAssertEqual(plan.destination.cloudKitAlbumID, serverAlbumID, "precondition: the move adopts the server's album")
        CloudKitMigrationManager.boundaryHook = { [weak manager] boundary in
            guard case .transferred(verified: 1) = boundary else { return }
            _ = await MainActor.run { manager?.requestCancel(plan: plan) }
        }

        await manager.start(album: album)

        XCTAssertTrue(store.deletedAlbumCalls.isEmpty, "an album the move did not create is never deleted")
        XCTAssertEqual(store.deleteCalls, [plan.items[0].recordName], "only this move's record goes")
        XCTAssertEqual(store.savedAlbumCalls.last?.albumID, serverAlbumID)
        XCTAssertEqual(store.savedAlbumCalls.last?.migrationInProgress, false, "the album is listed everywhere again")
        let checkpoint = await MigrationPlanStore(album: album).load()
        XCTAssertNil(checkpoint)
    }

    func testCancelledMoveBackRemovesTheTwinAndThePlan() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer {
            CloudKitMigrationManager.boundaryHook = nil
            cleanup(fixture)
        }
        let plan = fixture.plan
        CloudKitMigrationManager.boundaryHook = { [weak manager = fixture.manager] boundary in
            guard case .transferred(verified: 1) = boundary else { return }
            _ = await MainActor.run { manager?.requestCancel(plan: plan) }
        }

        await fixture.manager.start(plan: fixture.plan)

        XCTAssertEqual(fixture.manager.state, .idle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: LocalStorageModel(album: fixture.local).baseURL.path),
                       "the local copies go with the twin")
        XCTAssertTrue(fixture.store.deleteCalls.isEmpty, "no record is touched")
        let checkpoint = await MigrationPlanStore(album: fixture.album).load()
        XCTAssertNil(checkpoint)
    }

    func testRollBackOfUnfinishedMoveToCloudKitQueuesDeletesForUploadedRecords() async throws {
        let album = makeAlbum()
        let (manager, albumManager, store) = makeExecutableManager(for: album)
        store.reflectUploadsInMetadata = true
        defer { cleanup(album) }
        let ids = try await seedLocalAlbum(count: 3, albumManager: albumManager, album: album)
        albumManager.albumsOnDisk = [album]
        let plan = try await manager.plan(album: album)
        let lastRecord = try XCTUnwrap(plan.items.last?.recordName)
        store.uploadFailures[lastRecord] = CloudKitMediaStoreError.underlying(NSError(domain: "test", code: 1))
        await manager.start(album: album)
        guard case .failed = manager.state else { return XCTFail("precondition: the move failed part-way") }
        store.deleteError = CloudKitMediaStoreError.retry(after: 1)

        let rolledBack = await manager.rollBack(plan: plan)

        XCTAssertTrue(rolledBack)
        let uploaded = Set(plan.items.prefix(2).map(\.recordName))
        XCTAssertTrue(uploaded.isSubset(of: CloudKitMediaDeleteQueue().pending()),
                      "deletes that cannot run now are queued for the next drain")
        for id in ids {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceEncURL(album: album, id: id).path))
        }
        let checkpoint = await MigrationPlanStore(album: album).load()
        XCTAssertNil(checkpoint)
        uploaded.forEach { CloudKitMediaDeleteQueue().forgetDeletion(of: $0) }
    }

    func testMoveBackDuringUnfinishedMoveToLocalWithdrawsDeletesWithoutReuploading() async throws {
        let fixture = try makeToLocalFixture(count: 2)
        defer { cleanup(fixture) }
        fixture.store.deleteError = CloudKitMediaStoreError.retry(after: 1)
        await fixture.manager.start(plan: fixture.plan)
        let pending = await MigrationPlanStore(album: fixture.album).load()
        XCTAssertEqual(pending?.removalPendingCount, 2, "precondition: both deletes are only queued")

        let rolledBack = await fixture.manager.rollBack(plan: fixture.plan)

        XCTAssertTrue(rolledBack)
        XCTAssertTrue(fixture.store.uploadCalls.isEmpty, "records that were never deleted are not uploaded again")
        XCTAssertTrue(CloudKitMediaDeleteQueue().pending().isDisjoint(with: fixture.recordNames),
                      "no queued delete is left to reach a record the album keeps")
        XCTAssertFalse(FileManager.default.fileExists(atPath: LocalStorageModel(album: fixture.local).baseURL.path))
        let checkpoint = await MigrationPlanStore(album: fixture.album).load()
        XCTAssertNil(checkpoint)
        let index = await MediaIndexStore(album: fixture.album).current()?.entries.map(\.id) ?? []
        XCTAssertEqual(Set(index), Set(fixture.ids), "the iCloud album lists both items again")
    }

    func testMoveBackReuploadsOnlyItemsWhoseDeleteWasConfirmed() async throws {
        let cloudAlbum = makeAlbum(storage: .cloudKit)
        let albumID = try XCTUnwrap(cloudAlbum.albumID)
        let twin = Album.localTwin(of: cloudAlbum)
        let (manager, albumManager, store) = makeExecutableManager(for: cloudAlbum)
        store.reflectUploadsInMetadata = true
        albumManager.albumsOnDisk = [cloudAlbum]
        try CloudKitAlbumMarker(album: cloudAlbum, isHidden: false).write(albumID: albumID)
        defer {
            cleanup(twin)
            cleanup(cloudAlbum)
            try? FileManager.default.removeItem(at: MigrationPlanStore.planURL(sourceAlbum: twin,
                                                                               planID: CloudKitMigrationManager.rollbackPlanID))
        }
        let ids = try await seedLocalAlbum(count: 2, albumManager: albumManager, album: twin)
        let model = LocalStorageModel(album: twin)
        let items = ids.enumerated().map { offset, id -> MigrationItem in
            let size = model.driveURLForMedia(withID: id, type: .photo).fileSizeBytes() ?? 0
            var item = MigrationItem(mediaID: id,
                                     recordName: CloudKitFileAccess.componentRecordName(mediaID: id, type: .photo),
                                     mediaType: .photo, createdAt: Date(), sizeBytes: size,
                                     state: offset == 0 ? .sourceDeleted : .verified)
            item.verifiedSizeBytes = size
            return item
        }
        // The second record is still on the server; the first was deleted.
        store.metadataToReturn = [CloudKitMediaMetadata(recordName: items[1].recordName, albumID: albumID,
                                                        mediaID: ids[1], mediaType: .photo, createdAt: Date(),
                                                        sizeBytes: items[1].sizeBytes, creationDeviceID: "mock",
                                                        schemaVersion: 1, recordChangeTag: "tag")]
        let plan = try MigrationPlan.album(cloudAlbum, items: items)
        try await MigrationPlanStore(album: cloudAlbum).save(plan)

        let rolledBack = await manager.rollBack(plan: plan)

        XCTAssertTrue(rolledBack)
        XCTAssertEqual(store.uploadCalls, [ids[0]], "only the item whose record was deleted is uploaded again")
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.baseURL.path), "the twin is gone")
        let checkpoint = await MigrationPlanStore(album: cloudAlbum).load()
        XCTAssertNil(checkpoint)
    }
}
