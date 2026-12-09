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
            XCTAssertFalse(output.isAutoDeferredPhotoDeliveryEnabled, "Deferred photo delivery must never be enabled")
        }
        #endif
    }
}
