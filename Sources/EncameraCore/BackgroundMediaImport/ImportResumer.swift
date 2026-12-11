//
//  ImportResumer.swift
//  EncameraCore
//
//  Finishes the imports the import journal still lists as unfinished: imports
//  the system killed part-way through.
//

import Foundation
import Photos

/// Looks Photos library assets up by local identifier.
public protocol ImportAssetResolving {
    /// The assets the library still has and shares with the app, keyed by
    /// local identifier. Identifiers it has no asset for are left out.
    func assets(forLocalIdentifiers identifiers: [String]) -> [String: MediaSelectionResult]
    /// The identifiers among `identifiers` whose asset is a Live Photo. An
    /// identifier the library has no asset for is left out.
    func livePhotoIdentifiers(among identifiers: [String]) -> Set<String>
}

/// Fetches assets from the photo library. Without Photos access, or once an
/// asset is deleted, the fetch leaves it out.
public struct PhotoLibraryAssetResolver: ImportAssetResolving {
    public init() {}

    public func assets(forLocalIdentifiers identifiers: [String]) -> [String: MediaSelectionResult] {
        guard !identifiers.isEmpty else { return [:] }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var results: [String: MediaSelectionResult] = [:]
        fetched.enumerateObjects { asset, _, _ in results[asset.localIdentifier] = .phAsset(asset) }
        return results
    }

    public func livePhotoIdentifiers(among identifiers: [String]) -> Set<String> {
        guard !identifiers.isEmpty else { return [] }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var live = Set<String>()
        fetched.enumerateObjects { asset, _, _ in
            if asset.mediaSubtypes.contains(.photoLive) { live.insert(asset.localIdentifier) }
        }
        return live
    }
}

/// The components an album's media index holds for one media id.
public struct StoredMediaComponents: Equatable, Sendable {
    public let hasPhoto: Bool
    public let hasVideo: Bool

    public init(hasPhoto: Bool, hasVideo: Bool) {
        self.hasPhoto = hasPhoto
        self.hasVideo = hasVideo
    }

    /// The components of every entry in the album's media index, by media id.
    public static func byMediaId(in album: Album) -> [String: StoredMediaComponents] {
        var components: [String: StoredMediaComponents] = [:]
        for entry in MediaIndexStore.storedEntries(for: album) {
            components[entry.id] = StoredMediaComponents(hasPhoto: entry.hasPhotoComponent, hasVideo: entry.hasVideoComponent)
        }
        return components
    }
}

/// What resuming one unfinished journal job did.
public struct ImportResumeOutcome: Equatable {
    public let jobId: String
    public let albumId: String
    /// Items the resumed run imported.
    public let resumedCount: Int
    /// Pending items the album already held, so they were marked imported
    /// without importing them again.
    public let alreadyImportedCount: Int
    /// Pending items that could not be found again. When the album is gone,
    /// every pending item.
    public let unresumable: [ImportJobItem]

    public init(jobId: String, albumId: String, resumedCount: Int, alreadyImportedCount: Int, unresumable: [ImportJobItem]) {
        self.jobId = jobId
        self.albumId = albumId
        self.resumedCount = resumedCount
        self.alreadyImportedCount = alreadyImportedCount
        self.unresumable = unresumable
    }
}

/// Resumes the import journal's unfinished jobs, oldest first, one at a time.
///
/// For each job: a job whose album is gone is dropped with its staged files.
/// A pending item the album's media index already holds in full was saved
/// before the process died, so it is marked imported. A Live Photo is held in
/// full only with both its photo and its video: one the index holds only part
/// of is imported again under its media id, unless its asset is gone, in which
/// case the part already saved is all there is and it is marked imported.
/// Every other pending item is looked
/// up again — a photo asset in the library, a file in its staged copy — and
/// one that can't be found is marked failed. The rest are imported by a run
/// under the job's own id, which removes the job when it ends.
@MainActor
public final class ImportResumer: DebugPrintable {

    /// Journal failure reason for a pending item whose original could not be
    /// found again.
    public static let unresolvableReason = "unresolvable"

    private let journal: ImportJournal
    private let importer: ImportJobResuming
    private let albumManager: AlbumManaging
    private let assetResolver: ImportAssetResolving
    /// The components the album's media index holds now, by media id.
    private let storedComponents: (Album) -> [String: StoredMediaComponents]
    /// Jobs a call is resuming now, so an overlapping call skips them.
    private var resumingJobIds = Set<String>()

    public init(journal: ImportJournal = .shared,
                importer: ImportJobResuming,
                albumManager: AlbumManaging,
                assetResolver: ImportAssetResolving = PhotoLibraryAssetResolver(),
                storedComponents: @escaping (Album) -> [String: StoredMediaComponents] = StoredMediaComponents.byMediaId(in:)) {
        self.journal = journal
        self.importer = importer
        self.albumManager = albumManager
        self.assetResolver = assetResolver
        self.storedComponents = storedComponents
    }

    /// Resumes every unfinished job that isn't already running in this
    /// process and returns what happened to each one it took on.
    @discardableResult
    public func resumeUnfinishedImports() async -> [ImportResumeOutcome] {
        var outcomes: [ImportResumeOutcome] = []
        for listed in await journal.unfinishedJobs() {
            let jobId = listed.jobId
            guard !resumingJobIds.contains(jobId), !importer.isImportRunning(jobId: jobId) else {
                printDebug("resume SKIP jobId=\(jobId) reason=alreadyRunning")
                continue
            }
            resumingJobIds.insert(jobId)
            // Read again after claiming it: another call may have finished it
            // since the list was read.
            if let job = await journal.job(id: jobId), job.isUnfinished {
                outcomes.append(await resume(job))
            }
            resumingJobIds.remove(jobId)
        }
        return outcomes
    }

    private func resume(_ job: ImportJob) async -> ImportResumeOutcome {
        let pending = job.items.filter { $0.state == .pending }

        guard let album = albumManager.fetchAlbumsFromSources(includingHidden: true).first(where: { $0.id == job.albumId }) else {
            printDebug("resume DROP jobId=\(job.jobId) reason=albumGone pending=\(pending.count)")
            await journal.removeLogged(jobId: job.jobId)
            return ImportResumeOutcome(jobId: job.jobId, albumId: job.albumId, resumedCount: 0,
                                       alreadyImportedCount: 0, unresumable: pending)
        }

        let stored = storedComponents(album)
        let livePhotoIdentifiers = assetResolver.livePhotoIdentifiers(among: pending.compactMap { item -> String? in
            guard stored[item.mediaId] != nil, case .photoAsset(let localIdentifier) = item.reference,
                  !localIdentifier.isEmpty else { return nil }
            return localIdentifier
        })
        var alreadyImportedCount = 0
        var remaining: [ImportJobItem] = []
        for item in pending {
            if let components = stored[item.mediaId],
               Self.holdsEveryComponent(components, of: item, livePhotoIdentifiers: livePhotoIdentifiers) {
                if await journal.markImportedLogged(jobId: job.jobId, index: item.index) {
                    await journal.removeStagedFile(jobId: job.jobId, index: item.index)
                }
                alreadyImportedCount += 1
            } else {
                if stored[item.mediaId] != nil {
                    printDebug("resume PARTIAL jobId=\(job.jobId) index=\(item.index) reason=livePhotoMissingComponent")
                }
                remaining.append(item)
            }
        }

        let photoIdentifiers = remaining.compactMap { item -> String? in
            guard case .photoAsset(let localIdentifier) = item.reference, !localIdentifier.isEmpty else { return nil }
            return localIdentifier
        }
        let assets = assetResolver.assets(forLocalIdentifiers: photoIdentifiers)
        var items: [ImportJobItem] = []
        var resolved: [ResolvedImportItem] = []
        var unresumable: [ImportJobItem] = []
        for item in remaining {
            switch item.reference {
            case .photoAsset(let localIdentifier):
                if let asset = assets[localIdentifier] {
                    items.append(item)
                    resolved.append(.photo(asset))
                    continue
                }
            case .stagedFile:
                if let url = await journal.stagedFileURL(for: item, jobId: job.jobId) {
                    items.append(item)
                    resolved.append(.stagedFile(url))
                    continue
                }
            }
            await journal.markFailedLogged(jobId: job.jobId, index: item.index, reason: Self.unresolvableReason)
            await journal.removeStagedFile(jobId: job.jobId, index: item.index)
            unresumable.append(item)
        }

        printDebug("resume START jobId=\(job.jobId) items=\(items.count) alreadyImported=\(alreadyImportedCount) unresumable=\(unresumable.count)")
        var resumedCount = 0
        do {
            let summary = try await importer.resumeImport(job: job, items: items, resolved: resolved)
            resumedCount = summary.success
        } catch {
            printDebug("resume FAILED jobId=\(job.jobId) raw=\(error)")
        }
        return ImportResumeOutcome(jobId: job.jobId, albumId: job.albumId, resumedCount: resumedCount,
                                   alreadyImportedCount: alreadyImportedCount, unresumable: unresumable)
    }

    /// Whether `components` are all `item` imports to: both a photo and a video
    /// for a Live Photo asset, any component for everything else.
    private static func holdsEveryComponent(_ components: StoredMediaComponents,
                                            of item: ImportJobItem,
                                            livePhotoIdentifiers: Set<String>) -> Bool {
        guard case .photoAsset(let localIdentifier) = item.reference,
              livePhotoIdentifiers.contains(localIdentifier) else {
            return components.hasPhoto || components.hasVideo
        }
        return components.hasPhoto && components.hasVideo
    }
}
