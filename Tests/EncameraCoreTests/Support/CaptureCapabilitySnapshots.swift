//
//  CaptureCapabilitySnapshots.swift
//  EncameraCoreTests
//
//  Capture capabilities of the cameras the camera screen opens: phones measured
//  on iOS 27.2.1, and phones we don't have, built from Apple's specs.
//

import Foundation
@testable import EncameraCore

/// The 1920x1080 and 3840x2160 `420v` formats of the cameras the camera screen
/// opens, as measured on the rig phones (iPhone 12 Pro, iPhone 11) and an
/// iPhone 15 Pro Max on iOS 27.2.1. Every session preset was accepted.
enum MeasuredCaptureCapabilities {
    /// The multi-lens back camera of the iPhone 12 Pro (triple) and iPhone 11
    /// (dual wide). 4K formats stop at 30 fps; 1080p reaches 60.
    static let rigBackCamera = VideoPresetSupport(
        formats: [
            format(1920, 1080, 1...30),
            format(1920, 1080, 2...60),
            format(1920, 1080, 2...60, binned: true),
            format(3840, 2160, 2...30)
        ],
        sessionPresetSupport: [.hd: true, .uhd4K: true])

    /// The front wide camera of the iPhone 12 Pro, iPhone 11 and iPhone 15 Pro
    /// Max. Unlike the rig back cameras, 4K reaches 60 fps.
    static let frontCamera = VideoPresetSupport(
        formats: [
            format(1920, 1080, 1...30),
            format(1920, 1080, 1...60),
            format(1920, 1080, 1...60, binned: true),
            format(1920, 1080, 1...120, binned: true),
            format(3840, 2160, 1...30),
            format(3840, 2160, 1...60)
        ],
        sessionPresetSupport: [.hd: true, .uhd4K: true])

    /// The triple back camera of the iPhone 15 Pro Max: 4K and 1080p reach 60 fps.
    static let iPhone15ProMaxBackCamera = VideoPresetSupport(
        formats: [
            format(1920, 1080, 1...30),
            format(1920, 1080, 1...60),
            format(1920, 1080, 1...60, binned: true),
            format(3840, 2160, 1...30),
            format(3840, 2160, 1...60)
        ],
        sessionPresetSupport: [.hd: true, .uhd4K: true])

    static let all: [String: VideoPresetSupport] = [
        "rigBackCamera": rigBackCamera,
        "frontCamera": frontCamera,
        "iPhone15ProMaxBackCamera": iPhone15ProMaxBackCamera
    ]

    private static func format(_ width: Int32, _ height: Int32, _ range: ClosedRange<Double>, binned: Bool = false) -> CaptureFormatSnapshot {
        CaptureFormatSnapshot(width: width, height: height, pixelFormat: "420v", frameRateRanges: [range], isVideoBinned: binned)
    }
}

/// Snapshots of phones not on the rig, built from Apple's published specs
/// rather than measured. Each lists the formats the spec implies for the back
/// camera: HD and 4K reaching 60 fps, alongside the 30 fps formats the session
/// presets select.
enum SpecDerivedCaptureCapabilities {
    /// iPhone 15 Pro: 4K at 24/25/30/60 fps, 1080p at 25/30/60 fps.
    /// https://support.apple.com/en-us/111829
    static let specDerivedIPhone15Pro = fourKSixtyCapable

    /// iPhone 17: 4K and 1080p at up to 60 fps. https://www.apple.com/iphone-17/specs/
    static let specDerivedIPhone17 = fourKSixtyCapable

    /// iPhone Air: 4K and 1080p at up to 60 fps. https://www.apple.com/iphone-air/specs/
    static let specDerivedIPhoneAir = fourKSixtyCapable

    /// iPhone 18 Pro: 4K and 1080p at up to 60 fps (higher rates not offered).
    /// https://www.apple.com/iphone-18-pro/specs/
    static let specDerivedIPhone18Pro = fourKSixtyCapable

    static let all: [String: VideoPresetSupport] = [
        "specDerivedIPhone15Pro": specDerivedIPhone15Pro,
        "specDerivedIPhone17": specDerivedIPhone17,
        "specDerivedIPhoneAir": specDerivedIPhoneAir,
        "specDerivedIPhone18Pro": specDerivedIPhone18Pro
    ]

    private static var fourKSixtyCapable: VideoPresetSupport {
        VideoPresetSupport(
            formats: [
                CaptureFormatSnapshot(width: 1920, height: 1080, pixelFormat: "420v", frameRateRanges: [1...30], isVideoBinned: false),
                CaptureFormatSnapshot(width: 1920, height: 1080, pixelFormat: "420v", frameRateRanges: [1...60], isVideoBinned: false),
                CaptureFormatSnapshot(width: 3840, height: 2160, pixelFormat: "420v", frameRateRanges: [1...30], isVideoBinned: false),
                CaptureFormatSnapshot(width: 3840, height: 2160, pixelFormat: "420v", frameRateRanges: [1...60], isVideoBinned: false)
            ],
            sessionPresetSupport: [.hd: true, .uhd4K: true])
    }
}
