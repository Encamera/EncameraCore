//
//  CaptureConfigurationSafety.swift
//  EncameraCore
//
//  Decisions that keep capture settings within what the active camera
//  supports. AVFoundation raises an exception, rather than returning an error,
//  for a flash mode, Live Photo request or frame duration the camera can't
//  serve, so each value is resolved here before it is set. They take plain
//  values so they run under `swift test` without a camera.
//

import Foundation
import AVFoundation

public enum CaptureConfigurationSafety {

    /// The order the flash button cycles through.
    static let flashCycle: [AVCaptureDevice.FlashMode] = [.off, .auto, .on]

    /// The flash mode to capture with: `requested` when the photo output
    /// supports it, otherwise `.off`, which every output accepts.
    public static func resolvedFlashMode(requested: AVCaptureDevice.FlashMode,
                                         supported: [AVCaptureDevice.FlashMode]) -> AVCaptureDevice.FlashMode {
        supported.contains(requested) ? requested : .off
    }

    /// The mode the flash button moves to after `current`: the next mode of
    /// off, auto, on that `supported` lists. Nil `supported` means not yet
    /// known, and every mode is offered.
    public static func nextFlashMode(after current: AVCaptureDevice.FlashMode,
                                     supported: [AVCaptureDevice.FlashMode]?) -> AVCaptureDevice.FlashMode {
        let start = flashCycle.firstIndex(of: current) ?? 0
        for step in 1...flashCycle.count {
            let candidate = flashCycle[(start + step) % flashCycle.count]
            if supported?.contains(candidate) ?? true {
                return candidate
            }
        }
        return .off
    }

    /// Whether the camera screen offers the flash button. Photos need a flash
    /// mode other than off; videos use the torch. Nil means not yet known, and
    /// the button is shown.
    public static func offersFlashControl(mode: CameraMode,
                                          supportedFlashModes: [AVCaptureDevice.FlashMode]?,
                                          hasTorch: Bool?) -> Bool {
        switch mode {
        case .photo:
            guard let supportedFlashModes else { return true }
            return supportedFlashModes.contains { $0 != .off }
        case .video:
            return hasTorch ?? true
        }
    }

    /// Whether a photo is captured as a Live Photo: only when the user wants
    /// one and the photo output has Live Photo capture enabled. The user's
    /// setting syncs between devices, so it can be on for a camera that can't
    /// capture Live Photos.
    public static func effectiveLivePhotoEnabled(requested: Bool, outputEnabled: Bool) -> Bool {
        requested && outputEnabled
    }
}

/// Which frame duration to set for a frame rate preset on one format.
public enum FrameDurationChoice: Equatable, Sendable {
    /// One frame at the preset's exact rate, which a range of the format
    /// includes.
    case nominal
    /// The fastest rate of the range at `rangeIndex` (its minimum frame
    /// duration): the preset's rate is just above the range, such as 30 on a
    /// camera reporting 29.97.
    case rangeMaximum(rangeIndex: Int)
    /// The slowest rate of the range at `rangeIndex` (its maximum frame
    /// duration): the preset's rate is just below the range.
    case rangeMinimum(rangeIndex: Int)
}

extension CaptureFormatSnapshot {

    /// The frame duration that delivers `frameRate` on this format without
    /// leaving its ranges, which AVFoundation refuses with an exception. Nil
    /// when no range reaches the rate.
    public func frameDurationChoice(for frameRate: VideoFrameRatePreset) -> FrameDurationChoice? {
        let rate = Double(frameRate.rawValue)
        if frameRateRanges.contains(where: { $0.contains(rate) }) {
            return .nominal
        }
        guard let index = frameRateRanges.firstIndex(where: {
            $0.lowerBound - Self.frameRateTolerance <= rate && rate <= $0.upperBound + Self.frameRateTolerance
        }) else {
            return nil
        }
        return rate > frameRateRanges[index].upperBound
            ? .rangeMaximum(rangeIndex: index)
            : .rangeMinimum(rangeIndex: index)
    }
}

/// Why the camera screen shows a message instead of the preview.
public enum CameraUnavailableState: Equatable, Sendable {
    /// The user hasn't given the app camera access.
    case missingPermission
    /// Access was given, but no camera could be set up, for example on a
    /// device without one.
    case noCamera

    /// Nil when the setup result leaves the camera usable or still starting.
    public init?(setupResult: SessionSetupResult) {
        switch setupResult {
        case .notAuthorized: self = .missingPermission
        case .configurationFailed: self = .noCamera
        case .authorized, .setupComplete, .notDetermined: return nil
        }
    }
}
