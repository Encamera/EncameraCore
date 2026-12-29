//
//  MediaEditHandler.swift
//  EncameraCore
//

import Foundation
import Combine
import AVFoundation

/// Handles editing encrypted media. `startVideoEdit` decrypts a video, applies a
/// `VideoEditRecipe` and re-encrypts the result, and `saveEditedPhoto` takes
/// already-edited photo bytes; both either overwrite the original or save a new
/// copy (see `EditSaveMode`). Uses BackgroundTaskManager for task state management.
public enum EditSaveMode: Sendable, Equatable {
    /// Replace the original under the same media ID.
    case overwrite
    /// Save the edit as a new item with a new ID; the original is not touched.
    case copy
}

/// Carries the saved item out of the `@Sendable` edit-task closure.
private final class SavedMediaBox: @unchecked Sendable {
    var media: InteractableMedia<EncryptedMedia>?
}

@MainActor
public class MediaEditHandler: DebugPrintable {

    // MARK: - Dependencies

    private let taskManager: BackgroundTaskManager
    private var albumManager: AlbumManaging?

    // MARK: - Private Properties

    private var activeBackgroundTask: BackgroundTaskID = .invalid
    private var currentEditTask: Task<Void, Error>?

    // MARK: - Initialization

    public init(taskManager: BackgroundTaskManager = .shared) {
        self.taskManager = taskManager
    }

    // MARK: - Public Configuration

    public func configure(albumManager: AlbumManaging) {
        self.albumManager = albumManager
    }

    // MARK: - Public Edit API

    /// Apply `recipe` to a video and save the result.
    ///
    /// - `.overwrite` replaces the video under the same media ID and returns `media`.
    /// - `.copy` saves the result as a new video in the same album, leaves the
    ///   original untouched and returns the new item.
    ///
    /// Capture date carries over in both modes; modification date is set to now.
    /// Failing or cancelling leaves the original as it was and adds nothing.
    /// - Throws: `MediaEditError.unsupportedMediaForVideoEdit` for anything but a
    ///   video, Live Photos included.
    @discardableResult
    public func startVideoEdit(
        media: InteractableMedia<EncryptedMedia>,
        recipe: VideoEditRecipe,
        mode: EditSaveMode,
        album: Album,
        progressHandler: ((EditProgressPhase) -> Void)? = nil
    ) async throws -> InteractableMedia<EncryptedMedia> {
        guard let albumManager = albumManager else {
            throw BackgroundImportError.configurationError
        }
        guard media.mediaType == .video else {
            throw MediaEditError.unsupportedMediaForVideoEdit
        }

        let task = createAndRegisterTask(media: media, operation: .video(recipe))
        return try await executeEditTask(task, recipe: recipe, mode: mode, album: album, albumManager: albumManager, progressHandler: progressHandler)
    }

    /// Save edited in-memory photo bytes for a still photo or a Live Photo's still frame.
    ///
    /// - `.overwrite` replaces the photo component under the same media ID. For a
    ///   Live Photo the video file is never read or rewritten, so the item stays a
    ///   Live Photo. Returns `media` unchanged.
    /// - `.copy` saves the bytes as a new still photo with a new ID in the same
    ///   album and leaves the original untouched. Returns the new item.
    ///
    /// Capture date carries over in both modes; modification date is set to now.
    @discardableResult
    public func saveEditedPhoto(
        media: InteractableMedia<EncryptedMedia>,
        encodedImageData: Data,
        mode: EditSaveMode,
        album: Album,
        progressHandler: ((EditProgressPhase) -> Void)? = nil
    ) async throws -> InteractableMedia<EncryptedMedia> {
        guard let albumManager = albumManager else {
            throw BackgroundImportError.configurationError
        }

        guard let photoComponent = Self.editablePhotoComponent(of: media) else {
            throw MediaEditError.unsupportedMediaType
        }

        let task = createAndRegisterTask(media: media, operation: .photo)
        let savedBox = SavedMediaBox()
        _ = try await runEditTask(task) {
            let fileAccess = await InteractableMediaFileAccess(for: album, albumManager: albumManager)
            let startTime = Date()

            var preservedMetadata = try await fileAccess.loadMetadata(for: media) ?? EncryptedFileMetadata()
            preservedMetadata.modificationDate = Date()

            progressHandler?(.encrypting(progress: 0))
            await MainActor.run {
                self.reportProgress(taskId: task.id, overall: 0, startTime: startTime)
            }

            let saveProgress: (Double) -> Void = { [weak self] p in
                guard let self = self else { return }
                progressHandler?(.encrypting(progress: p))
                Task { @MainActor in
                    self.reportProgress(taskId: task.id, overall: p * 0.95, startTime: startTime)
                }
            }

            switch mode {
            case .overwrite:
                let cleartext = CleartextMedia(source: .data(encodedImageData), mediaType: .photo, id: photoComponent.id)
                try await self.overwriteOriginals(
                    with: InteractableMedia(underlyingMedia: [cleartext]),
                    metadata: preservedMetadata,
                    fileAccess: fileAccess,
                    progress: saveProgress
                )
                savedBox.media = media
            case .copy:
                let cleartext = CleartextMedia(source: .data(encodedImageData), mediaType: .photo, id: UUID().uuidString)
                let copyInteractable = try InteractableMedia(underlyingMedia: [cleartext])
                guard let saved = try await fileAccess.save(media: copyInteractable, metadata: preservedMetadata, progress: saveProgress) else {
                    throw MediaEditError.couldNotEncodeImage
                }
                savedBox.media = saved
            }

            progressHandler?(.completed)
            await MainActor.run {
                self.reportProgress(taskId: task.id, overall: 1.0, startTime: startTime)
            }
        }

        guard let saved = savedBox.media else {
            throw MediaEditError.unsupportedMediaType
        }
        return saved
    }

    /// The photo component `saveEditedPhoto` edits: the only component of a still
    /// photo, or the still frame of a Live Photo. `nil` for anything else.
    nonisolated static func editablePhotoComponent(of media: InteractableMedia<EncryptedMedia>) -> EncryptedMedia? {
        let components = media.underlyingMedia
        let photos = components.filter { $0.mediaType == .photo }
        let videos = components.filter { $0.mediaType == .video }
        switch media.mediaType {
        case .stillPhoto:
            guard components.count == 1, photos.count == 1 else { return nil }
        case .livePhoto:
            guard components.count == 2, photos.count == 1, videos.count == 1 else { return nil }
        case .video:
            return nil
        }
        return photos.first
    }

    /// Encrypts `edited` over the stored files of the same IDs. Each original is
    /// moved aside first and put back if the write fails or is cancelled, because
    /// the writers replace the destination before they finish.
    func overwriteOriginals(
        with edited: InteractableMedia<CleartextMedia>,
        metadata: EncryptedFileMetadata,
        fileAccess: InteractableMediaFileAccess,
        progress: @escaping (Double) -> Void
    ) async throws {
        try? FileManager.default.createDirectory(at: URL.tempMediaDirectory, withIntermediateDirectories: true)

        var movedAside: [(original: URL, backup: URL)] = []
        do {
            for component in edited.underlyingMedia {
                let originalURL = await fileAccess.sourceURL(id: component.id, type: component.mediaType)
                guard FileManager.default.fileExists(atPath: originalURL.path) else { continue }
                let backupURL = URL.tempMediaDirectory
                    .appendingPathComponent("backup-\(UUID().uuidString)")
                    .appendingPathExtension(originalURL.pathExtension)
                try FileManager.default.moveItem(at: originalURL, to: backupURL)
                movedAside.append((originalURL, backupURL))
            }
            _ = try await fileAccess.save(media: edited, metadata: metadata, progress: progress)
        } catch {
            for (original, backup) in movedAside {
                try? FileManager.default.removeItem(at: original)
                try? FileManager.default.moveItem(at: backup, to: original)
            }
            throw error
        }
        for (_, backup) in movedAside {
            try? FileManager.default.removeItem(at: backup)
        }
    }

    /// Saves `copy`, whose ID is new to the album. A failed or cancelled write
    /// leaves no file behind.
    private func saveCopy(
        _ copy: InteractableMedia<CleartextMedia>,
        metadata: EncryptedFileMetadata,
        fileAccess: InteractableMediaFileAccess,
        progress: @escaping (Double) -> Void
    ) async throws -> InteractableMedia<EncryptedMedia> {
        do {
            guard let saved = try await fileAccess.save(media: copy, metadata: metadata, progress: progress) else {
                throw MediaEditError.exportFailed
            }
            return saved
        } catch {
            for component in copy.underlyingMedia {
                let url = await fileAccess.sourceURL(id: component.id, type: component.mediaType)
                try? FileManager.default.removeItem(at: url)
            }
            throw error
        }
    }

    // MARK: - Task Creation

    private func createAndRegisterTask(
        media: InteractableMedia<EncryptedMedia>,
        operation: EditOperation
    ) -> EditTask {
        let taskId = UUID().uuidString

        let task = EditTask(
            id: taskId,
            mediaToEdit: media,
            operation: operation
        )

        taskManager.addTask(task)

        taskManager.registerCancellationHandler(for: taskId) { [weak self] in
            self?.printDebug("Cancellation handler invoked for edit task: \(taskId)")
            self?.currentEditTask?.cancel()
        }

        printDebug("Created edit task with ID: \(taskId)")
        return task
    }

    // MARK: - Edit Execution

    private func runEditTask(_ task: EditTask, work: @escaping @Sendable () async throws -> Void) async throws -> String {
        taskManager.markTaskRunning(taskId: task.id)
        startBackgroundTask()
        taskManager.resetTimeEstimationState()

        let editTask = Task { try await work() }
        currentEditTask = editTask

        do {
            try await editTask.value
            await MainActor.run {
                self.taskManager.finalizeTaskCompleted(taskId: task.id, totalItems: 1)
                self.endBackgroundTask()
            }
        } catch where error is CancellationError || editTask.isCancelled {
            // The encrypting writers report a cancelled write as a file error.
            await MainActor.run {
                self.printDebug("Edit was cancelled")
                self.taskManager.finalizeTaskCancelled(taskId: task.id)
                self.endBackgroundTask()
            }
            throw CancellationError()
        } catch {
            await MainActor.run {
                self.taskManager.finalizeTaskFailed(taskId: task.id, error: error)
                self.endBackgroundTask()
            }
            throw error
        }

        return task.id
    }

    private func executeEditTask(
        _ task: EditTask,
        recipe: VideoEditRecipe,
        mode: EditSaveMode,
        album: Album,
        albumManager: AlbumManaging,
        progressHandler: ((EditProgressPhase) -> Void)?
    ) async throws -> InteractableMedia<EncryptedMedia> {
        let savedBox = SavedMediaBox()
        _ = try await runEditTask(task) {
            let fileAccess = await InteractableMediaFileAccess(for: album, albumManager: albumManager)
            savedBox.media = try await self.performVideoEdit(task: task, recipe: recipe, mode: mode, fileAccess: fileAccess, progressHandler: progressHandler)
        }
        return savedBox.media ?? task.mediaToEdit
    }

    private func performVideoEdit(
        task: EditTask,
        recipe: VideoEditRecipe,
        mode: EditSaveMode,
        fileAccess: InteractableMediaFileAccess,
        progressHandler: ((EditProgressPhase) -> Void)?
    ) async throws -> InteractableMedia<EncryptedMedia> {
        let media = task.mediaToEdit
        let startTime = Date()

        var tempURLsToClean: [URL] = []
        defer {
            for url in tempURLsToClean {
                try? FileManager.default.removeItem(at: url)
            }
        }

        // Read the original's embedded metadata up front (best-effort) so the
        // edited file keeps its capture date — and, crucially, so the save below
        // runs the metadata-bearing V2 writer: with a nil metadata
        // `DiskFileAccess.save` falls back to the legacy V1 handler, which
        // writes no magic bytes at all, silently downgrading the file format.
        var metadata = try await fileAccess.loadMetadata(for: media) ?? EncryptedFileMetadata()

        progressHandler?(.decrypting(progress: 0))
        reportProgress(taskId: task.id, overall: 0, startTime: startTime)

        let decryptedURLs = try await fileAccess.loadMediaToURLs(media: media) { [weak self] status in
            guard let self = self else { return }
            Task { @MainActor in
                switch status {
                case .downloading(let p), .decrypting(let p):
                    progressHandler?(.decrypting(progress: p))
                    self.reportProgress(taskId: task.id, overall: p * 0.33, startTime: startTime)
                default:
                    break
                }
            }
        }
        tempURLsToClean.append(contentsOf: decryptedURLs)

        try Task.checkCancellation()
        progressHandler?(.decrypting(progress: 1.0))
        reportProgress(taskId: task.id, overall: 0.33, startTime: startTime)

        guard let decryptedURL = decryptedURLs.first else {
            throw MediaEditError.couldNotLoadVideoTrack
        }
        let renderedURL = URL.tempMediaDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mov")
        tempURLsToClean.append(renderedURL)

        progressHandler?(.rendering(progress: 0))
        try await VideoEditRenderer.render(source: decryptedURL, recipe: recipe, to: renderedURL) { [weak self] p in
            Task { @MainActor in
                progressHandler?(.rendering(progress: p))
                self?.reportProgress(taskId: task.id, overall: 0.33 + p * 0.34, startTime: startTime)
            }
        }
        metadata = try await Self.metadata(metadata, ofVideoAt: decryptedURL, editedWith: recipe, renderedTo: renderedURL)

        let id = mode == .copy ? UUID().uuidString : media.id
        let edited = try InteractableMedia(underlyingMedia: [CleartextMedia(source: renderedURL, mediaType: .video, id: id)])

        reportProgress(taskId: task.id, overall: 0.67, startTime: startTime)
        progressHandler?(.encrypting(progress: 0))
        try Task.checkCancellation()

        let saveProgress: (Double) -> Void = { [weak self] p in
            guard let self = self else { return }
            let overall = 0.67 + p * 0.28
            progressHandler?(.encrypting(progress: p))
            Task { @MainActor in
                self.reportProgress(taskId: task.id, overall: overall, startTime: startTime)
            }
        }

        // Once the save returns the edit is stored, so a cancel after it is too late.
        let saved: InteractableMedia<EncryptedMedia>
        switch mode {
        case .overwrite:
            try await overwriteOriginals(with: edited, metadata: metadata, fileAccess: fileAccess, progress: saveProgress)
            saved = media
        case .copy:
            saved = try await saveCopy(edited, metadata: metadata, fileAccess: fileAccess, progress: saveProgress)
        }

        progressHandler?(.completed)
        reportProgress(taskId: task.id, overall: 1.0, startTime: startTime)
        return saved
    }

    /// `original` brought up to date with the rendered file. Fields the original
    /// did not record stay empty, except that removed sound is always recorded.
    nonisolated static func metadata(
        _ original: EncryptedFileMetadata,
        ofVideoAt source: URL,
        editedWith recipe: VideoEditRecipe,
        renderedTo url: URL
    ) async throws -> EncryptedFileMetadata {
        let rendered = await MediaMetadataExtractor().extractMetadata(from: url, mediaType: .video)
        let renderedDuration = try await AVURLAsset(url: url).load(.duration)

        var metadata = original
        metadata.modificationDate = Date()
        if original.originalFileSize != nil { metadata.originalFileSize = rendered.originalFileSize }
        if original.originalExtension != nil { metadata.originalExtension = url.pathExtension }
        if original.mimeType != nil { metadata.mimeType = "video/quicktime" }
        if original.dimensions != nil { metadata.dimensions = rendered.dimensions }

        if let originalVideo = original.video {
            var ramp = originalVideo.slowMotion
            if ramp != nil {
                let sourceDuration = try await AVURLAsset(url: source).load(.duration)
                if let timeRange = recipe.clamped(toDuration: sourceDuration).timeRange {
                    ramp = ramp?.trimmed(to: timeRange)?
                        .trimmed(to: CMTimeRange(start: .zero, duration: renderedDuration))
                }
            }
            metadata.video = rendered.video
            metadata.video?.slowMotion = ramp
            if let ramp {
                metadata.video?.duration = ramp.playbackDuration(sourceDuration: renderedDuration).seconds
            }
        } else if recipe.removesAudio {
            metadata.video = .init(duration: renderedDuration.seconds, hasAudio: false)
        }
        return metadata
    }

    // MARK: - Progress Reporting

    private func reportProgress(taskId: String, overall: Double, startTime: Date) {
        let estimatedTimeRemaining = taskManager.calculateEstimatedTime(startTime: startTime, progress: overall)

        let progress = ImportProgressUpdate(
            taskId: taskId,
            currentFileIndex: 0,
            totalFiles: 1,
            currentFileProgress: overall,
            overallProgress: overall,
            currentFileName: nil,
            state: .running,
            estimatedTimeRemaining: estimatedTimeRemaining
        )

        taskManager.updateTaskProgress(taskId: taskId, progress: progress)
    }

    // MARK: - Background Task Management

    private func startBackgroundTask() {
        endBackgroundTask()

        activeBackgroundTask = BackgroundExecution.begin(name: "MediaEdit") {
            self.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        if activeBackgroundTask != .invalid {
            BackgroundExecution.end(activeBackgroundTask)
            activeBackgroundTask = .invalid
        }
    }
}

// MARK: - Edit Progress Phase

/// Phases of the edit operation, used to drive the video editor's VideoSaveProgressOverlay.
public enum EditProgressPhase {
    case decrypting(progress: Double)
    case rendering(progress: Double)
    case encrypting(progress: Double)
    case completed
}

// MARK: - Edit Errors

public enum MediaEditError: Error, LocalizedError {
    case couldNotEncodeImage
    case couldNotLoadVideoTrack
    case couldNotCreateExportSession
    case exportFailed
    case unsupportedMediaType
    case unsupportedMediaForVideoEdit

    public var errorDescription: String? {
        switch self {
        case .couldNotEncodeImage: return "Could not encode the edited image"
        case .couldNotLoadVideoTrack: return "Could not load video track"
        case .couldNotCreateExportSession: return "Could not create video export session"
        case .exportFailed: return "Video export failed"
        case .unsupportedMediaType: return "Only still photos can be edited"
        case .unsupportedMediaForVideoEdit: return "Only videos can be edited in the video editor"
        }
    }
}
