//  Created by Alexander Freas on 17.07.24.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

public actor InteractableMediaFileAccess: FileAccess {
    public init() {
    }

    /// The single per-album backend, chosen in `configure(for:)`. A `.cloudKit`
    /// album gets a `CloudKitFileAccess`; everything else gets a `DiskMediaBackend`.
    /// The facade talks to it only through `MediaBackend` — no `if cloudKit { … }`
    /// branching across the I/O methods.
    private var backend: (any MediaBackend)?
    private var album: Album?
    private var albumManager: AlbumManaging?

    // MARK: - Media Index state

    /// Kept for the disk-only `undownloadedMediaCount` scan and the `sourceURL`
    /// fallback; the media index itself is owned and cached by the backend.
    private var directoryModel: DataStorageModel?

    public init(for album: Album, albumManager: AlbumManaging) async {
        await configure(for: album, albumManager: albumManager)
    }

    /// A facade for the viewer showing files opened from outside the app
    /// (`OpenedMediaStager`). It belongs to no album; reads resolve each file's
    /// key by proof. Never `configure` it.
    public init(readingOpenedFilesWith keyManager: KeyManager) {
        self.backend = DiskMediaBackend(readingOpenedFilesWith: keyManager)
    }

    public func configure(for album: Album, albumManager: AlbumManaging) async {
        let albumChanged = self.album?.id != album.id
        self.album = album
        self.albumManager = albumManager
        self.directoryModel = albumManager.storageModel(for: album)

        if albumChanged || backend == nil {
            if album.storageOption == .cloudKit {
                let cloud = await CloudKitFileAccess(album: album, albumManager: albumManager)
                self.backend = cloud
                Task { await cloud.start() }
            } else {
                let disk = DiskMediaBackend()
                await disk.configure(for: album, albumManager: albumManager)
                self.backend = disk
            }
        } else {
            await backend?.configure(for: album, albumManager: albumManager)
        }
    }

    /// Throwing accessor for the configured backend. In practice `configure(...)`
    /// always runs before any I/O; this guards the parameterless-`init()` edge.
    private func requireBackend() throws -> any MediaBackend {
        guard let backend else { throw FileAccessError.missingDirectoryModel }
        return backend
    }

    // MARK: - Backend delegation (the `MediaBackend` surface)

    public func enumerateMedia<T>() async -> [InteractableMedia<T>] where T: MediaDescribing {
        await backend?.enumerateMedia() ?? []
    }

    public func enumerateMediaWithMetadata(
        sortBy sortOption: MediaSortOption = .dateAdded(ascending: false),
        filterBy filterOptions: MediaFilterOptions = .all
    ) async -> [MediaWithMetadata<InteractableMedia<EncryptedMedia>>] {
        await backend?.enumerateMediaWithMetadata(sortBy: sortOption, filterBy: filterOptions) ?? []
    }

    /// Facade-level, permission-gated cover resolution. The backend-level
    /// `loadLeadingThumbnail(coverImageId:)` does the actual fetch; this method
    /// owns the purchase-permission loop, which is not a backend concern.
    public func loadLeadingThumbnail(purchasedPermissions: (any PurchasedPermissionManaging)?) async throws -> PlatformImage? {
        guard let album, let albumManager else { return nil }
        guard let purchasedPermissions else { return nil }
        if albumManager.isAlbumCoverImageDisabled(album: album) {
            return nil
        }

        if let coverImageId = albumManager.getAlbumCoverImageId(album: album) {
            return try await requireBackend().loadLeadingThumbnail(coverImageId: coverImageId)
        }

        // Newest first by encryption date, as the gallery orders it. The
        // permission check counts back from the newest item, so the first item
        // the plan allows is found from the count alone.
        let order = MediaSortOption.dateAdded(ascending: false)
        let candidates: [InteractableMedia<EncryptedMedia>]
        let totalCount: Int
        let firstAllowed: Int
        if await backend?.mediaIndex() != nil {
            totalCount = await mediaPage(sortBy: order, filterBy: .all, offset: 0, pageSize: 0).totalCount
            guard let first = Self.firstAllowedCoverOffset(totalCount: totalCount, purchasedPermissions: purchasedPermissions) else {
                return nil
            }
            firstAllowed = first
            candidates = await mediaPage(sortBy: order, filterBy: .all, offset: first,
                                         pageSize: Self.maxCoverCandidates).media
        } else {
            let media = await enumerateMediaWithMetadata(sortBy: order).map(\.media)
            totalCount = media.count
            guard let first = Self.firstAllowedCoverOffset(totalCount: totalCount, purchasedPermissions: purchasedPermissions) else {
                return nil
            }
            firstAllowed = first
            candidates = Array(media[first...].prefix(Self.maxCoverCandidates))
        }

        for (position, targetMedia) in candidates.enumerated() {
            try Task.checkCancellation()
            let accessCount = Double(totalCount - (firstAllowed + position))
            guard purchasedPermissions.isAllowedAccess(feature: .accessPhoto(count: accessCount)) else { continue }
            do {
                let cleartextPreview = try await loadMediaPreview(for: targetMedia)
                guard let previewData = cleartextPreview.thumbnailMedia.data,
                      let thumbnail = PlatformImage(data: previewData) else {
                    continue
                }
                return thumbnail
            } catch {
                if error is CancellationError { throw error }
                continue
            }
        }

        return nil
    }

    /// How many of an album's newest items are tried as its default cover before
    /// it shows none, so an album whose newest records are gone never walks itself.
    static let maxCoverCandidates = 3

    /// The offset, newest first, of the first item the plan allows: the item at
    /// `offset` is allowed when an album of `totalCount - offset` photos is.
    /// Nil when the album is empty or no item is allowed.
    static func firstAllowedCoverOffset(totalCount: Int,
                                        purchasedPermissions: any PurchasedPermissionManaging) -> Int? {
        (0..<totalCount).first { offset in
            purchasedPermissions.isAllowedAccess(feature: .accessPhoto(count: Double(totalCount - offset)))
        }
    }

    /// Backend-level cover resolution (also part of `FileReader`). Delegates
    /// straight through to the configured backend.
    public func loadLeadingThumbnail(coverImageId: String?) async throws -> PlatformImage? {
        try await requireBackend().loadLeadingThumbnail(coverImageId: coverImageId)
    }

    public func loadMediaPreview<T>(for media: InteractableMedia<T>) async throws -> PreviewModel where T: MediaDescribing {
        try await requireBackend().loadMediaPreview(for: media)
    }

    public func loadMediaToURLs(
        media: InteractableMedia<EncryptedMedia>,
        progress: @escaping (FileLoadingStatus) -> Void) async throws -> [URL] {
        try await requireBackend().loadMediaToURLs(media: media, progress: progress)
    }

    public func loadMedia<T>(media: InteractableMedia<T>, progress: @escaping (FileLoadingStatus) -> Void) async throws -> InteractableMedia<CleartextMedia> where T: MediaDescribing {
        try await requireBackend().loadMedia(media: media, progress: progress)
    }

    public func storageDetails(for media: InteractableMedia<EncryptedMedia>) async -> MediaStorageDetails? {
        await backend?.storageDetails(for: media) ?? nil
    }

    public func evictLocalCopy(for media: InteractableMedia<EncryptedMedia>) async throws {
        try await requireBackend().evictLocalCopy(for: media)
    }

    public func loadMetadata(for media: InteractableMedia<EncryptedMedia>) async throws -> EncryptedFileMetadata? {
        try await requireBackend().loadMetadata(for: media)
    }

    public func streamingPlayback(for media: InteractableMedia<EncryptedMedia>,
                                  progress: @escaping @Sendable (Double) -> Void) async throws -> StreamingPlayback? {
        try await requireBackend().streamingPlayback(for: media, progress: progress)
    }

    public func save(media: InteractableMedia<CleartextMedia>, metadata: EncryptedFileMetadata?, progress: @escaping (Double) -> Void) async throws -> InteractableMedia<EncryptedMedia>? {
        try await requireBackend().save(media: media, metadata: metadata, progress: progress)
    }

    public func copy(media: InteractableMedia<EncryptedMedia>) async throws {
        try await requireBackend().copy(media: media)
    }

    public func move(media: InteractableMedia<EncryptedMedia>, progress: ((FileLoadingStatus) -> Void)? = nil) async throws {
        try await requireBackend().move(media: media, progress: progress)
    }

    /// Deletes `media`, then falls the album back to its default cover if one of
    /// the deleted items was its cover.
    public func delete(media: [InteractableMedia<EncryptedMedia>]) async throws {
        try await requireBackend().delete(media: media)
        guard let album, let albumManager else { return }
        for item in media {
            albumManager.resetAlbumCover(album: album, ifItIs: item.id)
        }
    }

    public func deleteAllMedia() async throws {
        if let backend {
            try await backend.deleteAllMedia()
        } else {
            try await DiskFileAccess().deleteAllMedia()
        }
    }

    public func discardAllMediaForErase() async throws {
        if let backend {
            try await backend.discardAllMediaForErase()
        } else {
            try await DiskFileAccess().deleteAllMedia()
        }
    }

    public func setKeyUUIDForExistingFiles() async throws {
        try await requireBackend().setKeyUUIDForExistingFiles()
    }

    public func totalStoredMediaCount() async -> Int {
        await backend?.totalStoredMediaCount() ?? 0
    }

    public func sourceURL(id: String, type: MediaType) async -> URL {
        if let backend {
            return await backend.sourceURL(id: id, type: type)
        }
        return directoryModel?.driveURLForMedia(withID: id, type: type) ?? URL(fileURLWithPath: "/dev/null")
    }

    /// `MediaBackend.mediaIndex` on the facade reads straight through to the
    /// configured backend, which owns the index.
    public func mediaIndex() async -> MediaIndex? {
        await backend?.mediaIndex()
    }

    /// `MediaBackend.reconcile` on the facade is the same operation as
    /// `reconcileIndex` — forward to the backend, which syncs its store and
    /// refreshes its own cache.
    @discardableResult
    public func reconcile(
        onProgress: (@Sendable (_ filesRead: Int, _ totalFiles: Int) async -> Void)? = nil
    ) async -> MediaReconcileOutcome {
        await reconcileIndex(onProgress: onProgress)
    }

    // MARK: - Media Index

    /// Rebuilds the index from scratch by reconciling against an empty index —
    /// every file on disk is treated as new and has its metadata read. Used by
    /// the startup migration.
    /// - Parameter onProgress: Optional `(filesRead, totalFiles)` callback for
    ///   reporting how far the rebuild has progressed.
    @discardableResult
    public func rebuildIndex(
        onProgress: (@Sendable (_ filesRead: Int, _ totalFiles: Int) async -> Void)? = nil
    ) async -> MediaIndex {
        await reconcileIndex(onProgress: onProgress)
        return await backend?.mediaIndex() ?? MediaIndex(entries: [])
    }

    /// Brings the index in sync with the album's backing store. The per-backend
    /// mechanics (disk scan vs. CloudKit delta sync) and the cache refresh both
    /// live in `MediaBackend.reconcile` now — the facade just forwards.
    /// - Parameter onProgress: Optional `(filesRead, totalFiles)` callback that
    ///   fires while a disk backend reads metadata for added/modified files
    ///   (ignored by the CloudKit backend).
    /// - Returns: the backend's outcome; `.unchanged` before `configure(for:)`.
    @discardableResult
    public func reconcileIndex(
        onProgress: (@Sendable (_ filesRead: Int, _ totalFiles: Int) async -> Void)? = nil
    ) async -> MediaReconcileOutcome {
        /* begin fault injection hook */
        let delayMs = MediaIndexTestHooks.reconcileDelayMs
        if delayMs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
        }
        /* end fault injection hook */
        return await backend?.reconcile(onProgress: onProgress) ?? .unchanged
    }

    /// Forwards to the configured backend; `false` before `configure(for:)`.
    public var indexSyncIsNetworkBound: Bool {
        get async { await backend?.indexSyncIsNetworkBound ?? false }
    }

    /// Produces a page of media from the index. Pure in-memory work: filter and
    /// sort the backend's index entries, then materialize the slice into
    /// `InteractableMedia` without touching the filesystem or decrypting anything.
    /// Returns an empty page if no index has been built yet — `reconcileIndex()`
    /// will build one.
    public func mediaPage(
        sortBy sortOption: MediaSortOption,
        filterBy filterOptions: MediaFilterOptions,
        offset: Int,
        pageSize: Int
    ) async -> MediaPageResult {
        guard let index = await backend?.mediaIndex() else {
            return MediaPageResult(media: [], totalCount: 0, nextOffset: 0)
        }
        /* begin fault injection hook */
        let delayMs = MediaIndexTestHooks.pageLoadDelayMs
        if delayMs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
        }
        /* end fault injection hook */
        let sorted = index.sortedFilteredEntries(sortBy: sortOption, filterBy: filterOptions)
        let start = max(0, min(offset, sorted.count))
        let limit = max(0, pageSize)
        var media: [InteractableMedia<EncryptedMedia>] = []
        var cursor = start
        while media.count < limit, cursor < sorted.count {
            if let item = await materialize(sorted[cursor]) {
                media.append(item)
            }
            cursor += 1
        }
        return MediaPageResult(media: media, totalCount: sorted.count, nextOffset: cursor)
    }

    // MARK: - Media Index helpers

    /// Builds an `InteractableMedia` for an index entry by reconstructing its
    /// file URLs — no filesystem read, no decryption. The per-backend URL scheme
    /// (`id.ext` for disk, `id#type` blob-cache path for CloudKit) comes from the
    /// backend's `sourceURL`, so the facade does not type-check the backend.
    private func materialize(_ entry: MediaIndexEntry) async -> InteractableMedia<EncryptedMedia>? {
        /* begin fault injection hook */
        let stride = MediaIndexTestHooks.failMaterializeStride
        if stride > 0, abs(entry.id.hashValue) % stride == 0 {
            return nil
        }
        /* end fault injection hook */
        guard let backend else { return nil }
        var underlying: [EncryptedMedia] = []
        if entry.hasPhotoComponent {
            let url = await backend.sourceURL(id: entry.id, type: .photo)
            underlying.append(EncryptedMedia(source: .url(url), mediaType: .photo, id: entry.id))
        }
        if entry.hasVideoComponent {
            let url = await backend.sourceURL(id: entry.id, type: .video)
            underlying.append(EncryptedMedia(source: .url(url), mediaType: .video, id: entry.id))
        }
        guard !underlying.isEmpty else { return nil }
        return try? InteractableMedia(underlyingMedia: underlying)
    }

    /// Media file URLs currently on disk, grouped by media id, from a cheap
    /// directory listing. The modification date is prefetched so the reconcile's
    /// in-place-edit check reads it from cache rather than issuing a fresh
    /// `stat` per file, and so is the iCloud download status, which
    /// `undownloadedMediaCount` reads.
    ///
    /// iCloud placeholder stubs (`.<id>.<encext>.icloud`) ARE included here
    /// even though their last path extension is `icloud`: the enumerator
    /// matches on the middle extension (see
    /// `DataStorageModel.enumeratorForStorageDirectory`).
    private func currentMediaURLsByID() -> [String: [URL]] {
        guard let directoryModel else { return [:] }
        let urls = directoryModel.enumeratorForStorageDirectory(
            resourceKeys: iCloudFileStatusUtil.resourceKeys(forListing: directoryModel.baseURL)
                .union([.contentModificationDateKey]),
            fileExtensionFilter: [
                MediaType.photo.encryptedFileExtension,
                MediaType.video.encryptedFileExtension
            ]
        )
        var grouped: [String: [URL]] = [:]
        for url in urls {
            guard let id = EncryptedMedia(source: .url(url), generateID: false)?.id else { continue }
            grouped[id, default: []].append(url)
        }
        return grouped
    }

    /// Number of media items in the album whose bytes are not all on this
    /// device, counting unique media ids across the whole album, independent of
    /// which pages the gallery has loaded.
    ///
    /// Judged by each file's iCloud download status (`UndownloadedFiles`), read
    /// from the values the listing prefetched: an evicted file on macOS 14+ and
    /// iOS 27 keeps its real name, so its name says nothing. A `.icloud` brick,
    /// the form older systems give an evicted file, is a file whose bytes are
    /// elsewhere by definition and is counted too.
    public func undownloadedMediaCount() -> Int {
        let needsDownload = UndownloadedFiles.needsDownload
        return currentMediaURLsByID().values.reduce(into: 0) { count, urls in
            if urls.contains(where: { $0.pathExtension == "icloud" || needsDownload($0) }) {
                count += 1
            }
        }
    }

    // MARK: - Test hooks

    /// Test-only: exposes the backend chosen by `configure(for:)` so a test can
    /// assert which `MediaBackend` an album's storage option selects, and that
    /// exactly one is constructed.
    internal func _testBackend() -> (any MediaBackend)? {
        backend
    }

    /// Test-only: injects a backend (e.g. a `MediaBackendMock`) so the facade's
    /// index/paging layer can be exercised without a real disk or CloudKit account.
    /// Passing `album` binds it too, so a later `configure(for:)` with the same
    /// album keeps the injected backend instead of building a real one.
    internal func _testSetBackend(_ backend: any MediaBackend, album: Album? = nil) {
        self.backend = backend
        if let album {
            self.album = album
        }
    }
}


