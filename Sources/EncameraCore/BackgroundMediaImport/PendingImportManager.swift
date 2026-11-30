//
//  PendingImportManager.swift
//  EncameraCore
//
//  Created for Share Extension import coordination
//

import Foundation
import Combine

/// Outcome of the most recent pending import, published so the app can expose it
/// as an accessibility marker. The import runs detached and its failures are only
/// logged, so without this a dropped import is indistinguishable from a slow one.
@MainActor
public final class PendingImportOutcome: ObservableObject {
    public static let shared = PendingImportOutcome()
    private init() {}

    /// "none" until an import finishes; then "ok=<n>:fail=<n>:album=<id>" or
    /// "error=<description>:album=<id>".
    @Published public private(set) var summary: String = "none"

    public func record(_ summary: String) {
        self.summary = summary
    }
}

/// The pending-import operations a destination picker drives, so a view model can
/// be exercised without the App Group container or a real background import.
@MainActor
public protocol PendingImportPerforming {
    var pendingMedia: [CleartextMedia] { get }
    func loadPendingMedia() async
    func importPendingMedia(toAlbumId albumId: String, albumManager: AlbumManaging) async throws -> Int
    func cancelPendingImports() async throws
}

/// Manages pending media imports from the Share Extension to the main app.
/// This class coordinates the detection and processing of media files that were
/// shared to Encamera from other apps via the Share Extension.
@MainActor
public class PendingImportManager: ObservableObject, DebugPrintable {
    
    // MARK: - Shared Instance
    
    public static let shared = PendingImportManager()
    
    // MARK: - Published Properties
    
    /// Whether there are pending imports waiting to be processed
    @Published public private(set) var hasPendingImports: Bool = false
    
    /// The count of pending media files
    @Published public private(set) var pendingCount: Int = 0
    
    /// The pending media items (loaded on demand)
    @Published public private(set) var pendingMedia: [CleartextMedia] = []
    
    // MARK: - Private Properties

    /// How long shared media waits in the App Group for the user to pick an
    /// album. Older media is deleted at the next check, so unencrypted copies do
    /// not outlive a share the user forgot about.
    public static let pendingMediaLifetime: TimeInterval = 24 * 60 * 60

    private let staging: PendingImportStaging
    private let now: @Sendable () -> Date
    private var cancellables = Set<AnyCancellable>()

    /// The check in progress, which an overlapping caller waits on so it reads
    /// that check's result instead of the value from before it.
    private var runningCheck: Task<Void, Never>?

    /// Files an import has claimed. They stay in the App Group until the import
    /// finishes, so they are left out of the count, the expiry and Cancel;
    /// otherwise the picker would offer them a second time.
    private var claimedURLs: Set<URL> = []
    
    /// UserDefaults key for tracking when imports were last added (used by extension)
    private static let lastImportTimestampKey = "PendingImport_LastTimestamp"
    
    /// UserDefaults key for tracking pending count (set by extension for quick access)
    private static let pendingCountKey = "PendingImport_Count"
    
    /// Shared UserDefaults suite for App Group
    private var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: UserDefaultUtils.appGroup)
    }
    
    // MARK: - Initialization
    
    public convenience init() {
        self.init(staging: AppGroupFileAccess.shared)
    }

    init(staging: PendingImportStaging, now: @escaping @Sendable () -> Date = { Date() }) {
        self.staging = staging
        self.now = now
        setupNotificationObservers()
    }
    
    // MARK: - Public API
    
    /// Deletes shared media older than `pendingMediaLifetime`, then checks for
    /// what is left. Call this when the app becomes active or when triggered by
    /// a deep link. A call that overlaps a running check waits for it, so
    /// `hasPendingImports` is current when this returns.
    public func checkForPendingImports() async {
        if let runningCheck {
            printDebug("Already checking for pending imports, waiting for that check")
            await runningCheck.value
            return
        }

        let check = Task { await performCheck() }
        runningCheck = check
        await check.value
    }

    private func performCheck() async {
        defer { runningCheck = nil }

        printDebug("Checking for pending imports from Share Extension...")

        let staging = staging
        let claimed = claimedURLs
        let cutoff = now().addingTimeInterval(-Self.pendingMediaLifetime)
        let count = await Task.detached(priority: .utility) {
            staging.deleteMedia(stagedBefore: cutoff, excluding: claimed)
            return PendingImportManager.unclaimed(staging.pendingMediaURLs(), claimed: claimed).count
        }.value

        let hadPending = hasPendingImports

        pendingCount = count
        hasPendingImports = count > 0

        if hasPendingImports {
            printDebug("Found \(count) pending media files")
        } else if hadPending {
            printDebug("No more pending imports")
        }
    }

    /// Loads all pending media items (call when showing the import UI)
    public func loadPendingMedia() async {
        printDebug("Loading pending media items...")
        let media = await unclaimedMedia()
        pendingMedia = media
        pendingCount = media.count
        hasPendingImports = !media.isEmpty
        printDebug("Loaded \(media.count) pending media items")
    }
    
    /// Imports all pending media to the specified album.
    /// This method returns immediately after starting the import - it does NOT wait for completion.
    /// The import continues in the background, and cleanup happens when the import completes.
    /// - Parameters:
    ///   - albumId: The album ID to import media into
    ///   - albumManager: The album manager for configuration
    /// - Returns: The number of media items that will be imported
    public func importPendingMedia(
        toAlbumId albumId: String,
        albumManager: AlbumManaging
    ) async throws -> Int {
        printDebug("Starting import of pending media to album: \(albumId)")

        MediaImportHandler.shared.configure(albumManager: albumManager)

        let mediaToImport = await claimPendingMedia()
        guard !mediaToImport.isEmpty else {
            printDebug("No pending media to import")
            return 0
        }
        let count = mediaToImport.count

        Task.detached { [weak self] in
            do {
                let result = try await MediaImportHandler.shared.startImport(
                    media: mediaToImport,
                    albumId: albumId,
                    source: .shareExtension,
                    assetIdentifiers: []
                )
                await PendingImportOutcome.shared.record(
                    "ok=\(result.success):fail=\(result.failure):album=\(albumId)"
                )
                ReviewPromptEligibility.shared.noteImportFinished(imported: result.success,
                                                                  hadFailures: result.failure > 0,
                                                                  stoppedForSpace: false)

                await self?.cleanupAfterImport(importedMedia: mediaToImport)
            } catch {
                await PendingImportOutcome.shared.record("error=\(error):album=\(albumId)")
                await self?.printDebug("Import failed: \(error)")
                await self?.releaseClaim(on: mediaToImport)
            }
        }
        
        return count
    }

    /// Takes every unclaimed pending item for an import: marks it claimed, lets
    /// it be read while the device is locked and clears the published state.
    func claimPendingMedia() async -> [CleartextMedia] {
        let media = await unclaimedMedia()
        guard !media.isEmpty else {
            pendingMedia = []
            pendingCount = 0
            hasPendingImports = false
            return []
        }

        let urls = media.compactMap(\.fileURL)
        claimedURLs.formUnion(urls)
        staging.allowReadingWhileLocked(urls)

        pendingMedia = []
        pendingCount = 0
        hasPendingImports = false
        clearPendingMetadata()
        return media
    }

    /// Returns media an import gave up on to the pending set, so the next check
    /// offers it again.
    func releaseClaim(on media: [CleartextMedia]) {
        claimedURLs.subtract(media.compactMap(\.fileURL))
    }
    
    /// Cancels/dismisses pending imports without importing them. Media an
    /// import has already claimed is left for that import.
    public func cancelPendingImports() async throws {
        printDebug("Cancelling pending imports - deleting files from app group")
        
        try await staging.delete(mediaList: await unclaimedMedia())
        
        pendingMedia = []
        pendingCount = 0
        hasPendingImports = false
        
        clearPendingMetadata()
        
        printDebug("Pending imports cancelled and cleaned up")
    }
    
    // MARK: - Metadata Management (Used by Share Extension)
    
    /// Clears the pending import metadata
    private func clearPendingMetadata() {
        sharedDefaults?.removeObject(forKey: Self.lastImportTimestampKey)
        sharedDefaults?.removeObject(forKey: Self.pendingCountKey)
        sharedDefaults?.synchronize()
    }
    
    // MARK: - Private Methods

    private func unclaimedMedia() async -> [CleartextMedia] {
        let claimedPaths = Self.paths(of: claimedURLs)
        return await staging.enumerateMedia().filter { media in
            guard let url = media.fileURL else { return true }
            return !claimedPaths.contains(url.standardizedFileURL.path)
        }
    }

    nonisolated private static func unclaimed(_ urls: [URL], claimed: Set<URL>) -> [URL] {
        let claimedPaths = paths(of: claimed)
        return urls.filter { !claimedPaths.contains($0.standardizedFileURL.path) }
    }

    nonisolated private static func paths(of urls: Set<URL>) -> Set<String> {
        Set(urls.map(\.standardizedFileURL.path))
    }
    
    private func cleanupAfterImport(importedMedia: [CleartextMedia]) async {
        printDebug("Cleaning up \(importedMedia.count) imported files from app group")
        
        do {
            try await staging.delete(mediaList: importedMedia)
            printDebug("Successfully cleaned up imported files")
        } catch {
            printDebug("WARNING: Failed to clean up some imported files: \(error)")
        }
        releaseClaim(on: importedMedia)
    }
    
    private func setupNotificationObservers() {
        NotificationUtils.didBecomeActivePublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    // Delay non-critical file I/O to let biometrics complete first
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    await self?.checkForPendingImports()
                }
            }
            .store(in: &cancellables)
    }
}

/// The App Group folder the share extension stages media in, as
/// `PendingImportManager` uses it.
public protocol PendingImportStaging: AnyObject {
    func pendingMediaURLs() -> [URL]
    func enumerateMedia() async -> [CleartextMedia]
    func delete(mediaList: [CleartextMedia]) async throws
    @discardableResult
    func deleteMedia(stagedBefore cutoff: Date, excluding excluded: Set<URL>) -> Int
    func allowReadingWhileLocked(_ urls: [URL])
}

extension AppGroupFileAccess: PendingImportStaging {}

private extension CleartextMedia {
    var fileURL: URL? {
        guard case .url(let url) = source else { return nil }
        return url
    }
}

extension PendingImportManager: PendingImportPerforming {}
