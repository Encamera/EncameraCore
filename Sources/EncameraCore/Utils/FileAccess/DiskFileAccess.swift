//
//  iCloudFilesManager.swift
//  Encamera
//
//  Created by Alexander Freas on 25.11.21.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif
import Combine
import AVFoundation



/// Thread-safe wrapper for caching PreviewModel in NSCache.
private final class PreviewModelWrapper: NSObject {
    let preview: PreviewModel
    init(_ preview: PreviewModel) { self.preview = preview }
}

public actor DiskFileAccess: DebugPrintable {

    /// Limits concurrent preview generation to avoid memory spikes from accumulated decrypted data.
    private static let previewSemaphore = AsyncSemaphore(value: 5)

    /// Whether a preview's source file is an iCloud Drive placeholder. Reads
    /// resource values only. Tests replace it to stand a local file in for one.
    @TaskLocal static var previewSourceNeedsDownload: @Sendable (URL) -> Bool = {
        iCloudFileStatusUtil.needsDownload(url: $0)
    }

    /// In-memory cache for decrypted preview thumbnails. NSCache is thread-safe,
    /// so it can be accessed outside actor isolation. Auto-evicts under memory pressure.
    private static let previewCache: NSCache<NSString, PreviewModelWrapper> = {
        let cache = NSCache<NSString, PreviewModelWrapper>()
        cache.countLimit = 200
        return cache
    }()

    var key: PrivateKey?

    /// Per-process discovery memo: media id → resolved key uuid. The stamp is
    /// the durable cache for local files, but iCloud files never get stamped,
    /// so without this every open of an unstamped iCloud file would re-run
    /// the full discovery sweep. Process-lifetime only and unbounded on
    /// purpose: ~50 bytes/entry is low single-digit MBs even at 100k items,
    /// so no LRU machinery is warranted.
    private var discoveredKeyMemo: [String: UUID] = [:]

    /// Short-lived snapshot of the key library, so sweeping an album costs one
    /// keychain query rather than one per image.
    ///
    /// The TTL bounds staleness the app cannot see coming: the key library also
    /// changes from OUTSIDE this process — iCloud Keychain sync adds and
    /// tombstones items with no local call to hook, which is precisely what the
    /// two-device suites exercise — so no set of local invalidation points is
    /// complete on its own.
    ///
    /// The one change that must NOT wait out the TTL is a key being added to fix
    /// exactly the media being looked at: the user types a phrase and
    /// expects the album to open. That posts `.keyLibraryDidGrow`, which bumps
    /// `storedKeysGeneration` below and retires every outstanding snapshot at
    /// once, so the re-enumerate that follows always reads the grown library.
    private var storedKeysSnapshot: (keys: [PrivateKey], readAt: Date, generation: UInt64)?

    /// Long enough to collapse one album sweep (~100ms for 120 images), short
    /// enough that a key arriving over iCloud shows up effectively immediately.
    ///
    /// Settable so tests that assert on keychain call counts can zero it and go
    /// on measuring what they were written to measure, rather than being
    /// silently weakened into passing by the cache.
    static var storedKeysSnapshotTTL: TimeInterval = 1.0

    /// Bumped on `.keyLibraryDidGrow`; a snapshot from an older generation is
    /// never reused. Static and observed once for the process, so this works for
    /// every `DiskFileAccess` instance without per-instance wiring.
    private static let storedKeysGenerationLock = NSLock()
    nonisolated(unsafe) private static var storedKeysGenerationValue: UInt64 = 0
    private static var storedKeysGeneration: UInt64 {
        storedKeysGenerationLock.lock()
        defer { storedKeysGenerationLock.unlock() }
        return storedKeysGenerationValue
    }
    private static let keyLibraryGrowthObserver: Void = {
        NotificationCenter.default.addObserver(
            forName: .keyLibraryDidGrow, object: nil, queue: nil
        ) { _ in
            storedKeysGenerationLock.lock()
            storedKeysGenerationValue &+= 1
            storedKeysGenerationLock.unlock()
        }
    }()

    /// The key library, re-reading it only once per `storedKeysSnapshotTTL` and
    /// never across a `.keyLibraryDidGrow`.
    private func currentStoredKeys(_ keyManager: KeyManager) -> [PrivateKey] {
        _ = Self.keyLibraryGrowthObserver
        let generation = Self.storedKeysGeneration
        if let snapshot = storedKeysSnapshot,
           snapshot.generation == generation,
           Date().timeIntervalSince(snapshot.readAt) < Self.storedKeysSnapshotTTL {
            return snapshot.keys
        }
        let keys = (try? keyManager.storedKeys()) ?? []
        storedKeysSnapshot = (keys, Date(), generation)
        return keys
    }

    private var cancellables = Set<AnyCancellable>()
    private var album: Album?
    public var directoryModel: DataStorageModel?
    private var keyManager: KeyManager?
    private var albumManager: AlbumManaging?

    public init() {

    }

    public init(for album: Album, albumManager: AlbumManaging) async {
        await configure(for: album, albumManager: albumManager)
    }

    /// An instance that only reads file metadata with `key`, for callers that hold
    /// an album's key but no directory to configure.
    init(key: PrivateKey) {
        self.key = key
    }

    /// An instance that makes previews into `directoryModel`'s preview location
    /// for files `key` encrypted, with no album to configure. `keyManager`
    /// resolves a file's key as an open does; `key` is the fallback and the key
    /// a preview of cleartext is saved under.
    init(key: PrivateKey, keyManager: KeyManager, directoryModel: DataStorageModel) {
        self.key = key
        self.keyManager = keyManager
        self.directoryModel = directoryModel
    }

    /// An instance that only reads files handed in from outside the app. It has
    /// no album, no directory and no fallback key: every open resolves its key
    /// by proof, a file no held key opens fails, and nothing is written next to
    /// the source (no preview, no key stamp).
    init(readingOpenedFilesWith keyManager: KeyManager) {
        self.keyManager = keyManager
    }

    public func configure(for album: Album, albumManager: AlbumManaging) async {
        self.key = album.key
        self.album = album
        self.keyManager = albumManager.keyManager
        self.albumManager = albumManager
        let storageModel = albumManager.storageModel(for: album)
        self.directoryModel = storageModel
        // A screen can still hold a local album after its move to CloudKit finished,
        // and re-creating the drained directory would list an empty duplicate album.
        if storageModel?.isDrainedSourceOfCloudKitMove != true {
            try? self.directoryModel?.initializeDirectories()
        }
    }

    public func enumerateMedia<T : MediaDescribing>() async -> [T] {
        guard let directoryModel = directoryModel else {
            return []
        }

        let urls: [URL] = directoryModel.enumeratorForStorageDirectory(
            resourceKeys: Self.enumerationResourceKeys,
            fileExtensionFilter: Self.mediaFileExtensionFilter
        )

        return Self.sortedMediaURLs(urls).compactMap { itemURL in
            T(source: .url(itemURL), generateID: false)
        }
    }

    /// Enumerates all encrypted media files across all albums in both local and iCloud storage
    /// This is like running a `find` command at the base storage directories
    public func enumerateAllMedia<T: MediaDescribing>() async -> [T] {
        var allURLs: [URL] = []

        allURLs.append(contentsOf: LocalStorageModel.enumeratorForStorageDirectory(
            at: LocalStorageModel.albumsURL,
            resourceKeys: Self.enumerationResourceKeys,
            fileExtensionFilter: Self.mediaFileExtensionFilter
        ))
        allURLs.append(contentsOf: LocalStorageModel.enumeratorForStorageDirectory(
            at: LocalStorageModel.rootURL,
            resourceKeys: Self.enumerationResourceKeys,
            fileExtensionFilter: Self.mediaFileExtensionFilter
        ))

        if case .available = DataStorageAvailabilityUtil.isStorageTypeAvailable(type: .icloud) {
            allURLs.append(contentsOf: iCloudStorageModel.enumeratorForStorageDirectory(
                at: iCloudStorageModel.albumsURL,
                resourceKeys: Self.enumerationResourceKeys,
                fileExtensionFilter: Self.mediaFileExtensionFilter
            ))
            allURLs.append(contentsOf: iCloudStorageModel.enumeratorForStorageDirectory(
                at: iCloudStorageModel.rootURL,
                resourceKeys: Self.enumerationResourceKeys,
                fileExtensionFilter: Self.mediaFileExtensionFilter
            ))
        }

        return Self.sortedMediaURLs(allURLs).compactMap { itemURL in
            T(source: .url(itemURL), generateID: false)
        }
    }

    // MARK: - Media URL Sorting

    /// Resource keys prefetched by `contentsOfDirectory` so `sortedMediaURLs`
    /// can read creation dates from cache instead of issuing fresh `stat` calls.
    private static let enumerationResourceKeys = Set<URLResourceKey>([.nameKey, .isDirectoryKey, .creationDateKey])

    private static let mediaFileExtensionFilter = [
        MediaType.photo.encryptedFileExtension,
        MediaType.video.encryptedFileExtension
    ]

    /// Pre-fetched per-file info, read once so the sort comparator never
    /// re-touches the filesystem.
    private struct SortableMediaURL {
        let url: URL
        let creationDate: Date
        let isPhoto: Bool
        let name: String
    }

    /// Sorts media URLs newest-first. Reads each URL's creation date exactly
    /// once — the value is already prefetched by `contentsOfDirectory` — instead
    /// of the O(n log n) `resourceValues` calls a comparator-based sort makes.
    /// Ties break photos before videos, then by filename.
    private static func sortedMediaURLs(_ urls: [URL]) -> [URL] {
        let photoExtension = MediaType.photo.encryptedFileExtension
        let entries: [SortableMediaURL] = urls.map { url in
            let creationDate = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            return SortableMediaURL(
                url: url,
                creationDate: creationDate ?? .distantPast,
                isPhoto: url.pathExtension == photoExtension,
                name: url.lastPathComponent
            )
        }

        return entries.sorted { lhs, rhs in
            let dateComparison = lhs.creationDate.compare(rhs.creationDate)
            if dateComparison != .orderedSame {
                return dateComparison == .orderedDescending
            }
            if lhs.isPhoto != rhs.isPhoto {
                return lhs.isPhoto
            }
            return lhs.name < rhs.name
        }.map { $0.url }
    }

    public func totalStoredMediaCount() async -> Int {
        let extensions = Set([MediaType.photo.encryptedFileExtension, MediaType.video.encryptedFileExtension])
        let maxDepth = 10
        var count = 0
        var countedMediaIDs = Set<String>()

        func collectMediaCount(at rootURL: URL) {
            _ = rootURL.startAccessingSecurityScopedResource()
            defer { rootURL.stopAccessingSecurityScopedResource() }

            guard let enumerator = FileManager.default.enumerator(
                at: rootURL,
                includingPropertiesForKeys: nil,
                options: []
            ) else { return }

            for case let fileURL as URL in enumerator {
                if enumerator.level > maxDepth {
                    enumerator.skipDescendants()
                    continue
                }

                let name = fileURL.lastPathComponent
                if name == ".Trash" || name == AppConstants.previewDirectory || name == "thumbs" {
                    enumerator.skipDescendants()
                    continue
                }
                if ICloudDriveAlbumMarkerFile.isMarkerFileName(name) {
                    continue
                }

                let components = name.split(separator: ".")
                guard components.count > 1,
                      let fileExtension = components[safe: 1],
                      extensions.contains(where: { $0.lowercased() == fileExtension.lowercased() }) else {
                    continue
                }

                let mediaID = String(components[0])
                if !mediaID.isEmpty, countedMediaIDs.insert(mediaID).inserted {
                    count += 1
                }
            }
        }

        collectMediaCount(at: LocalStorageModel.albumsURL)
        collectMediaCount(at: LocalStorageModel.rootURL)

        if case .available = DataStorageAvailabilityUtil.isStorageTypeAvailable(type: .icloud) {
            collectMediaCount(at: iCloudStorageModel.albumsURL)
            collectMediaCount(at: iCloudStorageModel.rootURL)
        }

        return count
    }

    /// Enumerates all preview files across all storage types
    private func enumerateAllPreviewFiles() -> [URL] {
        var allPreviewFiles: [URL] = []
        
        let localPreviewFiles = LocalStorageModel.enumeratorForStorageDirectory(
            at: LocalStorageModel.thumbnailDirectory,
            fileExtensionFilter: [MediaType.preview.encryptedFileExtension]
        )
        allPreviewFiles.append(contentsOf: localPreviewFiles)
        
        if case .available = DataStorageAvailabilityUtil.isStorageTypeAvailable(type: .icloud) {
            let iCloudPreviewFiles = iCloudStorageModel.enumeratorForStorageDirectory(
                at: iCloudStorageModel.thumbnailDirectory,
                fileExtensionFilter: [MediaType.preview.encryptedFileExtension]
            )
            allPreviewFiles.append(contentsOf: iCloudPreviewFiles)
        }
        
        return allPreviewFiles
    }
    
    // MARK: - Metadata Extraction Helpers
    
    /// The sort keys for a single media item: read from its encrypted
    /// metadata when it has some, and from the file's creation date and its
    /// component type when it does not.
    /// - Parameters:
    ///   - media: The encrypted media to extract metadata for
    ///   - v2Metadata: Pre-loaded V2 metadata (nil for V1 files)
    private func extractMetadataInfo(
        for media: EncryptedMedia,
        v2Metadata: EncryptedFileMetadata?
    ) -> MediaSortKeys {
        if let metadata = v2Metadata {
            return MediaSortKeys(metadata: metadata, componentType: media.mediaType)
        }
        if case .url(let url) = media.source {
            return FileAttributesSortKeySource.sortKeys(forFileAt: url, componentType: media.mediaType)
        }
        return MediaSortKeys(fileCreationDate: nil, componentType: media.mediaType)
    }
    
    // MARK: - Enumeration with Metadata
    
    /// Enumerates encrypted media with metadata for sorting and filtering
    /// This is the low-level implementation used by InteractableMediaFileAccess
    /// - Parameters:
    ///   - sortOption: How to sort results (default: dateAdded descending)
    ///   - filterOptions: Media subtypes to include (default: all)
    /// - Returns: Array of MediaWithMetadata containing media and extracted metadata
    public func enumerateEncryptedMediaWithMetadata(
        sortBy sortOption: MediaSortOption = .dateAdded(ascending: false),
        filterBy filterOptions: MediaFilterOptions = .all
    ) async -> [MediaWithMetadata<EncryptedMedia>] {
        let allMedia: [EncryptedMedia] = await enumerateMedia()
        
        guard !allMedia.isEmpty else {
            return []
        }
        
        guard let keyBytes = key?.keyBytes else {
            printDebug("enumerateEncryptedMediaWithMetadata: No key available, using file system fallback for all files")
            return buildMediaWithMetadataArray(
                media: allMedia,
                metadataMap: [:],
                sortOption: sortOption,
                filterOptions: filterOptions
            )
        }
        
        let urls: [URL] = allMedia.compactMap { media in
            if case .url(let url) = media.source {
                return url
            }
            return nil
        }
        
        let metadataHandler = EncryptedMetadataHandler()
        let metadataResults = await metadataHandler.readMetadataBatch(from: urls, keyBytes: keyBytes)
        
        var metadataMap: [URL: EncryptedFileMetadata] = [:]
        for (url, metadata) in metadataResults {
            if let metadata = metadata {
                metadataMap[url] = metadata
            }
        }
        
        return buildMediaWithMetadataArray(
            media: allMedia,
            metadataMap: metadataMap,
            sortOption: sortOption,
            filterOptions: filterOptions
        )
    }
    
    /// Reads metadata for a specific set of media rather than the whole album.
    /// Used for incremental index updates so only newly-added files are opened
    /// and decrypted. Returned items are unsorted and unfiltered.
    /// - Parameter onProgress: Optional `(completed, total)` callback forwarded
    ///   to the underlying metadata batch read, for driving a progress bar.
    public func encryptedMediaWithMetadata(
        for media: [EncryptedMedia],
        onProgress: (@Sendable (_ completed: Int, _ total: Int) async -> Void)? = nil
    ) async -> [MediaWithMetadata<EncryptedMedia>] {
        guard !media.isEmpty else { return [] }

        guard let keyBytes = key?.keyBytes else {
            return buildMediaWithMetadataArray(
                media: media,
                metadataMap: [:],
                sortOption: .dateAdded(ascending: false),
                filterOptions: .all
            )
        }

        let urls: [URL] = media.compactMap { item in
            if case .url(let url) = item.source { return url }
            return nil
        }
        let metadataHandler = EncryptedMetadataHandler()
        let metadataResults = await metadataHandler.readMetadataBatch(
            from: urls,
            keyBytes: keyBytes,
            onProgress: onProgress
        )

        var metadataMap: [URL: EncryptedFileMetadata] = [:]
        for (url, metadata) in metadataResults {
            if let metadata = metadata {
                metadataMap[url] = metadata
            }
        }

        return buildMediaWithMetadataArray(
            media: media,
            metadataMap: metadataMap,
            sortOption: .dateAdded(ascending: false),
            filterOptions: .all
        )
    }

    /// Builds the MediaWithMetadata array with filtering and sorting applied.
    /// `internal` for the test that compares its order with index paging.
    func buildMediaWithMetadataArray(
        media: [EncryptedMedia],
        metadataMap: [URL: EncryptedFileMetadata],
        sortOption: MediaSortOption,
        filterOptions: MediaFilterOptions
    ) -> [MediaWithMetadata<EncryptedMedia>] {
        var livePhotoIDs: Set<String> = []
        for mediaItem in media {
            var v2Metadata: EncryptedFileMetadata?
            if case .url(let url) = mediaItem.source {
                v2Metadata = metadataMap[url]
            }
            if let metadata = v2Metadata,
               metadata.contentAnalysis?.isLivePhoto == true || metadata.originalMediaType == "livePhoto" {
                livePhotoIDs.insert(mediaItem.id)
            }
        }

        var results: [(item: MediaWithMetadata<EncryptedMedia>, keys: MediaSortKeys)] = []

        for mediaItem in media {
            var v2Metadata: EncryptedFileMetadata?
            if case .url(let url) = mediaItem.source {
                v2Metadata = metadataMap[url]
            }

            var keys = extractMetadataInfo(for: mediaItem, v2Metadata: v2Metadata)

            if keys.subtype == .video && livePhotoIDs.contains(mediaItem.id) {
                keys.subtype = .stillImage
            }

            if !filterOptions.contains(keys.subtype) {
                continue
            }

            let wrapper = MediaWithMetadata(
                media: mediaItem,
                metadata: v2Metadata,
                dateTaken: keys.dateTaken,
                dateEncrypted: keys.dateAdded,
                mediaSubtype: keys.subtype
            )
            results.append((wrapper, keys))
        }

        results.sort {
            MediaSorter.isOrderedBefore(($0.item.media.id, $0.keys), ($1.item.media.id, $1.keys), by: sortOption)
        }

        return results.map(\.item)
    }

}

extension FileReader {

}


extension DiskFileAccess {

    


    public func loadMediaPreview<T: MediaDescribing>(for media: T) async throws -> PreviewModel  {
        let cacheKey = media.id as NSString
        if let cached = Self.previewCache.object(forKey: cacheKey) {
            return cached.preview
        }

        guard let thumbnailPath = directoryModel?.previewURLForMedia(media) else {
            printDebug("loadMediaPreview: No thumbnail path found")
            throw FileAccessError.missingDirectoryModel
        }
        let preview = T(source: .url(thumbnailPath), mediaType: .preview, id: media.id)

        let result: PreviewModel
        var stage = "decrypt"
        do {
            printDebug("loadMediaPreview: Trying to load thumbnail", media.id)
            let existingPreview = try await loadMediaInMemory(media: preview) { _ in }
            printDebug("loadMediaPreview: Found existing thumbnail", media.id)
            stage = "decode"
            do {
                result = try PreviewModel(source: existingPreview)
            } catch {
                printDebug("loadMediaPreview: preview JSON decode FAILED id=\(media.id) \(Self.describePreviewPlaintext(existingPreview)) raw=\(error)")
                throw error
            }
        } catch {
            if case FileAccessError.missingKeyForMedia = error {
                printDebug("loadMediaPreview: thumbnail needs an absent key for \(media.id)")
                throw error
            }
            // A missing file is the ordinary "no preview yet" case. A file that
            // exists but fails is a broken preview, and the error says why.
            let previewExists = FileManager.default.fileExists(atPath: thumbnailPath.path)
            let reason = previewExists ? "unreadable stage=\(stage) raw=\(error)" : "missing"
            printDebug("loadMediaPreview: thumbnail \(reason) id=\(media.id) mediaType=\(media.mediaType) preview=[\(FileFingerprint.describe(thumbnailPath))] keyUUID=\((try? ExtendedAttributesUtil.getKeyUUID(for: thumbnailPath))?.uuidString ?? "none")")
            switch media.mediaType {
            case .photo:
                printDebug("loadMediaPreview: No thumbnail found for photo with id: \(media.id)")
                result = try await createPreview(for: media)
            case .video:
                printDebug("loadMediaPreview: No thumbnail found for video with id: \(media.id)")
                result = try await createPreview(for: media)
            default:
                printDebug("loadMediaPreview: No thumbnail found for unknown media type")
                throw SecretFilesError.createThumbnailError
            }
        }
        Self.previewCache.setObject(PreviewModelWrapper(result), forKey: cacheKey)
        return result
    }

    /// Drops one preview from the shared in-memory cache, so the next load reads its file.
    static func removeCachedPreview(forMediaID id: String) {
        previewCache.removeObject(forKey: id as NSString)
    }
    /// The shape of a decrypted preview, never its content: its length and
    /// whether it opens and closes like a JSON object. A preview that decrypts
    /// but stops short of its closing brace lost its tail.
    private static func describePreviewPlaintext(_ media: CleartextMedia) -> String {
        guard case .data(let data) = media.source else { return "plaintext=notData" }
        let opensObject = data.first == UInt8(ascii: "{")
        let closesObject = data.last == UInt8(ascii: "}")
        return "plaintextBytes=\(data.count) opensObject=\(opensObject) closesObject=\(closesObject)"
    }

    public func loadLeadingThumbnail(purchasedPermissions: (any PurchasedPermissionManaging)? = nil) async throws -> PlatformImage? {
        if let album,
           let albumManager = albumManager,
           let coverImageId = albumManager.getAlbumCoverImageId(album: album) {
            if coverImageId == "none" {
                return nil
            } else if let coverImageURL = directoryModel?.driveURLForMedia(withID: coverImageId, type: .photo),
                      let preview = try? await loadMediaPreview(for: EncryptedMedia(source: .url(coverImageURL), mediaType: .photo, id: coverImageId)),
                      let previewData = preview.thumbnailMedia.data, let thumbnail = PlatformImage(data: previewData) {
                return thumbnail
            } else {
                return try await loadDefaultLeadingThumbnail()
            }
        } else {
            return try await loadDefaultLeadingThumbnail()
        }
    }

    public func loadMediaInMemory<T: MediaDescribing>(media: T, progress: @escaping (FileLoadingStatus) -> Void) async throws -> CleartextMedia {

        if var encrypted = media as? EncryptedMedia {
            encrypted = try await ensureFileIsDownloaded(encrypted: encrypted, progress: progress)
            return try await decryptMediaToData(encrypted: encrypted)
        } else {
            fatalError()
        }
    }
    
    /// Ensures the file is downloaded from iCloud if needed
    /// Works regardless of the current directoryModel type by checking the actual file status
    private func ensureFileIsDownloaded(encrypted: EncryptedMedia, progress: @escaping (FileLoadingStatus) -> Void) async throws -> EncryptedMedia {
        guard case .url(let sourceURL) = encrypted.source else {
            return encrypted
        }

        let status = iCloudFileStatusUtil.getStatus(for: sourceURL)

        guard status.isUbiquitousItem else {
            return encrypted
        }

        switch status.downloadState {
        case .current:
            return encrypted
            
        case .notDownloaded:
            printDebug("File needs download from iCloud", encrypted.id)
            progress(.downloading(progress: 0))
            
            if let iCloudDirectoryModel = directoryModel as? iCloudStorageModel {
                let downloaded = try await iCloudDirectoryModel.downloadFileFromiCloud(media: encrypted) { [weak self] prog in
                    self?.printDebug("Downloading file from iCloud", encrypted.id, prog)
                    progress(.downloading(progress: prog))
                }
                return downloaded
            } else {
                printDebug("File is in iCloud but directoryModel is not iCloudStorageModel, triggering download", encrypted.id)
                try iCloudFileStatusUtil.startDownload(for: sourceURL)
                
                let downloaded = try await waitForICloudDownload(media: encrypted, progress: progress)
                return downloaded
            }
            
        case .downloading(let downloadProgress):
            printDebug("File is currently downloading from iCloud, waiting", encrypted.id, downloadProgress)
            progress(.downloading(progress: downloadProgress / 100.0))
            let downloaded = try await waitForICloudDownload(media: encrypted, progress: progress)
            return downloaded
            
        case .downloadFailed:
            printDebug("Previous iCloud download failed, retrying", encrypted.id)
            progress(.downloading(progress: 0))
            try iCloudFileStatusUtil.startDownload(for: sourceURL)
            let downloaded = try await waitForICloudDownload(media: encrypted, progress: progress)
            return downloaded
            
        case .notUbiquitous:
            return encrypted
        }
    }

    public func loadMediaToURL<T: MediaDescribing>(media: T, progress: @escaping (FileLoadingStatus) -> Void) async throws -> CleartextMedia {
        if var encrypted = media as? EncryptedMedia {
            encrypted = try await ensureFileIsDownloaded(encrypted: encrypted, progress: progress)
            return try await decryptMediaToURL(encrypted: encrypted, progress: progress)
        } else if let cleartext = media as? CleartextMedia {
            return cleartext
        }
        fatalError()
    }



    /// `slowMotion` is the ramp of a video being saved; a stored video's own
    /// ramp is read from its metadata. The grid shows the slowed duration.
    ///
    /// - Throws: `FileAccessError.iCloudFileNotDownloaded` for an encrypted file
    ///   whose bytes are not on disk, after asking iCloud Drive for them. A read
    ///   of such a file waits on the download, which may never finish, and would
    ///   hold a preview slot every other album's saves need.
    @discardableResult public func createPreview<T: MediaDescribing>(for media: T, slowMotion: SlowMotionRamp? = nil) async throws -> PreviewModel {
        // Without `unlessFileExistsAt` a preview is always made.
        try await makePreview(for: media, slowMotion: slowMotion, unlessFileExistsAt: nil)!
    }

    /// `createPreview`, unless a file is at `previewURL` once a preview slot is
    /// free, so a preview another load made while this one waited is kept and the
    /// source is not decrypted again.
    ///
    /// - Returns: whether a preview was made.
    func createPreviewIfMissing(for media: EncryptedMedia, at previewURL: URL) async throws -> Bool {
        try await makePreview(for: media, slowMotion: nil, unlessFileExistsAt: previewURL) != nil
    }

    /// - Returns: nil when a file is at `existingPreviewURL` and nothing was made.
    private func makePreview<T: MediaDescribing>(for media: T,
                                                 slowMotion: SlowMotionRamp?,
                                                 unlessFileExistsAt existingPreviewURL: URL?) async throws -> PreviewModel? {
        try Task.checkCancellation()
        if let encrypted = media as? EncryptedMedia,
           case .url(let sourceURL) = encrypted.source,
           Self.previewSourceNeedsDownload(sourceURL) {
            printDebug("createPreview: skipped id=\(media.id) mediaType=\(media.mediaType) reason=needsDownload")
            try? iCloudFileStatusUtil.startDownload(for: sourceURL)
            throw FileAccessError.iCloudFileNotDownloaded(status: iCloudFileStatusUtil.getStatus(for: sourceURL))
        }
        await Self.previewSemaphore.wait()
        defer { Task { await Self.previewSemaphore.signal() } }
        try Task.checkCancellation()
        if let existingPreviewURL, FileManager.default.fileExists(atPath: existingPreviewURL.path) {
            return nil
        }

        do {
            var preview: PreviewModel

            if let encrypted = media as? EncryptedMedia, encrypted.mediaType == .video {
                let decrypted: CleartextMedia = try await decryptMediaToURL(encrypted: encrypted, progress: { _ in })
                guard let url = decrypted.url else {
                    printDebug("createPreview: Could not get video URL")
                    throw SecretFilesError.createPreviewError
                }
                let thumb = try await ThumbnailUtils.createThumbnailMediaFrom(cleartext: decrypted)
                preview = PreviewModel(thumbnailMedia: thumb)
                let ramp = try? await loadMetadata(of: encrypted)?.video?.slowMotion
                preview.videoDuration = await Self.playbackDurationText(of: url, slowMotion: ramp)
            } else {
                let thumbnail = try await createThumbnail(for: media)
                preview = PreviewModel(thumbnailMedia: thumbnail)
                if let decrypted = media as? CleartextMedia, decrypted.mediaType == .video,
                   case .url(let source) = decrypted.source {
                    preview.videoDuration = await Self.playbackDurationText(of: source, slowMotion: slowMotion)
                }
            }

            printDebug("createPreview: Created preview for \(media.id)")
            try await savePreview(preview: preview,
                                  sourceMedia: media,
                                  underKey: await sourceKey(of: media))
            Self.previewCache.setObject(PreviewModelWrapper(preview), forKey: media.id as NSString)
            return preview
        } catch {
            printDebug("createPreview: Error creating preview for \(media.id) mediaType=\(media.mediaType) source=[\(Self.describeSource(of: media))] raw=\(error)")
            throw error
        }
    }


    /// Where a preview is being made from: an encrypted file's fingerprint, or
    /// that the cleartext is in memory.
    private static func describeSource<T: MediaDescribing>(of media: T) -> String {
        switch media.source {
        case .url(let url): return FileFingerprint.describe(url)
        case .data(let data): return "inMemory bytes=\(data.count)"
        }
    }

    private static func playbackDurationText(of url: URL, slowMotion: SlowMotionRamp?) async -> String? {
        guard let duration = try? await AVURLAsset(url: url).load(.duration) else { return nil }
        return (slowMotion?.playbackDuration(sourceDuration: duration) ?? duration).durationText
    }

    /// The key the media at hand is encrypted with, or nil when it is cleartext — a
    /// capture being encrypted for the first time, which is under the album key by
    /// construction.
    private func sourceKey<T: MediaDescribing>(of media: T) async -> PrivateKey? {
        guard let encrypted = media as? EncryptedMedia,
              case .url(let sourceURL) = encrypted.source else {
            return nil
        }
        return try? await resolveKey(for: sourceURL, mediaID: encrypted.id).key
    }

    private func decryptMediaToData(encrypted: EncryptedMedia) async throws -> CleartextMedia {
        guard keyManager != nil else {
            throw FileAccessError.missingKeyManager
        }
        guard case .url(let sourceURL) = encrypted.source else {
            throw FileAccessError.couldNotLoadMedia
        }

        let resolution = try await resolveKey(for: sourceURL, mediaID: encrypted.id)

        let fileHandler = SecretFileHandler(keyBytes: resolution.key.keyBytes, source: encrypted)

        let decrypted: CleartextMedia = try await fileHandler.decryptInMemory()
        discoveredKeyMemo[encrypted.id] = resolution.key.uuid
        return decrypted
    }

    /// The file's encrypted metadata under the key that opens it, resolved as an
    /// open resolves it. Nil for an iCloud Drive placeholder, which would have to
    /// be downloaded first, and for a file that carries no metadata.
    public func loadMetadata(of encrypted: EncryptedMedia) async throws -> EncryptedFileMetadata? {
        guard case .url(let sourceURL) = encrypted.source,
              !iCloudFileStatusUtil.needsDownload(url: sourceURL) else {
            return nil
        }
        let resolution = try await resolveKey(for: sourceURL, mediaID: encrypted.id)
        return try await EncryptedMetadataHandler().readMetadata(from: sourceURL, keyBytes: resolution.key.keyBytes)
    }

    /// Shared key resolution for the open paths: discovery confirms the key
    /// by authenticating the file's first block (stamp hint → xattr hint →
    /// current key → stored-key sweep). When nothing decrypts, fall back to
    /// the album key and preserve today's failure behavior exactly — the full
    /// decrypt fails through the existing `decryptError` path.
    ///
    /// A file whose bytes are not on this device throws
    /// `FileAccessError.iCloudFileNotDownloaded` before anything is read: it is
    /// neither a missing key nor damaged bytes, and no key is chosen for it.
    private func resolveKey(for sourceURL: URL, mediaID: String) async throws -> (key: PrivateKey, stampMatched: Bool) {
        guard let keyManager else {
            throw FileAccessError.missingKeyManager
        }
        guard !UndownloadedFiles.needsDownload(sourceURL) else {
            printDebug("resolveKey: file \(mediaID) needs an iCloud download; not reading it")
            throw FileAccessError.iCloudFileNotDownloaded(status: iCloudFileStatusUtil.getStatus(for: sourceURL))
        }

        if let memoizedUUID = discoveredKeyMemo[mediaID],
           let memoizedKey = await keyManager.keyWith(uuid: memoizedUUID) {
            let (proof, stamp) = await KeyDiscovery.proveFirstBlockReadingStamp(of: sourceURL, with: memoizedKey)
            if proof == .proved {
                let stampMatched = stamp == memoizedKey.stampPrefix
                if !stampMatched && shouldStampFile(at: sourceURL) {
                    KeyStampSlot.writeStamp(memoizedKey.stampPrefix, url: sourceURL)
                }
                return (memoizedKey, stampMatched)
            }
            discoveredKeyMemo[mediaID] = nil
        }

        switch await KeyDiscovery.discoverKeyOutcome(for: sourceURL,
                                                     keyManager: keyManager,
                                                     storedKeysSnapshot: currentStoredKeys(keyManager)) {
        case .resolved(let discovered):
            printDebug("resolveKey: Discovered key \(discovered.key.keyFingerprint) for file \(mediaID), stampMatched: \(discovered.stampMatched)")
            discoveredKeyMemo[mediaID] = discovered.key.uuid
            if !discovered.stampMatched && shouldStampFile(at: sourceURL) {
                // First-block authentication is sufficient proof of the key
                // association — a mid-file corruption failure later in the
                // full decrypt doesn't invalidate it. Failures are swallowed
                // inside writeStamp; a failed stamp never fails an open.
                KeyStampSlot.writeStamp(discovered.key.stampPrefix, url: sourceURL)
            }
            return (discovered.key, discovered.stampMatched)

        case .noKnownKey(let requiredStampPrefix):
            printDebug("resolveKey: no known key decrypts \(mediaID), stamped=\(requiredStampPrefix != nil)")
            throw FileAccessError.missingKeyForMedia(requiredStampPrefix: requiredStampPrefix)

        case .unreadable:
            guard let currentKey = key else {
                throw FileAccessError.missingPrivateKey
            }
            printDebug("resolveKey: file \(mediaID) is unreadable as encrypted media, falling back to current key source=[\(FileFingerprint.describe(sourceURL))]")
            return (currentKey, false)
        }
    }

    /// The iCloud Documents root (`iCloudStorageModel.rootURL` without its test
    /// override or placeholder), resolved once. Nil when no ubiquity container exists.
    private static let ubiquityDocumentsURL: URL? = FileManager.default
        .url(forUbiquityContainerIdentifier: nil)?
        .appendingPathComponent("Documents")

    /// Local-only gate for in-file stamp writes: iCloud files still get
    /// discovery but never an in-file write — a one-byte change re-uploads
    /// the whole file (in-file stamping of iCloud files is a deferred chunk).
    /// Belt-and-braces: require local storage AND that the URL is not under
    /// the iCloud container.
    private func shouldStampFile(at url: URL) -> Bool {
        guard directoryModel is LocalStorageModel else {
            return false
        }
        if let ubiquityDocuments = Self.ubiquityDocumentsURL,
           url.standardizedFileURL.path.hasPrefix(ubiquityDocuments.standardizedFileURL.path) {
            return false
        }
        return true
    }

    private func loadDefaultLeadingThumbnail() async throws -> PlatformImage? {
        let media: [EncryptedMedia] = await enumerateMedia()
        guard let firstMedia = media.first else {
            return nil
        }

        do {
            let cleartextPreview = try await loadMediaPreview(for: firstMedia)
            guard let previewData = cleartextPreview.thumbnailMedia.data, let thumbnail = PlatformImage(data: previewData) else {
                return nil
            }
            return thumbnail

        } catch {
            return nil
        }
    }

    private func decryptMediaToURL(
        encrypted: EncryptedMedia,
        progress: @escaping (FileLoadingStatus) -> Void
    ) async throws -> CleartextMedia {
        printDebug("decryptMediaToURL: Starting decryption for \(encrypted.id)")
        printDebug("decryptMediaToURL: keyManager exists: \(keyManager != nil)")
        
        guard keyManager != nil else {
            printDebug("decryptMediaToURL: ERROR - Missing keyManager")
            throw FileAccessError.missingKeyManager
        }

        guard case .url(let sourceURL) = encrypted.source else {
            printDebug("decryptMediaToURL: ERROR - Could not get URL from encrypted.source")
            printDebug("decryptMediaToURL: encrypted.source = \(encrypted.source)")
            throw FileAccessError.couldNotLoadMedia
        }
        
        printDebug("decryptMediaToURL: Source URL: \(sourceURL.path)")
        printDebug("decryptMediaToURL: File exists: \(FileManager.default.fileExists(atPath: sourceURL.path))")

        defer { sourceURL.stopAccessingSecurityScopedResource() }

        let targetURL = URL.tempMediaDirectory
            .appendingPathComponent(encrypted.id)
            .appendingPathExtension(encrypted.mediaType.decryptedFileExtension)
        
        printDebug("decryptMediaToURL: Target URL: \(targetURL.path)")

        if FileManager.default.fileExists(atPath: targetURL.path) {
            let size = (try? FileManager.default.attributesOfItem(atPath: targetURL.path)[.size] as? Int) ?? 0
            if size > 0 {
                printDebug("decryptMediaToURL: Target already exists, returning cached")
                return CleartextMedia(source: targetURL)
            }
            // An empty copy is what a failed decrypt used to leave behind.
            printDebug("decryptMediaToURL: Target exists but is empty, deleting and decrypting again")
            try? FileManager.default.removeItem(at: targetURL)
        }

        let resolution = try await resolveKey(for: sourceURL, mediaID: encrypted.id)

        let fileHandler = SecretFileHandler(keyBytes: resolution.key.keyBytes, source: encrypted, targetURL: targetURL)

        fileHandler.progress
            .receive(on: DispatchQueue.main)
            .sink { percent in
                progress(.decrypting(progress: percent))
            }
            .store(in: &cancellables)
        
        printDebug("decryptMediaToURL: Calling fileHandler.decryptToURL()...")
        do {
            let decrypted = try await fileHandler.decryptToURL()
            printDebug("decryptMediaToURL: Decryption successful!")
            discoveredKeyMemo[encrypted.id] = resolution.key.uuid
            return decrypted
        } catch {
            printDebug("decryptMediaToURL: ERROR - Decryption failed: \(error)")
            printDebug("decryptMediaToURL: Error type: \(type(of: error))")
            throw error
        }
    }

    @discardableResult private func createThumbnail<T: MediaDescribing>(for media: T) async throws -> CleartextMedia {


        var thumb: CleartextMedia
        if let encrypted = media as? EncryptedMedia {

            switch encrypted.mediaType {

            case .photo:
                let decrypted: CleartextMedia = try await decryptMediaToData(encrypted: encrypted)
                thumb = try await ThumbnailUtils.createThumbnailMediaFrom(cleartext: decrypted)

            case .video:
                let decrypted: CleartextMedia = try await self.decryptMediaToURL(encrypted: encrypted) { _ in }
                thumb = try await ThumbnailUtils.createThumbnailMediaFrom(cleartext: decrypted)
            default:
                throw SecretFilesError.fileTypeError
            }
        } else if let cleartext = media as? CleartextMedia {
            thumb = try await ThumbnailUtils.createThumbnailMediaFrom(cleartext: cleartext)
        } else {
            fatalError()
        }
        return thumb
    }
}



extension DiskFileAccess {

    /// `underKey` is the key the source media is encrypted with. It defaults to the
    /// album's key, which is correct only when the source is under that key — pass the
    /// resolved key for anything read off disk.
    ///
    /// The preview is written to a temporary file beside its final path and renamed
    /// over it, so a reader sees the old preview or the new one, never a mix. A
    /// reader that already opened the old file keeps reading it. A failed or
    /// cancelled write removes only its temporary file.
    @discardableResult public func savePreview<T: MediaDescribing>(preview: PreviewModel,
                                                                   sourceMedia: T,
                                                                   underKey: PrivateKey? = nil) async throws -> CleartextMedia {
        guard let key = underKey ?? key else {
            throw FileAccessError.missingPrivateKey
        }
        guard let destinationURL = directoryModel?.previewURLForMedia(sourceMedia) else {
            throw FileAccessError.missingDirectoryModel
        }
        let data = try JSONEncoder().encode(preview)
        let cleartextPreview = CleartextMedia(source: data, mediaType: .preview, id: sourceMedia.id)
        let tempURL = Self.temporaryPreviewURL(for: destinationURL, mediaID: sourceMedia.id)

        do {
            let fileHandler = SecretFileHandler(keyBytes: key.keyBytes, source: cleartextPreview, targetURL: tempURL)
            _ = try await fileHandler.encrypt()
            try Task.checkCancellation()

            try? ExtendedAttributesUtil.setKeyUUID(key.uuid, for: tempURL)
            if directoryModel?.storageType == .local {
                var tempFile = tempURL
                var resourceValues = URLResourceValues()
                resourceValues.isExcludedFromBackup = false
                try? tempFile.setResourceValues(resourceValues)
            }

            // POSIX rename replaces an existing preview in one step; FileManager's
            // moveItem fails when the destination exists.
            guard rename(tempURL.path, destinationURL.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            printDebug("savePreview FAILED id=\(sourceMedia.id) temp=\(tempURL.lastPathComponent) raw=\(error)")
            throw error
        }

        printDebug("Saved preview for \(sourceMedia.id) key=\(key.keyFingerprint) previewJSONBytes=\(data.count) preview=[\(FileFingerprint.describe(destinationURL))]")
        return cleartextPreview
    }

    /// A hidden file in the preview's own directory, so the rename never crosses a
    /// volume. Its extension is not the preview extension, so preview listings and
    /// storage totals skip it.
    static func temporaryPreviewURL(for previewURL: URL, mediaID: String) -> URL {
        previewURL.deletingLastPathComponent()
            .appendingPathComponent(".\(mediaID).\(UUID().uuidString).\(previewURL.pathExtension).tmp")
    }

    /// Deliberately has NO storage-type availability gate. Adding media to an album
    /// that already exists is permitted for every storage type, including deprecated
    /// iCloud Drive — the deprecation closes that type to new *albums*, not to writes
    /// into the ones users already have. Gating this on
    /// `DataStorageAvailabilityUtil.isStorageTypeAvailable` would silently break
    /// exactly that case; `ICloudDriveLegacyContractTests` fails if anyone does.
    /// `writesPreview` is false for a component whose preview another component of
    /// the same media writes, such as a Live Photo's video.
    @discardableResult public func save(media: CleartextMedia,
                                        metadata: EncryptedFileMetadata? = nil,
                                        writesPreview: Bool = true,
                                        progress: @escaping (Double) -> Void) async throws -> EncryptedMedia? {
        try Task.checkCancellation()
        
        guard let key = key else {
            throw FileAccessError.missingPrivateKey
        }

        guard let directoryModel else {
            throw FileAccessError.missingDirectoryModel
        }
        let destinationURL = directoryModel.driveURLForMedia(media)

        let encrypted: EncryptedMedia

        let plaintextLength = media.url.flatMap { $0.fileSizeBytes() } ?? 0
        if let sourceURL = media.url,
           VideoChunkingPolicy.shouldWriteSeekableFormat(mediaType: media.mediaType,
                                                         plaintextLength: plaintextLength,
                                                         storageType: directoryModel.storageType) {
            let metadataJSON = try metadata.map { try SeekableEncryptedFormat.encodeMetadata($0) }
            let keyBytes = key.keyBytes
            // Detached: the seekable writer is synchronous, and a multi-GB encrypt
            // must not pin this actor's cooperative thread for its whole run.
            _ = try await Task.detached(priority: .userInitiated) {
                try SeekableEncryptedWriter(keyBytes: keyBytes)
                    .encrypt(source: sourceURL, destination: destinationURL, metadata: metadataJSON) { percent in
                        DispatchQueue.main.async { progress(percent) }
                    }
            }.value
            guard let enc3Media = EncryptedMedia(source: destinationURL) else {
                throw SecretFilesError.destinationFileAccessError
            }
            encrypted = enc3Media
        } else if let metadata = metadata {
            let fileHandler = SecretFileHandlerV2(keyBytes: key.keyBytes, source: media, targetURL: destinationURL)
            fileHandler.progress
                .receive(on: DispatchQueue.main)
                .sink { percent in
                    progress(percent)
                }.store(in: &cancellables)

            encrypted = try await fileHandler.encryptWithMetadata(metadata)
        } else {
            let fileHandler = SecretFileHandler(keyBytes: key.keyBytes, source: media, targetURL: destinationURL)
            fileHandler.progress
                .receive(on: DispatchQueue.main)
                .sink { percent in
                    progress(percent)
                }.store(in: &cancellables)

            encrypted = try await fileHandler.encrypt()
        }
        
        if var encryptedURL = encrypted.url {
            try? ExtendedAttributesUtil.setKeyUUID(key.uuid, for: encryptedURL)

            if shouldStampFile(at: encryptedURL) {
                KeyStampSlot.writeStamp(key.stampPrefix, url: encryptedURL)
            }

            if directoryModel.storageType == .local {
                var resourceValues = URLResourceValues()
                resourceValues.isExcludedFromBackup = false
                try? encryptedURL.setResourceValues(resourceValues)
            }
        }
        
        if writesPreview {
            Self.previewCache.removeObject(forKey: media.id as NSString)
            try await createPreview(for: media, slowMotion: metadata?.video?.slowMotion)
        }
        operationBus.didCreate(encrypted)
        return encrypted
    }

    public func copy(media: EncryptedMedia) async throws {
        guard var destinationURL = directoryModel?.driveURLForMedia(media), case .url(let source) = media.source else {
            throw FileAccessError.missingDirectoryModel
        }
        try FileManager.default.copyItem(at: source, to: destinationURL)
        
        if let keyUUID = try? ExtendedAttributesUtil.getKeyUUID(for: source) {
            try? ExtendedAttributesUtil.setKeyUUID(keyUUID, for: destinationURL)
        }
        
        if directoryModel?.storageType == .local {
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = false
            try? destinationURL.setResourceValues(resourceValues)
        }
        
        if let newMedia = EncryptedMedia(source: destinationURL) {
            operationBus.didCreate(newMedia)
        }
    }

    public func move(media: EncryptedMedia, progress: ((FileLoadingStatus) -> Void)? = nil) async throws {
        guard var destinationURL = directoryModel?.driveURLForMedia(media), case .url(let source) = media.source else {
            throw FileAccessError.missingDirectoryModel
        }

        // CRITICAL: Ensure iCloud files are downloaded before moving
        // iCloud files may exist only as placeholders locally. Attempting to move
        // a placeholder will either fail or only move the metadata, not the actual data.
        let downloadedMedia = try await ensureFileIsDownloadedForMove(encrypted: media, progress: progress)
        
        guard case .url(let downloadedSource) = downloadedMedia.source else {
            throw FileAccessError.couldNotLoadMedia
        }
        
        try FileManager.default.moveItem(at: downloadedSource, to: destinationURL)

        
        if directoryModel?.storageType == .local {
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = false
            try? destinationURL.setResourceValues(resourceValues)
        }
    }
    
    /// Ensures the file is downloaded from iCloud before a move operation
    /// Similar to ensureFileIsDownloaded but with specific handling for move operations
    private func ensureFileIsDownloadedForMove(encrypted: EncryptedMedia, progress: ((FileLoadingStatus) -> Void)?) async throws -> EncryptedMedia {
        guard case .url(let sourceURL) = encrypted.source else {
            return encrypted
        }
        
        let status = iCloudFileStatusUtil.getStatus(for: sourceURL)
        
        guard status.isUbiquitousItem else {
            return encrypted
        }
        
        switch status.downloadState {
        case .current:
            return encrypted
            
        case .notDownloaded:
            printDebug("File needs download from iCloud before move", encrypted.id)
            progress?(.downloading(progress: 0))
            
            if let iCloudDirectoryModel = directoryModel as? iCloudStorageModel {
                let downloaded = try await iCloudDirectoryModel.downloadFileFromiCloud(media: encrypted) { [weak self] prog in
                    self?.printDebug("Downloading file from iCloud for move", encrypted.id, prog)
                    progress?(.downloading(progress: prog))
                }
                return downloaded
            } else {
                printDebug("File is in iCloud but directoryModel is not iCloudStorageModel, triggering download", encrypted.id)
                try iCloudFileStatusUtil.startDownload(for: sourceURL)
                
                let downloaded = try await waitForICloudDownload(media: encrypted, progress: progress)
                return downloaded
            }
            
        case .downloading(let downloadProgress):
            printDebug("File is currently downloading from iCloud, waiting", encrypted.id, downloadProgress)
            progress?(.downloading(progress: downloadProgress))
            let downloaded = try await waitForICloudDownload(media: encrypted, progress: progress)
            return downloaded
            
        case .downloadFailed:
            printDebug("Previous iCloud download failed, retrying", encrypted.id)
            try iCloudFileStatusUtil.startDownload(for: sourceURL)
            let downloaded = try await waitForICloudDownload(media: encrypted, progress: progress)
            return downloaded
            
        case .notUbiquitous:
            return encrypted
        }
    }
    
    /// Waits for an iCloud file download to complete by polling
    private func waitForICloudDownload(media: EncryptedMedia, progress: ((FileLoadingStatus) -> Void)?) async throws -> EncryptedMedia {
        guard case .url(let sourceURL) = media.source else {
            return media
        }
        
        let maxWaitTime: TimeInterval = 300
        let pollInterval: TimeInterval = 0.5
        let startTime = Date()
        
        while Date().timeIntervalSince(startTime) < maxWaitTime {
            try Task.checkCancellation()
            
            let status = iCloudFileStatusUtil.getStatus(for: sourceURL)
            
            switch status.downloadState {
            case .current:
                progress?(.downloading(progress: 1.0))
                return media
                
            case .downloading(let downloadProgress):
                progress?(.downloading(progress: downloadProgress / 100.0))
                
            case .downloadFailed(let error):
                throw FileAccessError.iCloudDownloadFailed(status: status)
                
            case .notDownloaded:
                break
                
            case .notUbiquitous:
                return media
            }
            
            try await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
        
        printDebug("iCloud download timed out for file", media.id)
        throw FileAccessError.iCloudDownloadTimeout
    }

    public func delete(media: [EncryptedMedia]) async throws {
        var deletedMedia: [EncryptedMedia] = []
        
        for mediaItem in media {
            try Task.checkCancellation()
            
            guard case .url(let source) = mediaItem.source else {
                printDebug("Error deleting media: \(mediaItem)")
                throw FileAccessError.missingDirectoryModel
            }
            
            try FileManager.default.removeItem(at: source)
            if let previewURL = directoryModel?.previewURLForMedia(mediaItem) {
                try? FileManager.default.removeItem(at: previewURL)
            }
            Self.previewCache.removeObject(forKey: mediaItem.id as NSString)
            deletedMedia.append(mediaItem)
        }
        
        operationBus.didDelete(deletedMedia)
    }

    public func deleteAllMedia() async throws {
        for type in StorageType.allCases {
            guard case .available = DataStorageAvailabilityUtil.isStorageTypeAvailable(type: type) else {
                continue
            }
            do {
                try type.modelForType.deleteAllFiles()
            } catch {
                print("Could not delete all files for \(type): ", error)
            }
        }
        Self.previewCache.removeAllObjects()
    }
    
    public func setKeyUUIDForExistingFiles() async throws {
        guard let keyManager = keyManager else {
            printDebug("setKeyUUIDForExistingFiles: No key manager available")
            throw FileAccessError.missingKeyManager
        }
        
        guard let currentKey = keyManager.currentKey else {
            printDebug("setKeyUUIDForExistingFiles: No current key available")
            throw FileAccessError.missingPrivateKey
        }
        
        printDebug("setKeyUUIDForExistingFiles: Starting UUID migration for existing files")
        
        var allEncryptedMedia: [EncryptedMedia] = await enumerateAllMedia()
        
        if let directoryModel = directoryModel {
            let currentAlbumMedia: [EncryptedMedia] = await enumerateMedia()
            allEncryptedMedia.append(contentsOf: currentAlbumMedia)
        }
        
        var uniqueMedia: [EncryptedMedia] = []
        var seenURLs: Set<URL> = []
        
        for media in allEncryptedMedia {
            if case .url(let fileURL) = media.source, !seenURLs.contains(fileURL) {
                seenURLs.insert(fileURL)
                uniqueMedia.append(media)
            }
        }
        
        var processedCount = 0
        var updatedCount = 0
        print("encrypted media", uniqueMedia.map({$0.id}))

        for media in uniqueMedia {
            try Task.checkCancellation()
            
            guard case .url(let fileURL) = media.source else {
                continue
            }
            
            processedCount += 1
            
            do {
                let existingUUID = try? ExtendedAttributesUtil.getKeyUUID(for: fileURL)
                
                if existingUUID == nil {
                    try ExtendedAttributesUtil.setKeyUUID(currentKey.uuid, for: fileURL)
                    updatedCount += 1
                    printDebug("setKeyUUIDForExistingFiles: Set UUID for file \(media.id)")
                } else {
                    printDebug("setKeyUUIDForExistingFiles: File \(media.id) already has UUID, skipping")
                }
            } catch {
                printDebug("setKeyUUIDForExistingFiles: Failed to process file \(media.id): \(error)")
            }
        }
        
        var allPreviewFiles = enumerateAllPreviewFiles()
        
        if let directoryModel = directoryModel {
            let currentAlbumPreviewFiles = directoryModel.enumeratePreviewFiles()
            allPreviewFiles.append(contentsOf: currentAlbumPreviewFiles)
        }
        
        let uniquePreviewFiles = Array(Set(allPreviewFiles))
        
        for previewURL in uniquePreviewFiles {
            try Task.checkCancellation()
            
            processedCount += 1
            
            do {
                let existingUUID = try? ExtendedAttributesUtil.getKeyUUID(for: previewURL)
                
                if existingUUID == nil {
                    try ExtendedAttributesUtil.setKeyUUID(currentKey.uuid, for: previewURL)
                    updatedCount += 1
                    printDebug("setKeyUUIDForExistingFiles: Set UUID for preview file \(previewURL.lastPathComponent)")
                }
            } catch {
                printDebug("setKeyUUIDForExistingFiles: Failed to process preview file \(previewURL.lastPathComponent): \(error)")
            }
        }
        
        printDebug("setKeyUUIDForExistingFiles: Completed. Processed \(processedCount) files, updated \(updatedCount) files")
    }
    public static func deleteThumbnailDirectory() throws {
        try LocalStorageModel.deletePreviewDirectory()
        try iCloudStorageModel.deletePreviewDirectory()
    }

    var operationBus: FileOperationBus {
        FileOperationBus.shared
    }


}

