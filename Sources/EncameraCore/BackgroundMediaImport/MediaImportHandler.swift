//
//  MediaImportHandler.swift
//  EncameraCore
//
//  Created by Alexander Freas on 10.12.25.
//

import Foundation
import BackgroundTasks
import Combine

// MARK: - Import Media Source

/// Represents the source of media for an import operation.
/// Supports both preloaded media (already in memory) and streaming from selection results.
enum ImportMediaSource {
    /// Media that has already been loaded into memory (e.g., from Files app or Share Extension)
    case preloaded([CleartextMedia])
    
    /// Media selection results that need to be loaded on-demand (e.g., from Photo Picker)
    /// Enables memory-efficient streaming where items are loaded one at a time.
    /// `mediaIds`, when given, has one entry per result: the id to import it under.
    case streaming([MediaSelectionResult], mediaIds: [String?]?)
    
    var count: Int {
        switch self {
        case .preloaded(let media):
            return Set(media.map { $0.id }).count
        case .streaming(let results, _):
            return results.count
        }
    }
}

// MARK: - Import Result Summary

/// Details of a single media group that failed to import. Carries the media id
/// and the underlying error so callers can surface a reason to the user
/// and classify it for analytics.
///
/// `@unchecked Sendable`: the wrapped `Error` values here are immutable enum/value
/// errors, so they are safe to hand back through a throwing task group.
public struct ImportItemFailure: @unchecked Sendable {
    public let id: String
    public let error: Error

    public init(id: String, error: Error) {
        self.id = id
        self.error = error
    }
}

/// The outcome of an import run: how many media groups succeeded, how many failed,
/// and the per-item failure details.
public struct ImportResultSummary: Sendable {
    public let success: Int
    public let failure: Int
    public let failedItems: [ImportItemFailure]
    /// The run stopped early because the device ran out of space.
    public let stoppedForSpace: Bool
    /// Items never tried because the run stopped for space.
    public let notAttemptedCount: Int
    /// The id of the batch's record in the album's import history, or nil when
    /// the run never reached the point of recording one.
    public var batchId: String?

    public init(success: Int, failure: Int, failedItems: [ImportItemFailure] = [], stoppedForSpace: Bool = false,
                notAttemptedCount: Int = 0, batchId: String? = nil) {
        self.success = success
        self.failure = failure
        self.failedItems = failedItems
        self.stoppedForSpace = stoppedForSpace
        self.notAttemptedCount = notAttemptedCount
        self.batchId = batchId
    }
}

/// Starts imports into an album; `MediaImportHandler` is the live one.
@MainActor
public protocol MediaImporting: AnyObject {
    func startImport(results: [MediaSelectionResult], albumId: String, source: ImportSource, plannedSizes: [Int64?]?) async throws -> ImportResultSummary
    func startImport(media: [CleartextMedia], albumId: String, source: ImportSource, assetIdentifiers: [String], userBatchId: String?, plannedSizes: [Int64?]?) async throws -> ImportResultSummary
    func startImport(media: [CleartextMedia], albumId: String, source: ImportSource, journalJob: ImportJob, plannedSizes: [Int64?]?) async throws -> ImportResultSummary
}

/// Where a pending item of an unfinished journal job can be read from again.
public enum ResolvedImportItem {
    /// A Photos library asset, loaded the way a picked one is.
    case photo(MediaSelectionResult)
    /// The journal's staged copy of a file.
    case stagedFile(URL)
}

/// Runs the remaining items of an unfinished journal job; `MediaImportHandler`
/// is the live one.
@MainActor
public protocol ImportJobResuming: AnyObject {
    /// Whether this process is running, or still showing, the import with
    /// this job id.
    func isImportRunning(jobId: String) -> Bool
    /// Imports `items` of `job`, each read from the matching entry of
    /// `resolved`, under the job's id, batch id and media ids.
    func resumeImport(job: ImportJob, items: [ImportJobItem], resolved: [ResolvedImportItem]) async throws -> ImportResultSummary
}

/// Loads one selected item into temporary cleartext files, reporting 0...1
/// while it does. Progress may arrive on any queue. Not main-actor isolated,
/// so a nonisolated loader does its work off the main thread.
///
/// A non-nil `mediaId` is the id every loaded component must carry; nil means
/// the loader picks a fresh one.
public protocol ImportMediaLoading: Sendable {
    func loadSingleMedia(from result: MediaSelectionResult, mediaId: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> LoadedMediaItem
}

extension MediaLoaderService: ImportMediaLoading {}

/// Writes one media group into the album. Injected so tests can fail a save.
/// Called off the main thread; `progress` may be called from any queue.
public typealias ImportSaveOperation = @Sendable (
    _ fileAccess: FileAccess,
    _ media: InteractableMedia<CleartextMedia>,
    _ metadata: EncryptedFileMetadata?,
    _ progress: @escaping @Sendable (Double) -> Void
) async throws -> Void

// MARK: - Media Import Handler

/// Handles all import-specific logic for importing media into encrypted albums.
/// Uses BackgroundTaskManager for task state management.
@MainActor
public class MediaImportHandler: DebugPrintable, MediaImporting, ImportJobResuming {
    
    public static let shared = MediaImportHandler()
    
    // MARK: - Dependencies
    
    private let taskManager: BackgroundTaskManager
    private var albumManager: AlbumManaging?
    
    // MARK: - Private Properties
    
    private var cancellables = Set<AnyCancellable>()
    /// Imports between the start of their run and its end, including one that
    /// was cancelled and is still finishing its current item. Temp files are
    /// only cleaned up when this is zero.
    private var runningImportCount = 0
    private let mediaLoader: ImportMediaLoading
    private let saveOperation: ImportSaveOperation
    private var freeSpace: DeviceFreeSpaceProviding
    /// Records each import's items as they land, so an import the system
    /// killed can be resumed.
    private let journal: ImportJournal
    /// Called each time an import's progress is about to hop to the main
    /// actor, from the thread that reported it. Lets tests count the hops.
    var onProgressHopToMain: (@Sendable () -> Void)?
    
    // MARK: - Initialization
    
    public init(
        taskManager: BackgroundTaskManager = .shared,
        freeSpace: DeviceFreeSpaceProviding = LiveDeviceFreeSpace(),
        mediaLoader: ImportMediaLoading? = nil,
        saveOperation: ImportSaveOperation? = nil,
        journal: ImportJournal = .shared
    ) {
        self.taskManager = taskManager
        self.freeSpace = freeSpace
        self.journal = journal
        self.mediaLoader = mediaLoader ?? MediaLoaderService()
        self.saveOperation = saveOperation ?? { @Sendable fileAccess, media, metadata, progress in
            try await fileAccess.save(media: media, metadata: metadata, progress: progress)
        }
        setupNotificationObservers()
    }
    
    // MARK: - Public Configuration
    
    public func configure(albumManager: AlbumManaging) {
        printDebug("Configuring MediaImportHandler with albumManager")
        self.albumManager = albumManager
    }

    /// Replaces the free-space source, e.g. with a UI-test fake.
    public func configure(freeSpace: DeviceFreeSpaceProviding) {
        self.freeSpace = freeSpace
    }
    
    // MARK: - Public Import API
    
    /// High-level API: Start import directly from MediaSelectionResults (PHAssets or PHPickerResults)
    /// This handles the complete flow: load each item, import it, then cleanup its temp files atomically.
    /// Uses streaming mode for memory efficiency - items are loaded one at a time.
    /// Returns a summary of successful and failed imports.
    ///
    /// Every import stops once the device is full. `plannedSizes`, one entry per
    /// result, lets it stop before an item that won't fit rather than after its
    /// write fails.
    @discardableResult
    public func startImport(results: [MediaSelectionResult], albumId: String, source: ImportSource, plannedSizes: [Int64?]? = nil) async throws -> ImportResultSummary {
        try await startImport(results: results, mediaIds: nil, albumId: albumId, source: source, plannedSizes: plannedSizes)
    }

    /// Streaming import where `mediaIds`, one entry per result, fixes the id
    /// each item is saved under. A nil array or entry gets a fresh id.
    ///
    /// The import is recorded in the journal before its first item loads,
    /// keyed by the task's id, with each item's asset identifier and media id.
    @discardableResult
    func startImport(results: [MediaSelectionResult], mediaIds: [String?]?, albumId: String, source: ImportSource, plannedSizes: [Int64?]? = nil) async throws -> ImportResultSummary {
        printDebug("Starting import from \(results.count) MediaSelectionResults to album: \(albumId)")
        
        _ = try validateAndGetAlbum(albumId: albumId)

        let itemMediaIds = results.indices.map { index in
            mediaIds.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? UUID().uuidString
        }
        let taskId = UUID().uuidString
        let userBatchId = UUID().uuidString
        let createdAt = Date()
        // Recorded before the task is registered: from `addTask` on, a Stop has
        // to reach the run's Task with no suspension in between.
        await journal.recordLogged(makeStreamingJob(jobId: taskId, userBatchId: userBatchId, albumId: albumId, source: source,
                                              createdAt: createdAt, results: results, mediaIds: itemMediaIds))

        let task = createAndRegisterTask(
            taskId: taskId,
            totalFiles: results.count,
            albumId: albumId,
            source: source,
            userBatchId: userBatchId
        )
        
        return try await executeImportTask(task, mediaSource: .streaming(results, mediaIds: itemMediaIds), plannedSizes: plannedSizes)
    }

    /// A journal job for a streaming import. A result with no asset identifier
    /// can't be found again on a later launch, so it starts out failed; the
    /// run still imports it.
    private func makeStreamingJob(jobId: String,
                                  userBatchId: String,
                                  albumId: String,
                                  source: ImportSource,
                                  createdAt: Date,
                                  results: [MediaSelectionResult],
                                  mediaIds: [String]) -> ImportJob {
        let items = results.enumerated().map { index, result -> ImportJobItem in
            let assetIdentifier = result.assetIdentifier
            return ImportJobItem(index: index,
                                 reference: .photoAsset(localIdentifier: assetIdentifier ?? ""),
                                 mediaId: mediaIds[index],
                                 state: assetIdentifier == nil ? .failed(reason: Self.noAssetIdentifierReason) : .pending)
        }
        return ImportJob(jobId: jobId, userBatchId: userBatchId, albumId: albumId, source: source,
                         createdAt: createdAt, items: items)
    }

    /// Journal failure reason for a picked item with no asset identifier.
    static let noAssetIdentifierReason = "noAssetIdentifier"
    /// Journal failure reason for a file whose copy could not be staged; it
    /// is imported from its temporary copy instead.
    public static let stagingFailedReason = "stagingFailed"
    
    /// Start import from preloaded media (e.g., from Files app or Share Extension).
    /// Returns a summary of successful and failed imports, including per-item failure
    /// details so callers can surface skipped files to the user and to analytics.
    /// `plannedSizes` has one entry per media group (a Live Photo is one group).
    @discardableResult
    public func startImport(media: [CleartextMedia], albumId: String, source: ImportSource, assetIdentifiers: [String] = [], userBatchId: String? = nil, plannedSizes: [Int64?]? = nil) async throws -> ImportResultSummary {
        printDebug("Starting import for \(media.count) media items to album: \(albumId) from source: \(source.rawValue) with \(assetIdentifiers.count) asset identifiers")
        
        _ = try validateAndGetAlbum(albumId: albumId)
        
        for (index, mediaItem) in media.prefix(5).enumerated() {
            printDebug("Media item \(index): id=\(mediaItem.id)")
            if case .url(let url) = mediaItem.source {
                printDebug("  - URL: \(url.path)")
                printDebug("  - File exists: \(FileManager.default.fileExists(atPath: url.path))")
                printDebug("  - Is temp file: \(url.path.contains("/tmp/"))")
            }
        }
        if media.count > 5 {
            printDebug("... and \(media.count - 5) more media items")
        }
        
        let task = createAndRegisterTask(
            media: media,
            albumId: albumId,
            source: source,
            assetIdentifiers: assetIdentifiers,
            userBatchId: userBatchId
        )
        
        return try await executeImportTask(task, mediaSource: .preloaded(media), plannedSizes: plannedSizes)
    }

    /// Preloaded import recorded in the journal as `journalJob`, whose id
    /// becomes the task's id and whose `userBatchId` groups the import.
    ///
    /// Each media group is matched to the job item with its media id. An item
    /// is marked imported once its save returns, then its staged copy is
    /// deleted; a failed item is marked failed and keeps its copy until the run
    /// ends. Every way the run ends removes the job and its staging folder.
    @discardableResult
    public func startImport(media: [CleartextMedia], albumId: String, source: ImportSource, journalJob: ImportJob, plannedSizes: [Int64?]? = nil) async throws -> ImportResultSummary {
        printDebug("Starting journaled import for \(media.count) media items to album: \(albumId) job: \(journalJob.jobId)")

        do {
            _ = try validateAndGetAlbum(albumId: albumId)
        } catch {
            await journal.removeLogged(jobId: journalJob.jobId)
            throw error
        }

        // Recorded before the task is registered: from `addTask` on, a Stop has
        // to reach the run's Task with no suspension in between.
        await journal.recordLogged(journalJob)

        // `runBatch` numbers groups by their media's distinct ids in first-seen order.
        var seenIds = Set<String>()
        let groupIds = media.map(\.id).filter { seenIds.insert($0).inserted }
        let itemIndexByMediaId = Dictionary(journalJob.items.map { ($0.mediaId, $0.index) },
                                            uniquingKeysWith: { first, _ in first })
        let journalIndexes = groupIds.map { itemIndexByMediaId[$0] }

        let task = createAndRegisterTask(
            taskId: journalJob.jobId,
            media: media,
            albumId: albumId,
            source: source,
            userBatchId: journalJob.userBatchId
        )

        return try await executeImportTask(task, mediaSource: .preloaded(media), plannedSizes: plannedSizes,
                                           preloadedJournalIndexes: journalIndexes)
    }

    public func isImportRunning(jobId: String) -> Bool {
        taskManager.hasTask(jobId)
    }

    /// Imports the remaining `items` of an unfinished journal job, each read
    /// from the matching entry of `resolved`.
    ///
    /// The run's task takes the job's id and `userBatchId`, and each item keeps
    /// its journal media id. The existing job is updated in place, not
    /// recorded again: each item is marked by its job index as it ends, and a
    /// staged copy is deleted once its item imports. The album's import history
    /// gets one record for the whole job, counting the items earlier runs
    /// imported. With no items, only that record is written. Every way the run
    /// ends removes the job.
    ///
    /// Photo assets and staged files can't be mixed in one call.
    @discardableResult
    public func resumeImport(job: ImportJob, items: [ImportJobItem], resolved: [ResolvedImportItem]) async throws -> ImportResultSummary {
        printDebug("Resuming journal job \(job.jobId): \(items.count) items to album: \(job.albumId)")
        guard items.count == resolved.count else {
            throw BackgroundImportError.configurationError
        }

        let album: Album
        do {
            album = try validateAndGetAlbum(albumId: job.albumId)
        } catch {
            await journal.removeLogged(jobId: job.jobId)
            throw error
        }

        var results: [MediaSelectionResult] = []
        var media: [CleartextMedia] = []
        for (item, source) in zip(items, resolved) {
            switch source {
            case .photo(let result):
                results.append(result)
            case .stagedFile(let url):
                var originalFilename: String?
                if case .stagedFile(_, let name) = item.reference { originalFilename = name }
                media.append(CleartextMedia(source: url, mediaType: MediaType.from(url: url), id: item.mediaId,
                                            originalFilename: originalFilename))
            }
        }
        guard results.isEmpty || media.isEmpty else {
            throw BackgroundImportError.configurationError
        }

        guard !items.isEmpty else {
            await recordJobHistory(job, album: album, state: .completed)
            await journal.removeLogged(jobId: job.jobId)
            return ImportResultSummary(success: 0, failure: 0, batchId: job.userBatchId)
        }

        let journalIndexes = items.map(\.index)
        if !media.isEmpty {
            let task = createAndRegisterTask(taskId: job.jobId, media: media, albumId: job.albumId, source: job.source,
                                             userBatchId: job.userBatchId)
            return try await executeImportTask(task, mediaSource: .preloaded(media),
                                               preloadedJournalIndexes: journalIndexes, resumedJob: job)
        }
        let task = createAndRegisterTask(taskId: job.jobId, totalFiles: results.count, albumId: job.albumId,
                                         source: job.source, userBatchId: job.userBatchId)
        return try await executeImportTask(task, mediaSource: .streaming(results, mediaIds: items.map(\.mediaId)),
                                           streamingJournalIndexes: journalIndexes, resumedJob: job)
    }

    /// Marks the batches these tasks belong to as deleted from the photo library in
    /// each album's import history, after their originals were deleted elsewhere
    /// (the progress pill).
    public func markDeletedFromLibrary(_ tasks: [ImportTask]) {
        guard let albumManager else { return }
        let albums = albumManager.fetchAlbumsFromSources(includingHidden: true)
        for (albumId, albumTasks) in Dictionary(grouping: tasks, by: \.albumId) {
            guard let album = albums.first(where: { $0.id == albumId }) else { continue }
            let batchIds = Set(albumTasks.map { $0.userBatchId ?? $0.id })
            do {
                try AlbumImportHistory(album: album).markDeletedFromLibrary(ids: batchIds)
            } catch {
                printDebug("Could not mark import history deleted for album \(album.name): \(error)")
            }
        }
    }

    /// Cancels an import task - delegates to BackgroundTaskManager
    public func cancelImport(taskId: String) {
        printDebug("Cancelling import task: \(taskId)")
        taskManager.cancelTask(taskId: taskId)
    }
    
    // MARK: - Task Creation
    
    /// Creates and registers a new import task with the manager.
    private func createAndRegisterTask(
        taskId: String = UUID().uuidString,
        media: [CleartextMedia] = [],
        totalFiles: Int? = nil,
        albumId: String,
        source: ImportSource,
        assetIdentifiers: [String] = [],
        userBatchId: String? = nil
    ) -> ImportTask {
        let batchId = userBatchId ?? UUID().uuidString
        
        let task: ImportTask
        if media.isEmpty, let total = totalFiles {
            task = ImportTask(id: taskId, totalFiles: total, albumId: albumId, source: source, userBatchId: batchId)
        } else {
            task = ImportTask(id: taskId, media: media, albumId: albumId, source: source, assetIdentifiers: assetIdentifiers, userBatchId: batchId)
        }
        
        taskManager.addTask(task)
        
        printDebug("Created import task with ID: \(taskId) for \(task.progress.totalFiles) items")
        
        return task
    }
    
    // MARK: - Validation
    
    /// Validates album configuration and returns the album if valid.
    private func validateAndGetAlbum(albumId: String) throws -> Album {
        guard let albumManager = albumManager else {
            printDebug("Failed to start import - albumManager not configured")
            throw BackgroundImportError.configurationError
        }
        
        let albums = albumManager.fetchAlbumsFromSources(includingHidden: true)
        guard let album = albums.first(where: { $0.id == albumId }) else {
            printDebug("Failed to start import - album not found: \(albumId)")
            throw BackgroundImportError.configurationError
        }
        
        return album
    }
    
    // MARK: - Import Execution
    
    /// Unified import task execution that supports both preloaded and streaming modes.
    ///
    /// `preloadedJournalIndexes`, for a journaled preloaded import, holds the
    /// journal item index of each media group; nil means the preloaded import
    /// has no journal job. `streamingJournalIndexes`, for a streaming run of
    /// part of a job, holds the journal item index of each result; nil means
    /// each result's position is its index.
    ///
    /// `resumedJob`, for a resumed run, makes the import history record cover
    /// the whole job rather than this run.
    @discardableResult
    private func executeImportTask(_ task: ImportTask, mediaSource: ImportMediaSource, plannedSizes: [Int64?]? = nil,
                                   preloadedJournalIndexes: [Int?]? = nil,
                                   streamingJournalIndexes: [Int]? = nil,
                                   resumedJob: ImportJob? = nil) async throws -> ImportResultSummary {
        printDebug("Executing import task: \(task.id) with source: \(mediaSource.count) items")

        let album: Album
        do {
            album = try validateAndGetAlbum(albumId: task.albumId)
        } catch {
            await journal.removeLogged(jobId: task.id)
            throw error
        }
        guard let albumManager = albumManager else {
            await journal.removeLogged(jobId: task.id)
            throw BackgroundImportError.configurationError
        }

        taskManager.markTaskRunning(taskId: task.id)

        let backgroundTask = beginBackgroundTask(for: task.id)
        runningImportCount += 1
        TempFileAccess.activeImportRuns += 1
        defer {
            runningImportCount -= 1
            TempFileAccess.activeImportRuns -= 1
            endBackgroundTask(backgroundTask)
            cleanupTempFilesIfSafe()
        }
        taskManager.resetTimeEstimationState()

        let isPreloaded: Bool
        if case .preloaded = mediaSource { isPreloaded = true } else { isPreloaded = false }
        let totalItems = mediaSource.count
        let startTime = Date()
        let sink = ImportProgressSink(aggregator: ImportProgressAggregator(totalItems: totalItems),
                                      onMainHop: onProgressHopToMain) { [weak self] item, mediaId, aggregator in
            self?.updateImportProgress(task: task, groupIndex: item, totalGroups: totalItems,
                                       startTime: startTime, mediaId: mediaId, progress: aggregator)
        }
        let taskManager = taskManager
        let journal = journal
        let jobId = task.id
        let recordItemInJournal: ImportPipeline.ItemFinished = { position, result in
            let index: Int
            if let streamingJournalIndexes {
                guard streamingJournalIndexes.indices.contains(position) else { return }
                index = streamingJournalIndexes[position]
            } else {
                index = position
            }
            switch result {
            case .imported:
                await journal.markImportedLogged(jobId: jobId, index: index)
            case .failed(let failure):
                await journal.markFailedLogged(jobId: jobId, index: index,
                                         reason: ImportSkipReason(error: failure.error).rawValue)
            }
        }
        let recordGroupInJournal: ImportPipeline.ItemFinished? = preloadedJournalIndexes.map { indexes in
            { groupIndex, result in
                guard indexes.indices.contains(groupIndex), let index = indexes[groupIndex] else { return }
                switch result {
                case .imported:
                    // Only after the mark is saved: a copy deleted first would
                    // leave a pending item with nothing to resume from.
                    if await journal.markImportedLogged(jobId: jobId, index: index) {
                        await journal.removeStagedFile(jobId: jobId, index: index)
                    }
                case .failed(let failure):
                    await journal.markFailedLogged(jobId: jobId, index: index,
                                             reason: ImportSkipReason(error: failure.error).rawValue)
                }
            }
        }
        let pipeline = ImportPipeline(
            mediaLoader: mediaLoader,
            saveOperation: saveOperation,
            freeSpace: freeSpace,
            isTaskActive: { taskManager.hasTask(task.id) },
            canDeleteTempFiles: task.source.canDeleteTempFilesAfterImport,
            testHooks: MediaImportTestHooks.Snapshot(),
            sink: sink
        )

        // Inherits this actor, but only to start: the pipeline's methods are
        // nonisolated, so the per-item work runs off the main thread.
        let importTask = Task { () -> ImportRunOutcome in
            let fileAccess = await InteractableMediaFileAccess(for: album, albumManager: albumManager)

            switch mediaSource {
            case .preloaded(let media):
                let summary = try await pipeline.runBatch(task: task, media: media, fileAccess: fileAccess, plannedSizes: plannedSizes,
                                                          onItemFinished: recordGroupInJournal)
                return ImportRunOutcome(summary: summary, assetIdentifiers: task.assetIdentifiers,
                                        mediaIdsByAssetId: nil, wasCancelled: false)

            case .streaming(let results, let mediaIds):
                let outcome = await pipeline.runStreaming(task: task, results: results, mediaIds: mediaIds, fileAccess: fileAccess,
                                                        plannedSizes: plannedSizes, onItemFinished: recordItemInJournal)
                let summary = outcome.summary
                return ImportRunOutcome(summary: summary, assetIdentifiers: outcome.assetIdentifiers,
                                        mediaIdsByAssetId: outcome.mediaIdsByAssetId,
                                        wasCancelled: summary.success + summary.failure + summary.notAttemptedCount < results.count)
            }
        }
        // Registered right after the Task exists, with no suspension since
        // `addTask`, so a Stop always reaches this import's own Task.
        taskManager.registerCancellationHandler(for: task.id) { [weak self] in
            self?.printDebug("Cancel handler for \(task.id)")
            importTask.cancel()
        }

        let outcome: ImportRunOutcome
        do {
            outcome = try await importTask.value
            sink.close()
        } catch is CancellationError {
            // Only a batch run throws on cancel; a streaming run returns its
            // partial outcome instead.
            sink.close()
            let partialIdentifiers = task.assetIdentifiers
            printDebug("Import was cancelled with \(partialIdentifiers.count) asset identifiers")
            taskManager.finalizeTaskCancelled(taskId: task.id, assetIdentifiers: partialIdentifiers)
            if let resumedJob {
                await recordJobHistory(resumedJob, album: album, state: .cancelled)
            }
            await journal.removeLogged(jobId: task.id)
            return ImportResultSummary(success: 0, failure: 0)
        } catch {
            sink.close()
            taskManager.finalizeTaskFailed(taskId: task.id, error: error)
            if let resumedJob {
                await recordJobHistory(resumedJob, album: album, state: .completed)
            }
            await journal.removeLogged(jobId: task.id)
            throw error
        }

        var summary = outcome.summary
        summary.batchId = task.userBatchId ?? task.id
        let successCount = summary.success
        let failureCount = summary.failure
        let assetIdentifiers = outcome.assetIdentifiers
        let mediaIds = outcome.mediaIdsByAssetId
        if outcome.wasCancelled {
            printDebug("Streaming import was cancelled with \(assetIdentifiers.count) partial imports")
            taskManager.finalizeTaskCancelled(taskId: task.id, assetIdentifiers: assetIdentifiers,
                                              mediaIdsByAssetId: mediaIds)
            recordHistory(for: task, resumedJob: resumedJob, album: album, state: .cancelled, importedCount: successCount,
                          requestedCount: totalItems, assetIdentifiers: assetIdentifiers,
                          mediaIdsByAssetId: mediaIds)
        } else if summary.stoppedForSpace {
            printDebug("Import stopped for space after \(successCount) imports, \(summary.notAttemptedCount) not attempted")
            if successCount > 0 {
                let identifiers = isPreloaded ? [] : assetIdentifiers
                taskManager.finalizeTaskCompleted(taskId: task.id, totalItems: successCount, assetIdentifiers: identifiers,
                                                  mediaIdsByAssetId: mediaIds)
                recordHistory(for: task, resumedJob: resumedJob, album: album, state: .completed, importedCount: successCount,
                              requestedCount: totalItems, assetIdentifiers: identifiers,
                              mediaIdsByAssetId: mediaIds)
            } else {
                taskManager.finalizeTaskFailed(taskId: task.id, error: BackgroundImportError.outOfSpace)
            }
        } else if successCount == 0 && failureCount > 0 {
            printDebug("Import had \(failureCount) failures and no successes - finalizing failed")
            taskManager.finalizeTaskFailed(taskId: task.id, error: BackgroundImportError.allImportsFailed(failureCount: failureCount))
        } else {
            let completedItems = (isPreloaded && successCount > 0) ? successCount : totalItems
            taskManager.finalizeTaskCompleted(taskId: task.id, totalItems: completedItems, assetIdentifiers: assetIdentifiers,
                                              mediaIdsByAssetId: mediaIds)
            // Preloaded identifiers are the caller's, not per item, so once anything
            // failed there is no telling which original did not make it in.
            let deletableIdentifiers = isPreloaded && failureCount > 0 ? [] : assetIdentifiers
            recordHistory(for: task, resumedJob: resumedJob, album: album, state: .completed, importedCount: successCount,
                          requestedCount: totalItems, assetIdentifiers: deletableIdentifiers,
                          mediaIdsByAssetId: mediaIds)
        }
        if let resumedJob {
            await recordJobHistory(resumedJob, album: album, state: outcome.wasCancelled ? .cancelled : .completed)
        }
        // Every finalize path above ends the job. Only a killed process
        // leaves it in the journal.
        await journal.removeLogged(jobId: task.id)

        return summary
    }

    /// Adds the finished batch to the album's import history. An import that
    /// brought nothing in leaves no record: there is nothing to delete.
    private func recordHistory(for task: ImportTask,
                               resumedJob: ImportJob?,
                               album: Album,
                               state: ImportHistoryRecord.State,
                               importedCount: Int,
                               requestedCount: Int,
                               assetIdentifiers: [String],
                               mediaIdsByAssetId: [String: String]?) {
        // A resumed run records the whole job instead, in `recordJobHistory`.
        guard resumedJob == nil, importedCount > 0 else { return }
        let record = ImportHistoryRecord(id: task.userBatchId ?? task.id,
                                         createdAt: task.createdAt,
                                         source: task.source,
                                         importedCount: importedCount,
                                         requestedCount: requestedCount,
                                         assetIdentifiers: assetIdentifiers,
                                         mediaIdsByAssetId: mediaIdsByAssetId,
                                         state: state)
        do {
            try AlbumImportHistory(album: album).append(record)
        } catch {
            printDebug("Could not record import history for task \(task.id): \(error)")
        }
    }

    /// Adds one record for the whole of `job` to the album's import history,
    /// from the journal's current item states: every item any run imported,
    /// and the asset ids of those that came from the photo library. Replaces
    /// the job's earlier record, if any. A job that imported nothing leaves
    /// no record.
    private func recordJobHistory(_ job: ImportJob, album: Album, state: ImportHistoryRecord.State) async {
        let current = await journal.job(id: job.jobId) ?? job
        let imported = current.items.filter { $0.state == .imported }
        guard !imported.isEmpty else { return }
        var assetIdentifiers: [String] = []
        var mediaIdsByAssetId: [String: String] = [:]
        for item in imported {
            guard case .photoAsset(let localIdentifier) = item.reference, !localIdentifier.isEmpty else { continue }
            assetIdentifiers.append(localIdentifier)
            mediaIdsByAssetId[localIdentifier] = item.mediaId
        }
        let record = ImportHistoryRecord(id: job.userBatchId,
                                         createdAt: job.createdAt,
                                         source: job.source,
                                         importedCount: imported.count,
                                         requestedCount: job.items.count,
                                         assetIdentifiers: assetIdentifiers,
                                         mediaIdsByAssetId: job.source == .photos ? mediaIdsByAssetId : nil,
                                         state: state)
        do {
            try AlbumImportHistory(album: album).append(record)
        } catch {
            printDebug("Could not record import history for job \(job.jobId): \(error)")
        }
    }

    /// What one import run returns to the coordinator to finalize.
    private struct ImportRunOutcome: Sendable {
        let summary: ImportResultSummary
        let assetIdentifiers: [String]
        /// Which album item each original became; `nil` for preloaded media,
        /// whose asset ids are the caller's and not paired with items.
        let mediaIdsByAssetId: [String: String]?
        let wasCancelled: Bool
    }

    /// Share of a picked item's progress spent loading it; see `ImportPipeline`.
    static let streamingLoadShare = ImportPipeline.streamingLoadShare

    /// Publishes the import's current progress. Runs on main, through the
    /// pipeline's progress sink.
    private func updateImportProgress(
        task: ImportTask,
        groupIndex: Int,
        totalGroups: Int,
        startTime: Date,
        mediaId: String?,
        progress aggregator: ImportProgressAggregator
    ) {
        let overallProgress = aggregator.fraction
        let estimatedTimeRemaining = taskManager.calculateEstimatedTime(startTime: startTime, progress: overallProgress)
        
        let progress = ImportProgressUpdate(
            taskId: task.id,
            currentFileIndex: groupIndex,
            totalFiles: totalGroups,
            currentFileProgress: aggregator.fraction(ofItem: groupIndex),
            overallProgress: overallProgress,
            currentFileName: mediaId,
            state: .running,
            estimatedTimeRemaining: estimatedTimeRemaining
        )
        
        taskManager.updateTaskProgress(taskId: task.id, progress: progress)
    }
    
    private func cleanupTempFilesIfSafe() {
        printDebug("cleanupTempFilesIfSafe() called, running imports: \(runningImportCount)")
        
        printDebug("Current tasks count: \(taskManager.currentTasks.count)")
        for (index, task) in taskManager.currentTasks.enumerated() {
            if let importTask = task as? ImportTask {
                printDebug("Task \(index): id=\(importTask.id), state=\(importTask.progress.state), source=\(importTask.source.rawValue)")
            }
        }
        
        if runningImportCount == 0 {
            printDebug("No running imports - cleaning up temporary files")
            TempFileAccess.cleanupTemporaryFiles()
            printDebug("TempFileAccess.cleanupTemporaryFiles() completed")
        } else {
            printDebug("Running imports (\(runningImportCount)) - keeping temp files")
        }
    }
    
    // MARK: - Background Task Management
    
    /// Begins this import's own background task. The expiration handler and the
    /// run's end share one `ImportBackgroundTask`, so it is ended exactly once.
    private func beginBackgroundTask(for taskId: String) -> ImportBackgroundTask {
        let backgroundTask = ImportBackgroundTask()
        backgroundTask.id = BackgroundExecution.begin(name: "MediaImport") { [weak self] in
            self?.printDebug("UIBackgroundTask for import \(taskId) expired - time limit reached")
            self?.endBackgroundTask(backgroundTask)
        }
        if backgroundTask.id == .invalid {
            printDebug("Failed to start UIBackgroundTask for import \(taskId) - got invalid identifier")
        } else {
            printDebug("UIBackgroundTask \(backgroundTask.id.rawValue) started for import \(taskId)")
        }
        return backgroundTask
    }

    private func endBackgroundTask(_ backgroundTask: ImportBackgroundTask) {
        guard backgroundTask.id != .invalid else { return }
        printDebug("Ending UIBackgroundTask with identifier: \(backgroundTask.id.rawValue)")
        BackgroundExecution.end(backgroundTask.id)
        backgroundTask.id = .invalid
    }
    
    // MARK: - Notification Observers
    
    private func setupNotificationObservers() {
        printDebug("Setting up notification observers for background/foreground transitions")
        
        NotificationUtils.willEnterForegroundPublisher
            .sink { [weak self] _ in
                self?.printDebug("App will enter foreground - refreshing task states")
                self?.printDebug("Current tasks: \(self?.taskManager.currentTasks.count ?? 0)")
                Task { @MainActor in
                    // Delay non-critical work to let biometric authentication complete first
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    self?.taskManager.updateOverallProgress()
                    self?.cleanupTempFilesIfSafe()
                }
            }
            .store(in: &cancellables)
        
        NotificationUtils.willResignActivePublisher
            .sink { [weak self] _ in
                self?.printDebug("App will resign active - preparing for background")
                self?.printDebug("WARNING: Temp files may be cleaned up soon!")
            }
            .store(in: &cancellables)
    }
}

/// One import's background-task id, shared by its expiration handler and the
/// end of its run.
@MainActor
private final class ImportBackgroundTask {
    var id: BackgroundTaskID = .invalid
}

// MARK: - Array Extension

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}

/// Journal writes made while importing or resuming are best effort. A write that fails is
/// logged and the import goes ahead; only its resume after a kill is lost. A
/// failed `remove` keeps the job, so the next resume finds its saved items in
/// the album and marks them imported.
extension ImportJournal {
    func recordLogged(_ job: ImportJob) {
        do {
            try record(job)
        } catch {
            printDebug("record FAILED jobId=\(job.jobId) raw=\(error)")
        }
    }

    /// Returns whether the mark was saved.
    @discardableResult
    func markImportedLogged(jobId: String, index: Int) -> Bool {
        do {
            try markImported(jobId: jobId, index: index)
            return true
        } catch {
            printDebug("markImported FAILED jobId=\(jobId) index=\(index) raw=\(error)")
            return false
        }
    }

    func markFailedLogged(jobId: String, index: Int, reason: String) {
        do {
            try markFailed(jobId: jobId, index: index, reason: reason)
        } catch {
            printDebug("markFailed FAILED jobId=\(jobId) index=\(index) raw=\(error)")
        }
    }

    func removeLogged(jobId: String) {
        do {
            try remove(jobId: jobId)
        } catch {
            printDebug("remove FAILED jobId=\(jobId) raw=\(error)")
        }
    }
}
