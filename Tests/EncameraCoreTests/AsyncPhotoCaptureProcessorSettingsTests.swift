//
//  AsyncPhotoCaptureProcessorSettingsTests.swift
//  EncameraCoreTests
//
//  Every photo the camera takes asks for quality prioritization, which larger
//  sizes need, and never for deferred delivery, which would finish the photo
//  through the Photos library.
//

import XCTest
import AVFoundation
@testable import EncameraCore

final class AsyncPhotoCaptureProcessorSettingsTests: XCTestCase {

    func testPhotoSettingsRequestQualityPrioritizationAndNoDeferredDelivery() throws {
        try skipUnlessAppHosted("AsyncPhotoCaptureProcessor is iOS-only")
        #if os(iOS)
        let output = AVCapturePhotoOutput()
        for livePhotoEnabled in [false, true] {
            let processor = AsyncPhotoCaptureProcessor(output: output,
                                                       livePhotoEnabled: livePhotoEnabled,
                                                       flashMode: .off,
                                                       maxPhotoDimensions: CMVideoDimensions(width: 4032, height: 3024))
            let settings = processor.requestedPhotoSettings
            XCTAssertEqual(settings.photoQualityPrioritization, .quality)
            XCTAssertEqual(settings.maxPhotoDimensions.width, 4032)
            XCTAssertEqual(settings.maxPhotoDimensions.height, 3024)
            // Deferred photo delivery does not exist on Mac Catalyst.
            #if !targetEnvironment(macCatalyst)
            XCTAssertFalse(output.isAutoDeferredPhotoDeliveryEnabled, "Deferred photo delivery must never be enabled")
            #endif
        }
        #endif
    }

    /// An output that supports no flash mode and has Live Photo capture
    /// disabled (as with no camera connected) raises an exception for any
    /// flash mode but off or for a Live Photo movie URL. The processor asks
    /// for neither, and takes a still photo.
    func testUnsupportedFlashAndLivePhotoAreNotRequested() throws {
        try skipUnlessAppHosted("AsyncPhotoCaptureProcessor is iOS-only")
        #if os(iOS)
        let output = AVCapturePhotoOutput()
        XCTAssertFalse(output.supportedFlashModes.contains(.on))
        XCTAssertFalse(output.isLivePhotoCaptureEnabled)
        for flashMode in [AVCaptureDevice.FlashMode.on, .auto] {
            let processor = AsyncPhotoCaptureProcessor(output: output,
                                                       livePhotoEnabled: true,
                                                       flashMode: flashMode)
            let settings = processor.requestedPhotoSettings
            XCTAssertEqual(settings.flashMode, .off)
            XCTAssertNil(settings.livePhotoMovieFileURL)
        }
        #endif
    }
}
