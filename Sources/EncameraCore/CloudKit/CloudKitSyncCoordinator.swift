//
//  CloudKitSyncCoordinator.swift
//  EncameraCore
//
//  Orchestrates CloudKit for the zone that holds every album's media: walks the
//  zone change feed once per sync under one cursor and routes each record to its
//  album's MediaIndexStore (handed out by `AlbumManaging`), keeps an
//  app-controlled evictable blob cache, dedups concurrent blob fetches, applies
//  cross-device deletes and moves, and registers the zone push subscription. No
//  app-UI wiring. All CloudKit I/O goes through the `CloudKitMediaStoring` seam.
//

import Foundation

public extension Notification.Name {
    /// Posted (from the app delegate's silent-push handler, on scene-active on
    /// iOS as the backstop, and by `SyncKickScheduler` on the Mac) when the
    /// CloudKit zone may have changed. Observers trigger a `syncAll` of every
    /// CloudKit album.
    static let cloudKitZoneChanged = Notification.Name("EncameraCloudKitZoneChanged")
}

/// One caller waiting on a shared blob download.
///
/// `@unchecked Sendable` because it is only ever read or mutated inside
/// `CloudKitSyncCoordinator`'s actor isolation; it crosses into the cancellation
/// handler as an opaque identity, never as shared mutable state.
private final class BlobWaiter: @unchecked Sendable {

    private enum State {
        /// Created, but the continuation hasn't been installed yet — the
        /// cancellation handler can land in this window.
        case pending
        case waiting(CheckedContinuation<URL, Error>)
        case done
    }

    /// This waiter's own progress sink. Every waiter gets its own, which is the
    /// whole point: a joiner used to inherit silence.
    let progress: @Sendable (Double) -> Void
    private var state: State = .pending

    init(progress: @escaping @Sendable (Double) -> Void) {
        self.progress = progress
    }

    /// Installs the continuation. Returns false when the caller was already
    /// cancelled (in which case the continuation is resolved here), so the
    /// registration must be abandoned.
    func attach(_ continuation: CheckedContinuation<URL, Error>) -> Bool {
        switch state {
        case .pending:
            state = .waiting(continuation)
            return true
        case .waiting:
            return false
        case .done:
            continuation.resume(throwing: CancellationError())
            return false
        }
    }

    /// Resolves the waiter exactly once. Returns false when it was already
    /// resolved (or cancelled before it ever attached).
    @discardableResult
    func deliver(_ result: Result<URL, Error>) -> Bool {
        switch state {
        case .pending:
            state = .done
            return false
        case .waiting(let continuation):
            state = .done
            continuation.resume(with: result)
            return true
        case .done:
            return false
        }
    }
}

/// One shared `fetchBlob`, plus everyone waiting on it.
private final class BlobDownload {
    let id = UUID()
    var task: Task<Void, Never>?
    var waiters: [BlobWaiter] = []
    /// Highest fraction the fetch has reported, replayed to late joiners.
    var lastFraction: Double = 0
}

/// What an `EncMedia` record says about its blob: the chunk geometry — enough to
/// open a streaming session (header) or reclaim the chunks (count) — and the key
/// the writer proved it under.
public struct ChunkedBlobInfo: Sendable, Equatable {
    public let chunkCount: Int
    /// The ENC3 header bytes, when the sync that observed the record fetched them.
    public let encHeader: Data?
    /// The record's `keyFingerprint`. A hint for which key to try first, never the
    /// answer: it is not covered by the AEAD, so readers prove the key against the
    /// content. Nil when the record carried none.
    public let keyFingerprint: String?

    public init(chunkCount: Int, encHeader: Data?, keyFingerprint: String? = nil) {
        self.chunkCount = chunkCount
        self.encHeader = encHeader
        self.keyFingerprint = keyFingerprint.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// What one walk of the zone change feed said about albums, as opposed to media.
public struct CloudKitAlbumChanges: Sendable {
    /// `EncAlbum` records changed since the cursor.
    public let changedAlbums: [CloudKitAlbumMetadata]
    /// Album ids the zone reports deleted.
    public let deletedAlbumIDs: [String]

    public static let none = CloudKitAlbumChanges(changedAlbums: [], deletedAlbumIDs: [])

    public init(changedAlbums: [CloudKitAlbumMetadata], deletedAlbumIDs: [String]) {
        self.changedAlbums = changedAlbums
        self.deletedAlbumIDs = deletedAlbumIDs
    }

    public var isEmpty: Bool { changedAlbums.isEmpty && deletedAlbumIDs.isEmpty }
}

/// The album side of a sync: runs after the zone walk and before its media
/// changes are applied, so an album it adopts receives its records from the same
/// walk and an album it deletes is gone before anything is routed to it.
public typealias CloudKitAlbumPass = @Sendable (CloudKitAlbumChanges) async -> Void

public enum CloudKitSyncCoordinatorError: Error, Equatable {
    /// No album on this device has the record's `albumID`, so there is no index
    /// to put it in.
    case unknownAlbum(String)
}

public actor CloudKitSyncCoordinator: DebugPrintable {

    // MARK: - The shared coordinator

    private static let sharedLock = NSLock()
    nonisolated(unsafe) private static var sharedInstance: CloudKitSyncCoordinator?

    /// The coordinator for the zone, created on first request: every album's
    /// media lives in the one zone, so one coordinator walks it and keeps the
    /// per-record state (change tags, chunk geometry, downloads) for all of them.
    ///
    /// `albumManager` replaces the one the coordinator was built with, because
    /// the app builds a new manager each time the key becomes available.
    public static func shared(albumManager: AlbumManaging) -> CloudKitSyncCoordinator {
        sharedLock.withLock {
            if let existing = sharedInstance {
                existing.albumManagerBox.set(albumManager)
                return existing
            }
            let created = CloudKitSyncCoordinator(store: CloudKitStoreProvider.makeStore("zone"),
                                                  cache: .shared,
                                                  albumManager: albumManager,
                                                  uploadQueue: .shared)
            sharedInstance = created
            return created
        }
    }

    /// The shared coordinator if one has been created, without creating it.
    public static var existingShared: CloudKitSyncCoordinator? {
        sharedLock.withLock { sharedInstance }
    }

    /// Shuts the shared coordinator down and forgets it. A later `shared` call
    /// builds a fresh one.
    public static func shutdownShared() async {
        let coordinator = sharedLock.withLock {
            let current = sharedInstance
            sharedInstance = nil
            return current
        }
        await coordinator?.shutdown()
    }

    /// Forgets the shared coordinator without shutting it down, so the next
    /// `shared` call builds one on the store `CloudKitStoreProvider` now makes.
    static func resetShared() {
        sharedLock.withLock { sharedInstance = nil }
    }

    // MARK: - State

    private let store: CloudKitMediaStoring
    private let cache: CloudKitBlobCache
    /// Where each album's index store and size sidecar come from, by `albumID`.
    /// Boxed so `shared(albumManager:)` can swap it without an actor hop.
    private let albumManagerBox: AlbumManagerBox
    private var albumManager: AlbumManaging { albumManagerBox.get() }
    private let bus: FileOperationBus
    /// Chunk records for chunked blobs live here (`EncameraBlobZone`), outside the
    /// media store's zone; deletes reclaim them through this seam. Lazy so
    /// constructing a coordinator never touches the real container unless a
    /// chunked record is actually fetched or deleted.
    private let makeChunkStore: () -> ChunkedBlobStoring
    private lazy var chunkStore: ChunkedBlobStoring = makeChunkStore()
    /// Captures written to this device but not yet in CloudKit. Consulted before
    /// the cache on every read, so a just-taken photo opens immediately.
    private let uploadQueue: CloudKitUploadQueue
    /// The components a stopped move back to this device moved out of the upload
    /// queue, which the reap exempts like the captures still waiting there.
    public typealias MovedCaptureSource = @Sendable () async -> [(mediaID: String, mediaType: MediaType)]
    /// Overrides where moved captures are read from; nil reads every stored
    /// move-to-local plan of the CloudKit albums on this device.
    private let movedCaptureSource: MovedCaptureSource?
    /// Chunk geometry per record, learned from delta sync, from uploads this
    /// session, and from fetch-by-id. A zero `chunkCount` records "the server says
    /// this record is monolithic"; no entry at all means nothing has looked yet,
    /// and only that falls back to a fetch-by-id. In-memory only, so every entry
    /// dies with the process.
    private var chunkInfo: [String: ChunkedBlobInfo] = [:]
    /// Whether each record carries `encMetadata`, learned from delta sync, from
    /// uploads this session, from fetch-by-id, from a read's blob fetch and from
    /// a metadata backfill. No
    /// entry means nothing has looked yet. In-memory only.
    private var recordsCarryingMetadata: [String: Bool] = [:]

    /// In-flight blob fetches keyed by record name, so concurrent callers for the
    /// same record share one `fetchBlob` instead of issuing duplicates — while
    /// each keeps its own progress stream and its own right to walk away.
    private var downloads: [String: BlobDownload] = [:]
    /// Latest server change tag per record, used to invalidate stale cache copies.
    private var changeTags: [String: String] = [:]
    /// Both halves of the delete bookkeeping, and both process-wide: the deletes
    /// the server has not confirmed, persisted so an intent formed offline or
    /// interrupted by termination is retried on a later sync, and the names a
    /// delete has already claimed locally, which reads fail closed on. The latter
    /// is a within-session race guard — a delete that lands mid-fetch wins — but
    /// it has to be as shared as the queue, because a migration runs its own
    /// coordinator beside the shared one, and the one that republishes a name is
    /// not always the one that marked it.
    private let deleteQueue: CloudKitMediaDeleteQueue
    /// Albums whose index something other than this walk created, which get the
    /// same whole-zone walk as an album without an index.
    private let zoneWalkRequests: CloudKitZoneWalkRequests

    /// Whether a delete has already claimed this record name on this device —
    /// possibly on another coordinator.
    private func isKnownDeleted(_ recordName: String) -> Bool {
        deleteQueue.isKnownDeleted(recordName)
    }

    /// Drops every trace of a delete for `recordName`, because the record is live
    /// again. Both marks have to go together: the known-deleted mark alone would
    /// keep refusing to read the record, and a queued delete alone would still
    /// remove it.
    ///
    /// This is what makes a republished record name safe without asking the server
    /// whether it is live: an explicit upload of a name supersedes any delete still
    /// pending for it, and because both marks are process-wide the coordinator that
    /// republishes need not be the one that queued the delete.
    ///
    /// Waits out a server delete a drain already has in flight for the name, on
    /// any coordinator, so the republished record cannot land first and then be
    /// removed by it.
    private func forgetDeletion(of recordName: String) async {
        await deleteQueue.forgetDeletionAfterDeletesInFlight(of: recordName)
    }

    /// Deletes the local encrypted preview for a media id.
    ///
    /// Only safe once the media's LAST component is gone: previews are keyed by
    /// media id in one storage-agnostic directory, so a Live Photo's photo and
    /// video components share a single file. Every caller gates on the
    /// `entryRemoved` result of the index removal for exactly that reason.
    private func removeLocalPreview(mediaID: String) {
        let previewURL = CloudKitStorageModel.previewURL(forMediaID: mediaID)
        guard FileManager.default.fileExists(atPath: previewURL.path) else { return }
        do {
            try FileManager.default.removeItem(at: previewURL)
            printDebug("removeLocalPreview ok mediaID=\(mediaID)")
        } catch {
            printDebug("removeLocalPreview FAILED mediaID=\(mediaID) file=\(previewURL.lastPathComponent) raw=\(error)")
        }
    }

    /// The index of the album `albumID`, from `albumManager`.
    private func indexStore(forAlbumID albumID: String) -> MediaIndexStore? {
        albumManager.mediaIndexStore(forAlbumID: albumID)
    }

    /// The key `item`'s `encMetadata` opens under at capture: `heldKeyBytes`
    /// when the caller holds it, otherwise the album's key, which reads the
    /// keychain.
    private func captureMetadataKeyBytes(for item: CloudKitMediaUpload, heldKeyBytes: [UInt8]?) -> [UInt8]? {
        heldKeyBytes ?? albumManager.cloudKitAlbum(withID: item.albumID)?.key.keyBytes
    }

    /// Writes captured record sizes to the album's size sidecar.
    ///
    /// Only the sizes of `.cloudKit` components: a component the album's live
    /// index places on iCloud Drive keeps the size the folder scanner wrote, so
    /// nothing here writes over or removes it.
    ///
    /// Never throws: the sidecar answers a Settings screen, and a failure to write
    /// it must not fail a sync or hold up a change-token commit. The album goes on
    /// reporting a stale cloud figure until the next sync or a backfill. An album
    /// with no sidecar on this device (not materialized here) is skipped.
    private func persistSizes(albumID: String, updates: [String: Int64], removals: Set<String>) async {
        guard !updates.isEmpty || !removals.isEmpty,
              let sizeSidecar = albumManager.sizeSidecar(forAlbumID: albumID) else { return }
        let entries = await indexStore(forAlbumID: albumID)?.current()?.entries ?? []
        do {
            try await sizeSidecar.apply(updates: updates, removals: removals, owner: .cloudKit, entries: entries)
            printDebug("sizeSidecar ok albumID=\(albumID) updated=\(updates.count) removed=\(removals.count)")
        } catch {
            printDebug("sizeSidecar FAILED albumID=\(albumID) updated=\(updates.count) removed=\(removals.count) — cloud size will read stale raw=\(error)")
        }
    }

    public init(store: CloudKitMediaStoring,
                cache: CloudKitBlobCache,
                albumManager: AlbumManaging,
                bus: FileOperationBus = .shared,
                uploadQueue: CloudKitUploadQueue = .shared,
                deleteQueue: CloudKitMediaDeleteQueue = CloudKitMediaDeleteQueue(),
                chunkStore: ChunkedBlobStoring? = nil,
                zoneWalkRequests: CloudKitZoneWalkRequests = CloudKitZoneWalkRequests(),
                movedCaptures: MovedCaptureSource? = nil) {
        self.store = store
        self.cache = cache
        self.albumManagerBox = AlbumManagerBox(albumManager)
        self.bus = bus
        self.uploadQueue = uploadQueue
        self.deleteQueue = deleteQueue
        self.zoneWalkRequests = zoneWalkRequests
        self.movedCaptureSource = movedCaptures
        self.makeChunkStore = { chunkStore ?? CloudKitChunkedBlobStore() }
    }

    // MARK: - Sync

    /// The latest known server change tag for a record (so callers can detect a
    /// stale local copy after a remote re-upload).
    public func currentChangeTag(recordName: String) -> String? {
        changeTags[recordName]
    }

    /// Adopts the change tag a thumbnail-only save gave the record. The blob did
    /// not change, so the cached copy is re-keyed to the new tag rather than left
    /// to look stale and be downloaded again.
    public func adoptThumbnailChangeTag(recordName: String, changeTag: String) async {
        await adoptFieldOnlyChangeTag(recordName: recordName, changeTag: changeTag)
    }

    /// Re-keys the cached blob to the change tag a save that left the blob alone
    /// gave the record, so the copy is not taken for stale and downloaded again.
    private func adoptFieldOnlyChangeTag(recordName: String, changeTag: String) async {
        let previousTag = changeTags[recordName]
        changeTags[recordName] = changeTag
        await cache.retag(recordName: recordName, from: previousTag, to: changeTag)
    }

    /// Whether this session has learned that the record carries `encMetadata`.
    /// False both when it is known not to and when nothing has looked yet.
    /// Never fetches.
    public func isRecordKnownToCarryMetadata(recordName: String) -> Bool {
        recordsCarryingMetadata[recordName] == true
    }

    /// Whether this session has learned that the record has no `encMetadata`,
    /// from sync, a fetch by id or the blob fetch of a read. False when nothing
    /// has looked yet. Never fetches.
    public func isRecordKnownToLackMetadata(recordName: String) -> Bool {
        recordsCarryingMetadata[recordName] == false
    }

    /// Notes that the record carries `encMetadata`, as an attach that found a
    /// value already there reports.
    public func noteRecordCarriesMetadata(recordName: String) {
        recordsCarryingMetadata[recordName] = true
    }

    /// Takes in a metadata backfill this device saved onto the record: adopts
    /// the save's change tag, since the blob did not change, then re-dates the
    /// record's index entry from the record through the standard resolver, with
    /// `keyBytes`, the key the metadata is sealed under. The entry's dates and
    /// subtype are replaced, not merged, since a merge keeps the dates the
    /// entry was first indexed with (the record's `createdAt`). An index with
    /// no entry for the media is left alone. Failures are logged by record name
    /// and dropped: the record is already filled, and a later index rebuild
    /// reads it.
    public func applyBackfilledMetadata(recordName: String,
                                        albumID: String,
                                        changeTag: String?,
                                        keyBytes: [UInt8]) async {
        recordsCarryingMetadata[recordName] = true
        if let changeTag {
            await adoptFieldOnlyChangeTag(recordName: recordName, changeTag: changeTag)
        }
        guard let indexStore = indexStore(forAlbumID: albumID) else {
            printDebug("metadataBackfill reindex skip recordName=\(recordName) reason=noAlbumOnDevice")
            return
        }
        let meta: CloudKitMediaMetadata
        do {
            guard let fetched = try await store.fetchRecordMetadata(recordName: recordName) else {
                printDebug("metadataBackfill reindex skip recordName=\(recordName) reason=recordMissing")
                return
            }
            meta = fetched
        } catch {
            printDebug("metadataBackfill reindex FAILED recordName=\(recordName) raw=\(error)")
            return
        }
        guard meta.albumID == albumID else {
            printDebug("metadataBackfill reindex skip recordName=\(recordName) reason=recordInAnotherAlbum")
            return
        }
        let entry = await Self.indexEntry(from: meta, keyBytes: keyBytes)
        do {
            if try await indexStore.replaceSortKeys(of: [entry]) {
                bus.didCreate([Self.media(forRecordName: meta.mediaID, albumID: albumID, mediaType: meta.mediaType)], albumID: albumID)
                printDebug("metadataBackfill reindex ok recordName=\(recordName)")
            } else {
                printDebug("metadataBackfill reindex skip recordName=\(recordName) reason=entryUnchangedOrAbsent")
            }
        } catch {
            printDebug("metadataBackfill reindex FAILED recordName=\(recordName) raw=\(error)")
        }
    }

    /// The record's `keyFingerprint`, as far as this session has already learned it
    /// from sync, an upload or a fetch-by-id. Never fetches: it is only a hint for
    /// which key to try first, and a miss costs nothing but candidate order.
    public func keyFingerprintHint(recordName: String) -> String? {
        chunkInfo[recordName]?.keyFingerprint
    }

    /// Chunk geometry for a record: the in-memory map first (populated by delta
    /// sync and by uploads this session), then a strongly-consistent fetch-by-id.
    /// `nil` means monolithic — including a record the server does not hold.
    ///
    /// Only a video can be chunked (`VideoChunkingPolicy` is the single write
    /// chokepoint) and the record name carries its component type, so a photo
    /// answers monolithic without a round trip — the gate `resolveChunkCount`
    /// already applies.
    public func chunkedBlobInfo(recordName: String) async throws -> ChunkedBlobInfo? {
        if let info = chunkInfo[recordName] { return info.chunkCount > 0 ? info : nil }
        guard MediaRecordName.mediaType(from: recordName) == .video else { return nil }
        guard let meta = try await fetchAndBankMetadata(recordName: recordName), meta.chunkCount > 0 else {
            return nil
        }
        return ChunkedBlobInfo(chunkCount: meta.chunkCount, encHeader: meta.encHeader,
                               keyFingerprint: meta.keyFingerprint)
    }

    /// Fetch-by-id that banks everything the record carries, not only the field the
    /// caller came for: the change tag, the chunk geometry, and the byte size, into
    /// the size sidecar of the album the record belongs to. The info screen asks
    /// two questions about one record, and this is what makes them cost one round
    /// trip rather than two.
    ///
    /// The geometry is banked either way. A zero count is the server saying
    /// "monolithic", which is a different state from no entry at all — that one
    /// means nothing has looked yet, and it is the only one that fetches. A record
    /// the server does not hold banks nothing: an upload still in flight reads as
    /// absent, and "monolithic" learned from that would outlive the truth.
    private func fetchAndBankMetadata(recordName: String) async throws -> CloudKitMediaMetadata? {
        guard let meta = try await store.fetchRecordMetadata(recordName: recordName) else { return nil }
        if let tag = meta.recordChangeTag { changeTags[recordName] = tag }
        chunkInfo[recordName] = ChunkedBlobInfo(chunkCount: meta.chunkCount, encHeader: meta.encHeader,
                                                keyFingerprint: meta.keyFingerprint)
        recordsCarryingMetadata[recordName] = meta.encMetadata != nil
        await persistSizes(albumID: meta.albumID, updates: [recordName: meta.sizeBytes], removals: [])
        return meta
    }

    /// Best-effort chunk count for a delete. Photos cannot be chunked, so they
    /// never pay the fallback fetch; an unreachable server yields the "unknown"
    /// sentinel and the queued drain resolves it later.
    private func resolveChunkCount(recordName: String) async -> Int {
        if let info = chunkInfo[recordName] { return info.chunkCount }
        guard MediaRecordName.mediaType(from: recordName) == .video else { return 0 }
        do {
            return (try await store.fetchRecordMetadata(recordName: recordName))?.chunkCount ?? 0
        } catch {
            printDebug("resolveChunkCount recordName=\(recordName) unresolved raw=\(error)")
            return CloudKitMediaDeleteQueue.unknownChunkCount
        }
    }

    private var activeSync: Task<Void, Error>?
    private var resyncRequested = false
    /// The album pass a caller handed to `sync` while another sync was running,
    /// run by the next pass of that sync.
    private var pendingAlbumPass: CloudKitAlbumPass?
    private var isShutdown = false

    /// Cancels any active sync and blob downloads, and prevents new syncs from
    /// starting. Called during erase so the zone delete is the only CloudKit
    /// operation in flight.
    public func shutdown() {
        isShutdown = true
        activeSync?.cancel()
        activeSync = nil
        for (_, download) in downloads {
            download.task?.cancel()
            for waiter in download.waiters {
                waiter.deliver(.failure(CancellationError()))
            }
        }
        downloads.removeAll()
        printDebug("shutdown ok")
    }

    /// Whether `shutdown` has run.
    public var hasShutDown: Bool { isShutdown }

    /// Brings every album's index in line with the zone: drains the delete queue,
    /// walks the zone change feed once, and routes each changed or deleted record
    /// to the index of the album that holds it.
    ///
    /// - Parameter albumPass: runs between the walk and the media changes (see
    ///   `CloudKitAlbumPass`). Without one, the walk's album notices are applied
    ///   on their own (`CloudKitAlbumReconciler.applyRemoteAlbumChanges`), because
    ///   the cursor that moves past them is the one cursor for the zone.
    public func sync(albumPass: CloudKitAlbumPass? = nil) async throws {
        guard !isShutdown else { return }
        if let albumPass { pendingAlbumPass = albumPass }
        if let active = activeSync {
            printDebug("sync join — a sync is already running; flagged a re-run and awaiting it")
            resyncRequested = true
            try await active.value
            return
        }
        let task = Task {
            // Clear the single-flight slot HERE, in the same synchronous stretch
            // as drainSync's final `resyncRequested` check (no suspension between
            // the check, the return, and this defer). A joiner therefore either
            // sees the task — and its flag is guaranteed to be honored by the
            // loop — or sees no task and starts a fresh sync. Clearing in the
            // caller instead left a window where a joiner's request could land
            // after the final check yet still join the finished task.
            defer { activeSync = nil }
            await startObserving()
            try await drainSync()
        }
        activeSync = task
        do {
            try await task.value
        } catch {
            printDebug("sync FAILED raw=\(error)")
            throw error
        }
    }

    private func drainSync() async throws {
        var pass = 0
        var walkWholeZone = false
        repeat {
            pass += 1
            resyncRequested = false
            let albumPass = pendingAlbumPass
            pendingAlbumPass = nil
            do {
                walkWholeZone = try await performSync(albumPass: albumPass, walkWholeZone: walkWholeZone)
            } catch CloudKitMediaStoreError.changeTokenExpired {
                printDebug("drainSync token EXPIRED pass=\(pass) — resetting the zone cursor and walking the whole zone")
                await store.resetChangeToken()
                walkWholeZone = try await performSync(albumPass: albumPass, walkWholeZone: true)
            }
        } while resyncRequested || walkWholeZone
        printDebug("drainSync ok passes=\(pass)")
    }

    /// One component of a media item, identified the way the index identifies it
    /// (`indexEntry(from:)` derives the component flags from `mediaID` + `mediaType`).
    /// Comparing on this pair rather than on record names keeps the reap correct
    /// regardless of how a record name is spelled.
    private struct MediaComponent: Hashable {
        let mediaID: String
        let mediaType: MediaType
    }

    /// One changed record's entry, and whether its dates and subtype replace
    /// the existing entry's rather than merge with them. They do when they come
    /// from the record's `encMetadata`: those are the media's own dates, and a
    /// merge would keep the dates the entry was first indexed with.
    private struct IncomingEntry {
        let entry: MediaIndexEntry
        let replacesSortKeys: Bool
    }

    /// What one walk does to one album's index, accumulated before anything is
    /// saved.
    private struct PendingAlbumIndexChanges {
        let albumID: String
        let indexStore: MediaIndexStore
        /// The album's key, for the metadata sealed on its records. Nil when the
        /// album is locked on this device.
        let keyBytes: [UInt8]?
        /// Whether the album had a readable index before the walk.
        let hadIndexBeforeWalk: Bool
        /// The album's entries as loaded from disk, with the walk's changes made
        /// to them. Routing and the reap read this; it is never saved as is.
        var workingEntries: [MediaIndexEntry]
        /// Entries from changed records, in feed order, upserted onto the live
        /// index on save.
        var upsertedEntries: [IncomingEntry] = []
        /// Component record names the walk removed, removed from the live index
        /// on save.
        var removedComponentRecordNames: [String] = []
        /// Media to announce on the bus as created once the index is saved.
        var createdMediaToAnnounce: [EncryptedMedia] = []
        /// Media to announce on the bus as deleted once the index is saved.
        var deletedMediaToAnnounce: [EncryptedMedia] = []
        /// Record sizes to persist, keyed by record name.
        var recordSizeUpdates: [String: Int64] = [:]
        /// Record names whose persisted sizes are dropped.
        var recordSizeRemovals: Set<String> = []
        /// Components the walk returned for this album, for the reap.
        var componentsReturnedByWalk: Set<MediaComponent> = []

        func holdsEntry(forMediaID mediaID: String) -> Bool {
            workingEntries.contains { $0.id == mediaID }
        }

        var hasIndexChanges: Bool {
            !upsertedEntries.isEmpty || !removedComponentRecordNames.isEmpty
        }
    }

    /// Drops index entries whose records a from-scratch fetch did not return.
    ///
    /// Without this, a delete this device never saw in the change feed is invisible
    /// forever: `performSync` only ever applies what the feed reports, so a record
    /// deleted while the token was expired (or before an index rebuild) keeps its
    /// index entry, its cached blob and its preview for the life of the install.
    ///
    /// Items waiting in the upload queue are exempt. They are legitimately in the
    /// index and legitimately absent from the server — that is what "pending
    /// upload" means — and reaping them would delete a just-captured photo before
    /// its bytes ever left the device. That covers items pending when the fetch
    /// started (`pendingUploadBeforeFetch`) as well as now: an upload that
    /// completes while the fetch is suspended has left the queue but may be
    /// missing from a snapshot taken before its save landed. A capture a move back
    /// to this device moved out of the queue into its local album is exempt too
    /// while the move's plan is stored: it has no record either, and its preview
    /// is the one the local album reads. It is read once, just before the reap:
    /// only a move changes it, and a move runs under a coordinator of its own.
    ///
    /// Components stored on iCloud Drive are never reaped. They have no record
    /// yet, so their absence from the zone says nothing; the iCloud Drive folder
    /// scan owns them.
    ///
    /// A reaped record is marked without a claim, so it reads as deleted until a
    /// later fetch returns it, and then becomes readable again.
    private func reapComponentsMissingFromFullFetch(in pendingChanges: inout PendingAlbumIndexChanges,
                                                    pendingUpload: Set<MediaComponent>,
                                                    movedOutOfUploadQueue: Set<MediaComponent>) async {
        var reaped = 0
        var exempt = 0
        var exemptMoved = 0
        var onICloudDrive = 0

        for entry in pendingChanges.workingEntries {
            var components: [MediaComponent] = []
            if entry.hasPhotoComponent {
                if entry.photoLocation == .cloudKit {
                    components.append(.init(mediaID: entry.id, mediaType: .photo))
                } else {
                    onICloudDrive += 1
                }
            }
            if entry.hasVideoComponent {
                if entry.videoLocation == .cloudKit {
                    components.append(.init(mediaID: entry.id, mediaType: .video))
                } else {
                    onICloudDrive += 1
                }
            }

            for component in components where !pendingChanges.componentsReturnedByWalk.contains(component) {
                guard !pendingUpload.contains(component) else {
                    exempt += 1
                    printDebug("reap skip mediaID=\(component.mediaID) mediaType=\(component.mediaType) reason=pendingUpload")
                    continue
                }
                guard !movedOutOfUploadQueue.contains(component) else {
                    exemptMoved += 1
                    printDebug("reap skip mediaID=\(component.mediaID) mediaType=\(component.mediaType) reason=movedOutOfUploadQueue")
                    continue
                }
                let recordName = MediaRecordName.componentRecordName(mediaID: component.mediaID,
                                                                     type: component.mediaType)
                let entryRemoved = pendingChanges.workingEntries.removeComponent(recordName: recordName)
                pendingChanges.removedComponentRecordNames.append(recordName)
                deleteQueue.markDeletedFromFeed(recordName)
                changeTags[recordName] = nil
                pendingChanges.recordSizeRemovals.insert(recordName)
                await cache.evict(recordName: recordName)
                if entryRemoved { removeLocalPreview(mediaID: component.mediaID) }
                let media = Self.media(forRecordName: component.mediaID,
                                       albumID: pendingChanges.albumID,
                                       mediaType: component.mediaType)
                if entryRemoved { pendingChanges.deletedMediaToAnnounce.append(media) } else { pendingChanges.createdMediaToAnnounce.append(media) }
                reaped += 1
                printDebug("reap ok recordName=\(recordName) mediaID=\(component.mediaID) mediaType=\(component.mediaType) entryRemoved=\(entryRemoved) — absent from a full fetch")
            }
        }

        printDebug("reap done albumID=\(pendingChanges.albumID) reaped=\(reaped) exemptPendingUpload=\(exempt) exemptMovedOutOfUploadQueue=\(exemptMoved) exemptOnICloudDrive=\(onICloudDrive) seen=\(pendingChanges.componentsReturnedByWalk.count) entriesRemaining=\(pendingChanges.workingEntries.count)")
    }

    /// The components waiting in the upload queue, in the form the reap compares.
    private func pendingUploadComponents() async -> Set<MediaComponent> {
        Set(await uploadQueue.all().map {
            MediaComponent(mediaID: $0.mediaID, mediaType: $0.mediaType)
        })
    }

    /// The components every stored move back to this device moved out of the
    /// upload queue into its local album, in the form the reap compares.
    private func capturesMovedOutOfUploadQueue() async -> Set<MediaComponent> {
        let moved: [(mediaID: String, mediaType: MediaType)]
        if let movedCaptureSource {
            moved = await movedCaptureSource()
        } else {
            let albums = albumManager.fetchAlbumsFromSources(includingHidden: true)
                .filter { $0.storageOption == .cloudKit && MigrationPlanStore.hasPlans(for: $0) }
            var fromPlans: [(mediaID: String, mediaType: MediaType)] = []
            for album in albums {
                for plan in await MigrationPlanStore.plans(for: album) where plan.direction == .toLocal {
                    fromPlans += plan.items.filter { $0.movedOutOfUploadQueue != nil }.map { ($0.mediaID, $0.mediaType) }
                }
            }
            moved = fromPlans
        }
        return Set(moved.map { MediaComponent(mediaID: $0.mediaID, mediaType: $0.mediaType) })
    }

    /// The CloudKit albums on this device, locked ones included: their records
    /// are indexed too, so the album lists its media without its key. An
    /// unlocked album carries its key, nil for a locked one. Every key comes
    /// from one album listing, which is one keychain read for the whole set.
    private func localAlbumKeys() -> [(albumID: String, keyBytes: [UInt8]?)] {
        var albums: [(albumID: String, keyBytes: [UInt8]?)] = []
        var listed: Set<String> = []
        for album in albumManager.fetchAlbumsFromSources(includingHidden: true) where album.storageOption == .cloudKit {
            guard let albumID = album.albumID, listed.insert(albumID).inserted else { continue }
            albums.append((albumID, album.key.keyBytes))
        }
        for locked in albumManager.lockedAlbums where locked.storageOption == .cloudKit {
            guard let albumID = locked.albumID, listed.insert(albumID).inserted else { continue }
            albums.append((albumID, nil))
        }
        return albums
    }

    /// A change set for each local CloudKit album, keyed by album id, starting
    /// from the album's index as it is on disk now.
    private func loadPendingIndexChangesForLocalAlbums() async -> [String: PendingAlbumIndexChanges] {
        var pendingChangesByAlbumID: [String: PendingAlbumIndexChanges] = [:]
        for (albumID, keyBytes) in localAlbumKeys() {
            guard let indexStore = indexStore(forAlbumID: albumID) else { continue }
            let loaded = await indexStore.reloadFromDisk()
            pendingChangesByAlbumID[albumID] = PendingAlbumIndexChanges(albumID: albumID, indexStore: indexStore, keyBytes: keyBytes,
                                                                        hadIndexBeforeWalk: loaded != nil, workingEntries: loaded?.entries ?? [])
        }
        return pendingChangesByAlbumID
    }

    /// Walks the zone once and applies it to every album's index.
    ///
    /// - Returns: true when the walk was a delta and an album turned up without an
    ///   index part-way (one the album pass adopted). Its older records lie behind
    ///   the cursor, so the caller walks the whole zone again.
    private func performSync(albumPass: CloudKitAlbumPass?, walkWholeZone: Bool) async throws -> Bool {
        let undrainedDeletes = await drainPendingDeletes()

        var token = await store.loadChangeToken()
        if await store.hasChangeToken() {
            if walkWholeZone {
                printDebug("performSync token RESET — walking the whole zone")
                await store.resetChangeToken()
                token = nil
            } else {
                let walkRequested = zoneWalkRequests.requested()
                let withoutIndex = await loadPendingIndexChangesForLocalAlbums().values
                    .filter { !$0.hadIndexBeforeWalk || walkRequested.contains($0.albumID) }
                    .map(\.albumID)
                if !withoutIndex.isEmpty {
                    printDebug("performSync token DISCARDED albumsWithoutIndex=\(withoutIndex.sorted()) — an index is missing/corrupt while the zone cursor exists; walking the whole zone")
                    await store.resetChangeToken()
                    token = nil
                }
            }
        }
        let startedWithoutToken = token == nil
        // Taken before the first fetch so the reap still exempts an upload that
        // completes while the fetch is suspended.
        let pendingUploadBeforeFetch = startedWithoutToken ? await pendingUploadComponents() : []
        printDebug("performSync start hadToken=\(!startedWithoutToken) undrainedDeletes=\(undrainedDeletes.count)")

        var changed: [CloudKitMediaMetadata] = []
        var deleted: [String] = []
        var changedAlbums: [CloudKitAlbumMetadata] = []
        var deletedAlbumIDs: [String] = []
        var snapshotComplete = false
        var moreComing = true
        var page = 0
        while moreComing {
            page += 1
            let changeSet: CloudKitChangeSet
            do {
                changeSet = try await store.fetchChanges(since: token)
            } catch {
                printDebug("performSync fetchChanges FAILED page=\(page) hadToken=\(token != nil) raw=\(error)")
                throw error
            }
            printDebug("performSync page ok page=\(page) changed=\(changeSet.changed.count) deleted=\(changeSet.deleted.count) changedAlbums=\(changeSet.changedAlbums.count) deletedAlbums=\(changeSet.deletedAlbumIDs.count) moreComing=\(changeSet.moreComing) newToken=\(changeSet.token != nil)")
            if changeSet.token != nil { token = changeSet.token }
            moreComing = changeSet.moreComing
            snapshotComplete = changeSet.snapshotComplete
            changed += changeSet.changed
            deleted += changeSet.deleted
            changedAlbums += changeSet.changedAlbums
            deletedAlbumIDs += changeSet.deletedAlbumIDs
        }

        let albumChanges = CloudKitAlbumChanges(changedAlbums: changedAlbums, deletedAlbumIDs: deletedAlbumIDs)
        if let albumPass {
            await albumPass(albumChanges)
        } else if !albumChanges.isEmpty {
            _ = await CloudKitAlbumReconciler(store: store, keyManager: albumManager.keyManager,
                                              albumManager: albumManager,
                                              uploadQueue: uploadQueue)
                .applyRemoteAlbumChanges(albumChanges)
        }

        // Loaded after the album pass, so an album it adopted is routed to and
        // one it deleted is not.
        var pendingChangesByAlbumID = await loadPendingIndexChangesForLocalAlbums()
        let adoptedMidDelta = startedWithoutToken ? [] : pendingChangesByAlbumID.values.filter { !$0.hadIndexBeforeWalk }.map(\.albumID)
        var albumIDsHoldingMedia: [String: Set<String>] = [:]
        for pendingChanges in pendingChangesByAlbumID.values {
            for entry in pendingChanges.workingEntries { albumIDsHoldingMedia[entry.id, default: []].insert(pendingChanges.albumID) }
        }

        var skippedOtherAlbum = 0
        for meta in changed {
            let mediaID = meta.mediaID
            // The record left any other album that holds it: a move. A component
            // that album still holds on iCloud Drive is not this record's copy.
            for holderID in albumIDsHoldingMedia[mediaID] ?? [] where holderID != meta.albumID {
                guard var sourceAlbumChanges = pendingChangesByAlbumID[holderID], sourceAlbumChanges.holdsEntry(forMediaID: mediaID) else { continue }
                guard !sourceAlbumChanges.workingEntries.hasICloudDriveComponent(recordName: meta.recordName) else {
                    printDebug("performSync movedAway skip recordName=\(meta.recordName) mediaID=\(mediaID) fromAlbumID=\(holderID) reason=onICloudDrive")
                    continue
                }
                let entryRemoved = sourceAlbumChanges.workingEntries.removeComponent(recordName: meta.recordName)
                sourceAlbumChanges.removedComponentRecordNames.append(meta.recordName)
                await cache.evict(recordName: meta.recordName)
                changeTags[meta.recordName] = nil
                chunkInfo[meta.recordName] = nil
                sourceAlbumChanges.recordSizeRemovals.insert(meta.recordName)
                if entryRemoved {
                    removeLocalPreview(mediaID: mediaID)
                    albumIDsHoldingMedia[mediaID]?.remove(holderID)
                }
                let media = Self.media(forRecordName: mediaID, albumID: holderID, mediaType: meta.mediaType)
                if entryRemoved { sourceAlbumChanges.deletedMediaToAnnounce.append(media) } else { sourceAlbumChanges.createdMediaToAnnounce.append(media) }
                pendingChangesByAlbumID[holderID] = sourceAlbumChanges
                printDebug("performSync movedAway recordName=\(meta.recordName) mediaID=\(mediaID) fromAlbumID=\(holderID) toAlbumID=\(meta.albumID) entryRemoved=\(entryRemoved)")
            }

            guard var destinationAlbumChanges = pendingChangesByAlbumID[meta.albumID] else {
                skippedOtherAlbum += 1
                continue
            }
            if undrainedDeletes.contains(meta.recordName) {
                printDebug("performSync upsert skip recordName=\(meta.recordName) reason=deletePending")
                continue
            }

            if let tag = meta.recordChangeTag { changeTags[meta.recordName] = tag }
            deleteQueue.clearKnownDeletedIfNotQueued(meta.recordName)
            destinationAlbumChanges.recordSizeUpdates[meta.recordName] = meta.sizeBytes
            destinationAlbumChanges.recordSizeRemovals.remove(meta.recordName)
            chunkInfo[meta.recordName] = ChunkedBlobInfo(chunkCount: meta.chunkCount,
                                                         encHeader: meta.encHeader,
                                                         keyFingerprint: meta.keyFingerprint)
            recordsCarryingMetadata[meta.recordName] = meta.encMetadata != nil
            destinationAlbumChanges.componentsReturnedByWalk.insert(MediaComponent(mediaID: mediaID, mediaType: meta.mediaType))
            let (incoming, keysSource) = await Self.indexEntryAndSortKeySource(from: meta, keyBytes: destinationAlbumChanges.keyBytes)
            let replacesSortKeys = keysSource == .encryptedMetadata
            destinationAlbumChanges.upsertedEntries.append(IncomingEntry(entry: incoming, replacesSortKeys: replacesSortKeys))
            let upserted = destinationAlbumChanges.workingEntries.upsert(incoming)
            let redated = replacesSortKeys && destinationAlbumChanges.workingEntries.replaceSortKeys(with: incoming)
            if upserted || redated {
                destinationAlbumChanges.createdMediaToAnnounce.append(Self.media(forRecordName: mediaID, albumID: meta.albumID, mediaType: meta.mediaType))
                printDebug("performSync upsert recordName=\(meta.recordName) mediaID=\(mediaID) albumID=\(meta.albumID) mediaType=\(meta.mediaType) sizeBytes=\(meta.sizeBytes) changeTag=\(meta.recordChangeTag ?? "nil") sortKeysReplaced=\(redated)")
            } else {
                printDebug("performSync upsert skip recordName=\(meta.recordName) — index already current, no gallery refresh emitted")
            }
            albumIDsHoldingMedia[mediaID, default: []].insert(meta.albumID)
            pendingChangesByAlbumID[meta.albumID] = destinationAlbumChanges
        }

        for recordName in deleted {
            let mediaID = MediaRecordName.mediaID(from: recordName)
            await cache.evict(recordName: recordName)

            let allHolderIDs = (albumIDsHoldingMedia[mediaID] ?? []).filter { pendingChangesByAlbumID[$0]?.holdsEntry(forMediaID: mediaID) == true }
            // A component an album holds on iCloud Drive is owned by the folder
            // scan, not the record the feed deleted.
            let holderIDs = allHolderIDs.filter {
                pendingChangesByAlbumID[$0]?.workingEntries.hasICloudDriveComponent(recordName: recordName) == false
            }
            guard !holderIDs.isEmpty else {
                if allHolderIDs.isEmpty {
                    printDebug("performSync hardDelete skip recordName=\(recordName) mediaID=\(mediaID) — in no local index; cache evicted")
                } else {
                    printDebug("performSync hardDelete skip recordName=\(recordName) mediaID=\(mediaID) albumIDs=\(allHolderIDs.sorted()) reason=onICloudDrive; cache evicted")
                }
                continue
            }
            deleteQueue.markDeletedFromFeed(recordName)
            changeTags[recordName] = nil
            chunkInfo[recordName] = nil
            let mediaType = MediaRecordName.mediaType(from: recordName)
            for holderID in holderIDs {
                guard var pendingChanges = pendingChangesByAlbumID[holderID] else { continue }
                let entryRemoved = pendingChanges.workingEntries.removeComponent(recordName: recordName)
                pendingChanges.removedComponentRecordNames.append(recordName)
                pendingChanges.recordSizeUpdates[recordName] = nil
                pendingChanges.recordSizeRemovals.insert(recordName)
                if entryRemoved {
                    removeLocalPreview(mediaID: mediaID)
                    albumIDsHoldingMedia[mediaID]?.remove(holderID)
                }
                let media = Self.media(forRecordName: mediaID, albumID: holderID, mediaType: mediaType)
                if entryRemoved { pendingChanges.deletedMediaToAnnounce.append(media) } else { pendingChanges.createdMediaToAnnounce.append(media) }
                pendingChangesByAlbumID[holderID] = pendingChanges
                printDebug("performSync hardDelete recordName=\(recordName) mediaID=\(mediaID) albumID=\(holderID) mediaType=\(mediaType) entryRemoved=\(entryRemoved)")
            }
        }
        if skippedOtherAlbum > 0 {
            printDebug("performSync skip otherAlbumRecords=\(skippedOtherAlbum) — no local album holds them")
        }

        let reaps = startedWithoutToken && snapshotComplete
        if reaps {
            let pendingUpload = pendingUploadBeforeFetch.union(await pendingUploadComponents())
            let movedOutOfUploadQueue = await capturesMovedOutOfUploadQueue()
            for albumID in pendingChangesByAlbumID.keys.sorted() {
                guard var pendingChanges = pendingChangesByAlbumID[albumID] else { continue }
                await reapComponentsMissingFromFullFetch(in: &pendingChanges, pendingUpload: pendingUpload, movedOutOfUploadQueue: movedOutOfUploadQueue)
                pendingChangesByAlbumID[albumID] = pendingChanges
            }
        } else if startedWithoutToken {
            printDebug("reap skip reason=snapshotNotAcknowledged — the full fetch returned no cursor, so absence cannot be read as deletion")
        }

        // Commit each album as a FOLD onto its live index, in ONE write per album,
        // before emitting its events — and every album before the cursor, so a
        // crash or a failed save mid-sequence re-fetches rather than losing data.
        for albumID in pendingChangesByAlbumID.keys.sorted() {
            guard let pendingChanges = pendingChangesByAlbumID[albumID] else { continue }
            if pendingChanges.hasIndexChanges {
                do {
                    try await pendingChanges.indexStore.apply { liveEntries in
                        var changed = false
                        for incoming in pendingChanges.upsertedEntries {
                            if liveEntries.upsert(incoming.entry) { changed = true }
                            if incoming.replacesSortKeys, liveEntries.replaceSortKeys(with: incoming.entry) { changed = true }
                        }
                        for recordName in pendingChanges.removedComponentRecordNames
                        where !liveEntries.hasICloudDriveComponent(recordName: recordName) {
                            if liveEntries.removeComponent(recordName: recordName) { changed = true }
                        }
                        return changed
                    }
                } catch {
                    printDebug("performSync indexSave FAILED albumID=\(albumID) entries=\(pendingChanges.workingEntries.count) pendingCreates=\(pendingChanges.createdMediaToAnnounce.count) pendingDeletes=\(pendingChanges.deletedMediaToAnnounce.count) — zone cursor not committed raw=\(error)")
                    throw error
                }
            } else if reaps, await pendingChanges.indexStore.current() == nil {
                // An album the zone holds nothing for still gets an index, or the
                // missing-index guard would walk the whole zone on every sync.
                do {
                    try await pendingChanges.indexStore.replace(with: [])
                } catch {
                    printDebug("performSync emptyIndex FAILED albumID=\(albumID) — zone cursor not committed raw=\(error)")
                    throw error
                }
            }

            await persistSizes(albumID: albumID, updates: pendingChanges.recordSizeUpdates, removals: pendingChanges.recordSizeRemovals)

            bus.didCreate(pendingChanges.createdMediaToAnnounce, albumID: albumID)
            if !pendingChanges.deletedMediaToAnnounce.isEmpty { bus.didDelete(pendingChanges.deletedMediaToAnnounce) }
            if pendingChanges.hasIndexChanges || !pendingChanges.createdMediaToAnnounce.isEmpty || !pendingChanges.deletedMediaToAnnounce.isEmpty {
                printDebug("performSync applied albumID=\(albumID) entries=\(pendingChanges.workingEntries.count) creates=\(pendingChanges.createdMediaToAnnounce.count) deletes=\(pendingChanges.deletedMediaToAnnounce.count)")
            }
        }

        await store.commitChangeToken(token)
        if startedWithoutToken {
            zoneWalkRequests.clear(Set(pendingChangesByAlbumID.keys))
        }
        printDebug("performSync ok albums=\(pendingChangesByAlbumID.count) pages=\(page) changed=\(changed.count) deleted=\(deleted.count)")
        if token == nil {
            printDebug("performSync token WARNING — no token returned by the change feed; next sync will walk the whole zone")
        }

        if !adoptedMidDelta.isEmpty {
            printDebug("performSync albumsWithoutIndex=\(adoptedMidDelta.sorted()) appeared during a delta walk — walking the whole zone next")
            return true
        }
        return false
    }

    /// Retries deletes the server has not confirmed, and reports what is still
    /// outstanding so the caller can refuse to re-materialize those records.
    ///
    /// Runs BEFORE the change feed is read: a delete that lands here is reflected
    /// in the very fetch that follows, instead of the record arriving as a live
    /// change and being pulled straight back into the index.
    ///
    /// A record that is genuinely gone drains on `.notFound` — deleting is
    /// idempotent, so this needs no "is it still there?" round-trip. Only
    /// transient failures stay queued.
    ///
    /// The snapshot below goes stale while the drain awaits the server, so each
    /// server call — the `EncMedia` delete and the chunk delete separately — is
    /// issued only after the queue confirms the entry is still queued under the
    /// claim the snapshot saw. A record republished after the snapshot (an
    /// album moved back into iCloud reuses its record names) drops its entry,
    /// and the drain then issues nothing more for it.
    private func drainPendingDeletes() async -> Set<String> {
        let claims = deleteQueue.pendingClaims()
        let entries = deleteQueue.pendingEntries()
        guard !entries.isEmpty else { return [] }
        var outstanding = Set(entries.map(\.recordName))
        printDebug("drainPendingDeletes start pending=\(outstanding.count)")

        for entry in entries.sorted(by: { $0.recordName < $1.recordName }) {
            let recordName = entry.recordName
            guard let claim = claims[recordName] else { continue }

            var chunkCount = entry.chunkCount
            if chunkCount == CloudKitMediaDeleteQueue.unknownChunkCount {
                do {
                    chunkCount = (try await store.fetchRecordMetadata(recordName: recordName))?.chunkCount ?? 0
                    deleteQueue.updateChunkCount(chunkCount, for: recordName)
                } catch {
                    printDebug("drainPendingDeletes FAILED recordName=\(recordName) — geometry unresolved, left queued raw=\(error)")
                    continue
                }
            }

            switch await issueQueuedDeletes(of: recordName, chunkCount: chunkCount, claimedAs: claim) {
            case .confirmed:
                outstanding.remove(recordName)
            case .superseded:
                skipSupersededDelete(recordName, outstanding: &outstanding)
            case .failed, .unconfirmed:
                continue
            }
        }
        printDebug("drainPendingDeletes done stillPending=\(outstanding.count)")
        return outstanding
    }

    private enum QueuedDeleteOutcome {
        /// Both legs are gone and the queue entry was dropped.
        case confirmed
        /// Both legs are gone, but a newer claim now owns the entry.
        case unconfirmed
        /// A grant was refused: the entry was republished, or is held elsewhere.
        case superseded
        /// A leg failed; the entry stays queued for the next drain.
        case failed
    }

    /// Deletes a queued entry's `EncMedia` record (an absent one counts as done),
    /// then its `chunkCount` chunk records, each leg under its own grant, and
    /// confirms the entry when both are gone.
    private func issueQueuedDeletes(of recordName: String,
                                    chunkCount: Int,
                                    claimedAs claim: CloudKitDeleteClaim) async -> QueuedDeleteOutcome {
        do {
            let issued = try await issueQueuedDelete(of: recordName, claimedAs: claim) {
                do {
                    try await store.delete(recordName: recordName)
                    printDebug("drainPendingDeletes ok recordName=\(recordName)")
                } catch CloudKitMediaStoreError.notFound {
                    printDebug("drainPendingDeletes skip recordName=\(recordName) — already gone from the zone")
                }
            }
            guard issued else { return .superseded }
        } catch {
            printDebug("drainPendingDeletes FAILED recordName=\(recordName) — left queued raw=\(error)")
            return .failed
        }

        if chunkCount > 0 {
            do {
                let issued = try await issueQueuedDelete(of: recordName, claimedAs: claim) {
                    try await chunkStore.delete(mediaRecordName: recordName, chunkCount: chunkCount)
                }
                guard issued else { return .superseded }
                printDebug("drainPendingDeletes chunks ok recordName=\(recordName) chunkCount=\(chunkCount)")
            } catch {
                printDebug("drainPendingDeletes chunks FAILED recordName=\(recordName) chunkCount=\(chunkCount) — left queued raw=\(error)")
                return .failed
            }
        }

        return deleteQueue.confirmDelete(of: recordName, claimedAs: claim) ? .confirmed : .unconfirmed
    }

    /// Runs one server delete for a queued entry, holding the queue's in-flight
    /// grant for its duration so a republish of the name waits for it to finish.
    /// - Returns: false, without running `operation`, when the entry is no longer
    ///   queued under `claim` or another delete of it is already in flight.
    private func issueQueuedDelete(of recordName: String,
                                   claimedAs claim: CloudKitDeleteClaim,
                                   _ operation: () async throws -> Void) async throws -> Bool {
        guard deleteQueue.beginRemoteDelete(of: recordName, claimedAs: claim) else { return false }
        defer { deleteQueue.endRemoteDelete(of: recordName) }
        try await operation()
        return true
    }

    /// A drain refused to act on a snapshotted entry. A republished record is live
    /// again and must not be held back from the change feed; anything still queued
    /// (a newer delete, or one another drain is issuing) stays outstanding.
    private func skipSupersededDelete(_ recordName: String, outstanding: inout Set<String>) {
        if deleteQueue.pending().contains(recordName) {
            printDebug("drainPendingDeletes skip recordName=\(recordName) — still queued under a newer claim or in flight elsewhere")
        } else {
            printDebug("drainPendingDeletes skip recordName=\(recordName) — republished since the snapshot")
            outstanding.remove(recordName)
        }
    }

    // MARK: - Blob residency

    /// The record's ciphertext when this device already holds it, waiting in the
    /// upload queue or current in the blob cache, without fetching anything. Nil
    /// for a record known to be deleted.
    public func residentBlobURL(recordName: String) async -> URL? {
        guard !isKnownDeleted(recordName) else { return nil }
        if let waiting = await uploadQueue.pendingFileURL(recordName: recordName) {
            printDebug("residentBlobURL hit recordName=\(recordName) source=uploadQueue file=\(waiting.lastPathComponent)")
            return waiting
        }
        let expectedTag = changeTags[recordName]
        if let cached = await cache.cachedURL(recordName: recordName, changeTag: expectedTag) {
            printDebug("residentBlobURL hit recordName=\(recordName) source=cache expectedTag=\(expectedTag ?? "nil") file=\(cached.lastPathComponent)")
            return cached
        }
        return nil
    }

    /// Downloads the record's ciphertext into the blob cache, or returns the copy
    /// already there.
    ///
    /// Callers for the same record share ONE fetch, and every one of them is a
    /// first-class waiter: each gets its own progress stream (a late joiner is
    /// first replayed the fraction the download has already reached), and each can
    /// walk away independently. The fetch is cancelled only when the LAST waiter
    /// goes away.
    public func ensureBlobLocal(recordName: String,
                                albumID: String,
                                progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        if isKnownDeleted(recordName) {
            printDebug("ensureBlobLocal FAILED recordName=\(recordName) reason=knownDeletedLocally")
            throw CloudKitMediaStoreError.notFound
        }

        if let resident = await residentBlobURL(recordName: recordName) {
            progress(1.0)
            return resident
        }
        let expectedTag = changeTags[recordName]
        try Task.checkCancellation()

        let waiter = BlobWaiter(progress: progress)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                register(waiter: waiter,
                         continuation: continuation,
                         recordName: recordName,
                         albumID: albumID,
                         expectedTag: expectedTag)
            }
        } onCancel: {
            Task { await self.cancel(waiter: waiter, recordName: recordName) }
        }
    }

    /// Attaches `waiter` to the record's download, starting one if this is the
    /// first interested caller. Runs on the actor, synchronously, from inside the
    /// continuation body.
    private func register(waiter: BlobWaiter,
                          continuation: CheckedContinuation<URL, Error>,
                          recordName: String,
                          albumID: String,
                          expectedTag: String?) {
        guard waiter.attach(continuation) else {
            return
        }
        let download: BlobDownload
        if let existing = downloads[recordName] {
            download = existing
            printDebug("ensureBlobLocal join recordName=\(recordName) waiters=\(existing.waiters.count + 1) atFraction=\(existing.lastFraction) — an identical fetch is already in flight")
        } else {
            download = BlobDownload()
            downloads[recordName] = download
            printDebug("ensureBlobLocal MISS recordName=\(recordName) albumID=\(albumID) expectedTag=\(expectedTag ?? "nil") — downloading from CloudKit")
            download.task = fetchTask(downloadID: download.id,
                                      recordName: recordName,
                                      albumID: albumID,
                                      expectedTag: expectedTag)
        }
        download.waiters.append(waiter)
        if download.lastFraction > 0 {
            waiter.progress(download.lastFraction)
        }
    }

    /// Downloads one record's ciphertext to `destination` — the monolithic
    /// `encBlob` asset, or, for a chunked record, the reassembled ENC3 file
    /// (header bytes + chunks fetched in order reproduce the exact original;
    /// the byte-identical round-trip test is the proof).
    ///
    /// The chunked branch is tried when the record is KNOWN chunked (delta sync
    /// populated `chunkInfo`), and again when the blob fetch reports the asset
    /// missing — the record may be chunked and simply carry no `encBlob`. That
    /// keeps the common monolithic path at zero extra round trips. The blob
    /// fetch also says whether the record carries `encMetadata`, which is kept
    /// for the read's metadata backfill.
    private func downloadCiphertext(recordName: String,
                                    to destination: URL,
                                    progress: @escaping @Sendable (Double) -> Void) async throws {
        if let info = chunkInfo[recordName], info.chunkCount > 0 {
            try await reassembleChunks(recordName: recordName, info: info, to: destination, progress: progress)
            return
        }
        do {
            let fetched = try await store.fetchBlob(recordName: recordName, to: destination, progress: progress)
            recordsCarryingMetadata[recordName] = fetched.carriesMetadata
        } catch CloudKitMediaStoreError.notFound {
            guard let info = try await chunkedBlobInfo(recordName: recordName) else {
                throw CloudKitMediaStoreError.notFound
            }
            try await reassembleChunks(recordName: recordName, info: info, to: destination, progress: progress)
        }
    }

    /// Rebuilds the original ENC3 file from the record's header bytes plus its
    /// chunks, in order. Byte-identical to what the writer produced, so every
    /// existing reader (which sniffs the ENC3 magic) handles the result.
    private func reassembleChunks(recordName: String,
                                  info: ChunkedBlobInfo,
                                  to destination: URL,
                                  progress: @escaping @Sendable (Double) -> Void) async throws {
        let headerData: Data
        if let bytes = info.encHeader {
            headerData = bytes
        } else if let meta = try await store.fetchRecordMetadata(recordName: recordName), let bytes = meta.encHeader {
            headerData = bytes
        } else {
            throw CloudKitMediaStoreError.notFound
        }
        let header = try SeekableEncryptedHeader.decode(headerData)
        let geometry = header.geometry

        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try handle.write(contentsOf: headerData)

        let total = max(1, geometry.chunkCount)
        for index in 0..<geometry.chunkCount {
            try Task.checkCancellation()
            let chunk = try await chunkStore.fetchChunk(mediaRecordName: recordName, index: index)
            let expected = geometry.ciphertextSize(ofChunk: index)
            guard chunk.count == expected else {
                throw SeekableFormatError.chunkSizeMismatch(index: index, expected: expected, got: chunk.count)
            }
            try handle.write(contentsOf: chunk)
            progress(Double(index + 1) / Double(total))
        }
        try handle.synchronize()
        printDebug("reassembleChunks ok recordName=\(recordName) chunks=\(geometry.chunkCount) bytes=\(geometry.totalCiphertextLength)")
    }

    /// Drives one shared fetch. Reports progress and its result back onto the
    /// actor, which fans both out to the download's waiters.
    private func fetchTask(downloadID: UUID,
                           recordName: String,
                           albumID: String,
                           expectedTag: String?) -> Task<Void, Never> {
        let cache = self.cache
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("ckdl-\(recordName)-\(UUID().uuidString)")

        return Task { [weak self] in
            guard let self else { return }
            let result: Result<URL, Error>
            do {
                try await self.downloadCiphertext(recordName: recordName, to: destination) { fraction in
                    Task { await self.report(fraction: fraction, recordName: recordName, downloadID: downloadID) }
                }
                let cachedURL = try await cache.store(recordName: recordName,
                                                      changeTag: expectedTag,
                                                      albumID: albumID,
                                                      from: destination)
                result = .success(cachedURL)
            } catch {
                result = .failure(error)
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                do {
                    try FileManager.default.removeItem(at: destination)
                } catch {
                    Self.printDebug("ensureBlobLocal WARNING recordName=\(recordName) could not remove download temp file=\(destination.lastPathComponent) raw=\(error)")
                }
            }
            await self.finish(downloadID: downloadID, recordName: recordName, result: result)
        }
    }

    /// Fans a progress tick out to every waiter on the download.
    private func report(fraction: Double, recordName: String, downloadID: UUID) {
        guard let download = downloads[recordName], download.id == downloadID else { return }
        guard fraction > download.lastFraction else { return }
        download.lastFraction = fraction
        for waiter in download.waiters {
            waiter.progress(fraction)
        }
    }

    /// Resolves every waiter on the download and retires it.
    private func finish(downloadID: UUID, recordName: String, result: Result<URL, Error>) async {
        guard let download = downloads[recordName], download.id == downloadID else {
            return
        }
        downloads[recordName] = nil

        switch result {
        case .success(let url):
            if isKnownDeleted(recordName) {
                printDebug("ensureBlobLocal FAILED recordName=\(recordName) reason=deletedDuringFetch — evicting the just-fetched copy")
                await cache.evict(recordName: recordName)
                download.waiters.forEach { $0.deliver(.failure(CloudKitMediaStoreError.notFound)) }
                return
            }
            printDebug("ensureBlobLocal ok recordName=\(recordName) source=network waiters=\(download.waiters.count) file=\(url.lastPathComponent)")
            for waiter in download.waiters {
                waiter.progress(1.0)
                waiter.deliver(.success(url))
            }
        case .failure(let error):
            if let stale = await staleCopyWhenUnreachable(recordName: recordName, error: error) {
                printDebug("ensureBlobLocal ok recordName=\(recordName) source=staleCache waiters=\(download.waiters.count) file=\(stale.lastPathComponent) — CloudKit unreachable, raw=\(error)")
                for waiter in download.waiters {
                    waiter.progress(1.0)
                    waiter.deliver(.success(stale))
                }
                return
            }
            printDebug("ensureBlobLocal FAILED recordName=\(recordName) waiters=\(download.waiters.count) raw=\(error)")
            download.waiters.forEach { $0.deliver(.failure(error)) }
        }
    }

    /// The cached ciphertext under any change tag, when a fetch failed only
    /// because CloudKit could not be reached. A tag that moved on since the copy
    /// was cached usually reflects a metadata save; an older copy that still
    /// decrypts beats an error while offline, and the next online read replaces it.
    private func staleCopyWhenUnreachable(recordName: String, error: Error) async -> URL? {
        guard mapCKError(error).isRetryable, !isKnownDeleted(recordName) else { return nil }
        return await cache.cachedURL(recordName: recordName, changeTag: nil)
    }

    /// Releases one waiter. The shared fetch is stopped only once nobody is left
    /// waiting on it, so one view walking away never strands another.
    private func cancel(waiter: BlobWaiter, recordName: String) {
        guard waiter.deliver(.failure(CancellationError())) else { return }
        guard let download = downloads[recordName],
              download.waiters.contains(where: { $0 === waiter }) else { return }
        download.waiters.removeAll { $0 === waiter }
        guard download.waiters.isEmpty else {
            printDebug("ensureBlobLocal waiter cancelled recordName=\(recordName) remainingWaiters=\(download.waiters.count) — download continues")
            return
        }
        printDebug("ensureBlobLocal cancelled recordName=\(recordName) — last waiter went away; cancelling the CloudKit fetch")
        downloads[recordName] = nil
        download.task?.cancel()
    }

    // MARK: - Upload

    /// Puts a capture into the local index and announces it, without touching
    /// CloudKit — the photo becomes visible in the album straight away and the
    /// upload follows behind it (`CloudKitUploader`).
    ///
    /// - Parameter metadataKeyBytes: the key the item's `encMetadata` is sealed
    ///   under, when the caller holds it. Nil reads the album's key from the
    ///   keychain.
    public func registerLocally(_ item: CloudKitMediaUpload, metadataKeyBytes: [UInt8]? = nil) async throws {
        guard let indexStore = indexStore(forAlbumID: item.albumID) else {
            printDebug("registerLocally FAILED recordName=\(item.recordName) albumID=\(item.albumID) — no album on this device has the id")
            throw CloudKitSyncCoordinatorError.unknownAlbum(item.albumID)
        }
        do {
            try await indexStore.upsert([Self.indexEntry(fromUpload: item,
                                                         keyBytes: captureMetadataKeyBytes(for: item, heldKeyBytes: metadataKeyBytes))])
        } catch {
            printDebug("registerLocally indexUpsert FAILED recordName=\(item.recordName) mediaID=\(item.mediaID) raw=\(error)")
            throw error
        }
        bus.didCreate(Self.media(forRecordName: item.mediaID, albumID: item.albumID, mediaType: item.mediaType))
        printDebug("registerLocally ok recordName=\(item.recordName) mediaID=\(item.mediaID)")
    }

    /// - Parameter alreadyVisibleLocally: true when `registerLocally` has already
    ///   indexed and announced this item (the capture path). The index upsert
    ///   still runs — it is idempotent, and the migration path relies on it — but
    ///   the gallery is not told twice about the same photo.
    /// - Parameter cacheInsertion: where the uploaded blob enters the blob
    ///   cache's eviction order.
    /// - Parameter metadataKeyBytes: the key the item's `encMetadata` is sealed
    ///   under, when the caller holds it, as the migration does while the phone
    ///   is locked. With it, the dates and subtype sealed in the record replace
    ///   the index entry's. Nil reads no keychain, so the uploader can drain while the
    ///   phone is locked: the entry is built from the record's plaintext
    ///   fields, and the dates `registerLocally` indexed at capture stay,
    ///   because the index merge keeps an existing entry's dates.
    public func upload(_ item: CloudKitMediaUpload,
                       progress: @escaping @Sendable (Double) -> Void,
                       alreadyVisibleLocally: Bool = false,
                       cacheInsertion: CloudKitBlobCache.Insertion = .warm,
                       metadataKeyBytes: [UInt8]? = nil) async throws -> CloudKitMediaRef {
        printDebug("upload start recordName=\(item.recordName) albumID=\(item.albumID) mediaType=\(item.mediaType) sizeBytes=\(item.sizeBytes)")
        await forgetDeletion(of: item.recordName)
        let ref: CloudKitMediaRef
        do {
            ref = try await store.upload(item, progress: progress)
        } catch {
            printDebug("upload FAILED recordName=\(item.recordName) albumID=\(item.albumID) raw=\(error)")
            throw error
        }

        if isKnownDeleted(item.recordName) {
            printDebug("upload landed after delete recordName=\(item.recordName) — deleting the fresh record and discarding the result")
            let reclaimClaim = deleteQueue.claimDeletion(of: item.recordName, chunkCount: item.chunkCount, queueRemoteDelete: true)
            do {
                try await store.delete(recordName: item.recordName)
                if item.chunkCount > 0 {
                    try await chunkStore.delete(mediaRecordName: item.recordName, chunkCount: item.chunkCount)
                }
                deleteQueue.confirmDelete(of: item.recordName, claimedAs: reclaimClaim)
            } catch {
                printDebug("upload postDeleteReclaim FAILED recordName=\(item.recordName) — left queued raw=\(error)")
            }
            throw CloudKitMediaStoreError.cancelled
        }

        deleteQueue.forgetDeletion(of: ref.recordName)
        return try await recordLanded(item, ref: ref, alreadyVisibleLocally: alreadyVisibleLocally,
                                      cacheInsertion: cacheInsertion, metadataKeyBytes: metadataKeyBytes)
    }

    /// Adopts a record an earlier attempt of this upload already committed — the
    /// app was killed between the save and the queue clearing the item, so the
    /// retry's save conflicts with its own record. Fetches the record by id and
    /// does the post-upload bookkeeping only when its album and size match `item`,
    /// so a conflict on someone else's record is never taken for ours.
    ///
    /// Indexes the item as `upload` does without a key, so it reads no keychain.
    ///
    /// - Throws: `.cancelled` when the item has been deleted on this device since
    ///   the save, as `upload` does for a save that lands after a delete; anything
    ///   the metadata fetch throws.
    public func adoptLandedUpload(_ item: CloudKitMediaUpload,
                                  alreadyVisibleLocally: Bool = false) async throws -> LandedUploadMatch {
        guard let landed = try await store.fetchRecordMetadata(recordName: item.recordName) else {
            printDebug("adoptLandedUpload MISS recordName=\(item.recordName) — no record on the server")
            return .missing
        }
        guard landed.albumID == item.albumID, landed.sizeBytes == item.sizeBytes else {
            printDebug("adoptLandedUpload MISMATCH recordName=\(item.recordName) albumID=\(landed.albumID)/\(item.albumID) sizeBytes=\(landed.sizeBytes)/\(item.sizeBytes)")
            return .notThisItem
        }
        if isKnownDeleted(item.recordName) {
            printDebug("adoptLandedUpload skip recordName=\(item.recordName) — deleted on this device since the save")
            throw CloudKitMediaStoreError.cancelled
        }
        _ = try await recordLanded(item,
                                   ref: CloudKitMediaRef(recordName: item.recordName,
                                                         recordChangeTag: landed.recordChangeTag),
                                   alreadyVisibleLocally: alreadyVisibleLocally,
                                   cacheInsertion: .warm,
                                   metadataKeyBytes: nil)
        printDebug("adoptLandedUpload ok recordName=\(item.recordName)")
        return .adopted
    }

    /// What `adoptLandedUpload` found under the item's record name.
    public enum LandedUploadMatch: Sendable, Equatable {
        /// The record matched and is now recorded locally as uploaded.
        case adopted
        /// The server has no such record.
        case missing
        /// A record is there, but its album or size is not this item's.
        case notThisItem
    }

    /// Whether `recordName` has been deleted on this device this session — the
    /// condition under which `upload` reclaims a record and throws `.cancelled`.
    public func isDeletedOnThisDevice(recordName: String) -> Bool {
        isKnownDeleted(recordName)
    }

    /// Local bookkeeping for a record that is in CloudKit: change tag, chunk
    /// geometry, blob cache, index and sizes.
    private func recordLanded(_ item: CloudKitMediaUpload,
                              ref: CloudKitMediaRef,
                              alreadyVisibleLocally: Bool,
                              cacheInsertion: CloudKitBlobCache.Insertion,
                              metadataKeyBytes: [UInt8]?) async throws -> CloudKitMediaRef {
        if let tag = ref.recordChangeTag { changeTags[ref.recordName] = tag }
        let headerBytes = item.chunkCount > 0
            ? (try? SeekableEncryptedHeader.read(fromFileAt: item.encryptedFileURL))?.bytes
            : nil
        chunkInfo[ref.recordName] = ChunkedBlobInfo(chunkCount: item.chunkCount,
                                                    encHeader: headerBytes,
                                                    keyFingerprint: item.keyFingerprint)
        recordsCarryingMetadata[ref.recordName] = item.encMetadata != nil
        do {
            try await cache.store(recordName: ref.recordName,
                                  changeTag: ref.recordChangeTag,
                                  albumID: item.albumID,
                                  from: item.encryptedFileURL,
                                  insertion: cacheInsertion)
        } catch {
            printDebug("upload WARNING recordName=\(ref.recordName) local cache store failed; blob will be re-downloaded on next read raw=\(error)")
        }

        if let indexStore = indexStore(forAlbumID: item.albumID) {
            // The same fold a delta pass applies, so that pass finds the entry
            // already current when the record comes back through the change feed.
            let (entry, keysSource) = await Self.indexEntryAndSortKeySource(for: item.descriptor, keyBytes: metadataKeyBytes)
            do {
                try await indexStore.apply { entries in
                    var changed = entries.upsert(entry)
                    if keysSource == .encryptedMetadata, entries.replaceSortKeys(with: entry) { changed = true }
                    return changed
                }
            } catch {
                printDebug("upload indexUpsert FAILED recordName=\(ref.recordName) mediaID=\(item.mediaID) — record is in CloudKit but not in the local index raw=\(error)")
                throw error
            }
        } else {
            printDebug("upload indexUpsert skip recordName=\(ref.recordName) albumID=\(item.albumID) — no album on this device has the id; the record is in CloudKit")
        }
        await persistSizes(albumID: item.albumID, updates: [ref.recordName: item.sizeBytes], removals: [])
        printDebug("upload ok recordName=\(ref.recordName) changeTag=\(ref.recordChangeTag ?? "nil")")
        if !alreadyVisibleLocally {
            bus.didCreate(Self.media(forRecordName: item.mediaID, albumID: item.albumID, mediaType: item.mediaType))
        }
        return ref
    }

    // MARK: - Delete

    /// Deletes the record outright, then clears local state.
    ///
    /// The intent is queued durably BEFORE the delete is issued, so the delete is
    /// not lost to being offline or to termination mid-flight — the next sync
    /// drains the queue. That durability is also why a failed delete no longer
    /// aborts the local cleanup: the item leaves this device immediately and the
    /// server copy is reclaimed on a later pass, instead of the user's delete
    /// appearing to do nothing. Until the queue drains, `performSync` refuses to
    /// re-materialize the record from its still-live remote copy.
    ///
    /// - Parameter wasPending: true when the item was still in the upload queue.
    ///   Its record may still be in CloudKit — a save that committed before a
    ///   kill leaves the item queued — so the remote delete is queued and issued
    ///   like any other; an absent record counts as deleted. An upload may also
    ///   land while this delete runs, so the record is marked as known-deleted,
    ///   which `upload` checks after its store call.
    /// - Parameter pendingChunkCount: chunk geometry of an item that was still in
    ///   the upload queue, from its queue entry. A partially-drained chunked
    ///   upload may have committed chunk records even though its `EncMedia` never
    ///   landed, so those are reclaimed here too.
    ///
    /// - Returns: `.confirmed` when the server delete went through (or the record was
    ///   already gone), `.queued` when it is left in the delete queue for a later
    ///   drain.
    @discardableResult
    public func remove(recordName: String, albumID: String, wasPending: Bool = false,
                       pendingChunkCount: Int = 0) async throws -> CloudKitRemoveOutcome {
        printDebug("remove start recordName=\(recordName) albumID=\(albumID) wasPending=\(wasPending)")
        // A pending item is queued too: its save may have landed before the kill
        // that kept it in the upload queue. Deleting an absent record is
        // idempotent, and the drain treats `.notFound` as done.
        let claim = deleteQueue.claimDeletion(of: recordName,
                                              chunkCount: wasPending ? pendingChunkCount : 0,
                                              queueRemoteDelete: true,
                                              holdPastConfirmation: wasPending)
        changeTags[recordName] = nil
        await cache.evict(recordName: recordName)

        if !wasPending {
            // Capture the chunk geometry BEFORE the commit record is deleted —
            // afterwards nobody can say how many chunk records exist. Only videos
            // can be chunked, so photo deletes never pay the fallback fetch.
            let chunkCount = await resolveChunkCount(recordName: recordName)
            chunkInfo[recordName] = nil

            deleteQueue.enqueue(recordName, chunkCount: chunkCount)

            if chunkCount == CloudKitMediaDeleteQueue.unknownChunkCount {
                // Geometry unresolved — defer the entire remote delete to
                // drainPendingDeletes, which resolves against the still-live
                // record.  Deleting the commit record here would make the
                // drain see nil → 0 → monolithic, orphaning every chunk.
                printDebug("remove deferred recordName=\(recordName) — chunk geometry unknown, left for drain")
            } else {
                var commitRecordGone = false
                do {
                    try await store.delete(recordName: recordName)
                    commitRecordGone = true
                    printDebug("remove delete ok recordName=\(recordName)")
                } catch CloudKitMediaStoreError.notFound {
                    commitRecordGone = true
                    printDebug("remove delete skip recordName=\(recordName) — record already absent from the zone")
                } catch {
                    printDebug("remove delete FAILED recordName=\(recordName) albumID=\(albumID) — left queued for the next sync raw=\(error)")
                }
                if commitRecordGone {
                    if chunkCount > 0 {
                        do {
                            try await chunkStore.delete(mediaRecordName: recordName, chunkCount: chunkCount)
                            deleteQueue.confirmDelete(of: recordName, claimedAs: claim)
                        } catch {
                            printDebug("remove chunks FAILED recordName=\(recordName) chunkCount=\(chunkCount) — left queued raw=\(error)")
                        }
                    } else {
                        deleteQueue.confirmDelete(of: recordName, claimedAs: claim)
                    }
                }
            }
        } else {
            let outcome = await issueQueuedDeletes(of: recordName, chunkCount: pendingChunkCount, claimedAs: claim)
            printDebug("remove pending recordName=\(recordName) chunkCount=\(pendingChunkCount) outcome=\(outcome)")
        }

        var entryRemoved = false
        if let indexStore = indexStore(forAlbumID: albumID) {
            do {
                entryRemoved = try await indexStore.removeComponent(recordName: recordName)
            } catch {
                printDebug("remove indexRemove FAILED recordName=\(recordName) — record is deleted in CloudKit but still in the local index raw=\(error)")
                throw error
            }
        } else {
            printDebug("remove indexRemove skip recordName=\(recordName) albumID=\(albumID) — no album on this device has the id")
        }
        if entryRemoved { removeLocalPreview(mediaID: MediaRecordName.mediaID(from: recordName)) }
        await persistSizes(albumID: albumID, updates: [:], removals: [recordName])
        printDebug("remove ok recordName=\(recordName) entryRemoved=\(entryRemoved) stillQueued=\(deleteQueue.pending().count)")

        emitDeletion(mediaID: MediaRecordName.mediaID(from: recordName), albumID: albumID, entryRemoved: entryRemoved)
        return deleteQueue.pending().contains(recordName) ? .queued : .confirmed
    }

    /// Clears local state for a user delete of a component the index places on
    /// iCloud Drive, once the caller has removed its file from the album's linked
    /// folder: the index component, the preview once no component of the media is
    /// left, and its size. It has no record, so nothing is deleted in CloudKit;
    /// the record name is marked deleted all the same, so a migration upload of it
    /// already in flight is deleted when it lands (`upload`).
    ///
    /// - Returns: whether the whole index entry is gone.
    @discardableResult
    public func removeICloudDriveComponent(recordName: String, albumID: String) async throws -> Bool {
        printDebug("removeICloudDrive start recordName=\(recordName) albumID=\(albumID)")
        deleteQueue.claimDeletion(of: recordName, queueRemoteDelete: false)
        var entryRemoved = false
        if let indexStore = indexStore(forAlbumID: albumID) {
            do {
                entryRemoved = try await indexStore.removeComponent(recordName: recordName)
            } catch {
                printDebug("removeICloudDrive indexRemove FAILED recordName=\(recordName) raw=\(error)")
                throw error
            }
        }
        if entryRemoved { removeLocalPreview(mediaID: MediaRecordName.mediaID(from: recordName)) }
        await persistSizes(albumID: albumID, updates: [:], removals: [recordName])
        printDebug("removeICloudDrive ok recordName=\(recordName) entryRemoved=\(entryRemoved)")
        emitDeletion(mediaID: MediaRecordName.mediaID(from: recordName), albumID: albumID, entryRemoved: entryRemoved)
        return entryRemoved
    }

    /// Emit a delete when the whole item is gone, otherwise a refresh so the
    /// gallery re-reads the still-present item rather than dropping it.
    private func emitDeletion(mediaID: String, albumID: String, entryRemoved: Bool) {
        let media = Self.media(forRecordName: mediaID, albumID: albumID, mediaType: .unknown)
        if entryRemoved {
            bus.didDelete([media])
        } else {
            bus.didCreate(media)
        }
    }

    /// Whether the record's ciphertext is resident in the blob cache right now.
    /// Used by the flight check to assert that a cancelled download really stopped
    /// — a timing-free statement of it, unlike watching the clock on a fast link.
    public func isBlobCached(recordName: String) async -> Bool {
        await cache.cachedURL(recordName: recordName, changeTag: changeTags[recordName]) != nil
    }

    public func evict(recordName: String) async throws {
        printDebug("evict start recordName=\(recordName)")
        await cache.evict(recordName: recordName)
    }

    // MARK: - Residency

    /// Bytes the record occupies in CloudKit.
    ///
    /// The size sidecar answers offline and instantly. Delta sync fills it, and so
    /// does any geometry lookup on the same record, so only a record neither has
    /// touched pays a single metadata fetch — whose size is then banked in turn. An
    /// unreachable server yields `nil` rather than an error: an unknown size is a
    /// blank row, not a failed screen. For a component the index places on iCloud
    /// Drive the sidecar holds the file's size, not a record's, so it is not asked.
    public func remoteBytes(recordName: String, albumID: String) async -> Int64? {
        let onICloudDrive = await indexStore(forAlbumID: albumID)?.current()?.entries
            .hasICloudDriveComponent(recordName: recordName) ?? false
        if !onICloudDrive,
           let known = await albumManager.sizeSidecar(forAlbumID: albumID)?.bytes(forRecordName: recordName) {
            return known
        }
        return try? await fetchAndBankMetadata(recordName: recordName)?.sizeBytes
    }

    /// Bytes of the record resident in the blob cache right now, counting the ENC3
    /// chunks of a chunked blob rather than the monolithic asset it does not have.
    /// `nil` when nothing is cached — distinct from `0`, which would claim an
    /// empty local copy exists.
    public func cachedBytes(recordName: String) async -> Int64? {
        let expectedTag = changeTags[recordName]
        if let info = chunkInfo[recordName], info.chunkCount > 0 {
            var total: Int64 = 0
            var found = false
            for index in 0..<info.chunkCount {
                let chunkName = ChunkedBlobSchema.chunkRecordName(mediaRecordName: recordName, index: index)
                guard let bytes = await cache.cachedSize(recordName: chunkName, changeTag: expectedTag) else { continue }
                total += bytes
                found = true
            }
            if found { return total }
        }
        return await cache.cachedSize(recordName: recordName, changeTag: expectedTag)
    }

    /// The on-disk ciphertext for a record, when this device holds one: the cached
    /// blob, or a capture still waiting in the upload queue. `nil` for a chunked
    /// blob, whose bytes are many files and never one readable ENC3 stream.
    public func localCiphertextURL(recordName: String) async -> URL? {
        if let waiting = await uploadQueue.pendingFileURL(recordName: recordName) { return waiting }
        if let info = chunkInfo[recordName], info.chunkCount > 0 { return nil }
        return await cache.cachedURL(recordName: recordName, changeTag: changeTags[recordName])
    }

    /// Drops every local copy of a record — the monolithic blob and, for a chunked
    /// one, each of its cached chunks. The CloudKit records are untouched, so the
    /// next play re-downloads.
    public func evictLocalCopy(recordName: String) async throws {
        printDebug("evictLocalCopy start recordName=\(recordName)")
        var names = [recordName]
        if let info = chunkInfo[recordName], info.chunkCount > 0 {
            names += (0..<info.chunkCount).map {
                ChunkedBlobSchema.chunkRecordName(mediaRecordName: recordName, index: $0)
            }
        }
        await cache.evict(recordNames: names)
    }

    public func evictAll(olderThan date: Date) async throws {
        printDebug("evictAll start olderThan=\(date)")
        await cache.evictAll(olderThan: date)
    }

    // MARK: - Push

    public func startObserving() async {
        guard await store.accountAvailable() else {
            printDebug("startObserving skip reason=accountUnavailable — no push subscription registered")
            return
        }
        do {
            try await store.registerZoneSubscription()
            printDebug("startObserving ok zone subscription registered")
        } catch {
            printDebug("startObserving FAILED zone subscription not registered; push-driven sync is off until the next sync retries raw=\(error)")
        }
    }

    public func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async {
        printDebug("handleRemoteNotification start userInfoKeys=\(userInfo.keys.count)")
        do {
            try await sync()
            printDebug("handleRemoteNotification ok")
        } catch {
            printDebug("handleRemoteNotification FAILED raw=\(error)")
        }
    }

    // MARK: - Mapping helpers

    /// Maps one CloudKit component record to a single-component index entry.
    /// Source-specific (CloudKit -> entry), so it stays here rather than on the
    /// shared algebra — but it feeds the shared `upsert`. The component's
    /// location is `.cloudKit`, so upserting it moves a component the index held
    /// on iCloud Drive to CloudKit while the entry keeps its date. `internal` for
    /// the disk/cloud index-equivalence test.
    static func indexEntry(from meta: CloudKitMediaMetadata, keyBytes: [UInt8]?) async -> MediaIndexEntry {
        await indexEntry(for: meta.descriptor, keyBytes: keyBytes)
    }

    /// `indexEntry(from:keyBytes:)`, and where the resolver read its keys from.
    private static func indexEntryAndSortKeySource(from meta: CloudKitMediaMetadata,
                                                   keyBytes: [UInt8]?) async -> (MediaIndexEntry, MediaSortKeys.Source) {
        await indexEntryAndSortKeySource(for: meta.descriptor, keyBytes: keyBytes)
    }

    private static func indexEntry(fromUpload item: CloudKitMediaUpload, keyBytes: [UInt8]?) async -> MediaIndexEntry {
        await indexEntry(for: item.descriptor, keyBytes: keyBytes)
    }

    /// The entry's keys come from the standard resolver, given the record and no
    /// file, so no blob is read. The metadata sealed in the record's
    /// `encMetadata` under `keyBytes` supplies the dates and subtype; a record
    /// without the field, or sealed under another key, falls through to its
    /// plaintext `createdAt`, which stamps both "Date Added" and "Date Taken",
    /// with the subtype from the component type. A Live Photo's components
    /// collapse to a still in `MediaIndexEntry.merged`.
    private static func indexEntry(for descriptor: CloudKitMediaRecordDescriptor,
                                   keyBytes: [UInt8]?) async -> MediaIndexEntry {
        await indexEntryAndSortKeySource(for: descriptor, keyBytes: keyBytes).0
    }

    private static func indexEntryAndSortKeySource(for descriptor: CloudKitMediaRecordDescriptor,
                                                   keyBytes: [UInt8]?) async -> (MediaIndexEntry, MediaSortKeys.Source) {
        let request = MediaSortKeyRequest(mediaID: descriptor.mediaID,
                                          componentType: descriptor.mediaType,
                                          record: descriptor)
        let keys = await MediaSortKeyResolver.standard(keyBytes: keyBytes).sortKeys(for: request)
        let entry = MediaIndexEntry(id: descriptor.mediaID,
                                    hasPhotoComponent: descriptor.mediaType == .photo,
                                    hasVideoComponent: descriptor.mediaType == .video,
                                    keys: keys)
        return (entry, keys.source)
    }

    /// A lightweight `EncryptedMedia` carrying just the id/type so the gallery can
    /// react through the same `FileOperationBus` it uses for local file ops. The
    /// URL is synthetic — consumers key on `id`.
    private static func media(forRecordName recordName: String,
                              albumID: String,
                              mediaType: MediaType) -> EncryptedMedia {
        let url = URL(fileURLWithPath: "/cloudkit/\(albumID)/\(recordName)")
        return EncryptedMedia(source: url, mediaType: mediaType, id: recordName)
    }
}

/// Whether `CloudKitSyncCoordinator.remove` deleted the record on the server or left
/// the delete queued for a later drain.
public enum CloudKitRemoveOutcome: Equatable, Sendable {
    case confirmed
    case queued
}

/// The coordinator's `AlbumManaging`, swappable from outside the actor.
private final class AlbumManagerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var albumManager: AlbumManaging

    init(_ albumManager: AlbumManaging) {
        self.albumManager = albumManager
    }

    func get() -> AlbumManaging {
        lock.withLock { albumManager }
    }

    func set(_ albumManager: AlbumManaging) {
        lock.withLock { self.albumManager = albumManager }
    }
}
