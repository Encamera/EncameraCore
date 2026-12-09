//
//  VideoPreset.swift
//  EncameraCore
//
//  The fixed video qualities the camera offers: a resolution and a frame rate,
//  each shown only where the active camera supports it.
//

import Foundation

/// The video resolutions the camera offers.
public enum VideoResolutionPreset: String, Codable, CaseIterable, Sendable {
    case hd
    case uhd4K

    public var width: Int32 {
        switch self {
        case .hd: return 1920
        case .uhd4K: return 3840
        }
    }

    public var height: Int32 {
        switch self {
        case .hd: return 1080
        case .uhd4K: return 2160
        }
    }

    public var displayName: String {
        switch self {
        case .hd: return "HD"
        case .uhd4K: return "4K"
        }
    }
}

/// The video frame rates the camera offers.
public enum VideoFrameRatePreset: Int, Codable, CaseIterable, Sendable {
    case fps24 = 24
    case fps30 = 30
    case fps60 = 60

    public var displayName: String {
        "\(rawValue) fps"
    }

    /// The preset closest to `rate`, the lower one when two are equally close.
    public static func nearest(to rate: Int, among candidates: [VideoFrameRatePreset] = allCases) -> VideoFrameRatePreset? {
        candidates.min { lhs, rhs in
            let lhsDistance = abs(lhs.rawValue - rate)
            let rhsDistance = abs(rhs.rawValue - rate)
            return lhsDistance == rhsDistance ? lhs.rawValue < rhs.rawValue : lhsDistance < rhsDistance
        }
    }
}

/// A saved video quality choice. It is stored as preset names rather than
/// dimensions, so a choice the active camera can't serve is kept for the
/// camera that can.
public struct VideoPresetSelection: Codable, Equatable, Hashable, Sendable {
    public var resolution: VideoResolutionPreset
    public var frameRate: VideoFrameRatePreset

    public init(resolution: VideoResolutionPreset = .hd, frameRate: VideoFrameRatePreset = .fps30) {
        self.resolution = resolution
        self.frameRate = frameRate
    }

    public static let `default` = VideoPresetSelection()

    public var displayName: String {
        "\(resolution.displayName) \(frameRate.displayName)"
    }
}
