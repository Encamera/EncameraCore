// The capture service exists only on iOS.
#if os(iOS)
import XCTest
import AVFoundation
import Combine
@testable import EncameraCore

/// The photo size menu's support is loaded once per camera position. Every
/// capture reconfigures the photo output, and that must not reload or
/// republish the support.
final class CameraPhotoResolutionSupportPublishingTests: XCTestCase {

    private var service: CameraConfigurationService!
    private var published: [PhotoResolutionSupport] = []
    private let publishedLock = NSLock()
    private var subscription: AnyCancellable?

    override func setUp() {
        super.setUp()
        let model = CameraConfigurationServiceModel()
        model.setupResult = .setupComplete
        service = CameraConfigurationService(model: model,
                                             sessionRunner: FakeCaptureSession(),
                                             lifecycleNotificationCenter: NotificationCenter())
        published = []
        subscription = service.photoResolutionSupport.sink { [weak self] support in
            guard let self else { return }
            self.publishedLock.withLock { self.published.append(support) }
        }
    }

    override func tearDown() {
        subscription = nil
        service = nil
        super.tearDown()
    }

    private var publishedSupport: [PhotoResolutionSupport] {
        publishedLock.withLock { published }
    }

    func testCapturesDoNotRepublishPhotoResolutionSupport() async throws {
        await service.configureForMode(targetMode: .photo, force: true)
        XCTAssertEqual(publishedSupport.count, 1, "Configuring photo mode publishes the position's support")

        for _ in 0..<3 {
            _ = try await service.createPhotoProcessor(flashMode: .off, livePhotoEnabled: false)
        }
        await service.configureForMode(targetMode: .photo, force: true)

        XCTAssertEqual(publishedSupport.count, 1, "Captures and reconfiguring the same position publish nothing: \(publishedSupport)")
    }
}
#endif
