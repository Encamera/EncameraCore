//
//  ShareAttachmentStagerTests.swift
//  EncameraCoreTests
//
//  The share extension stages what it is given through `ShareAttachmentStager`.
//  These providers are built by hand, the way Photos and Finder register theirs.
//

import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import EncameraCore

final class ShareAttachmentStagerTests: XCTestCase {

    private var groupContainer: URL!
    private var sourceFolder: URL!
    private var fileAccess: AppGroupFileAccess!
    private var stager: ShareAttachmentStager!

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShareAttachmentStagerTests-\(UUID().uuidString)")
        groupContainer = root.appendingPathComponent("group")
        sourceFolder = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        fileAccess = AppGroupFileAccess(groupContainerURL: groupContainer)
        stager = ShareAttachmentStager(fileAccess: fileAccess)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: groupContainer.deletingLastPathComponent())
    }

    // MARK: - Ticket tests

    /// FB13531865: Photos on macOS fails the file representation and hands out
    /// `x.jpg` while the file on disk is `x.jpeg`.
    func testURLWithMismatchedExtensionStillStages() async throws {
        let onDisk = sourceFolder.appendingPathComponent("x.jpeg")
        try Self.imageData(type: .jpeg).write(to: onDisk)
        let advertised = sourceFolder.appendingPathComponent("x.jpg")

        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all) { completion in
            completion(nil, false, CocoaError(.fileNoSuchFile))
            return nil
        }
        provider.registerObject(advertised as NSURL, visibility: .all)

        let staged = try await stager.stage(provider)

        XCTAssertEqual(staged.pathExtension, "jpeg")
        XCTAssertEqual(try Data(contentsOf: staged), try Data(contentsOf: onDisk))
        XCTAssertEqual(fileAccess.pendingMediaURLs().map(\.lastPathComponent), [staged.lastPathComponent])
    }

    func testDataOnlyProviderStages() async throws {
        let png = try Self.imageData(type: .png)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
            completion(png, nil)
            return nil
        }

        let staged = try await stager.stage(provider)

        XCTAssertEqual(staged.pathExtension, "png")
        XCTAssertEqual(try Data(contentsOf: staged), png)
    }

    func testConcreteTypePreferredOverPublicImage() async throws {
        let jpeg = sourceFolder.appendingPathComponent("original.jpeg")
        try Self.imageData(type: .jpeg).write(to: jpeg)
        let converted = sourceFolder.appendingPathComponent("converted.png")
        try Self.imageData(type: .png).write(to: converted)

        var publicImageLoaded = false
        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: UTType.image.identifier, fileOptions: [], visibility: .all) { completion in
            publicImageLoaded = true
            completion(converted, false, nil)
            return nil
        }
        provider.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all) { completion in
            completion(jpeg, false, nil)
            return nil
        }

        let staged = try await stager.stage(provider)

        XCTAssertFalse(publicImageLoaded)
        XCTAssertEqual(staged.pathExtension, "jpeg")
        XCTAssertEqual(try Data(contentsOf: staged), try Data(contentsOf: jpeg))
    }

    func testEncryptedEncameraFileIsRejected() async throws {
        let ciphertext = sourceFolder.appendingPathComponent("photo.encimage")
        try Self.ciphertextBytes.write(to: ciphertext)

        let typed = NSItemProvider()
        typed.registerFileRepresentation(forTypeIdentifier: "me.freas.encamera.image", fileOptions: [], visibility: .all) { completion in
            completion(ciphertext, false, nil)
            return nil
        }
        let fromFinder = NSItemProvider()
        fromFinder.suggestedName = "photo.encimage"
        fromFinder.registerObject(ciphertext as NSURL, visibility: .all)
        let mislabelled = NSItemProvider()
        mislabelled.registerDataRepresentation(forTypeIdentifier: UTType.jpeg.identifier, visibility: .all) { completion in
            completion(Self.ciphertextBytes, nil)
            return nil
        }

        let outcome = await stager.stage([typed, fromFinder, mislabelled])

        XCTAssertEqual(outcome.stagedURLs, [])
        XCTAssertEqual(outcome.failures.compactMap { $0 as? ShareAttachmentStager.StagingError },
                       [.encryptedEncameraFile, .encryptedEncameraFile, .unsupportedContent])
        let left = try FileManager.default.contentsOfDirectory(atPath: try XCTUnwrap(fileAccess.importDirectoryURL).path)
        XCTAssertEqual(left, [], "a refused file leaves nothing behind, not even the hidden copy")
    }

    func testStagedFileNamedBySniffedType() async throws {
        let pngNamedJPG = sourceFolder.appendingPathComponent("photo.jpg")
        try Self.imageData(type: .png).write(to: pngNamedJPG)
        let movieNamedMP4 = sourceFolder.appendingPathComponent("clip.mp4")
        try Self.quickTimeHeader.write(to: movieNamedMP4)

        let image = NSItemProvider()
        image.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all) { completion in
            completion(pngNamedJPG, false, nil)
            return nil
        }
        let movie = NSItemProvider()
        movie.registerFileRepresentation(forTypeIdentifier: UTType.mpeg4Movie.identifier, fileOptions: [], visibility: .all) { completion in
            completion(movieNamedMP4, false, nil)
            return nil
        }

        let outcome = await stager.stage([image, movie])

        XCTAssertEqual(outcome.failures.count, 0)
        XCTAssertEqual(outcome.stagedURLs.map(\.pathExtension), ["png", "mov"])
        XCTAssertEqual(Set(fileAccess.pendingMediaURLs().map(\.lastPathComponent)),
                       Set(outcome.stagedURLs.map(\.lastPathComponent)))
    }

    // MARK: - Further cases

    func testHEICIsPreferredOverJPEG() async throws {
        let heic = sourceFolder.appendingPathComponent("photo.heic")
        try Self.imageData(type: .heic).write(to: heic)
        let jpeg = sourceFolder.appendingPathComponent("photo.jpeg")
        try Self.imageData(type: .jpeg).write(to: jpeg)

        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all) { completion in
            completion(jpeg, false, nil)
            return nil
        }
        provider.registerFileRepresentation(forTypeIdentifier: UTType.heic.identifier, fileOptions: [], visibility: .all) { completion in
            completion(heic, false, nil)
            return nil
        }

        let staged = try await stager.stage(provider)

        XCTAssertEqual(staged.pathExtension, "heic")
    }

    /// A Live Photo that only offers its bundle still stages the still.
    func testLivePhotoBundleStagesItsStill() async throws {
        let bundle = sourceFolder.appendingPathComponent("IMG_0001.livephoto", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Self.imageData(type: .jpeg).write(to: bundle.appendingPathComponent("IMG_0001.JPG"))
        try Self.quickTimeHeader.write(to: bundle.appendingPathComponent("IMG_0001.MOV"))

        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: ShareAttachmentStager.livePhotoBundleType,
                                            fileOptions: [], visibility: .all) { completion in
            completion(bundle, false, nil)
            return nil
        }

        let staged = try await stager.stage(provider)

        XCTAssertEqual(staged.pathExtension, "jpeg")
    }

    func testTextIsNotStaged() async throws {
        let provider = NSItemProvider(object: "hello" as NSString)

        let outcome = await stager.stage([provider])

        XCTAssertEqual(outcome.stagedURLs, [])
        XCTAssertEqual(fileAccess.pendingMediaCount(), 0)
    }

    // MARK: - Staging directory destination

    func testStagingDirectoryDestinationStagesOutsideTheImportDirectory() async throws {
        let scratch = groupContainer.deletingLastPathComponent().appendingPathComponent("scratch/dropped")
        let source = sourceFolder.appendingPathComponent("photo.jpg")
        try Self.imageData(type: .png).write(to: source)
        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all) { completion in
            completion(source, false, nil)
            return nil
        }

        let staged = try await ShareAttachmentStager(stagingDirectory: scratch).stage(provider)

        XCTAssertEqual(staged.deletingLastPathComponent().standardizedFileURL, scratch.standardizedFileURL)
        XCTAssertEqual(staged.pathExtension, "png", "named by the sniffed type, as in the import directory")
        XCTAssertEqual(try Data(contentsOf: staged), try Data(contentsOf: source))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "the source is copied, never moved")
        XCTAssertEqual(fileAccess.pendingMediaCount(), 0, "a directory-staged file is not a pending import")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: scratch.path)
        XCTAssertEqual(leftovers, [staged.lastPathComponent], "no hidden incoming copy is left behind")
    }

    func testStagingDirectoryDestinationRejectsUnsupportedContentAndLeavesNothing() async throws {
        let scratch = groupContainer.deletingLastPathComponent().appendingPathComponent("scratch/dropped")
        let text = sourceFolder.appendingPathComponent("notes.txt")
        try Data("not media at all".utf8).write(to: text)

        let outcome = await ShareAttachmentStager(stagingDirectory: scratch).stage([
            NSItemProvider(contentsOf: text)!,
            NSItemProvider(object: URL(string: "https://example.com/attachment")! as NSURL)
        ])

        XCTAssertEqual(outcome.stagedURLs, [])
        XCTAssertEqual(outcome.failures.count, 2)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? []
        XCTAssertEqual(leftovers, [])
    }

    func testExpiryRemovesAbandonedIncomingCopies() throws {
        let incoming = try fileAccess.reserveIncomingFileURL()
        try Data([0xFF]).write(to: incoming)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)],
                                              ofItemAtPath: incoming.path)
        let fresh = try fileAccess.reserveIncomingFileURL()
        try Data([0xFF]).write(to: fresh)

        fileAccess.deleteMedia(stagedBefore: Date(timeIntervalSinceNow: -60))

        XCTAssertFalse(FileManager.default.fileExists(atPath: incoming.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path), "a copy still in progress is left alone")
    }

    func testMovieTypeFromHeader() {
        XCTAssertEqual(ShareAttachmentStager.movieType(ofHeader: Self.quickTimeHeader), .quickTimeMovie)
        XCTAssertEqual(ShareAttachmentStager.movieType(ofHeader: Self.ftypHeader(brand: "isom")), .mpeg4Movie)
        XCTAssertEqual(ShareAttachmentStager.movieType(ofHeader: Self.ftypHeader(brand: "M4V ")),
                       UTType("com.apple.m4v-video"))
        XCTAssertNil(ShareAttachmentStager.movieType(ofHeader: Self.ciphertextBytes))
    }

    func testMPEGStartCodesAreMovies() {
        XCTAssertEqual(ShareAttachmentStager.movieType(ofHeader: Self.mpegProgramStreamHeader), .mpeg)
        XCTAssertEqual(ShareAttachmentStager.movieType(ofHeader: Self.mpegVideoSequenceHeader), .mpeg2Video)
        XCTAssertNil(ShareAttachmentStager.movieType(ofHeader: Self.riffAVIHeader), "AVI is still refused")
    }

    /// The share extension's old loader accepted `public.mpeg-2-video`; the Mac
    /// stager keeps accepting MPEG-2 files.
    func testMPEG2FileStagesAsAMovie() async throws {
        let source = sourceFolder.appendingPathComponent("clip.mpg")
        let bytes = Self.mpegProgramStreamHeader + Data(repeating: 0x22, count: 64)
        try bytes.write(to: source)
        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: UTType.mpeg2Video.identifier, fileOptions: [], visibility: .all) { completion in
            completion(source, false, nil)
            return nil
        }

        let staged = try await stager.stage(provider)

        XCTAssertEqual(staged.pathExtension, "mpg")
        XCTAssertEqual(MediaType.from(url: staged), .video)
        XCTAssertEqual(try Data(contentsOf: staged), bytes)
        XCTAssertEqual(fileAccess.pendingMediaURLs().map(\.lastPathComponent), [staged.lastPathComponent])
    }

    // MARK: - Fixtures

    /// An ENC2 header: the `ENC2` magic and then opaque bytes.
    static let ciphertextBytes = Data("ENC2".utf8) + Data(repeating: 0xA5, count: 60)

    static let quickTimeHeader = ftypHeader(brand: "qt  ")

    /// An MPEG program stream's pack header.
    static let mpegProgramStreamHeader = Data([0x00, 0x00, 0x01, 0xBA, 0x44, 0x00, 0x04, 0x00, 0x04, 0x01, 0x01, 0x89, 0xC3, 0xF8, 0x00, 0x00])
    /// An MPEG-2 video elementary stream's sequence header.
    static let mpegVideoSequenceHeader = Data([0x00, 0x00, 0x01, 0xB3, 0x2D, 0x01, 0xE0, 0x24, 0xFF, 0xFF, 0xE0, 0xA0, 0x00, 0x00, 0x01, 0xB5])
    static let riffAVIHeader = Data("RIFF".utf8) + Data([0x24, 0x00, 0x00, 0x00]) + Data("AVI LIST".utf8)

    static func ftypHeader(brand: String) -> Data {
        var data = Data([0x00, 0x00, 0x00, 0x14])
        data.append(Data("ftyp".utf8))
        data.append(Data(brand.utf8))
        data.append(Data(repeating: 0, count: 8))
        return data
    }

    static func imageData(type: UTType) throws -> Data {
        let width = 8, height = 8
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
