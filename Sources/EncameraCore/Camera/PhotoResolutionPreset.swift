//
//  PhotoResolutionPreset.swift
//  EncameraCore
//
//  The fixed photo sizes the camera offers, and which camera and zoom can
//  deliver each one.
//
//  24 MP is not offered: measured on the iPhone 15 Pro Max, a 5712x4284 request
//  is delivered at 4032x3024 unless deferred photo delivery is on, and deferred
//  photos are finished through the Photos library, where encrypted photos must
//  never land.
//

import Foundation

/// A photo size in pixels.
public struct PhotoSize: Hashable, Codable, Sendable {
    public let width: Int32
    public let height: Int32

    public init(width: Int32, height: Int32) {
        self.width = width
        self.height = height
    }

    public var pixelCount: Int {
        Int(width) * Int(height)
    }
}

/// The photo sizes the camera offers.
public enum PhotoResolutionPreset: String, Codable, CaseIterable, Sendable {
    case mp12
    case mp48

    public var size: PhotoSize {
        switch self {
        case .mp12: return PhotoSize(width: 4032, height: 3024)
        case .mp48: return PhotoSize(width: 8064, height: 6048)
        }
    }

    public var displayName: String {
        switch self {
        case .mp12: return "12 MP"
        case .mp48: return "48 MP"
        }
    }

    /// The preset among `presets` nearest to `pixelCount`, the smaller on a tie.
    static func nearest(toPixelCount pixelCount: Int, among presets: [PhotoResolutionPreset]) -> PhotoResolutionPreset? {
        presets.min { lhs, rhs in
            let lhsDistance = abs(lhs.size.pixelCount - pixelCount)
            let rhsDistance = abs(rhs.size.pixelCount - pixelCount)
            return lhsDistance == rhsDistance ? lhs.size.pixelCount < rhs.size.pixelCount : lhsDistance < rhsDistance
        }
    }

    /// Maps a size saved by builds that offered raw sizes to the nearest preset
    /// by pixel count. A saved 24 MP becomes 12 MP.
    public static func convertingLegacy(width: Int32, height: Int32) -> PhotoResolutionPreset {
        nearest(toPixelCount: PhotoSize(width: width, height: height).pixelCount, among: allCases) ?? .mp12
    }
}

/// Which camera a photo preset is captured with.
public enum PhotoResolutionCamera: Equatable, Sendable {
    /// The camera the camera screen opens for this position.
    case open
    /// The single-lens back camera, opened in place of a multi-lens back camera
    /// whose formats don't list the preset's size.
    case singleLensMain
}

/// Which photo presets one camera position supports.
public struct PhotoResolutionSupport: Equatable, Sendable {
    /// The `.photo` preset format's sizes on the camera the screen opens.
    public let openCameraSizes: [PhotoSize]
    /// The `.photo` preset format's sizes on the single-lens back camera, when
    /// the screen opens a multi-lens back camera; nil otherwise.
    public let singleLensMainSizes: [PhotoSize]?

    public init(openCameraSizes: [PhotoSize], singleLensMainSizes: [PhotoSize]? = nil) {
        self.openCameraSizes = openCameraSizes
        self.singleLensMainSizes = singleLensMainSizes
    }

    /// The presets the menu lists, smallest first. Presets are matched by exact
    /// size, so sizes that share a megapixel label never produce two entries.
    public var supportedPresets: [PhotoResolutionPreset] {
        PhotoResolutionPreset.allCases.filter { camera(for: $0) != nil }
    }

    /// The camera `preset` is captured with: the open one when it lists the
    /// size, otherwise the single-lens main camera when that does. Nil when
    /// neither does.
    public func camera(for preset: PhotoResolutionPreset) -> PhotoResolutionCamera? {
        if openCameraSizes.contains(preset.size) { return .open }
        if singleLensMainSizes?.contains(preset.size) == true { return .singleLensMain }
        return nil
    }

    public var defaultPreset: PhotoResolutionPreset? {
        let supported = supportedPresets
        return supported.contains(.mp12) ? .mp12 : supported.first
    }

    /// The presets that can be captured at the current zoom, smallest first.
    /// Sizes above 12 MP exist only on the main sensor, so away from 1x only
    /// 12 MP is served.
    public func servedPresets(atOneX: Bool) -> [PhotoResolutionPreset] {
        supportedPresets.filter { atOneX || $0 == .mp12 }
    }

    /// The preset to capture with for a saved choice. A saved choice that
    /// can't be served at the current zoom falls back to the nearest served
    /// preset by pixel count, the smaller on a tie; nothing saved gives the
    /// default.
    public func resolvedPreset(for saved: PhotoResolutionPreset?, atOneX: Bool) -> PhotoResolutionPreset? {
        let served = servedPresets(atOneX: atOneX)
        guard let saved else {
            return defaultPreset.flatMap { served.contains($0) ? $0 : nil } ?? served.first
        }
        if served.contains(saved) { return saved }
        return PhotoResolutionPreset.nearest(toPixelCount: saved.size.pixelCount, among: served)
    }
}
