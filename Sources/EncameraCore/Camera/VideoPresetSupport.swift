//
//  VideoPresetSupport.swift
//  EncameraCore
//
//  Decides which video presets a camera supports, from a plain description of
//  its formats, so the decision can be tested against measured phones without
//  camera hardware.
//

import Foundation

/// The parts of an `AVCaptureDevice.Format` the video presets depend on.
public struct CaptureFormatSnapshot: Equatable, Sendable {
    public let width: Int32
    public let height: Int32
    /// The pixel format's four-character code, e.g. `420v`.
    public let pixelFormat: String
    public let frameRateRanges: [ClosedRange<Double>]
    public let isVideoBinned: Bool

    public init(width: Int32,
                height: Int32,
                pixelFormat: String,
                frameRateRanges: [ClosedRange<Double>],
                isVideoBinned: Bool) {
        self.width = width
        self.height = height
        self.pixelFormat = pixelFormat
        self.frameRateRanges = frameRateRanges
        self.isVideoBinned = isVideoBinned
    }

    /// Cameras report rates such as 29.97 or 30.0003 for a nominal 30.
    static let frameRateTolerance = 0.05

    func hasSize(of resolution: VideoResolutionPreset) -> Bool {
        width == resolution.width && height == resolution.height
    }

    func reaches(_ frameRate: VideoFrameRatePreset) -> Bool {
        let rate = Double(frameRate.rawValue)
        return frameRateRanges.contains {
            $0.lowerBound - Self.frameRateTolerance <= rate && rate <= $0.upperBound + Self.frameRateTolerance
        }
    }
}

/// Which video presets one camera supports.
public struct VideoPresetSupport: Equatable, Sendable {
    public let formats: [CaptureFormatSnapshot]
    /// Whether the session accepts each resolution's preset with this camera
    /// (`AVCaptureSession.canSetSessionPreset`).
    public let sessionPresetSupport: [VideoResolutionPreset: Bool]

    public init(formats: [CaptureFormatSnapshot], sessionPresetSupport: [VideoResolutionPreset: Bool]) {
        self.formats = formats
        self.sessionPresetSupport = sessionPresetSupport
    }

    /// Resolutions the session accepts and that have at least one supported
    /// frame rate, in preset order.
    public var supportedResolutions: [VideoResolutionPreset] {
        VideoResolutionPreset.allCases.filter { !supportedFrameRates(for: $0).isEmpty }
    }

    /// The frame rates some format of exactly `resolution`'s size reaches.
    /// Empty when the session doesn't accept the resolution.
    public func supportedFrameRates(for resolution: VideoResolutionPreset) -> [VideoFrameRatePreset] {
        guard sessionPresetSupport[resolution] == true else { return [] }
        let sized = formats.filter { $0.hasSize(of: resolution) }
        return VideoFrameRatePreset.allCases.filter { rate in sized.contains { $0.reaches(rate) } }
    }

    public func supports(_ selection: VideoPresetSelection) -> Bool {
        supportedFrameRates(for: selection.resolution).contains(selection.frameRate)
    }

    /// The selection to record with for a saved choice: the choice itself when
    /// supported, otherwise its resolution (or the other one) at the supported
    /// rate nearest the saved rate, the lower one on a tie. Nil when the camera
    /// supports no preset at all.
    public func resolvedSelection(for saved: VideoPresetSelection) -> VideoPresetSelection? {
        if supports(saved) { return saved }
        let resolutions = supportedResolutions
        guard let resolution = resolutions.contains(saved.resolution)
                ? saved.resolution
                : resolutions.first(where: { $0 != saved.resolution }),
              let frameRate = VideoFrameRatePreset.nearest(to: saved.frameRate.rawValue,
                                                           among: supportedFrameRates(for: resolution)) else {
            return nil
        }
        return VideoPresetSelection(resolution: resolution, frameRate: frameRate)
    }

    /// The index in `formats` of the format to set directly when the session
    /// preset's own format doesn't reach the selected rate: the first format of
    /// exactly the preset size that reaches it, unbinned before binned.
    public func fallbackFormatIndex(for selection: VideoPresetSelection) -> Int? {
        let candidates = formats.indices.filter {
            formats[$0].hasSize(of: selection.resolution) && formats[$0].reaches(selection.frameRate)
        }
        return candidates.first { !formats[$0].isVideoBinned } ?? candidates.first
    }
}
