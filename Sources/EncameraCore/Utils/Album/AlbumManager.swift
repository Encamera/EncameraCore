//  Created by Alexander Freas on 12.11.23.
//

import Foundation
import Combine

// MARK: - Album Errors

public enum AlbumError: Error, CustomStringConvertible, Equatable {
    case albumNameError
    case albumNameForbidden
    case albumExists
    case albumNotFoundAtSourceLocation
    case noCurrentKeySet
    /// iCloud Drive album storage is deprecated: no new `.icloud` albums may be
    /// created or moved into — CloudKit is the only cloud-backed option.
    case iCloudDriveDeprecated
    /// Moving an album to CloudKit is a resumable, long-running upload — it must go
    /// through `CloudKitMigrationManager`, never the synchronous `moveAlbum`.
    case migrationRequiredForCloudKit
    /// Moving a CloudKit album to another storage means downloading its blobs and
    /// cleaning up the remote records — the migration engine, never the
    /// synchronous `moveAlbum` (which would move raw record-named cache files
    /// into a layout that cannot read them, and leave a live cloud copy behind).
    case downloadRequiredFromCloudKit
    /// The CloudKit discovery marker could not be written after a migration — the
    /// album's bytes are safe in CloudKit but the album would be undiscoverable on
    /// this device, so finalize must fail (and be retried) rather than proceed.
    case cloudKitMarkerWriteFailed
    /// A storage move is running on the album. Its plan names the album, so a rename
    /// waits until the run stops.
    case moveInProgress
    /// An iCloud Drive -> This Device move finished with these files still in
    /// iCloud Drive, because they could not be downloaded or moved. Everything else
    /// moved; the iCloud Drive directory was kept, so the album shows in both places
    /// until the move is retried.
    case itemsStayedInICloudDrive(filenames: [String])
    /// The album record still has members outside the move (records on the server
    /// or captures waiting to upload), so deleting it would delete them too.
    case albumStillHasMembers

    public var description: String {
        switch self {
        case .albumNameError:
            return L10n.albumNameInvalid
        case .albumNameForbidden:
            return L10n.AlbumNameValidator.forbidden
        case .albumExists:
            return L10n.aKeyWithThisNameAlreadyExists
        case .albumNotFoundAtSourceLocation:
            return L10n.albumNotFoundAtSourceLocation
        case .noCurrentKeySet:
            return L10n.noKeyAvailable
        case .iCloudDriveDeprecated:
            return "iCloud Drive albums are no longer supported. Use CloudKit instead."
        case .migrationRequiredForCloudKit:
            return "Moving an album to iCloud must go through the migration flow."
        case .downloadRequiredFromCloudKit:
            return "Moving an album out of iCloud must go through the download flow."
        case .cloudKitMarkerWriteFailed:
            return "Could not finish moving the album — its files are safe in iCloud. Try again."
        case .moveInProgress:
            return L10n.albumMoveInProgressRenameError
        case .itemsStayedInICloudDrive(let filenames):
            return L10n.AlbumMove.itemsStayedInICloudDrive("\(filenames.count)")
        case .albumStillHasMembers:
            return L10n.CloudKitMigration.albumStillHasItems
        }
    }
}

public enum AlbumOperation {
    case selectedAlbumChanged(album: Album?)
    case albumsUpdated(albums: [Album])
    case albumMoved(album: Album)
    case albumDeleted(album: Album)
    case albumRenamed(album: Album)
    case albumCreated(album: Album)
}

public class AlbumManager: AlbumManaging, ObservableObject, DebugPrintable {

    public var albumOperationPublisher: AnyPublisher<AlbumOperation, Never> {
        albumOperationSubject.eraseToAnyPublisher()
    }

    private var albumOperationSubject: PassthroughSubject<AlbumOperation, Never> = PassthroughSubject()

    @Published public var currentAlbum: Album? {
        didSet {
            albumOperationSubject.send(.selectedAlbumChanged(album: currentAlbum))
            UserDefaultUtils.set(currentAlbum?.id, forKey: .currentAlbumID)
        }
    }

    public var currentAlbumMediaCount: Int? {
        guard let currentAlbum else {
            return nil
        }
        return albumMediaCount(album: currentAlbum)
    }

    private var _defaultStorageForAlbum: StorageType {
        didSet {
            UserDefaultUtils.set(_defaultStorageForAlbum.rawValue, forKey: .defaultStorageLocation)
        }
    }

    public var defaultStorageForAlbum: StorageType {
        get {
            if _defaultStorageForAlbum == .icloud {
                return .local
            }
            return _defaultStorageForAlbum
        }
        set {
            _defaultStorageForAlbum = newValue
        }
    }

    public private(set) var keyManager: KeyManager

    /// Resolves an album's key by decrypting its name, rather than by looking a key up
    /// under a name no key has ever carried. See `matchAlbumToKeyIfNeeded`.
    private lazy var keyDiscovery = KeyDiscovery(keyManager: keyManager)

    /// Which key, if any, opens the media of a directory album whose name key is
    /// absent. See `albumFromReadableContents`.
    let lockedContentProbes = LockedAlbumContentProbeCache()

    /// Removes a deleted CloudKit album's iCloud Drive folder, plan, pass and watch.
    var iCloudDriveAlbumDeletion: ICloudDriveAlbumDeletion = .shared

    /// Each iCloud Drive album folder's marker, read off the main thread. See
    /// `isListedICloudDriveFolder`.
    var iCloudDriveFolderMarkers = ICloudDriveFolderMarkerCache()

    /// The iCloud Drive album folders a listing considers. Replaced in tests, which
    /// have no ubiquity container.
    var listICloudDriveAlbumFolders: () -> [URL] = { ICloudDriveAlbumFolderWalk.albumFolders() }


    /// Albums found on disk whose key is not on this device, as of the last scan.
    /// A directory album whose media a held key opens is listed instead, even when
    /// its name cannot be read (see `albumFromReadableContents`).
    ///
    /// They are deliberately absent from `fetchAlbumsFromSources` — an album cannot be
    /// shown, counted, or written to without the key that encrypted it — but dropping
    /// them silently would tell a user their photos are gone when the album is intact
    /// and only its key is missing.
    public private(set) var lockedAlbumCount: Int = 0

    /// The locked album placeholders collected during the last scan, carrying enough
    /// metadata to render a "Missing Key" tile in the album grid.
    public private(set) var lockedAlbums: [LockedAlbumPlaceholder] = []

    /// The synced data store for album settings (optional, uses legacy UserDefaults if nil)
    private var albumsSyncedStore: AlbumsSyncedStore?

    private var syncedStoreCancellables = Set<AnyCancellable>()

    /// Sets the hidden state for an album. A CloudKit album keeps it in `album.json`
    /// and on its record; other albums use the synced store if available, falling
    /// back to legacy UserDefaults.
    public func setIsAlbumHidden(_ isAlbumHidden: Bool, album: Album) {
        if album.storageOption == .cloudKit {
            updateCloudKitAlbumMarker(album) { $0.isHidden = isAlbumHidden }
            broadcastAlbumsUpdated()
            return
        }
        if let syncedStore = albumsSyncedStore {
            do {
                try syncedStore.setAlbumHidden(album.name, isHidden: isAlbumHidden)
                removeLegacyHiddenKey(albumName: album.name)
            } catch {
                printDebug("Failed to use synced store, falling back to UserDefaults: \(error)")
                legacyDefaults.set(isAlbumHidden, forKey: Self.legacyHiddenKey(albumName: album.name))
            }
        } else {
            legacyDefaults.set(isAlbumHidden, forKey: Self.legacyHiddenKey(albumName: album.name))
        }
        broadcastAlbumsUpdated()
    }

    /// Checks if an album is hidden. A CloudKit album reads its `album.json`; other
    /// albums use the synced store if available, falling back to legacy UserDefaults.
    public func isAlbumHidden(_ album: Album) -> Bool {
        if album.storageOption == .cloudKit {
            return cloudKitAlbumMarker(album)?.isHidden ?? false
        }
        if let syncedStore = albumsSyncedStore {
            do {
                let hidden = try syncedStore.isAlbumHidden(album.name)
                if try syncedStore.fetchAlbum(name: album.name) != nil {
                    return hidden
                }
                let legacyKey = Self.legacyHiddenKey(albumName: album.name)
                if legacyDefaults.object(forKey: legacyKey) != nil {
                    let legacyValue = legacyDefaults.bool(forKey: legacyKey)
                    try syncedStore.setAlbumHidden(album.name, isHidden: legacyValue)
                    removeLegacyHiddenKey(albumName: album.name)
                    return legacyValue
                }
                return false
            } catch {
                printDebug("Failed to read from synced store, falling back to UserDefaults: \(error)")
                return legacyDefaults.bool(forKey: Self.legacyHiddenKey(albumName: album.name))
            }
        }
        return legacyDefaults.bool(forKey: Self.legacyHiddenKey(albumName: album.name))
    }

    public func fetchAlbumsFromSources(includingHidden: Bool) -> [Album] {
        listAlbums(includingHidden: includingHidden, uncheckedFolders: .readNow)
    }

    public func fetchAlbumsForDisplay(includingHidden: Bool) -> [Album] {
        listAlbums(includingHidden: includingHidden, uncheckedFolders: .leaveOutUntilRead)
    }

    /// What a listing does with an iCloud Drive folder whose marker has no current
    /// reading in `iCloudDriveFolderMarkers`.
    enum UncheckedICloudDriveFolders {
        /// Reads the marker on the calling thread, so the list is exact.
        case readNow
        /// Leaves the folder out, reads its marker in the background and
        /// announces a new list when the reading arrives.
        case leaveOutUntilRead
    }

    private func listAlbums(includingHidden: Bool, uncheckedFolders: UncheckedICloudDriveFolders) -> [Album] {
        let fileManager = FileManager.default
        let storedKeys = (try? keyManager.storedKeys()) ?? []
        var lockedPlaceholders: [LockedAlbumPlaceholder] = []
        let mapToAlbum: (URL, StorageType) -> Album? = { url, storageType in
            let directoryName = url.lastPathComponent
            let attributes = try? fileManager.attributesOfItem(atPath: url.path)
            let creationDate = attributes?[.creationDate] as? Date

            guard let creationDate else { return nil }
            let album = self.matchAlbumToKeyIfNeeded(albumName: directoryName,
                                                     directoryURL: url,
                                                     storageType: storageType,
                                                     creationDate: creationDate,
                                                     storedKeys: storedKeys)
            if album == nil {
                // The listing reads no media file: the required key and whether
                // the contents open both come from the background probe, and
                // stay unknown until it finishes.
                let keyLibrary = self.keyLibraryIdentity(storedKeys: storedKeys)
                let probed = self.lockedContentProbes.result(for: url, keyLibrary: keyLibrary)
                if probed == nil {
                    self.startContentProbe(directoryURL: url,
                                           storageType: storageType,
                                           storedKeys: storedKeys,
                                           keyLibrary: keyLibrary)
                }
                lockedPlaceholders.append(LockedAlbumPlaceholder(
                    encryptedDirectoryName: directoryName,
                    storageOption: storageType,
                    creationDate: creationDate,
                    requiredKey: probed?.requiredKey,
                    contentsUnreadable: probed?.outcome == .noneOpened
                ))
            }
            return album
        }

        let localAlbums = LocalStorageModel.enumerateAlbumsDirectory()
            .compactMap { url -> Album? in
                return mapToAlbum(url, .local)
            }
        var hiddenCloudKitAlbumIDs = Set<String>()
        var linkedFolderAlbumIDs: [String: String] = [:]
        let cloudKitAlbums = CloudKitAlbumMarker.all().compactMap { entry -> Album? in
            let album = self.cloudKitAlbum(albumID: entry.albumID, marker: entry.marker, storedKeys: storedKeys)
            if entry.marker.isHidden { hiddenCloudKitAlbumIDs.insert(entry.albumID) }
            if album != nil, let path = entry.marker.iCloudDriveFolderPath {
                linkedFolderAlbumIDs[path] = entry.albumID
            }
            if album == nil {
                lockedPlaceholders.append(LockedAlbumPlaceholder(
                    encryptedDirectoryName: entry.marker.encName,
                    storageOption: .cloudKit,
                    creationDate: entry.marker.createdAt,
                    requiredKey: RequiredKeyIdentity(fingerprintHex: entry.marker.keyFingerprint),
                    albumID: entry.albumID
                ))
            }
            return album
        }
        let listedCloudKitAlbumIDs = Set(cloudKitAlbums.compactMap(\.albumID))
        // A folder whose marker names an album deleted here is what is left of
        // that album, not an album of its own.
        let deletion = iCloudDriveAlbumDeletion
        let deletedAlbumIDs = deletion.deletedAlbums.all()
        let iCloudAlbums = listICloudDriveAlbumFolders()
            .filter { folder in
                isListedICloudDriveFolder(folder,
                                          listedCloudKitAlbumIDs: listedCloudKitAlbumIDs,
                                          linkedFolderAlbumIDs: linkedFolderAlbumIDs,
                                          deletedAlbumIDs: deletedAlbumIDs,
                                          uncheckedFolders: uncheckedFolders)
            }
            .compactMap { url -> Album? in
                return mapToAlbum(url, .icloud)
            }
        lockedAlbumCount = lockedPlaceholders.count
        lockedAlbums = lockedPlaceholders
        return Set(Self.excludingMoveBackTwins(localAlbums, cloudKitAlbums: cloudKitAlbums))
            .union(Set(iCloudAlbums))
            .union(Set(cloudKitAlbums))
            .filter { album in
                if includingHidden { return true }
                if album.storageOption == .cloudKit, let albumID = album.albumID {
                    return !hiddenCloudKitAlbumIDs.contains(albumID)
                }
                return !isAlbumHidden(album)
            }
            .sorted(by: { $0.creationDate < $1.creationDate })
    }

    /// Whether an iCloud Drive album folder is listed as an album of its own: it is
    /// not the iCloud Drive half of a listed CloudKit album (`isICloudDriveHalf`)
    /// and its marker does not name an album deleted here, which would make it
    /// what is left of that album.
    ///
    /// The marker is read only when one of those can apply, and then from
    /// `iCloudDriveFolderMarkers`. A folder whose reading is out of date, because
    /// the folder changed since, is a half when a listed album links it, so an
    /// album adopted a moment ago never shows twice. Otherwise
    /// `uncheckedFolders` decides between reading it now and leaving it out until
    /// a background read finishes.
    func isListedICloudDriveFolder(_ folder: URL,
                                   listedCloudKitAlbumIDs: Set<String>,
                                   linkedFolderAlbumIDs: [String: String],
                                   deletedAlbumIDs: Set<String>,
                                   uncheckedFolders: UncheckedICloudDriveFolders) -> Bool {
        guard !listedCloudKitAlbumIDs.isEmpty || !deletedAlbumIDs.isEmpty else { return true }
        let reading: ICloudDriveFolderMarkerCache.Reading
        if let lookup = iCloudDriveFolderMarkers.lookup(folder), lookup.isCurrent {
            if lookup.isDueForRefresh { readFolderMarkerInBackground(folder) }
            reading = lookup.reading
        } else {
            switch uncheckedFolders {
            case .readNow:
                reading = iCloudDriveFolderMarkers.readNow(folder)
            case .leaveOutUntilRead:
                let staleReading = iCloudDriveFolderMarkers.lookup(folder)?.reading
                readFolderMarkerInBackground(folder)
                guard let staleReading,
                      staleReading.folderPath.flatMap({ linkedFolderAlbumIDs[$0] }) == nil else {
                    return false
                }
                reading = staleReading
            }
        }
        return !Self.isICloudDriveHalf(reading,
                                       ofListedCloudKitAlbumIDs: listedCloudKitAlbumIDs,
                                       linkedFolderAlbumIDs: linkedFolderAlbumIDs)
            && !ICloudDriveAlbumDeletion.isDeletedAlbumMarker(reading.marker, deletedAlbumIDs: deletedAlbumIDs)
    }

    /// Reads `folder`'s marker in the background. When a reading changes what was
    /// cached, a new album list is announced once the last read in flight has
    /// finished, so a listing that starts reads for many folders announces once.
    private func readFolderMarkerInBackground(_ folder: URL) {
        iCloudDriveFolderMarkers.readInBackground(folder) { [weak self] batchChangedReadings in
            guard batchChangedReadings else { return }
            DispatchQueue.main.async {
                self?.broadcastAlbumsUpdated()
            }
        }
    }

    /// Waits for the marker reads the last listing started. For tests.
    func waitForICloudDriveFolderMarkerReads() async {
        await iCloudDriveFolderMarkers.waitForReads()
    }

    /// Whether the iCloud Drive album folder `folder` is the iCloud Drive half of
    /// a CloudKit album in the list: its marker file names that album, or the
    /// album's `album.json` links the folder and the marker cannot be read here
    /// right now (evicted, or in conflict with a version naming the album). Such a
    /// folder holds the album's media not yet in CloudKit and is not listed as an
    /// album of its own. Any other folder, including one whose marker names an
    /// album not adopted or not openable here, is listed as a plain iCloud Drive
    /// album, so a folder leaves the list only together with the CloudKit album
    /// taking its place.
    ///
    /// - Parameter linkedFolderAlbumIDs: the listed CloudKit albums by the
    ///   root-relative path of the folder each links
    ///   (`CloudKitAlbumMarker.iCloudDriveFolderPath`).
    static func isICloudDriveHalf(folder: URL,
                                  ofListedCloudKitAlbumIDs listedIDs: Set<String>,
                                  linkedFolderAlbumIDs: [String: String] = [:]) -> Bool {
        guard !listedIDs.isEmpty else { return false }
        return isICloudDriveHalf(ICloudDriveFolderMarkerCache.readMarkerFromDisk(of: folder),
                                 ofListedCloudKitAlbumIDs: listedIDs,
                                 linkedFolderAlbumIDs: linkedFolderAlbumIDs)
    }

    /// `isICloudDriveHalf(folder:…)` decided from a reading of the folder's marker.
    static func isICloudDriveHalf(_ reading: ICloudDriveFolderMarkerCache.Reading,
                                  ofListedCloudKitAlbumIDs listedIDs: Set<String>,
                                  linkedFolderAlbumIDs: [String: String] = [:]) -> Bool {
        guard !listedIDs.isEmpty else { return false }
        let marker = reading.marker
        let adoptionState = ICloudDriveAlbumAdoptionState.classify(marker: marker,
                                                                    isAdopted: { listedIDs.contains($0) })
        guard adoptionState.listsFolderAsPlainAlbum else { return true }
        guard let path = reading.folderPath,
              let linkingAlbumID = linkedFolderAlbumIDs[path] else { return false }
        switch marker {
        case .evicted:
            return true
        case .conflicted(let versions):
            return versions.contains { $0.albumID == linkingAlbumID }
        case .absent, .unreadable, .present:
            return false
        }
    }

    /// Leaves out the local album a move back to this device is filling. Its
    /// directory exists from the start of the run, but until finalize the album is
    /// the CloudKit one: listing both shows a duplicate the user could delete, or
    /// save into, mid-move. A local album is hidden only while a CloudKit album it
    /// is the twin of is still listed and a plan names it the destination of a move
    /// back, running or not (a cancelled move keeps its plan for a resume). Once
    /// finalize removes the CloudKit album, the local one shows even before the
    /// plan is deleted. A move's source is never hidden: `planRole` reports the
    /// album's own plan first.
    ///
    /// Only a local album sharing its name and key with a listed CloudKit album
    /// costs a plan lookup, so the listing stays cheap.
    static func excludingMoveBackTwins(_ localAlbums: [Album], cloudKitAlbums: [Album]) -> [Album] {
        let twinIDs = Set(cloudKitAlbums.map { Album.localTwin(of: $0).id })
        guard !twinIDs.isEmpty else { return localAlbums }
        return localAlbums.filter { album in
            guard twinIDs.contains(album.id),
                  case .destination(.toLocal, _) = MigrationPlanStore.planRole(forAlbumID: album.id) else {
                return true
            }
            return false
        }
    }

    /// Picks the album the camera and the launch flow start from. A selected album
    /// that still exists is kept, hidden or not; otherwise the saved selection is
    /// restored, hidden or not. Only when neither exists does it fall back to the
    /// oldest visible album, so a hidden album is never chosen on the user's behalf.
    public func restoreCurrentAlbumFromUserDefaults() {
        let albums = fetchAlbumsFromSources(includingHidden: true)
        if let currentAlbum, albums.contains(where: { $0.id == currentAlbum.id }) {
            return
        }
        if let currentAlbumID = UserDefaultUtils.string(forKey: .currentAlbumID),
           let foundAlbum = albums.first(where: { $0.id == currentAlbumID }) {
            currentAlbum = foundAlbum
        } else {
            currentAlbum = fetchAlbumsFromSources().first
        }
    }

    private func broadcastAlbumsUpdated() {
        albumOperationSubject.send(.albumsUpdated(albums: fetchAlbumsForDisplay()))
    }

    public func notifyAlbumsChanged() {
        broadcastAlbumsUpdated()
    }

    /// - Parameters:
    ///   - keyManager: The key manager for encryption operations
    ///   - syncedDataStore: Optional synced data store for iCloud sync (uses legacy UserDefaults if nil)
    /// Builds the materializer `moveAlbum` uses to download evicted iCloud Drive
    /// files before moving them. Replaced in tests, which have no ubiquity container.
    var makeICloudDriveMaterializer: @MainActor () -> ICloudDriveMaterializing = { ICloudDriveMaterializer() }

    /// Called with each source URL just before `moveAlbum` moves it. Test seam only.
    var willMoveAlbumItem: ((URL) -> Void)?

    required public init(keyManager: KeyManager, syncedDataStore: SyncedDataStore? = nil) {
        self.keyManager = keyManager

        if let defaultStorageLocationValue = UserDefaultUtils.string(forKey: .defaultStorageLocation),
           let defaultStorageLocation = StorageType(rawValue: defaultStorageLocationValue) {
            self._defaultStorageForAlbum = defaultStorageLocation
        } else {
            self._defaultStorageForAlbum = .local
        }

        if let syncedDataStore = syncedDataStore {
            self.albumsSyncedStore = AlbumsSyncedStore(store: syncedDataStore)

            albumsSyncedStore?.externalChangePublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    self.broadcastAlbumsUpdated()
                    self.restoreCurrentAlbumFromUserDefaults()
                }
                .store(in: &syncedStoreCancellables)
        }

        restoreCurrentAlbumFromUserDefaults()
    }

    /// Deletes the album and everything in it. Throws `AlbumError.moveInProgress`,
    /// touching nothing, when the album is the source or destination of a
    /// whole-album move this device knows about (running, paused or failed), or
    /// when any move is running on it: the move's items live on both sides until it
    /// finalizes, and a CloudKit album's record takes every media record already
    /// moved into it with it.
    ///
    /// A CloudKit album partly still in its linked iCloud Drive folder is not in a
    /// move: its delete goes ahead while its blob migration runs, and while a
    /// paused whole-album move into it from that folder waits (`isPausedMoveIntoLinkedAlbum`).
    /// The delete removes the records, the `EncAlbum`, the folder with its marker
    /// file and the migration plans together; see `ICloudDriveAlbumDeletion` for
    /// the order. It throws `ICloudDriveItemDeleteError.folderUnavailable`,
    /// touching nothing, when the album has a component on iCloud Drive and the
    /// folder cannot be verified.
    public func delete(album: Album) throws {
        if Self.refusesDelete(album) {
            printDebug("delete REFUSED album=\(album.id) — a move names the album")
            throw AlbumError.moveInProgress
        }
        let deletion = iCloudDriveAlbumDeletion
        var iCloudDriveFolder: URL?
        if album.storageOption == .cloudKit, let albumID = album.albumID {
            iCloudDriveFolder = try deletion.folderToRemove(for: album)
            if Self.isPausedMoveIntoLinkedAlbum(album) {
                MigrationPlanStore.removeWholeAlbumPlans(intoAlbumID: album.id)
            }
            deletion.markDeleted(albumID: albumID)
        }
        let fileManager = FileManager.default
        let albumURL = album.storageURL

        if fileManager.fileExists(atPath: albumURL.path) {
            try? fileManager.removeItem(at: albumURL)
        }

        wipeImportHistory(album.id)
        dropAlbumStores(album)
        if album.storageOption == .cloudKit {
            removeCloudKitAlbumLocalState(album)
            deleteCloudKitAlbumRecord(album, iCloudDriveFolder: iCloudDriveFolder)
        } else {
            removeNameKeyedAlbumSettings(albumName: album.name)
            if let key = CloudKitMoveNotice.key(for: album) { CloudKitMoveNotice.clear(albumID: key) }
        }

        albumOperationSubject.send(.albumDeleted(album: album))
        broadcastAlbumsUpdated()
        fixUpCurrentAlbum(deletedAlbum: album)
    }

    /// Forgets the albums' index stores and size sidecars, for an album that is gone,
    /// has left its storage, or has a new id: a store kept past that would go on
    /// serving its in-memory index after the file under it was removed or moved.
    private func dropAlbumStores(_ albums: Album...) {
        for album in albums {
            AlbumStoreRegistry.shared.drop(albumWithID: album.id)
        }
    }

    /// Whether a storage move holds `album`: a whole-album plan on this device names
    /// it, or a run of either scope is moving items in or out of it.
    static func isInAMove(_ album: Album) -> Bool {
        MigrationPlanStore.planRole(forAlbumID: album.id) != .none
            || CloudKitMigrationManager.isActive(albumID: album.id)
    }

    /// Whether a move refuses `album`'s delete: any move but a paused one into a
    /// CloudKit album from the iCloud Drive folder it links.
    static func refusesDelete(_ album: Album) -> Bool {
        isInAMove(album) && !isPausedMoveIntoLinkedAlbum(album)
    }

    /// Whether the only move naming the CloudKit album `album` is a whole-album
    /// move into it, not running, from an iCloud Drive folder it links
    /// (`CloudKitMigrationManager.isMoveFromLinkedICloudDriveFolder`). That move
    /// has nothing to roll back to and the album's delete takes its plan with it.
    static func isPausedMoveIntoLinkedAlbum(_ album: Album) -> Bool {
        guard album.storageOption == .cloudKit,
              !CloudKitMigrationManager.isActive(albumID: album.id),
              case .destination(.toCloudKit, isRunning: false) = MigrationPlanStore.planRole(forAlbumID: album.id) else {
            return false
        }
        return CloudKitMigrationManager.isMoveFromLinkedICloudDriveFolder(source: nil, destinationCloudKitAlbumID: album.albumID)
    }

    /// Local-only album removal for the reconciler: cleans up the filesystem,
    /// synced-store entries, and CloudKit discovery artefacts without touching the
    /// remote `EncAlbum` record or enqueueing chunk reclaim — the device that
    /// deleted the album already handled the server side.
    public func applyRemoteAlbumDeletion(album: Album) {
        let fileManager = FileManager.default
        let albumURL = album.storageURL

        if fileManager.fileExists(atPath: albumURL.path) {
            try? fileManager.removeItem(at: albumURL)
        }

        // The album's iCloud Drive folder goes on every device, so a remnant still
        // syncing here never shows as a plain iCloud Drive album.
        var iCloudDriveFolder: URL?
        if album.storageOption == .cloudKit, let albumID = album.albumID {
            iCloudDriveFolder = try? iCloudDriveAlbumDeletion.folderToRemove(for: album)
            iCloudDriveAlbumDeletion.markDeleted(albumID: albumID)
        }

        wipeImportHistory(album.id)
        dropAlbumStores(album)

        if album.storageOption == .cloudKit {
            removeCloudKitAlbumLocalState(album)
            if let albumID = album.albumID {
                let deletion = iCloudDriveAlbumDeletion
                deletion.track(albumID: albumID, Task {
                    await deletion.removeICloudDriveHalf(albumID: albumID, folder: iCloudDriveFolder)
                    Self.removeCloudKitAlbumIndexFiles(album)
                })
            }
        } else {
            removeNameKeyedAlbumSettings(albumName: album.name)
            if let key = CloudKitMoveNotice.key(for: album) { CloudKitMoveNotice.clear(albumID: key) }
        }

        albumOperationSubject.send(.albumDeleted(album: album))
        broadcastAlbumsUpdated()
        fixUpCurrentAlbum(deletedAlbum: album)
    }

    /// Removes a deleted CloudKit album's index and size sidecar again, with the
    /// stores held for them: a blob migration item or folder scan in flight when
    /// the album went can have written them back.
    private static func removeCloudKitAlbumIndexFiles(_ album: Album) {
        AlbumStoreRegistry.shared.drop(albumWithID: album.id)
        try? FileManager.default.removeItem(at: MediaIndexStore.indexURL(for: album))
        try? FileManager.default.removeItem(at: AlbumSizeSidecar.sidecarURL(for: album))
    }

    /// Removes what this device holds for a CloudKit album besides its blob cache:
    /// the encrypted preview of every item in its index, `album.json`, the media
    /// index and the size and cover sidecars. All of it is keyed by the album id, so
    /// a same-named local album's settings are untouched.
    ///
    /// Previews live outside the album, keyed by media id, and the index is the only
    /// list of what the album held. Once it is gone no sync can name those items
    /// again, so they go here, before it. A move between CloudKit albums keeps the
    /// media id, so a preview another CloudKit album still indexes is left to it.
    private func removeCloudKitAlbumLocalState(_ album: Album) {
        let fileManager = FileManager.default
        let mediaIDs = Set(MediaIndexStore.storedEntries(for: album).map(\.id))
        if !mediaIDs.isEmpty {
            let stillIndexed = mediaIDsIndexedByOtherCloudKitAlbums(than: album)
            for mediaID in mediaIDs.subtracting(stillIndexed) {
                try? fileManager.removeItem(at: CloudKitStorageModel.previewURL(forMediaID: mediaID))
            }
        }
        if let albumID = album.albumID {
            try? CloudKitAlbumMarker.remove(albumID: albumID)
            CloudKitMoveNotice.clear(albumID: albumID)
        }
        try? fileManager.removeItem(at: MediaIndexStore.indexURL(for: album))
        try? fileManager.removeItem(at: AlbumSizeSidecar.sidecarURL(for: album))
        try? fileManager.removeItem(at: AlbumCoverSidecar.sidecarURL(for: album))
    }

    private func mediaIDsIndexedByOtherCloudKitAlbums(than album: Album) -> Set<String> {
        let storedKeys = (try? keyManager.storedKeys()) ?? []
        var mediaIDs = Set<String>()
        for entry in CloudKitAlbumMarker.all() where entry.albumID != album.albumID {
            guard let other = cloudKitAlbum(albumID: entry.albumID, marker: entry.marker,
                                            storedKeys: storedKeys) else { continue }
            mediaIDs.formUnion(MediaIndexStore.storedEntries(for: other).map(\.id))
        }
        return mediaIDs
    }

    /// Removes the hidden flag and cover a local or iCloud Drive album keeps under
    /// its name.
    private func removeNameKeyedAlbumSettings(albumName: String) {
        albumsSyncedStore?.deleteAlbum(name: albumName)
        removeLegacyHiddenKey(albumName: albumName)
        removeLegacyCoverImageKey(albumName: albumName)
    }

    /// After deleting the current album, fall back to the first remaining album.
    private func fixUpCurrentAlbum(deletedAlbum: Album) {
        guard currentAlbum?.id == deletedAlbum.id else { return }
        currentAlbum = fetchAlbumsFromSources().first
    }

    // MARK: - CloudKit album record sync

    private func cloudKitAlbumMarker(_ album: Album) -> CloudKitAlbumMarker? {
        album.albumID.flatMap { CloudKitAlbumMarker.read(albumID: $0) }
    }

    /// Applies `change` to a CloudKit album's `album.json`, marks the fields it
    /// changed dirty and saves the album record from it. The marker stays dirty until a save succeeds, and
    /// `CloudKitAlbumReconciler` retries dirty markers on every pass. An album with no
    /// marker is not on this device, so nothing is written.
    ///
    /// - Returns: whether `album.json` was written.
    @discardableResult
    func updateCloudKitAlbumMarker(_ album: Album, _ change: (inout CloudKitAlbumMarker) -> Void) -> Bool {
        guard CloudKitAlbumMarker.withExclusiveAccess({ writeChangedMarker(of: album, change) }) else { return false }
        pushCloudKitAlbumRecord(album)
        return true
    }

    /// The `album.json` half of `updateCloudKitAlbumMarker`, called with exclusive
    /// access to the markers.
    private func writeChangedMarker(of album: Album, _ change: (inout CloudKitAlbumMarker) -> Void) -> Bool {
        guard album.storageOption == .cloudKit,
              let albumID = album.albumID,
              var marker = CloudKitAlbumMarker.read(albumID: albumID) else {
            printDebug("updateCloudKitAlbumMarker skip album=\(album.id) reason=noMarker")
            return false
        }
        let before = marker
        change(&marker)
        let touched = marker.fields(differingFrom: before)
        if !before.dirty {
            marker.dirtyFields = touched
        } else if let pending = before.dirtyFields {
            marker.dirtyFields = pending.union(touched)
        }
        marker.dirty = true
        do {
            try marker.write(albumID: albumID)
        } catch {
            printDebug("updateCloudKitAlbumMarker write FAILED albumID=\(albumID) error=\(error)")
            return false
        }
        return true
    }

    /// Upsert the album's `EncAlbum` record from its `album.json` so it syncs across
    /// devices. Fire-and-forget: the marker already makes the album usable locally.
    /// A successful save clears the marker's `dirty` flag if the marker is unchanged
    /// since; a failed one leaves it for `CloudKitAlbumReconciler` to retry. No-op for
    /// non-CloudKit albums, albums with no marker, and when CloudKit is unavailable
    /// (the store guards on account status, so the `try?` discards that error).
    private func pushCloudKitAlbumRecord(_ album: Album) {
        guard album.storageOption == .cloudKit,
              let albumID = album.albumID,
              let marker = CloudKitAlbumMarker.read(albumID: albumID) else { return }
        let pushed = Album(encryptedName: marker.encName, storageOption: .cloudKit,
                           creationDate: marker.createdAt, key: album.key, albumID: albumID)
        guard let albumFingerprint = CloudKitKeyStamp.provenAlbumFingerprint(for: pushed,
                                                                             keyManager: keyManager) else { return }
        let upload = CloudKitAlbumUpload(albumID: albumID,
                                         encName: marker.encName,
                                         createdAt: marker.createdAt,
                                         isHidden: marker.isHidden,
                                         keyFingerprint: albumFingerprint,
                                         coverMediaID: marker.coverMediaID)
        let store = CloudKitStoreProvider.makeStore(albumID)
        Task {
            guard (try? await store.saveAlbum(upload)) != nil else { return }
            CloudKitAlbumPublishRegistry().markConfirmedOnServer(albumID)
            do {
                try CloudKitAlbumMarker.clearDirty(albumID: albumID, ifUnchangedFrom: marker)
            } catch {
                Self.printDebug("pushCloudKitAlbumRecord clearDirty FAILED albumID=\(albumID) error=\(error)")
            }
        }
    }

    /// Delete the album's `EncAlbum` record (cross-device delete). The durable
    /// intent is persisted FIRST: a fire-and-forget call alone loses the delete when
    /// the device is offline or the app is killed before the task runs — and a live
    /// remote record with no local marker would then be re-materialized by the album
    /// reconciler, resurrecting the "deleted" album on this device and every other.
    /// The reconciler drains the queue and refuses to re-materialize pending albums
    /// until the delete is confirmed.
    ///
    /// The record's media parent to it with `.deleteSelf`, so this reclaims their
    /// blobs too — which the old soft delete never did, because `.deleteSelf`
    /// cascades on a real delete only.
    ///
    /// The album's iCloud Drive half goes first
    /// (`ICloudDriveAlbumDeletion.removeICloudDriveHalf`): a blob migration item in
    /// flight lands its record and chunks before the members are listed, so the
    /// cascade and the chunk reclaim take it too.
    private func deleteCloudKitAlbumRecord(_ album: Album, iCloudDriveFolder: URL?) {
        guard album.storageOption == .cloudKit,
              let albumID = album.albumID else { return }
        let queue = CloudKitAlbumDeleteQueue()
        queue.enqueue(albumID)
        let publishRegistry = CloudKitAlbumPublishRegistry()
        let store = CloudKitStoreProvider.makeStore(albumID)
        let deletion = iCloudDriveAlbumDeletion
        deletion.track(albumID: albumID, Task {
            await deletion.removeICloudDriveHalf(albumID: albumID, folder: iCloudDriveFolder)
            Self.removeCloudKitAlbumIndexFiles(album)
            // Queue the chunked members' blob-zone reclaim BEFORE the album
            // record goes: the `.deleteSelf` cascade covers every `EncMedia` and
            // its assets, but chunk records live in a different zone with no
            // references, so nothing cascades to them. Once queued, any album's
            // next sync drains them (the cascaded `EncMedia` resolves as
            // already-gone and the chunks are deleted). If the membership query
            // fails, the album stays queued and the reconciler retries on its
            // next pass — the destructive erase's blob-zone wipe remains the
            // backstop.
            do {
                let members = try await store.fetchMetadata(albumID: albumID, includeThumbnail: false)
                let mediaDeleteQueue = CloudKitMediaDeleteQueue()
                for meta in members where meta.chunkCount > 0 {
                    // A move reassigns the record to another album, and the
                    // eventually-consistent query may still return it here. Confirm
                    // the record still belongs HERE before enqueueing a chunk delete
                    // that would destroy the other album's data.
                    if let currentOwner = try await store.confirmAlbum(recordName: meta.recordName),
                       currentOwner != albumID {
                        Self.printDebug("deleteCloudKitAlbumRecord skip chunk reclaim recordName=\(meta.recordName) — now owned by \(currentOwner)")
                        continue
                    }
                    mediaDeleteQueue.enqueue(meta.recordName, chunkCount: meta.chunkCount)
                }
            } catch {
                Self.printDebug("deleteCloudKitAlbumRecord chunk enumeration FAILED albumID=\(albumID) — chunked members' blob records may be orphaned until erase raw=\(error)")
                return
            }
            // A move that started on the album since `delete` checked it leaves the
            // delete queued: the reconciler's drain issues it only once the
            // membership check finds nothing the move put there.
            if Self.isInAMove(album) {
                Self.printDebug("deleteCloudKitAlbumRecord deferred albumID=\(albumID) — a move now names the album; left queued for the reconciler")
                return
            }
            do {
                try await store.deleteAlbum(albumID: albumID)
                queue.remove(albumID)
                publishRegistry.forget(albumID)
            } catch {
                // Left queued — the album reconciler retries on its next pass.
            }
        })
    }

    /// `AlbumManaging.adoptCloudKitAlbum`: materialize an album the reconciler
    /// discovered in CloudKit through the manager, so observers receive the same
    /// broadcasts a locally created album produces (grid refresh, current-album
    /// consistency) instead of the marker appearing behind everyone's back.
    ///
    /// `album.json` takes the record's `encName` byte for byte, so the album this
    /// device shows is the one the record names, under the record's id.
    public func adoptCloudKitAlbum(record: CloudKitAlbumMetadata, key: PrivateKey) {
        adoptCloudKitAlbum(record: record, key: key, linkingICloudDriveFolder: nil)
    }

    /// The link goes into the same `album.json` write that adopts the album. The
    /// album list hides an iCloud Drive folder whose marker file names a listed
    /// CloudKit album, so that one write is what replaces the folder with the
    /// CloudKit album in the list.
    public func adoptCloudKitAlbum(record: CloudKitAlbumMetadata, key: PrivateKey, linkingICloudDriveFolder folder: URL?) {
        let album = Album(encryptedName: record.encName, storageOption: .cloudKit,
                          creationDate: record.createdAt, key: key, albumID: record.albumID)
        var marker = CloudKitAlbumMarker(encName: record.encName,
                                         createdAt: record.createdAt,
                                         isHidden: record.isHidden,
                                         coverMediaID: record.coverMediaID,
                                         keyFingerprint: key.keyFingerprint,
                                         dirty: false)
        if let folder {
            marker.linkICloudDriveFolder(folder)
        }
        do {
            try marker.write(albumID: record.albumID)
        } catch {
            printDebug("adoptCloudKitAlbum marker write FAILED albumID=\(record.albumID) error=\(error)")
        }
        albumOperationSubject.send(.albumCreated(album: album))
        broadcastAlbumsUpdated()
        if currentAlbum == nil {
            currentAlbum = album
        }
    }

    public func setAlbumCoverImage(album: Album, image: InteractableMedia<EncryptedMedia>) {
        if album.storageOption == .cloudKit {
            updateCloudKitAlbumMarker(album) { $0.coverMediaID = image.id }
            return
        }
        if let syncedStore = albumsSyncedStore {
            do {
                try syncedStore.setCoverImageId(album.name, coverImageId: image.id)
                removeLegacyCoverImageKey(albumName: album.name)
                return
            } catch {
                printDebug("Failed to set cover image in synced store: \(error)")
            }
        }
        legacyDefaults.set(image.id, forKey: Self.legacyCoverImageKey(albumName: album.name))
    }

    public func removeAlbumCover(album: Album) {
        if album.storageOption == .cloudKit {
            updateCloudKitAlbumMarker(album) { $0.coverMediaID = CloudKitAlbumMarker.disabledCoverID }
            return
        }
        if let syncedStore = albumsSyncedStore {
            do {
                try syncedStore.setCoverImageId(album.name, coverImageId: "none")
                removeLegacyCoverImageKey(albumName: album.name)
                return
            } catch {
                printDebug("Failed to remove cover image in synced store: \(error)")
            }
        }
        legacyDefaults.set("none", forKey: Self.legacyCoverImageKey(albumName: album.name))
    }

    public func resetAlbumCover(album: Album) {
        if album.storageOption == .cloudKit {
            updateCloudKitAlbumMarker(album) { $0.coverMediaID = nil }
            // The synced cover cached from the record would otherwise stand in for it.
            try? FileManager.default.removeItem(at: AlbumCoverSidecar.sidecarURL(for: album))
            return
        }
        if let syncedStore = albumsSyncedStore {
            do {
                try syncedStore.setCoverImageId(album.name, coverImageId: nil)
                removeLegacyCoverImageKey(albumName: album.name)
                return
            } catch {
                printDebug("Failed to reset cover image in synced store: \(error)")
            }
        }
        legacyDefaults.removeObject(forKey: Self.legacyCoverImageKey(albumName: album.name))
    }

    /// The album's chosen cover: a media id, `"none"` when the cover is turned off,
    /// or nil when the album picks its own. A CloudKit album reads its `album.json`.
    public func getAlbumCoverImageId(album: Album) -> String? {
        if album.storageOption == .cloudKit {
            return cloudKitAlbumMarker(album)?.coverMediaID
        }
        if let syncedStore = albumsSyncedStore {
            do {
                if let id = try syncedStore.getCoverImageId(album.name) {
                    return id
                }
                let legacyKey = Self.legacyCoverImageKey(albumName: album.name)
                if let legacyValue = legacyDefaults.string(forKey: legacyKey) {
                    try syncedStore.setCoverImageId(album.name, coverImageId: legacyValue)
                    removeLegacyCoverImageKey(albumName: album.name)
                    return legacyValue
                }
                return nil
            } catch {
                printDebug("Failed to read cover image from synced store: \(error)")
            }
        }
        return legacyDefaults.string(forKey: Self.legacyCoverImageKey(albumName: album.name))
    }

    /// Writes a local album's cover (a media id, or `"none"`) under its name.
    private func setNameKeyedCoverImageId(_ coverImageId: String, albumName: String) {
        if let syncedStore = albumsSyncedStore {
            do {
                try syncedStore.setCoverImageId(albumName, coverImageId: coverImageId)
                removeLegacyCoverImageKey(albumName: albumName)
                return
            } catch {
                printDebug("Failed to set cover image in synced store: \(error)")
            }
        }
        legacyDefaults.set(coverImageId, forKey: Self.legacyCoverImageKey(albumName: albumName))
    }

    public func isAlbumCoverImageDisabled(album: Album) -> Bool {
        return getAlbumCoverImageId(album: album) == "none"
    }

    // MARK: - Legacy key helpers

    private static func legacyCoverImageKey(albumName: String) -> String {
        "albumCoverImage(albumName: \"\(albumName)\")"
    }

    private static func legacyHiddenKey(albumName: String) -> String {
        "isAlbumHidden(name: \"\(albumName)\")"
    }

    private var legacyDefaults: UserDefaults {
        UserDefaults(suiteName: UserDefaultUtils.appGroup) ?? .standard
    }

    private func removeLegacyCoverImageKey(albumName: String) {
        let key = Self.legacyCoverImageKey(albumName: albumName)
        legacyDefaults.removeObject(forKey: key)
        NSUbiquitousKeyValueStore.default.removeObject(forKey: key)
    }

    private func removeLegacyHiddenKey(albumName: String) {
        let key = Self.legacyHiddenKey(albumName: albumName)
        legacyDefaults.removeObject(forKey: key)
        NSUbiquitousKeyValueStore.default.removeObject(forKey: key)
    }

    @discardableResult public func create(name: String, storageOption: StorageType) throws -> Album  {
        try validateAlbumName(name: name)
        if storageOption == .icloud {
            throw AlbumError.iCloudDriveDeprecated
        }
        guard let currentKey = keyManager.currentKey else {
            throw AlbumError.noCurrentKeySet
        }

        if let existingAlbum = fetchAlbumsFromSources(includingHidden: true).first(where: { $0.name == name }) {
            return existingAlbum
        }

        let album = Album(name: name,
                          storageOption: storageOption,
                          creationDate: Date(),
                          key: currentKey,
                          albumID: storageOption == .cloudKit ? UUID().uuidString : nil)
        printDebug("Starting album creation process")

        let fileManager = FileManager.default
        let albumURL = album.storageURL

        printDebug("File manager and album URL are set up")

        printDebug("Checking if the directory exists at path: \(albumURL.path)")
        if fileManager.fileExists(atPath: albumURL.path) {
            printDebug("Directory already exists, throwing albumExists error")
            throw AlbumError.albumExists
        }

        printDebug("Directory does not exist, proceeding to create it")

        try fileManager.createDirectory(
            at: albumURL,
            withIntermediateDirectories: true,
            attributes: nil
        )

        if storageOption == .cloudKit, let albumID = album.albumID {
            try CloudKitAlbumMarker(album: album, isHidden: false, dirty: true).write(albumID: albumID)
            // Proving the key fingerprint reads the keychain. The caller opens the album as
            // soon as this returns, and the dirty marker already makes the album usable.
            Task.detached(priority: .utility) { [self] in
                self.pushCloudKitAlbumRecord(album)
            }
        }

        printDebug("Directory created successfully")
        printDebug("Broadcasting album creation")
        // Every album-list observer refreshes on `.albumCreated`, so no `.albumsUpdated`
        // follows it: that would rescan every album and key on the caller's thread, then
        // again in each observer, before the new album can open.
        albumOperationSubject.send(.albumCreated(album: album))
        return album
    }

    
    /// Moves an iCloud Drive (or local) album's files into local storage.
    ///
    /// Runs off the main actor. Every file is downloaded through the iCloud Drive
    /// materializer before it moves, so an evicted file's `.icloud` placeholder is
    /// never what lands in local storage. A file that cannot be downloaded or moved
    /// stays where it is; the source directory is removed only once every file has
    /// moved, and otherwise the call throws `AlbumError.itemsStayedInICloudDrive`
    /// naming what stayed, leaving the album readable in both places.
    ///
    /// When the destination already holds a file of the same name, identical bytes
    /// drop the source copy (the destination is a confirmed copy) and different
    /// bytes keep both, the moved one under a new name.
    public func moveAlbum(album: Album,
                          toStorage: StorageType,
                          onProgress: @escaping @Sendable (AlbumMoveProgress) -> Void) async throws -> Album {
        if toStorage == .icloud {
            throw AlbumError.iCloudDriveDeprecated
        }
        if toStorage == .cloudKit {
            throw AlbumError.migrationRequiredForCloudKit
        }
        if album.storageOption == .cloudKit {
            throw AlbumError.downloadRequiredFromCloudKit
        }
        let fileManager = FileManager.default
        let sourceDirectory = album.storageOption.modelForType.init(album: album).baseURL
        printDebug("Starting the move process for album: \(album.name)")
        printDebug("Current storage URL: \(sourceDirectory)")

        guard fileManager.fileExists(atPath: sourceDirectory.path) else {
            printDebug("Album not found at the source location.")
            throw AlbumError.albumNotFoundAtSourceLocation
        }

        let destinationDirectory = LocalStorageModel(album: album).baseURL
        printDebug("New storage URL: \(destinationDirectory)")

        if !fileManager.fileExists(atPath: destinationDirectory.path) {
            printDebug("Destination directory does not exist. Creating new directory.")
            try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true, attributes: nil)
        }

        let entries = try fileManager.contentsOfDirectory(at: sourceDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: [])
        var files: [URL] = []
        var stayed: [String] = []
        var seen = Set<String>()
        for entry in entries {
            if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                printDebug("Leaving directory \(entry.lastPathComponent) in place; only files are moved")
                stayed.append(entry.lastPathComponent)
                continue
            }
            // A `.<name>.icloud` placeholder stands for `<name>`; the file moved is
            // always the materialized one, never the placeholder.
            let name = ICloudPlaceholderName.materializedFilename(from: entry.lastPathComponent)
            guard seen.insert(name).inserted else { continue }
            files.append(sourceDirectory.appendingPathComponent(name))
        }

        let total = files.count
        var completed = 0
        onProgress(AlbumMoveProgress(completed: 0, total: total))

        let materializer = await makeICloudDriveMaterializer()
        let batchSize = max(ICloudDriveMigrationBatchSize.current, 1)
        for batchStart in stride(from: 0, to: files.count, by: batchSize) {
            let batch = Array(files[batchStart..<min(batchStart + batchSize, files.count)])
            let results = await materializer.materialize(batch, inAlbumDirectory: sourceDirectory, onProgress: { _ in })
            for url in batch {
                defer {
                    completed += 1
                    onProgress(AlbumMoveProgress(completed: completed, total: total))
                }
                switch results[url] {
                case .success(let downloaded)?:
                    guard ICloudPlaceholderName.isMaterialized(downloaded) else {
                        printDebug("\(url.lastPathComponent) is still a placeholder after download; leaving it in iCloud Drive")
                        stayed.append(url.lastPathComponent)
                        continue
                    }
                    do {
                        try moveDownloadedAlbumItem(downloaded, into: destinationDirectory)
                    } catch {
                        printDebug("Could not move \(url.lastPathComponent): \(error); leaving it in iCloud Drive")
                        stayed.append(url.lastPathComponent)
                    }
                case .failure(let error)?:
                    printDebug("Could not download \(url.lastPathComponent): \(error); leaving it in iCloud Drive")
                    stayed.append(url.lastPathComponent)
                case nil:
                    printDebug("No download result for \(url.lastPathComponent); leaving it in iCloud Drive")
                    stayed.append(url.lastPathComponent)
                }
            }
        }

        if stayed.isEmpty {
            let leftovers = (try? fileManager.contentsOfDirectory(atPath: sourceDirectory.path)) ?? []
            if leftovers.isEmpty {
                printDebug("Source directory is empty after moving files. Deleting source directory.")
                try fileManager.removeItem(at: sourceDirectory)
            } else {
                printDebug("Source directory still holds \(leftovers.count) item(s); keeping it")
                stayed = leftovers
            }
        }

        guard stayed.isEmpty else {
            printDebug("Move of album \(album.name) left \(stayed.count) item(s) in place: \(stayed)")
            broadcastAlbumsUpdated()
            throw AlbumError.itemsStayedInICloudDrive(filenames: stayed.sorted())
        }

        var movedAlbum = album
        movedAlbum.storageOption = toStorage
        wipeImportHistory(album.id, movedAlbum.id)
        dropAlbumStores(album, movedAlbum)
        albumOperationSubject.send(.albumMoved(album: movedAlbum))
        broadcastAlbumsUpdated()
        printDebug("Completed the move process for album: \(album.name)")
        return movedAlbum
    }

    /// Moves one downloaded file into `destinationDirectory`, resolving a name
    /// collision: identical bytes drop the source copy, different bytes keep both.
    private func moveDownloadedAlbumItem(_ sourceURL: URL, into destinationDirectory: URL) throws {
        let fileManager = FileManager.default
        let destinationURL = destinationDirectory.appendingPathComponent(sourceURL.lastPathComponent)
        willMoveAlbumItem?(sourceURL)

        guard fileManager.fileExists(atPath: destinationURL.path) else {
            try fileManager.moveItem(at: sourceURL, to: destinationURL)
            return
        }
        if fileManager.contentsEqual(atPath: sourceURL.path, andPath: destinationURL.path) {
            printDebug("\(sourceURL.lastPathComponent) already exists at the destination with identical contents; removing the source copy")
            try fileManager.removeItem(at: sourceURL)
            return
        }
        let keptURL = Self.uniqueDestinationURL(for: sourceURL.lastPathComponent, in: destinationDirectory)
        printDebug("\(sourceURL.lastPathComponent) differs from the file already at the destination; keeping both, moved copy saved as \(keptURL.lastPathComponent)")
        try fileManager.moveItem(at: sourceURL, to: keptURL)
    }

    /// `<id>-<n>.<extensions>` for the first `n` not already taken in `directory`.
    static func uniqueDestinationURL(for filename: String, in directory: URL) -> URL {
        let stem = filename.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? filename
        let suffix = filename.dropFirst(stem.count)
        var index = 1
        while true {
            let candidate = directory.appendingPathComponent("\(stem)-\(index)\(suffix)")
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            index += 1
        }
    }

    /// Completes a resumable local/iCloud -> CloudKit migration by flipping the
    /// album's storage *identity* (the bytes are already in CloudKit + its on-device
    /// cache; the migration engine uploaded and deleted every file). Writes
    /// `albums/<albumID>/album.json` so the album is found as a CloudKit album, drops
    /// the drained source directory so it isn't also discovered as an empty
    /// source-storage album, and broadcasts the change so the grid refreshes.
    ///
    /// The source's hidden flag and cover move into `album.json`, and its name-keyed
    /// settings are removed once its directory is gone. A move into a CloudKit album
    /// this device already holds keeps that album's `album.json` as it is.
    @discardableResult
    public func finalizeMigrationToCloudKit(album: Album, albumID: String) throws -> Album {
        let cloudKitAlbum: Album
        if let existing = CloudKitAlbumMarker.read(albumID: albumID) {
            cloudKitAlbum = Album(encryptedName: existing.encName, storageOption: .cloudKit,
                                  creationDate: existing.createdAt, key: album.key, albumID: albumID)
        } else {
            cloudKitAlbum = Album.cloudKitTwin(of: album, albumID: albumID)
            try CloudKitAlbumMarker(album: cloudKitAlbum,
                                    isHidden: isAlbumHidden(album),
                                    coverMediaID: getAlbumCoverImageId(album: album),
                                    dirty: true).write(albumID: albumID)
        }
        guard CloudKitAlbumMarker.exists(albumID: albumID) else {
            throw AlbumError.cloudKitMarkerWriteFailed
        }
        pushCloudKitAlbumRecord(cloudKitAlbum)

        if album.storageOption != .cloudKit {
            let sourceModel = album.storageOption.modelForType.init(album: album)
            if Album.removeDrainedSourceDirectory(at: sourceModel.baseURL) {
                removeNameKeyedAlbumSettings(albumName: album.name)
            }
        }

        wipeImportHistory(album.id, cloudKitAlbum.id)
        if album.storageOption != .cloudKit { dropAlbumStores(album) }
        if currentAlbum?.id == album.id { currentAlbum = cloudKitAlbum }
        albumOperationSubject.send(.albumMoved(album: cloudKitAlbum))
        broadcastAlbumsUpdated()
        return cloudKitAlbum
    }

    /// Completes a whole CloudKit album's move back to local storage. The engine has
    /// already copied and verified every item into the local layout and removed
    /// every media record; this drops what is left of the album in CloudKit and on
    /// this device: the album record, `album.json`, the blob cache, both indexes and
    /// the sidecars. The album id goes with them; a later move back to CloudKit
    /// resolves a new one. `album.json` going is what makes the local album
    /// discoverable, so a failure to remove it throws and the engine keeps its
    /// checkpoint to retry.
    ///
    /// The hidden flag and cover in `album.json` move to the local album's name-keyed
    /// settings.
    ///
    /// The album record is deleted only after `CloudKitAlbumMembership` finds nothing
    /// but `movedRecordNames` pointing at it: every media record parents to it with
    /// `.deleteSelf`, so the delete would take any other member with it. Otherwise,
    /// or when the check cannot run, it throws before touching anything, leaving
    /// the record, `album.json`, the blob cache and the indexes as they are.
    @discardableResult
    public func finalizeMigrationToLocal(album: Album, movedRecordNames: Set<String>) async throws -> Album {
        let localAlbum = Album.localTwin(of: album)
        let marker = cloudKitAlbumMarker(album)
        if let albumID = album.albumID {
            let store = CloudKitStoreProvider.makeStore(albumID)
            let remaining = try await CloudKitAlbumMembership.members(ofAlbumID: albumID, store: store)
                .excluding(movedRecordNames)
            guard remaining.isEmpty else {
                printDebug("finalizeMigrationToLocal REFUSED album=\(album.name) — records=\(remaining.records.count) queued=\(remaining.queuedUploads.count) still point at the album record")
                throw AlbumError.albumStillHasMembers
            }
            let queue = CloudKitAlbumDeleteQueue()
            queue.enqueue(albumID, requiresNoMembers: true)
            do {
                try await store.deleteAlbum(albumID: albumID)
                queue.remove(albumID)
                CloudKitAlbumPublishRegistry().forget(albumID)
            } catch {
                printDebug("finalizeMigrationToLocal album delete FAILED album=\(album.name) — left queued for retry raw=\(error)")
            }
            try CloudKitAlbumMarker.remove(albumID: albumID)
        }
        try? FileManager.default.removeItem(at: CloudKitStorageModel(album: album).baseURL)
        try? FileManager.default.removeItem(at: MediaIndexStore.indexURL(for: album))
        try? FileManager.default.removeItem(at: MediaIndexStore.indexURL(for: localAlbum))
        try? FileManager.default.removeItem(at: AlbumSizeSidecar.sidecarURL(for: album))
        try? FileManager.default.removeItem(at: AlbumCoverSidecar.sidecarURL(for: album))
        dropAlbumStores(album, localAlbum)

        if let marker {
            removeNameKeyedAlbumSettings(albumName: localAlbum.name)
            if marker.isHidden {
                setIsAlbumHidden(true, album: localAlbum)
            }
            if let coverMediaID = marker.coverMediaID {
                setNameKeyedCoverImageId(coverMediaID, albumName: localAlbum.name)
            }
        }
        wipeImportHistory(album.id, localAlbum.id)

        if currentAlbum?.id == album.id { currentAlbum = localAlbum }
        albumOperationSubject.send(.albumMoved(album: localAlbum))
        broadcastAlbumsUpdated()
        printDebug("finalizeMigrationToLocal completed album=\(album.name)")
        return localAlbum
    }

    /// Renames an album in place. A local album's directory moves to the new name's
    /// ciphertext, carrying its name-keyed hidden flag and cover, and its unfinished
    /// storage moves: a local album's id is its name, so every plan naming it moves
    /// with it (`MigrationPlanStore.carryPlans`). A CloudKit album keeps its id and
    /// everything keyed by it: only `encName` in `album.json` changes, and the record
    /// is saved from it in the background (see `updateCloudKitAlbumMarker`).
    ///
    /// A CloudKit album partly still in its linked iCloud Drive folder is renamed
    /// the same way, while its blob migration runs: the folder keeps its name, so
    /// older builds go on showing a stable folder, and its marker file, which names
    /// the album by id, links it either way.
    ///
    /// Throws `.albumExists` when any other album on this device, hidden or not and in
    /// any storage, already has the name, and `.moveInProgress` while a storage move
    /// is running on the album.
    public func renameAlbum(album: Album, to newName: String) throws -> Album {
        try validateAlbumName(name: newName)
        if newName == album.name {
            return album
        }
        if CloudKitMigrationManager.isActive(albumID: album.id) {
            throw AlbumError.moveInProgress
        }
        if albumNamed(newName, otherThan: album) != nil {
            throw AlbumError.albumExists
        }
        guard var albumToUpdate = fetchAlbumsFromSources(includingHidden: true).first(where: { $0.id == album.id }) else {
            throw AlbumError.albumNotFoundAtSourceLocation
        }

        if album.storageOption == .cloudKit {
            albumToUpdate.name = newName
            let encName = albumToUpdate.encryptedPathComponent
            guard updateCloudKitAlbumMarker(albumToUpdate, { $0.encName = encName }) else {
                throw AlbumError.albumNotFoundAtSourceLocation
            }
            if currentAlbum?.id == album.id {
                currentAlbum = albumToUpdate
            }
            albumOperationSubject.send(.albumRenamed(album: albumToUpdate))
            broadcastAlbumsUpdated()
            return albumToUpdate
        }

        // The synced store keys the hidden flag and cover by name, so both are read
        // before the rename and written under the new name after it.
        let wasHidden = isAlbumHidden(album)
        let coverId = getAlbumCoverImageId(album: album)

        let renamedFrom = albumToUpdate
        albumToUpdate.name = newName
        let fileManager = FileManager.default
        let oldURL = album.storageURL
        let newURL = oldURL.deletingLastPathComponent().appendingPathComponent(albumToUpdate.encryptedPathComponent)

        if fileManager.fileExists(atPath: oldURL.path) {
            try fileManager.moveItem(at: oldURL, to: newURL)
        } else {
            throw AlbumError.albumNotFoundAtSourceLocation
        }

        if wasHidden {
            setIsAlbumHidden(true, album: albumToUpdate)
        }
        if let coverId {
            if let syncedStore = albumsSyncedStore {
                try? syncedStore.setCoverImageId(albumToUpdate.name, coverImageId: coverId)
            } else {
                legacyDefaults.set(coverId, forKey: Self.legacyCoverImageKey(albumName: albumToUpdate.name))
            }
        }
        albumsSyncedStore?.deleteAlbum(name: album.name)
        removeLegacyHiddenKey(albumName: album.name)
        removeLegacyCoverImageKey(albumName: album.name)
        if let oldKey = CloudKitMoveNotice.key(for: renamedFrom), let newKey = CloudKitMoveNotice.key(for: albumToUpdate) {
            CloudKitMoveNotice.carry(from: oldKey, to: newKey)
        }

        do {
            let carried = try MigrationPlanStore.carryPlans(acrossRenameOf: renamedFrom, to: albumToUpdate,
                                                            otherAlbums: fetchAlbumsFromSources(includingHidden: true))
            // A move of the whole album can already have an `album.json` for its
            // destination, adopted from the server mid-move. Finalize keeps that
            // marker, so it takes the new name now.
            for plan in carried where plan.scope == .album {
                guard let twinID = plan.destination.cloudKitAlbumID else { continue }
                let twin = Album.cloudKitTwin(of: albumToUpdate, albumID: twinID)
                let encName = twin.encryptedPathComponent
                _ = updateCloudKitAlbumMarker(twin) { $0.encName = encName }
            }
        } catch {
            printDebug("renameAlbum could not carry the album's pending moves: \(error)")
        }

        dropAlbumStores(renamedFrom)

        // A local album's id is its name, so its history file moves with the rename.
        do {
            try AlbumImportHistory.moveFile(fromAlbumId: album.id, toAlbumId: albumToUpdate.id)
        } catch {
            printDebug("Could not carry import history over to renamed album \(newName): \(error)")
        }

        albumOperationSubject.send(.albumRenamed(album: albumToUpdate))
        broadcastAlbumsUpdated()
        if currentAlbum?.id == album.id {
            currentAlbum = albumToUpdate
        }
        return albumToUpdate
    }

    /// Removes the import history kept under each album id. Moving an album starts
    /// its history over: nothing is carried across storage types.
    private func wipeImportHistory(_ albumIds: String...) {
        for albumId in albumIds {
            do {
                try AlbumImportHistory.deleteFile(forAlbumId: albumId)
            } catch {
                printDebug("Could not remove import history for album id \(albumId): \(error)")
            }
        }
    }

    public func storageModel(for album: Album) -> DataStorageModel? {
        album.storageOption.modelForType.init(album: album)
    }

    public func validateAlbumName(name: String) throws {
        try AlbumNameValidator.validate(name)
    }

    public func albumMediaCount(album: Album) -> Int {
        // CloudKit albums keep membership in the synced index, not as on-disk files —
        // a directory scan would report 0 on a metadata-only device.
        if album.storageOption == .cloudKit {
            return MediaIndexStore.entryCount(for: album)
        }
        let storageModel = storageModel(for: album)
        return storageModel?.countOfFiles(matchingFileExtension: [MediaType.photo.encryptedFileExtension, MediaType.video.encryptedFileExtension]) ?? 0
    }

    /// Builds the CloudKit album a marker describes, with the key that encrypted its
    /// name. Nil when no held key opens the name: a CloudKit album never falls back
    /// to the current key, since the name ciphertext always came from a real key.
    private func cloudKitAlbum(albumID: String,
                               marker: CloudKitAlbumMarker,
                               storedKeys: [PrivateKey]) -> Album? {
        switch keyDiscovery.key(forEncryptedAlbumName: marker.encName,
                                hint: marker.keyFingerprint,
                                storedKeysSnapshot: storedKeys) {
        case .resolved(let key):
            return Album(encryptedName: marker.encName,
                         storageOption: .cloudKit,
                         creationDate: marker.createdAt,
                         key: key,
                         albumID: albumID)
        case .notProvable, .noKnownKey:
            return nil
        }
    }

    /// Builds the album a directory represents, keyed by the key that actually
    /// encrypted it.
    ///
    /// The directory name IS the album's name encrypted with the album's own key, so
    /// the key is recoverable from it by trying candidates and keeping the one that
    /// authenticates. Names cannot identify a key here: every key is named
    /// `encamera_default_key`.
    ///
    /// When no held key opens the name, the album does not simply take the current
    /// key. `Album.key` feeds the album's media index and its CloudKit hash and is the
    /// key new media is written under, so a key that cannot read the album's contents
    /// would write media its other contents do not share. It takes a key only once a
    /// probe shows that key opens the media (`albumFromReadableContents`), and is
    /// otherwise reported locked.
    private func matchAlbumToKeyIfNeeded(albumName: String,
                                         directoryURL: URL,
                                         storageType: StorageType,
                                         creationDate: Date,
                                         storedKeys: [PrivateKey]) -> Album? {
        switch keyDiscovery.key(forEncryptedAlbumName: albumName, storedKeysSnapshot: storedKeys) {
        case .resolved(let key):
            return Album(encryptedName: albumName, storageOption: storageType, creationDate: creationDate, key: key)
        case .notProvable:
            // A legacy plaintext directory name, which no key encrypted. The current
            // key is as good an answer as exists, and is what shipped.
            guard let key = keyManager.currentKey else { return nil }
            return Album(encryptedName: albumName, storageOption: storageType, creationDate: creationDate, key: key)
        case .noKnownKey:
            return albumFromReadableContents(albumName: albumName,
                                             directoryURL: directoryURL,
                                             storageType: storageType,
                                             creationDate: creationDate,
                                             storedKeys: storedKeys)
        }
    }

    /// The album a directory represents when no held key opens its name but one
    /// opens its media, keyed by that key. Up to 2.9.x every directory album opened
    /// under the current key, so media imported then was encrypted with a key that
    /// never encrypted the name.
    ///
    /// The directory name stays the album's `name` (and so its identity and path);
    /// views show `displayName`. Media no held key opens stays in the grid as a
    /// missing-key tile, the same as any other file whose key is absent.
    ///
    /// The probe reads files, so it never runs here: the first listing reports the
    /// album locked and starts a background probe, whose result is cached for this
    /// key library and announced with `albumsUpdated` when it changes anything.
    private func albumFromReadableContents(albumName: String,
                                           directoryURL: URL,
                                           storageType: StorageType,
                                           creationDate: Date,
                                           storedKeys: [PrivateKey]) -> Album? {
        let keyLibrary = keyLibraryIdentity(storedKeys: storedKeys)
        guard let outcome = lockedContentProbes.outcome(for: directoryURL, keyLibrary: keyLibrary) else {
            startContentProbe(directoryURL: directoryURL,
                              storageType: storageType,
                              storedKeys: storedKeys,
                              keyLibrary: keyLibrary)
            return nil
        }
        guard case .readable(let key, _) = outcome else {
            return nil
        }
        return Album(encryptedName: albumName, storageOption: storageType, creationDate: creationDate, key: key)
    }

    /// Probes a locked directory album in the background: which held key opens
    /// its media and, for a local album, which key its stamps name. A new listing
    /// is announced only when the result differs from the one cached before, so
    /// a re-probe after the directory's modification date changes does not
    /// trigger another listing on its own.
    @discardableResult
    func startContentProbe(directoryURL: URL,
                           storageType: StorageType,
                           storedKeys: [PrivateKey],
                           keyLibrary: Set<String>) -> Task<LockedAlbumContentProbeCache.Result, Never> {
        let keyManager = self.keyManager
        let readsStamps = storageType == .local
        return lockedContentProbes.probe(directory: directoryURL, keyLibrary: keyLibrary, run: {
            let outcome = await LockedAlbumContentProbe.probe(albumDirectory: directoryURL,
                                                              keyManager: keyManager,
                                                              storedKeys: storedKeys)
            // iCloud Drive files are never stamped (`DiskFileAccess.shouldStampFile`).
            let requiredKey = readsStamps ? LockedAlbumKeyProbe.requiredKey(albumDirectory: directoryURL) : nil
            return LockedAlbumContentProbeCache.Result(outcome: outcome, requiredKey: requiredKey)
        }, onFinished: { [weak self] _, changed in
            guard changed else { return }
            DispatchQueue.main.async {
                self?.broadcastAlbumsUpdated()
            }
        })
    }

    /// Identifies the keys a probe ran against, so adding a key re-probes.
    func keyLibraryIdentity(storedKeys: [PrivateKey]) -> Set<String> {
        var labels = Set(storedKeys.map(\.keyFingerprint))
        if let currentKey = keyManager.currentKey {
            labels.insert(currentKey.keyFingerprint)
        }
        return labels
    }

    /// Waits for the content probes the last listing started. For tests.
    func waitForLockedContentProbes() async {
        await lockedContentProbes.waitForProbes()
    }
}
