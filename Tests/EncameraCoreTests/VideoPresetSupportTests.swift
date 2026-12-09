//
//  VideoPresetSupportTests.swift
//  EncameraCoreTests
//
//  Which video presets a camera offers, checked against measured phones and
//  against snapshots built from Apple's specs.
//

import XCTest
@testable import EncameraCore

final class VideoPresetSupportTests: XCTestCase {

    private func format(_ width: Int32, _ height: Int32, _ ranges: [ClosedRange<Double>], binned: Bool = false) -> CaptureFormatSnapshot {
        CaptureFormatSnapshot(width: width, height: height, pixelFormat: "420v", frameRateRanges: ranges, isVideoBinned: binned)
    }

    func testRigBackCamerasOfferFourKAtTwentyFourAndThirtyOnly() {
        let back = MeasuredCaptureCapabilities.rigBackCamera
        XCTAssertEqual(back.supportedResolutions, [.hd, .uhd4K])
        XCTAssertEqual(back.supportedFrameRates(for: .uhd4K), [.fps24, .fps30])
        XCTAssertEqual(back.supportedFrameRates(for: .hd), [.fps24, .fps30, .fps60])
    }

    func testFrontCamerasOfferFourKAtSixty() {
        let front = MeasuredCaptureCapabilities.frontCamera
        XCTAssertEqual(front.supportedFrameRates(for: .uhd4K), [.fps24, .fps30, .fps60])
        XCTAssertEqual(front.supportedFrameRates(for: .hd), [.fps24, .fps30, .fps60])
    }

    func testNoPresetIsListedTwice() {
        for (name, support) in MeasuredCaptureCapabilities.all {
            XCTAssertEqual(Set(support.supportedResolutions).count, support.supportedResolutions.count, name)
            for resolution in support.supportedResolutions {
                let rates = support.supportedFrameRates(for: resolution)
                XCTAssertEqual(Set(rates).count, rates.count, "\(name) \(resolution)")
            }
        }
    }

    func testFourByThreeFormatsDoNotCountForHD() {
        let support = VideoPresetSupport(formats: [format(1440, 1080, [2...60]), format(1920, 1080, [1...30])],
                                         sessionPresetSupport: [.hd: true])
        XCTAssertEqual(support.supportedFrameRates(for: .hd), [.fps24, .fps30])
    }

    func testRangesReportedAsTwentyNineNinetySevenSupportThirty() {
        let support = VideoPresetSupport(formats: [format(1920, 1080, [29.97...29.97]), format(3840, 2160, [1...30.0003])],
                                         sessionPresetSupport: [.hd: true, .uhd4K: true])
        XCTAssertEqual(support.supportedFrameRates(for: .hd), [.fps30])
        XCTAssertEqual(support.supportedFrameRates(for: .uhd4K), [.fps24, .fps30])
    }

    func testRangeMinimumAboveTwentyFourHidesTwentyFour() {
        let support = VideoPresetSupport(formats: [format(1920, 1080, [25...60])], sessionPresetSupport: [.hd: true])
        XCTAssertEqual(support.supportedFrameRates(for: .hd), [.fps30, .fps60])
    }

    func testSessionPresetRejectionHidesTheResolution() {
        let support = VideoPresetSupport(formats: [format(1920, 1080, [1...30]), format(3840, 2160, [1...30])],
                                         sessionPresetSupport: [.hd: true, .uhd4K: false])
        XCTAssertEqual(support.supportedResolutions, [.hd])
        XCTAssertEqual(support.supportedFrameRates(for: .uhd4K), [])
    }

    func testIPhone15ProMaxBackCameraSupportsFourKSixty() {
        let back = MeasuredCaptureCapabilities.iPhone15ProMaxBackCamera
        XCTAssertEqual(back.supportedFrameRates(for: .uhd4K), [.fps24, .fps30, .fps60])
        XCTAssertEqual(back.supportedFrameRates(for: .hd), [.fps24, .fps30, .fps60])
    }

    func testSpecDerivedSnapshotsOfferEveryPreset() {
        for (name, support) in SpecDerivedCaptureCapabilities.all {
            XCTAssertEqual(support.supportedResolutions, [.hd, .uhd4K], name)
            for resolution in [VideoResolutionPreset.hd, .uhd4K] {
                let rates = support.supportedFrameRates(for: resolution)
                XCTAssertTrue(rates.contains(.fps30) && rates.contains(.fps60), "\(name) \(resolution): \(rates)")
            }
        }
    }

    func testResolvedSelectionFallsBackToNearestSupportedRate() {
        let back = MeasuredCaptureCapabilities.rigBackCamera
        XCTAssertEqual(back.resolvedSelection(for: VideoPresetSelection(resolution: .uhd4K, frameRate: .fps60)),
                       VideoPresetSelection(resolution: .uhd4K, frameRate: .fps30))

        let hdOnly = VideoPresetSupport(formats: [format(1920, 1080, [1...30])], sessionPresetSupport: [.hd: true])
        XCTAssertEqual(hdOnly.resolvedSelection(for: VideoPresetSelection(resolution: .uhd4K, frameRate: .fps60)),
                       VideoPresetSelection(resolution: .hd, frameRate: .fps30))

        let twentyFourAndSixty = VideoPresetSupport(formats: [format(1920, 1080, [24...24]), format(1920, 1080, [60...60])],
                                                   sessionPresetSupport: [.hd: true])
        XCTAssertEqual(twentyFourAndSixty.resolvedSelection(for: VideoPresetSelection(resolution: .hd, frameRate: .fps30)),
                       VideoPresetSelection(resolution: .hd, frameRate: .fps24),
                       "30 is closer to 24 than to 60")

        XCTAssertNil(VideoPresetSupport(formats: [], sessionPresetSupport: [:]).resolvedSelection(for: .default))
    }

    func testResolvedSelectionKeepsSavedChoiceWhenSupported() {
        let front = MeasuredCaptureCapabilities.frontCamera
        let saved = VideoPresetSelection(resolution: .uhd4K, frameRate: .fps60)
        XCTAssertEqual(front.resolvedSelection(for: saved), saved)
        XCTAssertEqual(front.resolvedSelection(for: .default), .default)
    }

    func testFallbackFormatPrefersUnbinnedThenDeviceOrder() {
        let support = VideoPresetSupport(
            formats: [
                format(1920, 1080, [1...30]),
                format(1920, 1080, [1...60], binned: true),
                format(1440, 1080, [1...60]),
                format(1920, 1080, [1...60]),
                format(1920, 1080, [1...60])
            ],
            sessionPresetSupport: [.hd: true])
        XCTAssertEqual(support.fallbackFormatIndex(for: VideoPresetSelection(resolution: .hd, frameRate: .fps60)), 3)
        XCTAssertEqual(support.fallbackFormatIndex(for: VideoPresetSelection(resolution: .hd, frameRate: .fps30)), 0)
        XCTAssertNil(support.fallbackFormatIndex(for: VideoPresetSelection(resolution: .uhd4K, frameRate: .fps30)))

        let binnedOnly = VideoPresetSupport(formats: [format(1920, 1080, [1...60], binned: true)], sessionPresetSupport: [.hd: true])
        XCTAssertEqual(binnedOnly.fallbackFormatIndex(for: VideoPresetSelection(resolution: .hd, frameRate: .fps60)), 0)
    }

    func testLegacyConversionMapsWidthAndSnapsRate() {
        XCTAssertEqual(VideoPresetSelection.convertingLegacy(width: 3840, height: 2160, frameRate: 60),
                       VideoPresetSelection(resolution: .uhd4K, frameRate: .fps60))
        XCTAssertEqual(VideoPresetSelection.convertingLegacy(width: 1440, height: 1080, frameRate: 30),
                       VideoPresetSelection(resolution: .hd, frameRate: .fps30))
        XCTAssertEqual(VideoPresetSelection.convertingLegacy(width: 1280, height: 720, frameRate: 120),
                       VideoPresetSelection(resolution: .hd, frameRate: .fps60))
    }
}
