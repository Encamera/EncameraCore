import XCTest
@testable import EncameraCore

final class URLTypeTests: XCTestCase {

    func testEncimageFileURLMapsToMedia() throws {
        let url = URL(fileURLWithPath: "/Users/someone/Desktop/ABC-123.encimage")
        guard case .media(let media) = URLType(url: url) else {
            return XCTFail("an .encimage file URL is media, got \(String(describing: URLType(url: url)))")
        }
        guard case .url(let source) = media.source else { return XCTFail("media is read from the file") }
        XCTAssertEqual(source, url)
        XCTAssertEqual(media.mediaType, .photo)
        XCTAssertEqual(media.id, "ABC-123")
        XCTAssertEqual(URLType(url: url)?.url, url)
    }

    func testEncvideoFileURLMapsToMedia() {
        let url = URL(fileURLWithPath: "/tmp/clip.encvideo")
        guard case .media(let media) = URLType(url: url) else {
            return XCTFail("an .encvideo file URL is media")
        }
        XCTAssertEqual(media.mediaType, .video)
    }

    func testUppercaseEncryptedExtensionIsMedia() throws {
        let cases: [(name: String, id: String, type: MediaType)] = [
            ("ABC-123.ENCIMAGE", "ABC-123", .photo),
            ("clip.EncVideo", "clip", .video),
            ("x.EncImage", "x", .photo),
        ]
        for (name, id, type) in cases {
            let url = URL(fileURLWithPath: "/tmp/\(name)")
            guard case .media(let media) = URLType(url: url) else {
                return XCTFail("\(name) is media, got \(String(describing: URLType(url: url)))")
            }
            guard case .url(let source) = media.source else { return XCTFail("media is read from the file") }
            XCTAssertEqual(source, url, name)
            XCTAssertEqual(media.mediaType, type, name)
            XCTAssertEqual(media.id, id, name)
        }
    }

    func testPendingImportScheme() throws {
        let url = try XCTUnwrap(URL(string: "encamera://pendingImport"))
        XCTAssertEqual(URLType(url: url), .pendingImport)
        XCTAssertEqual(URLType.pendingImport.url, url)
    }

    func testCameraScheme() throws {
        let url = try XCTUnwrap(URL(string: "encamera://camera"))
        XCTAssertEqual(URLType(url: url), .cameraFromWidget)
    }

    func testUnknownURLIsNil() throws {
        XCTAssertNil(URLType(url: try XCTUnwrap(URL(string: "encamera://somethingElse"))))
        XCTAssertNil(URLType(url: try XCTUnwrap(URL(string: "https://encamera.app/"))))
        XCTAssertNil(URLType(url: URL(fileURLWithPath: "/tmp/photo.jpg")))
    }
}
