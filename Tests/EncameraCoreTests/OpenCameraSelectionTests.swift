// The capture service exists only on iOS.
#if os(iOS)
import XCTest
import AVFoundation
@testable import EncameraCore

/// Opening the camera, flipping it and the photo presets' `.open` camera all
/// pick the camera the screen opens through one choice, checked here against
/// the camera types real phones report.
final class OpenCameraSelectionTests: XCTestCase {

    private func selectOpenCameraType(among available: [AVCaptureDevice.DeviceType]) -> AVCaptureDevice.DeviceType? {
        CameraConfigurationService.selectOpenCameraType(among: available)
    }

    func testTripleCameraBackOpensTheTripleCamera() {
        let proBack: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera,
            .builtInDualCamera, .builtInDualWideCamera, .builtInTripleCamera
        ]
        XCTAssertEqual(selectOpenCameraType(among: proBack), .builtInTripleCamera)
    }

    func testDualWideBackOpensTheDualWideCamera() {
        let back: [AVCaptureDevice.DeviceType] = [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInDualWideCamera]
        XCTAssertEqual(selectOpenCameraType(among: back), .builtInDualWideCamera)
    }

    func testWideAndTelephotoBackOpensTheDualCamera() {
        let back: [AVCaptureDevice.DeviceType] = [.builtInTelephotoCamera, .builtInWideAngleCamera, .builtInDualCamera]
        XCTAssertEqual(selectOpenCameraType(among: back), .builtInDualCamera)
    }

    func testSingleLensBackOpensTheWideCamera() {
        XCTAssertEqual(selectOpenCameraType(among: [.builtInWideAngleCamera]), .builtInWideAngleCamera)
    }

    func testFrontOpensTheWideCameraOverTrueDepth() {
        let front: [AVCaptureDevice.DeviceType] = [.builtInTrueDepthCamera, .builtInWideAngleCamera]
        XCTAssertEqual(selectOpenCameraType(among: front), .builtInWideAngleCamera)
    }

    func testPositionWithoutWideLensOpensTheTelephotoBeforeTheUltraWide() {
        let back: [AVCaptureDevice.DeviceType] = [.builtInUltraWideCamera, .builtInTelephotoCamera]
        XCTAssertEqual(selectOpenCameraType(among: back), .builtInTelephotoCamera)
    }

    func testPositionWithNoCameraOpensNothing() {
        XCTAssertNil(selectOpenCameraType(among: []))
        XCTAssertNil(selectOpenCameraType(among: [.builtInTrueDepthCamera]))
    }

    func testChoiceDoesNotDependOnTheOrderCamerasAreReported() {
        let back: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera, .builtInUltraWideCamera, .builtInDualWideCamera, .builtInTripleCamera
        ]
        XCTAssertEqual(selectOpenCameraType(among: back), .builtInTripleCamera)
        XCTAssertEqual(selectOpenCameraType(among: back.reversed()), .builtInTripleCamera)
    }
}
#endif
