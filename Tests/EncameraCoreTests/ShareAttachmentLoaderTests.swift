//
//  ShareAttachmentLoaderTests.swift
//  EncameraCoreTests
//
//  On iPhone and iPad the share extension loads what it is given through
//  `ShareAttachmentLoader`. The staged files must land where the app looks for
//  pending imports, named so the app's reader accepts them.
//

import CoreGraphics
import UniformTypeIdentifiers
import XCTest
@testable import EncameraCore

final class ShareAttachmentLoaderTests: XCTestCase {

    private var root: URL!
    private var groupContainer: URL!
    private var fileAccess: AppGroupFileAccess!
    private var loader: ShareAttachmentLoader!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShareAttachmentLoaderTests-\(UUID().uuidString)")
        groupContainer = root.appendingPathComponent("group")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        fileAccess = AppGroupFileAccess(groupContainerURL: groupContainer)
        loader = ShareAttachmentLoader(fileAccess: fileAccess)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Messages, WhatsApp and similar apps hand over an image object rather
    /// than a file. It is saved as a JPEG in `ImportImages.noindex`.
    func testIOSShareLoaderStagesAnImageObjectWhereTheAppReadsIt() async throws {
        let image = try Self.image()
        let provider = NSItemProvider(item: image, typeIdentifier: UTType.image.identifier)

        let saved = await loader.saveAll([provider])

        XCTAssertEqual(saved, 1)
        let pending = await Self.pendingMediaAsTheAppReadsIt(in: groupContainer)
        XCTAssertEqual(pending.count, 1)
        let staged = try XCTUnwrap(pending.first)
        XCTAssertEqual(staged.deletingLastPathComponent().lastPathComponent, AppGroupFileAccess.importDirectoryName)
        XCTAssertEqual(staged.pathExtension, "jpeg")
        XCTAssertEqual(MediaType.from(url: staged), .photo)
        let bytes = try Data(contentsOf: staged)
        XCTAssertEqual(Array(bytes.prefix(3)), [0xFF, 0xD8, 0xFF], "JPEG bytes")
        XCTAssertFalse(try Self.hiddenFiles(in: staged.deletingLastPathComponent()).contains { $0.hasPrefix(".incoming-") },
                       "no hidden incoming copy is made")
    }

    /// Files shares a movie as a file URL. It is copied under its own extension.
    func testIOSShareLoaderStagesAMovieFile() async throws {
        let movie = root.appendingPathComponent("clip.MOV")
        let movieBytes = Self.quickTimeHeader + Data(repeating: 0x11, count: 64)
        try movieBytes.write(to: movie)
        let provider = NSItemProvider(item: movie as NSURL, typeIdentifier: UTType.quickTimeMovie.identifier)

        let saved = await loader.saveAll([provider])

        XCTAssertEqual(saved, 1)
        let pending = await Self.pendingMediaAsTheAppReadsIt(in: groupContainer)
        let staged = try XCTUnwrap(pending.first)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(staged.deletingLastPathComponent().lastPathComponent, AppGroupFileAccess.importDirectoryName)
        XCTAssertEqual(staged.pathExtension, "mov")
        XCTAssertEqual(MediaType.from(url: staged), .video)
        XCTAssertEqual(try Data(contentsOf: staged), movieBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: movie.path), "the source is copied, not moved")
    }

    /// Every attachment of the shared item is saved, and anything that is not
    /// an image or a movie is skipped.
    func testIOSShareLoaderSavesEveryMediaAttachmentAndSkipsTheRest() async throws {
        let movie = root.appendingPathComponent("clip.mp4")
        try (Self.quickTimeHeader + Data(count: 16)).write(to: movie)
        let providers = [
            NSItemProvider(item: try Self.image(), typeIdentifier: UTType.image.identifier),
            NSItemProvider(item: movie as NSURL, typeIdentifier: UTType.mpeg4Movie.identifier),
            NSItemProvider(item: "just text" as NSString, typeIdentifier: UTType.plainText.identifier)
        ]

        let saved = await loader.saveAll(providers)

        XCTAssertEqual(saved, 2)
        let extensions = await Self.pendingMediaAsTheAppReadsIt(in: groupContainer).map(\.pathExtension).sorted()
        XCTAssertEqual(extensions, ["jpeg", "mp4"])
    }

    /// The extension reads the attachments of the first shared item.
    func testAttachmentsComeFromTheFirstInputItem() {
        let first = NSExtensionItem()
        let a = NSItemProvider(item: "a" as NSString, typeIdentifier: UTType.plainText.identifier)
        let b = NSItemProvider(item: "b" as NSString, typeIdentifier: UTType.plainText.identifier)
        first.attachments = [a, b]
        let second = NSExtensionItem()
        second.attachments = [NSItemProvider(item: "c" as NSString, typeIdentifier: UTType.plainText.identifier)]

        let attachments = ShareAttachmentLoader.attachments(in: [first, second])

        XCTAssertEqual(attachments.count, 2)
        XCTAssertTrue(attachments[0] === a)
        XCTAssertTrue(attachments[1] === b)
        XCTAssertTrue(ShareAttachmentLoader.attachments(in: []).isEmpty)
    }

    /// Every type the share extension's activation rule admits (image, movie)
    /// is one the loader accepts, MPEG-2 and AVI included.
    func testLoaderAcceptsEveryTypeTheActivationRuleAdmits() {
        let admitted: [UTType] = [.image, .jpeg, .png, .heic, .gif, .webP, .rawImage,
                                  .movie, .quickTimeMovie, .mpeg4Movie, .mpeg2Video, .avi, .mpeg]
        for type in admitted {
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { completion in
                completion(Data(), nil)
                return nil
            }
            XCTAssertTrue(ShareAttachmentLoader.isImageType(provider) || ShareAttachmentLoader.isVideoType(provider),
                          "\(type.identifier)")
        }
    }

    // MARK: - Helpers

    /// What the app finds: a fresh `AppGroupFileAccess` on the same container,
    /// enumerating the way `PendingImportManager` does.
    private static func pendingMediaAsTheAppReadsIt(in groupContainer: URL) async -> [URL] {
        let appSide = AppGroupFileAccess(groupContainerURL: groupContainer)
        let urls = appSide.pendingMediaURLs()
        let enumerated = await appSide.enumerateMedia().compactMap { media -> URL? in
            if case .url(let url) = media.source { return url }
            return nil
        }
        XCTAssertEqual(Set(urls.map(\.lastPathComponent)), Set(enumerated.map(\.lastPathComponent)))
        return urls
    }

    private static func hiddenFiles(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(".") }
    }

    static let quickTimeHeader: Data = {
        var data = Data([0x00, 0x00, 0x00, 0x14])
        data.append(Data("ftyp".utf8))
        data.append(Data("qt  ".utf8))
        data.append(Data(repeating: 0, count: 8))
        return data
    }()

    static func image() throws -> PlatformImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.8, green: 0.3, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return PlatformImage(cgImage: try XCTUnwrap(context.makeImage()))
    }
}
