//
//  CaptureConfigurationSafetyTests.swift
//  EncameraCoreTests
//
//  The camera only asks for a flash mode, a Live Photo and a frame rate the
//  active camera supports. Fixtures come from a Mac Catalyst probe of three
//  cameras (built-in, Continuity iPhone, OBS virtual camera) and from measured
//  iPhones.
//

import XCTest
import AVFoundation
@testable import EncameraCore

final class CaptureConfigurationSafetyTests: XCTestCase {

    // MARK: - Fixtures

    /// Mac Catalyst probe: the built-in camera runs at 15–30 fps and its photo
    /// output supports only `.off`. The probe recorded rates, not sizes; the
    /// sizes are the camera's usual 1080p and 720p.
    private static let macBuiltInCamera = VideoPresetSupport(
        formats: [
            CaptureFormatSnapshot(width: 1920, height: 1080, pixelFormat: "420v", frameRateRanges: [15...30], isVideoBinned: false),
            CaptureFormatSnapshot(width: 1280, height: 720, pixelFormat: "420v", frameRateRanges: [15...30], isVideoBinned: false)
        ],
        sessionPresetSupport: [.hd: true, .uhd4K: false])
    private static let macBuiltInFlashModes: [AVCaptureDevice.FlashMode] = [.off]

    /// Mac Catalyst probe: the OBS virtual camera runs at 60 fps only.
    private static let obsVirtualCameraFormat = CaptureFormatSnapshot(width: 1920, height: 1080, pixelFormat: "420v",
                                                                      frameRateRanges: [60...60], isVideoBinned: false)
    private static let obsVirtualCamera = VideoPresetSupport(formats: [obsVirtualCameraFormat],
                                                             sessionPresetSupport: [.hd: true, .uhd4K: false])

    private static let everyFlashMode: [AVCaptureDevice.FlashMode] = [.off, .on, .auto]

    // MARK: - Flash

    func testResolvedFlashModeFallsBackToOffWhenUnsupported() {
        for requested in Self.everyFlashMode {
            XCTAssertEqual(CaptureConfigurationSafety.resolvedFlashMode(requested: requested, supported: Self.macBuiltInFlashModes), .off,
                           "A camera supporting only off must never be asked for \(requested.rawValue)")
            XCTAssertEqual(CaptureConfigurationSafety.resolvedFlashMode(requested: requested, supported: []), .off)
            XCTAssertEqual(CaptureConfigurationSafety.resolvedFlashMode(requested: requested, supported: Self.everyFlashMode), requested,
                           "An iPhone camera keeps the user's choice")
        }
        XCTAssertEqual(CaptureConfigurationSafety.resolvedFlashMode(requested: .auto, supported: [.off, .on]), .off)
        XCTAssertEqual(CaptureConfigurationSafety.resolvedFlashMode(requested: .on, supported: [.off, .on]), .on)
    }

    func testFlashCannotBeCycledWhenOnlyOffIsSupported() {
        XCTAssertFalse(CaptureConfigurationSafety.offersFlashControl(mode: .photo, supportedFlashModes: Self.macBuiltInFlashModes, hasTorch: false))
        for current in Self.everyFlashMode {
            XCTAssertEqual(CaptureConfigurationSafety.nextFlashMode(after: current, supported: Self.macBuiltInFlashModes), .off)
        }
    }

    func testFlashCyclesOffAutoOnWhenEverythingIsSupported() {
        // The iPhone order, unchanged; also while the modes aren't known yet.
        for supported in [Self.everyFlashMode, nil] {
            XCTAssertEqual(CaptureConfigurationSafety.nextFlashMode(after: .off, supported: supported), .auto)
            XCTAssertEqual(CaptureConfigurationSafety.nextFlashMode(after: .auto, supported: supported), .on)
            XCTAssertEqual(CaptureConfigurationSafety.nextFlashMode(after: .on, supported: supported), .off)
        }
        XCTAssertEqual(CaptureConfigurationSafety.nextFlashMode(after: .off, supported: [.off, .on]), .on,
                       "An unsupported mode is skipped")
    }

    func testFlashControlFollowsFlashForPhotosAndTorchForVideo() {
        XCTAssertTrue(CaptureConfigurationSafety.offersFlashControl(mode: .photo, supportedFlashModes: Self.everyFlashMode, hasTorch: true))
        XCTAssertTrue(CaptureConfigurationSafety.offersFlashControl(mode: .photo, supportedFlashModes: nil, hasTorch: nil),
                      "Before the camera is configured the button stays")
        XCTAssertTrue(CaptureConfigurationSafety.offersFlashControl(mode: .video, supportedFlashModes: Self.macBuiltInFlashModes, hasTorch: true))
        XCTAssertFalse(CaptureConfigurationSafety.offersFlashControl(mode: .video, supportedFlashModes: Self.everyFlashMode, hasTorch: false))
        XCTAssertTrue(CaptureConfigurationSafety.offersFlashControl(mode: .video, supportedFlashModes: nil, hasTorch: nil))
    }

    // MARK: - Live Photo

    func testEffectiveLivePhotoIsFalseWhenOutputDisablesIt() {
        XCTAssertFalse(CaptureConfigurationSafety.effectiveLivePhotoEnabled(requested: true, outputEnabled: false),
                       "A synced Live Photo setting must not ask a camera without Live Photos for one")
        XCTAssertFalse(CaptureConfigurationSafety.effectiveLivePhotoEnabled(requested: false, outputEnabled: true))
        XCTAssertFalse(CaptureConfigurationSafety.effectiveLivePhotoEnabled(requested: false, outputEnabled: false))
        XCTAssertTrue(CaptureConfigurationSafety.effectiveLivePhotoEnabled(requested: true, outputEnabled: true))
    }

    // MARK: - Frame rates

    func testVideoQualitiesRespectMinimumFrameRate() {
        XCTAssertEqual(Self.obsVirtualCamera.supportedResolutions, [.hd])
        XCTAssertEqual(Self.obsVirtualCamera.supportedFrameRates(for: .hd), [.fps60],
                       "A 60–60 camera can't run at 24 or 30")
        XCTAssertEqual(Self.macBuiltInCamera.supportedFrameRates(for: .hd), [.fps24, .fps30])
        XCTAssertEqual(Self.macBuiltInCamera.supportedFrameRates(for: .uhd4K), [])

        // The iPhones are unchanged.
        XCTAssertEqual(MeasuredCaptureCapabilities.rigBackCamera.supportedFrameRates(for: .uhd4K), [.fps24, .fps30])
        XCTAssertEqual(MeasuredCaptureCapabilities.rigBackCamera.supportedFrameRates(for: .hd), [.fps24, .fps30, .fps60])
        XCTAssertEqual(MeasuredCaptureCapabilities.frontCamera.supportedFrameRates(for: .uhd4K), [.fps24, .fps30, .fps60])
        XCTAssertEqual(MeasuredCaptureCapabilities.iPhone15ProMaxBackCamera.supportedFrameRates(for: .uhd4K), [.fps24, .fps30, .fps60])
    }

    func testFormatSelectionRespectsFrameRateRange() throws {
        let obs = Self.obsVirtualCamera
        // The default HD 30 resolves to the only rate the camera has.
        let resolved = try XCTUnwrap(obs.resolvedSelection(for: .default))
        XCTAssertEqual(resolved, VideoPresetSelection(resolution: .hd, frameRate: .fps60))
        XCTAssertNil(obs.fallbackFormatIndex(for: VideoPresetSelection(resolution: .hd, frameRate: .fps30)),
                     "No format may be chosen for a rate below its minimum")
        XCTAssertEqual(obs.fallbackFormatIndex(for: resolved), 0)

        // Applying the resolved preset sets a duration inside the range.
        XCTAssertEqual(Self.obsVirtualCameraFormat.frameDurationChoice(for: .fps60), .nominal)
        XCTAssertNil(Self.obsVirtualCameraFormat.frameDurationChoice(for: .fps30))
        XCTAssertNil(Self.obsVirtualCameraFormat.frameDurationChoice(for: .fps24))

        let builtIn = try XCTUnwrap(Self.macBuiltInCamera.formats.first)
        XCTAssertEqual(builtIn.frameDurationChoice(for: .fps24), .nominal)
        XCTAssertEqual(builtIn.frameDurationChoice(for: .fps30), .nominal)
        XCTAssertNil(builtIn.frameDurationChoice(for: .fps60))
    }

    func testFrameDurationStaysInsideARangeReportedJustOffTheNominalRate() {
        // A camera reporting 29.97–29.97 is offered 30 fps; exactly 1/30 is
        // outside its range, so the range's own duration is used.
        let ntsc = CaptureFormatSnapshot(width: 1920, height: 1080, pixelFormat: "420v",
                                         frameRateRanges: [29.97...29.97], isVideoBinned: false)
        XCTAssertEqual(ntsc.frameDurationChoice(for: .fps30), .rangeMaximum(rangeIndex: 0))

        let slightlyFast = CaptureFormatSnapshot(width: 1920, height: 1080, pixelFormat: "420v",
                                                 frameRateRanges: [1...24, 60.03...60.03], isVideoBinned: false)
        XCTAssertEqual(slightlyFast.frameDurationChoice(for: .fps60), .rangeMinimum(rangeIndex: 1))
        XCTAssertEqual(slightlyFast.frameDurationChoice(for: .fps24), .nominal)

        // Every measured iPhone format that reaches a preset reaches it exactly.
        for (name, support) in MeasuredCaptureCapabilities.all {
            for format in support.formats {
                for rate in VideoFrameRatePreset.allCases where format.reaches(rate) {
                    XCTAssertEqual(format.frameDurationChoice(for: rate), .nominal,
                                   "\(name) \(format.width)x\(format.height) at \(rate.rawValue)")
                }
            }
        }
    }

    // MARK: - Setup failure

    func testOnlyFailedSetupAndMissingPermissionReplaceThePreview() {
        XCTAssertEqual(CameraUnavailableState(setupResult: .configurationFailed), .noCamera)
        XCTAssertEqual(CameraUnavailableState(setupResult: .notAuthorized), .missingPermission)
        XCTAssertNil(CameraUnavailableState(setupResult: .setupComplete))
        XCTAssertNil(CameraUnavailableState(setupResult: .authorized))
        XCTAssertNil(CameraUnavailableState(setupResult: .notDetermined))
    }
}
