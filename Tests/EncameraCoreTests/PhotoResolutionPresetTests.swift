//
//  PhotoResolutionPresetTests.swift
//  EncameraCoreTests
//
//  Which photo sizes a camera offers and which camera captures each, checked
//  against measured phones and against snapshots built from Apple's specs.
//

import XCTest
@testable import EncameraCore

final class PhotoResolutionPresetTests: XCTestCase {

    private let twelve = PhotoSize(width: 4032, height: 3024)
    private let twentyFour = PhotoSize(width: 5712, height: 4284)
    private let fortyEight = PhotoSize(width: 8064, height: 6048)

    func testRigCamerasSupportOnlyTwelveMegapixels() {
        XCTAssertEqual(MeasuredPhotoCapabilities.rigBackCamera.supportedPresets, [.mp12])
        XCTAssertEqual(MeasuredPhotoCapabilities.frontCamera.supportedPresets, [.mp12])
    }

    func testIPhone15ProMaxBackCameraPresets() {
        XCTAssertEqual(MeasuredPhotoCapabilities.iPhone15ProMaxBackCamera.supportedPresets, [.mp12, .mp48])
    }

    func testFortyEightMegapixelsComesFromTheSingleLensCameraOnIPhone15ProMax() {
        let back = MeasuredPhotoCapabilities.iPhone15ProMaxBackCamera
        XCTAssertEqual(back.camera(for: .mp12), .open)
        XCTAssertEqual(back.camera(for: .mp48), .singleLensMain,
                       "The multi-lens camera doesn't list 8064x6048, so 48 MP needs the single-lens camera")
    }

    func testOpenCameraListingFortyEightIsUsedWithoutASwitch() {
        let support = PhotoResolutionSupport(openCameraSizes: [twelve, fortyEight], singleLensMainSizes: [twelve, fortyEight])
        XCTAssertEqual(support.camera(for: .mp48), .open)
    }

    func testTwentyFourMegapixelSizesAreNeverOffered() {
        let support = PhotoResolutionSupport(openCameraSizes: [twelve, twentyFour])
        XCTAssertEqual(support.supportedPresets, [.mp12])
    }

    func testSpecDerivedFrontCamerasSupportOnlyTwelveMegapixels() {
        XCTAssertEqual(SpecDerivedPhotoCapabilities.specDerivedFrontCamera.supportedPresets, [.mp12])
        for back in [SpecDerivedPhotoCapabilities.specDerivedIPhone15ProBack,
                     SpecDerivedPhotoCapabilities.specDerivedIPhone17Back,
                     SpecDerivedPhotoCapabilities.specDerivedIPhone18ProBack] {
            XCTAssertEqual(back.supportedPresets, [.mp12, .mp48])
        }
    }

    func testDefaultIsTwelveMegapixels() {
        XCTAssertEqual(MeasuredPhotoCapabilities.iPhone15ProMaxBackCamera.defaultPreset, .mp12)
        XCTAssertEqual(MeasuredPhotoCapabilities.rigBackCamera.defaultPreset, .mp12)
        XCTAssertEqual(MeasuredPhotoCapabilities.iPhone15ProMaxBackCamera.resolvedPreset(for: nil, atOneX: true), .mp12)
    }

    func testResolvedPresetFallsBackToNearestByPixelCount() {
        let rig = MeasuredPhotoCapabilities.rigBackCamera
        XCTAssertEqual(rig.resolvedPreset(for: .mp48, atOneX: true), .mp12)
        XCTAssertNil(PhotoResolutionSupport(openCameraSizes: []).resolvedPreset(for: .mp12, atOneX: true))
    }

    func testFortyEightMegapixelsResolvesToTwelveAwayFromOneX() {
        let back = MeasuredPhotoCapabilities.iPhone15ProMaxBackCamera
        XCTAssertEqual(back.resolvedPreset(for: .mp48, atOneX: true), .mp48)
        XCTAssertEqual(back.resolvedPreset(for: .mp48, atOneX: false), .mp12)
    }

    func testIPhone15ProMaxServesFortyEightMegapixelsOnlyAtOneX() {
        let back = MeasuredPhotoCapabilities.iPhone15ProMaxBackCamera
        XCTAssertEqual(back.servedPresets(atOneX: true), [.mp12, .mp48])
        XCTAssertEqual(back.servedPresets(atOneX: false), [.mp12])
    }

    func testTwelveMegapixelCamerasServeTheSameAtEveryZoom() {
        for support in [MeasuredPhotoCapabilities.rigBackCamera, MeasuredPhotoCapabilities.frontCamera] {
            XCTAssertEqual(support.servedPresets(atOneX: true), [.mp12])
            XCTAssertEqual(support.servedPresets(atOneX: false), [.mp12])
        }
    }

    func testResolvedPresetIsAlwaysAmongTheServedPresets() {
        let back = MeasuredPhotoCapabilities.iPhone15ProMaxBackCamera
        for atOneX in [true, false] {
            for saved in [nil] + PhotoResolutionPreset.allCases.map(Optional.some) {
                let resolved = back.resolvedPreset(for: saved, atOneX: atOneX)
                XCTAssertTrue(resolved.map(back.servedPresets(atOneX: atOneX).contains) ?? false,
                              "\(String(describing: saved)) at 1x=\(atOneX) resolved to \(String(describing: resolved))")
            }
        }
    }

    func testSavedPresetIsKeptWhenSupported() {
        let back = MeasuredPhotoCapabilities.iPhone15ProMaxBackCamera
        XCTAssertEqual(back.resolvedPreset(for: .mp12, atOneX: true), .mp12)
        XCTAssertEqual(back.resolvedPreset(for: .mp12, atOneX: false), .mp12)
    }

    func testLegacyConversionPicksNearestPreset() {
        XCTAssertEqual(PhotoResolutionPreset.convertingLegacy(width: 4032, height: 3024), .mp12)
        XCTAssertEqual(PhotoResolutionPreset.convertingLegacy(width: 8064, height: 6048), .mp48)
        XCTAssertEqual(PhotoResolutionPreset.convertingLegacy(width: 2112, height: 1188), .mp12)
        XCTAssertEqual(PhotoResolutionPreset.convertingLegacy(width: 5712, height: 4284), .mp12, "A saved 24 MP becomes 12 MP")
    }
}
