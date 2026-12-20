//
//  MediaEditHandler.swift
//  EncameraCore
//

import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#endif
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Handles editing encrypted media. Rotation decrypts, rotates, re-encrypts and
/// replaces the original. `saveEditedPhoto` takes already-edited photo bytes and
/// either overwrites the original's photo component or saves them as a new copy
/// (see `EditSaveMode`). Uses BackgroundTaskManager for task state management.
public enum EditSaveMode: Sendable, Equatable {
    /// Replace the photo under the same media ID.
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
    private var exportSession: AVAssetExportSession?

    // MARK: - Initialization

    public init(taskManager: BackgroundTaskManager = .shared) {
        self.taskManager = taskManager
    }

    // MARK: - Public Configuration

    public func configure(albumManager: AlbumManaging) {
        self.albumManager = albumManager
    }

    // MARK: - Public Edit API

    /// Start editing (rotating) a media item.
    @discardableResult
    public func startEdit(
        media: InteractableMedia<EncryptedMedia>,
        rotationAngle: Int,
        album: Album,
        progressHandler: ((EditProgressPhase) -> Void)? = nil
    ) async throws -> String {
        guard let albumManager = albumManager else {
            throw BackgroundImportError.configurationError
        }

        let task = createAndRegisterTask(media: media, rotationAngle: rotationAngle)
        return try await executeEditTask(task, album: album, albumManager: albumManager, progressHandler: progressHandler)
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

        let task = createAndRegisterTask(media: media, rotationAngle: 0)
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
                try await self.overwritePhotoComponent(
                    id: photoComponent.id,
                    with: encodedImageData,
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

    /// Re-encrypts the photo component under its existing ID. The original file is
    /// moved aside first and restored if the write fails, because the writer
    /// truncates the destination before it finishes.
    private func overwritePhotoComponent(
        id componentId: String,
        with encodedImageData: Data,
        metadata: EncryptedFileMetadata,
        fileAccess: InteractableMediaFileAccess,
        progress: @escaping (Double) -> Void
    ) async throws {
        let cleartext = CleartextMedia(source: .data(encodedImageData), mediaType: .photo, id: componentId)
        let editedInteractable = try InteractableMedia(underlyingMedia: [cleartext])

        let originalURL = await fileAccess.sourceURL(id: componentId, type: .photo)
        let backupDir = URL.tempMediaDirectory
        try? FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let backupURL = backupDir
            .appendingPathComponent("backup-\(UUID().uuidString)")
            .appendingPathExtension(originalURL.pathExtension)

        let hadOriginal = FileManager.default.fileExists(atPath: originalURL.path)
        if hadOriginal {
            try FileManager.default.moveItem(at: originalURL, to: backupURL)
        }

        do {
            _ = try await fileAccess.save(media: editedInteractable, metadata: metadata, progress: progress)
            if hadOriginal {
                try? FileManager.default.removeItem(at: backupURL)
            }
        } catch {
            if hadOriginal {
                try? FileManager.default.removeItem(at: originalURL)
                try? FileManager.default.moveItem(at: backupURL, to: originalURL)
            }
            throw error
        }
    }

    // MARK: - Task Creation

    private func createAndRegisterTask(
        media: InteractableMedia<EncryptedMedia>,
        rotationAngle: Int
    ) -> EditTask {
        let taskId = UUID().uuidString

        let task = EditTask(
            id: taskId,
            mediaToEdit: media,
            rotationAngle: rotationAngle
        )

        taskManager.addTask(task)

        taskManager.registerCancellationHandler(for: taskId) { [weak self] in
            self?.printDebug("Cancellation handler invoked for edit task: \(taskId)")
            self?.exportSession?.cancelExport()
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

        currentEditTask = Task { try await work() }

        do {
            try await currentEditTask!.value
            await MainActor.run {
                self.taskManager.finalizeTaskCompleted(taskId: task.id, totalItems: 1)
                self.endBackgroundTask()
            }
        } catch is CancellationError {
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
        album: Album,
        albumManager: AlbumManaging,
        progressHandler: ((EditProgressPhase) -> Void)?
    ) async throws -> String {
        try await runEditTask(task) {
            let fileAccess = await InteractableMediaFileAccess(for: album, albumManager: albumManager)
            try await self.performEdit(task: task, fileAccess: fileAccess, album: album, progressHandler: progressHandler)
        }
    }

    private func performEdit(
        task: EditTask,
        fileAccess: InteractableMediaFileAccess,
        album: Album,
        progressHandler: ((EditProgressPhase) -> Void)?
    ) async throws {
        let media = task.mediaToEdit
        let rotationAngle = task.rotationAngle
        let startTime = Date()

        var tempURLsToClean: [URL] = []
        defer {
            for url in tempURLsToClean {
                try? FileManager.default.removeItem(at: url)
            }
        }

        // Read the original's embedded metadata up front (best-effort) so the
        // rotated replacement keeps its capture date — and, crucially, so the
        // save below runs the metadata-bearing V2 writer: with a nil metadata
        // `DiskFileAccess.save` falls back to the legacy V1 handler, which
        // writes no magic bytes at all, silently downgrading the file format.
        var preservedMetadata = try await fileAccess.loadMetadata(for: media) ?? EncryptedFileMetadata()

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

        var rotatedCleartextMedia: [CleartextMedia] = []
        let totalComponents = media.underlyingMedia.count

        for (index, component) in media.underlyingMedia.enumerated() {
            try Task.checkCancellation()

            guard index < decryptedURLs.count else { continue }
            let decryptedURL = decryptedURLs[index]

            let componentProgress: (Double) -> Void = { [weak self] p in
                guard let self = self else { return }
                let baseProgress = 0.33 + (Double(index) / Double(totalComponents)) * 0.34
                let componentRange = 0.34 / Double(totalComponents)
                let overall = baseProgress + p * componentRange
                progressHandler?(.rotating(progress: p))
                Task { @MainActor in
                    self.reportProgress(taskId: task.id, overall: overall, startTime: startTime)
                }
            }

            let rotatedURL: URL
            if component.mediaType == .video {
                rotatedURL = try await rotateVideo(at: decryptedURL, byDegrees: rotationAngle, progress: componentProgress)
            } else {
                rotatedURL = try await Task.detached(priority: .userInitiated) {
                    try Self.rotateImage(at: decryptedURL, byDegrees: rotationAngle)
                }.value
                componentProgress(1.0)
            }
            tempURLsToClean.append(rotatedURL)

            let cleartext = CleartextMedia(source: rotatedURL, mediaType: component.mediaType, id: component.id)
            rotatedCleartextMedia.append(cleartext)
        }

        try Task.checkCancellation()
        progressHandler?(.rotating(progress: 1.0))
        reportProgress(taskId: task.id, overall: 0.67, startTime: startTime)

        progressHandler?(.encrypting(progress: 0))

        let rotatedInteractable = try InteractableMedia(underlyingMedia: rotatedCleartextMedia)
        preservedMetadata.modificationDate = Date()
        _ = try await fileAccess.save(media: rotatedInteractable, metadata: preservedMetadata, progress: { [weak self] p in
            guard let self = self else { return }
            let overall = 0.67 + p * 0.28
            progressHandler?(.encrypting(progress: p))
            Task { @MainActor in
                self.reportProgress(taskId: task.id, overall: overall, startTime: startTime)
            }
        })

        try Task.checkCancellation()

        progressHandler?(.completed)
        reportProgress(taskId: task.id, overall: 1.0, startTime: startTime)
    }

    // MARK: - Rotation

    nonisolated static func rotateImage(at url: URL, byDegrees degrees: Int) throws -> URL {
        guard let image = PlatformImage(contentsOfFile: url.path) else {
            throw MediaEditError.couldNotLoadImage
        }

        let radians = CGFloat(degrees) * .pi / 180.0
        let rotatedImage = image.rotated(byRadians: radians)

        let originalExtension = url.pathExtension.lowercased()
        let data: Data
        let outputExtension: String

        switch originalExtension {
        case "png":
            guard let pngData = rotatedImage.pngData() else {
                throw MediaEditError.couldNotEncodeImage
            }
            data = pngData
            outputExtension = "png"
        case "heic":
            guard let heicData = Self.heicData(from: rotatedImage, compressionQuality: 0.95) else {
                throw MediaEditError.couldNotEncodeImage
            }
            data = heicData
            outputExtension = "heic"
        case "jpeg", "jpg":
            guard let jpegData = rotatedImage.jpegData(compressionQuality: 0.95) else {
                throw MediaEditError.couldNotEncodeImage
            }
            data = jpegData
            outputExtension = originalExtension
        default:
            guard let jpegData = rotatedImage.jpegData(compressionQuality: 0.95) else {
                throw MediaEditError.couldNotEncodeImage
            }
            data = jpegData
            outputExtension = "jpg"
        }

        try FileManager.default.createDirectory(at: URL.tempMediaDirectory, withIntermediateDirectories: true)
        let tempURL = URL.tempMediaDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(outputExtension)

        try data.write(to: tempURL)
        return tempURL
    }

    private nonisolated static func heicData(from image: PlatformImage, compressionQuality: CGFloat) -> Data? {
        guard let cgImage = image.cgImage else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.heic.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: compressionQuality
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    private func rotateVideo(at url: URL, byDegrees degrees: Int, progress: @escaping (Double) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: url)
        let composition = AVMutableComposition()

        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw MediaEditError.couldNotLoadVideoTrack
        }

        let duration = try await asset.load(.duration)
        let timeRange = CMTimeRange(start: .zero, duration: duration)

        let compositionVideoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        try compositionVideoTrack?.insertTimeRange(timeRange, of: videoTrack, at: .zero)

        if let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first {
            let compositionAudioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            try? compositionAudioTrack?.insertTimeRange(timeRange, of: audioTrack, at: .zero)
        }

        let radians = CGFloat(degrees) * .pi / 180.0
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let existingTransform = CGAffineTransform(
            a: preferredTransform.a,
            b: preferredTransform.b,
            c: preferredTransform.c,
            d: preferredTransform.d,
            tx: 0,
            ty: 0
        )

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compositionVideoTrack!)
        let rotationTransform = existingTransform.concatenating(CGAffineTransform(rotationAngle: radians))

        let transformedSize = naturalSize.applying(rotationTransform)
        let newSize = CGSize(width: abs(transformedSize.width), height: abs(transformedSize.height))

        let finalTransform = CGAffineTransform.identity
            .concatenating(CGAffineTransform(translationX: -naturalSize.width / 2, y: -naturalSize.height / 2))
            .concatenating(rotationTransform)
            .concatenating(CGAffineTransform(translationX: newSize.width / 2, y: newSize.height / 2))

        layerInstruction.setTransform(finalTransform, at: .zero)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = timeRange
        instruction.layerInstructions = [layerInstruction]

        let videoComposition = AVMutableVideoComposition()
        videoComposition.instructions = [instruction]
        let nominalFrameRate = (try? await videoTrack.load(.nominalFrameRate)) ?? 0
        let frameRate = nominalFrameRate > 0 ? nominalFrameRate : 30
        let frameRateTimescale = CMTimeScale(max(1, Int32(frameRate.rounded())))
        videoComposition.frameDuration = CMTime(value: 1, timescale: frameRateTimescale)
        videoComposition.renderSize = newSize

        try FileManager.default.createDirectory(at: URL.tempMediaDirectory, withIntermediateDirectories: true)
        let outputURL = URL.tempMediaDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mov")

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw MediaEditError.couldNotCreateExportSession
        }

        session.outputURL = outputURL
        session.outputFileType = .mov
        session.videoComposition = videoComposition

        self.exportSession = session

        let progressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            progress(Double(session.progress))
        }

        await session.export()
        progressTimer.invalidate()
        self.exportSession = nil

        try Task.checkCancellation()

        switch session.status {
        case .completed:
            return outputURL
        case .cancelled:
            throw CancellationError()
        default:
            throw session.error ?? MediaEditError.exportFailed
        }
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

/// Phases of the edit operation, used to drive the OperationProgressView.
public enum EditProgressPhase {
    case decrypting(progress: Double)
    case rotating(progress: Double)
    case encrypting(progress: Double)
    case completed
}

// MARK: - Edit Errors

public enum MediaEditError: Error, LocalizedError {
    case couldNotLoadImage
    case couldNotEncodeImage
    case couldNotLoadVideoTrack
    case couldNotCreateExportSession
    case exportFailed
    case unsupportedMediaType

    public var errorDescription: String? {
        switch self {
        case .couldNotLoadImage: return "Could not load image for editing"
        case .couldNotEncodeImage: return "Could not encode rotated image"
        case .couldNotLoadVideoTrack: return "Could not load video track"
        case .couldNotCreateExportSession: return "Could not create video export session"
        case .exportFailed: return "Video export failed"
        case .unsupportedMediaType: return "Only still photos can be edited"
        }
    }
}

// MARK: - Image Rotation

private extension PlatformImage {
    func rotated(byRadians radians: CGFloat) -> PlatformImage {
        let newSize: CGSize
        let transform: CGAffineTransform

        let normalizedRadians = radians.truncatingRemainder(dividingBy: 2 * .pi)
        let isOddMultipleOf90 = abs(abs(normalizedRadians) - .pi / 2) < 0.01 || abs(abs(normalizedRadians) - 3 * .pi / 2) < 0.01

        if isOddMultipleOf90 {
            newSize = CGSize(width: size.height, height: size.width)
        } else {
            newSize = size
        }

        #if canImport(UIKit)
        let format = UIGraphicsImageRendererFormat()
        format.scale = self.scale
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        return renderer.image { context in
            let cgContext = context.cgContext
            cgContext.translateBy(x: newSize.width / 2, y: newSize.height / 2)
            cgContext.rotate(by: radians)
            draw(in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
        }
        #else
        // CoreGraphics' y axis points up, so the angle is negated to turn the
        // image the same way UIKit's y-down rotation does.
        guard let source = cgImage,
              let rotated = PlatformImage.rendered(size: newSize, { context in
                  context.translateBy(x: newSize.width / 2, y: newSize.height / 2)
                  context.rotate(by: -radians)
                  context.draw(source, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
              }) else {
            return self
        }
        return rotated
        #endif
    }
}
