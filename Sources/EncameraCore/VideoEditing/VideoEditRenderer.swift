//
//  VideoEditRenderer.swift
//  EncameraCore
//

import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins

/// Applies a `VideoEditRecipe` to a decrypted video file.
public enum VideoEditRenderer {

    private static let imageContext = CIContext()

    /// Draws `recipe`'s picture changes while `asset` plays, or `nil` when it has
    /// none. Rotation counts, so that the preview turns even though `render` saves a
    /// rotation without drawing anything. Trimming and sound are the player's job.
    public static func previewComposition(for asset: AVAsset, recipe: VideoEditRecipe) async throws -> AVVideoComposition? {
        guard recipe.needsReencode || recipe.quarterTurns != 0 else { return nil }
        return try await pictureComposition(for: asset, recipe: recipe)
    }

    private static func pictureComposition(for asset: AVAsset, recipe: VideoEditRecipe) async throws -> AVVideoComposition {
        let brightness = recipe.brightness
        let quarterTurns = recipe.quarterTurns
        let cropRect = recipe.cropsPicture ? recipe.cropRect : nil
        let composition = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            let source = request.sourceImage
            var image = source
            if brightness != 0 {
                let filter = CIFilter.colorControls()
                filter.inputImage = image
                filter.brightness = brightness
                image = (filter.outputImage ?? image).cropped(to: source.extent)
            }
            image = turnedClockwise(image, quarterTurns: quarterTurns)
            let kept = pixelRect(for: cropRect, in: image.extent.size)
                .offsetBy(dx: image.extent.minX, dy: image.extent.minY)
            image = image
                .cropped(to: kept)
                .transformed(by: CGAffineTransform(translationX: -kept.minX, y: -kept.minY))
            request.finish(with: image, context: imageContext)
        }
        let displayed = composition.renderSize
        let turned = quarterTurns.isMultiple(of: 2)
            ? displayed
            : CGSize(width: displayed.height, height: displayed.width)
        composition.renderSize = pixelRect(for: cropRect, in: turned).size
        return composition
    }

    /// Writes `source` with `recipe` applied to a new `.mov` at `destination`.
    /// `source` is never modified. Cancelling the task, or any failure, leaves no
    /// file at `destination`.
    ///
    /// Cropping or changing the brightness re-encodes the video. So does trimming
    /// the start to a time that isn't in `losslessStarts(of:)`, because a copy would
    /// still hold footage from before it. Everything else copies the compressed video
    /// as it is. A copy can hold a frame or so from after the chosen end.
    public static func render(
        source: URL,
        recipe: VideoEditRecipe,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: source)
        let recipe = recipe.clamped(toDuration: try await asset.load(.duration))

        try? FileManager.default.removeItem(at: destination)
        do {
            let copiesCutFootage = try await startsBetweenLosslessStarts(recipe, in: asset)
            if recipe.needsReencode || copiesCutFootage {
                try await exportReencoded(asset, recipe: recipe, to: destination, progress: progress)
            } else {
                try await exportPassthrough(asset, recipe: recipe, to: destination, progress: progress)
            }
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: destination)
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    // MARK: - Lossless trimming

    /// The times, in order, where a copied video can start without holding any frame
    /// from before them. A copy has to start at a keyframe, and HEVC can store frames
    /// that are shown before a keyframe after it, so not every keyframe counts.
    public static func losslessStarts(of asset: AVAsset) async throws -> [CMTime] {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw MediaEditError.couldNotLoadVideoTrack
        }
        // Stored times only match playback times when the track plays straight through.
        let segments = try await track.load(.segments)
        guard segments.count == 1, let mapping = segments.first?.timeMapping,
              mapping.source.start == mapping.target.start,
              mapping.source.duration == mapping.target.duration,
              let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return [] }

        var starts: [CMTime] = []
        var keyframe: CMTime?
        repeat {
            try Task.checkCancellation()
            let time = cursor.presentationTimeStamp
            if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
                if let keyframe { starts.append(keyframe) }
                keyframe = time
            } else if let start = keyframe, time < start {
                keyframe = nil
            }
        } while cursor.stepInDecodeOrder(byCount: 1) == 1
        if let keyframe { starts.append(keyframe) }
        return starts
    }

    private static func startsBetweenLosslessStarts(_ recipe: VideoEditRecipe, in asset: AVAsset) async throws -> Bool {
        guard let start = recipe.timeRange?.start, start > .zero else { return false }
        return try await !losslessStarts(of: asset).contains(start)
    }

    // MARK: - Export

    private static func exportPassthrough(
        _ asset: AVAsset,
        recipe: VideoEditRecipe,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let edited = try await self.asset(for: asset, recipe: recipe)
        guard let session = AVAssetExportSession(asset: edited, presetName: AVAssetExportPresetPassthrough) else {
            throw MediaEditError.couldNotCreateExportSession
        }
        session.metadata = try await asset.load(.metadata)
        if let timeRange = recipe.timeRange {
            session.timeRange = timeRange
        }
        try await run(session, to: destination, progress: progress)
    }

    /// HEVC keeps 10-bit HDR; the plain preset covers devices without an HEVC encoder.
    private static func exportReencoded(
        _ asset: AVAsset,
        recipe: VideoEditRecipe,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        // The video composition turns the picture, so the track must not turn it too.
        var trackRecipe = recipe
        trackRecipe.quarterTurns = 0
        let edited = try await self.asset(for: asset, recipe: trackRecipe)
        // Without a video composition the export copies HEVC instead of re-encoding it.
        let videoComposition = try await pictureComposition(for: edited, recipe: recipe)
        let metadata = try await asset.load(.metadata)

        var lastError: Error = MediaEditError.couldNotCreateExportSession
        for preset in [AVAssetExportPresetHEVCHighestQuality, AVAssetExportPresetHighestQuality] {
            guard let session = AVAssetExportSession(asset: edited, presetName: preset) else { continue }
            session.metadata = metadata
            session.videoComposition = videoComposition
            if let timeRange = recipe.timeRange {
                session.timeRange = timeRange
            }
            try? FileManager.default.removeItem(at: destination)
            do {
                try await run(session, to: destination, progress: progress)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private static func run(
        _ session: AVAssetExportSession,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        // `states(updateInterval:)` can crash inside AVFoundation, so read `progress` instead.
        let progressTask = Task {
            while !Task.isCancelled {
                progress(Double(session.progress))
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        let result: Result<Void, Error>
        do {
            result = .success(try await session.export(to: destination, as: .mov))
        } catch {
            result = .failure(error)
        }
        // Wait for the task to end, so that nothing is reported after the final value.
        progressTask.cancel()
        await progressTask.value
        if case .failure = result {
            if Task.isCancelled { throw CancellationError() }
            throw MediaEditError.exportFailed
        }
        progress(1)
    }

    // MARK: - Source

    /// `source` itself, or a composition of it when the recipe turns the picture or
    /// drops the sound. The turn is only written as the track's transform.
    private static func asset(for source: AVAsset, recipe: VideoEditRecipe) async throws -> AVAsset {
        guard let videoTrack = try await source.loadTracks(withMediaType: .video).first else {
            throw MediaEditError.couldNotLoadVideoTrack
        }
        guard recipe.quarterTurns != 0 || recipe.removesAudio else { return source }

        let (naturalSize, transform) = try await videoTrack.load(.naturalSize, .preferredTransform)
        let duration = try await source.load(.duration)
        let composition = AVMutableComposition()
        try await composition.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: source, at: .zero)
        if recipe.removesAudio {
            composition.tracks(withMediaType: .audio).forEach(composition.removeTrack)
        }
        composition.tracks(withMediaType: .video).first?.preferredTransform = turned(
            transform,
            naturalSize: naturalSize,
            quarterTurns: recipe.quarterTurns
        )
        return composition
    }

    /// `transform` followed by clockwise quarter turns, moved so the displayed
    /// picture starts at the origin.
    static func turned(_ transform: CGAffineTransform, naturalSize: CGSize, quarterTurns: Int) -> CGAffineTransform {
        guard quarterTurns != 0 else { return transform }
        let clockwise = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
        let turned = (0..<quarterTurns).reduce(transform) { result, _ in result.concatenating(clockwise) }
        let displayed = CGRect(origin: .zero, size: naturalSize).applying(turned)
        return turned.concatenating(CGAffineTransform(translationX: -displayed.minX, y: -displayed.minY))
    }

    // MARK: - Picture

    private static func turnedClockwise(_ image: CIImage, quarterTurns: Int) -> CIImage {
        // Core Image's y axis points up, so clockwise is a negative angle.
        let clockwise = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
        return (0..<quarterTurns).reduce(image) { image, _ in image.transformed(by: clockwise) }
    }

    /// Where `cropRect` lies in a displayed picture of `size`, in whole pixels with
    /// Core Image's bottom-left origin. Both sides are even, as H.264 and HEVC require.
    static func pixelRect(for cropRect: CGRect?, in size: CGSize) -> CGRect {
        let crop = cropRect ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        func even(_ value: CGFloat) -> CGFloat {
            // The epsilon keeps 0.1 × 160 from landing just under 16.
            max(2, ((value + 1e-6) / 2).rounded(.down) * 2)
        }
        let width = even(crop.width * size.width)
        let height = even(crop.height * size.height)
        let left = (crop.minX * size.width).rounded()
        let top = (crop.minY * size.height).rounded()
        return CGRect(
            x: min(left, max(0, size.width - width)),
            y: max(0, size.height - top - height),
            width: width,
            height: height
        )
    }
}
