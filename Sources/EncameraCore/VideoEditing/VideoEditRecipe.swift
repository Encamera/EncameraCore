//
//  VideoEditRecipe.swift
//  EncameraCore
//

import CoreGraphics
import CoreMedia

/// Every edit the video editor can make to one video. The same recipe drives the
/// live preview and the saved file.
public struct VideoEditRecipe: Equatable, Sendable {

    public static let minimumDuration = CMTime(value: 1, timescale: 2)
    public static let minimumCropSide: CGFloat = 0.1
    /// Narrower than the −1…1 Core Image accepts, which washes the picture out.
    public static let brightnessRange: ClosedRange<Float> = -0.5...0.5

    /// The part of the video to keep. `nil` keeps all of it.
    public var timeRange: CMTimeRange?

    /// 90° clockwise turns, 0…3, on top of the way the source displays.
    public var quarterTurns: Int

    /// The part of the picture to keep, normalized to 0…1 with a top-left origin,
    /// in the video as displayed after `quarterTurns`. `nil` keeps all of it.
    public var cropRect: CGRect?

    public var brightness: Float

    public var removesAudio: Bool

    public init(
        timeRange: CMTimeRange? = nil,
        quarterTurns: Int = 0,
        cropRect: CGRect? = nil,
        brightness: Float = 0,
        removesAudio: Bool = false
    ) {
        self.timeRange = timeRange
        self.quarterTurns = quarterTurns
        self.cropRect = cropRect
        self.brightness = brightness
        self.removesAudio = removesAudio
    }

    /// Whether saving would change nothing. The recipe doesn't know the video's
    /// length, so a `timeRange` counts as a trim until `clamped(toDuration:)` has
    /// dropped one that covers the whole video.
    public var isIdentity: Bool {
        timeRange == nil && quarterTurns == 0 && !removesAudio && !needsReencode
    }

    /// Whether the picture itself changes. Turning and removing the sound work on the
    /// compressed video as it is, and so does trimming where `losslessStarts` allows.
    public var needsReencode: Bool {
        cropsPicture || brightness != 0
    }

    var cropsPicture: Bool {
        guard let cropRect else { return false }
        return !Self.isFullFrame(cropRect)
    }

    /// The nearest recipe that is valid for a video of `duration`. A time range or
    /// crop that keeps everything becomes `nil`.
    public func clamped(toDuration duration: CMTime) -> VideoEditRecipe {
        var recipe = self
        recipe.timeRange = timeRange.flatMap { Self.clamp($0, toDuration: duration) }
        recipe.cropRect = cropRect.flatMap(Self.clamp)
        recipe.brightness = brightness.isFinite
            ? min(max(brightness, Self.brightnessRange.lowerBound), Self.brightnessRange.upperBound)
            : 0
        recipe.quarterTurns = Self.normalizedTurns(quarterTurns)
        return recipe
    }

    /// The recipe turned a further 90° clockwise, with the crop still on the same
    /// part of the picture.
    public func rotatedClockwise() -> VideoEditRecipe {
        var recipe = self
        recipe.quarterTurns = Self.normalizedTurns(quarterTurns + 1)
        recipe.cropRect = cropRect.map {
            CGRect(x: 1 - $0.minY - $0.height, y: $0.minX, width: $0.height, height: $0.width)
        }
        return recipe
    }

    private static func normalizedTurns(_ turns: Int) -> Int {
        ((turns % 4) + 4) % 4
    }

    private static func isFullFrame(_ rect: CGRect) -> Bool {
        let tolerance: CGFloat = 1e-6
        return rect.minX <= tolerance && rect.minY <= tolerance
            && rect.maxX >= 1 - tolerance && rect.maxY >= 1 - tolerance
    }

    private static func clamp(_ range: CMTimeRange, toDuration duration: CMTime) -> CMTimeRange? {
        guard range.start.isNumeric, range.duration.isNumeric,
              duration.isNumeric, duration > minimumDuration else { return nil }
        let start = min(max(range.start, .zero), duration - minimumDuration)
        let end = min(max(range.end, start + minimumDuration), duration)
        guard start > .zero || end < duration else { return nil }
        return CMTimeRange(start: start, end: end)
    }

    private static func clamp(_ rect: CGRect) -> CGRect? {
        let edges = [rect.minX, rect.minY, rect.maxX, rect.maxY]
        guard !rect.isNull, edges.allSatisfy(\.isFinite) else { return nil }
        let x = min(max(rect.minX, 0), 1 - minimumCropSide)
        let y = min(max(rect.minY, 0), 1 - minimumCropSide)
        let clamped = CGRect(
            x: x,
            y: y,
            width: max(min(rect.maxX, 1) - x, minimumCropSide),
            height: max(min(rect.maxY, 1) - y, minimumCropSide)
        )
        return isFullFrame(clamped) ? nil : clamped
    }
}
