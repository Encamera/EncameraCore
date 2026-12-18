//
//  MediaEditHandlerTests.swift
//  EncameraCore
//

#if os(iOS)

import XCTest
@testable import EncameraCore

final class MediaEditHandlerTests: XCTestCase {

    private var tempMediaDir: URL { URL.tempMediaDirectory }
    private var systemTempDir: URL { FileManager.default.temporaryDirectory }

    override func setUpWithError() throws {
        try skipUnlessAppHosted("Rotation uses UIGraphicsImageRenderer")
        try? FileManager.default.createDirectory(at: tempMediaDir, withIntermediateDirectories: true)
    }

    // MARK: - Helpers

    private func snapshotTempFiles() -> (media: Set<String>, system: Set<String>) {
        let mediaFiles = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: tempMediaDir.path)) ?? []
        )
        let systemFiles = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: systemTempDir.path)) ?? []
        )
        return (mediaFiles, systemFiles)
    }

    private func createTestPNG(size: CGSize = CGSize(width: 10, height: 20)) throws -> URL {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        guard let data = image.pngData() else {
            throw MediaEditError.couldNotEncodeImage
        }
        let dir = URL.tempMediaDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("test-\(UUID().uuidString).png")
        try data.write(to: url)
        return url
    }

    private func createTestPNGData(size: CGSize = CGSize(width: 30, height: 40), color: UIColor = .blue) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        guard let data = image.pngData() else {
            throw MediaEditError.couldNotEncodeImage
        }
        return data
    }

    /// Creates a local album in a temp directory, encrypts a test photo into it,
    /// and returns everything needed to test `saveEditedPhoto`.
    @MainActor
    private func createEncryptedFixture(
        captureDate: Date = Date(timeIntervalSince1970: 1_000_000),
        imageSize: CGSize = CGSize(width: 10, height: 20)
    ) async throws -> (handler: MediaEditHandler, album: Album, media: InteractableMedia<EncryptedMedia>, fileAccess: InteractableMediaFileAccess) {
        let key = PrivateKey(keyBytes: Array(repeating: 0x42, count: 32), creationDate: Date())
        let albumName = "EditTest-\(UUID().uuidString)"
        let album = Album(name: albumName, storageOption: .local, creationDate: Date(), key: key)

        let albumManager = DemoAlbumManager()
        albumManager.keyManager = DemoKeyManager(keys: [key])

        let fileAccess = await InteractableMediaFileAccess(for: album, albumManager: albumManager)

        let imageData = try createTestPNGData(size: imageSize, color: .red)
        let componentId = UUID().uuidString
        let cleartext = CleartextMedia(source: .data(imageData), mediaType: .photo, id: componentId)
        let cleartextInteractable = try InteractableMedia(underlyingMedia: [cleartext])

        var metadata = EncryptedFileMetadata()
        metadata.captureDate = captureDate
        metadata.modificationDate = captureDate
        _ = try await fileAccess.save(media: cleartextInteractable, metadata: metadata, progress: { _ in })

        let allMedia: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
        let saved = allMedia.first { $0.id == componentId }!

        let handler = MediaEditHandler()
        handler.configure(albumManager: albumManager)

        return (handler, album, saved, fileAccess)
    }

    // MARK: - Rotation Tests

    func testRotationWritesToTempMediaDirectory() throws {
        let inputURL = try createTestPNG()
        defer { try? FileManager.default.removeItem(at: inputURL) }

        let outputURL = try MediaEditHandler.rotateImage(at: inputURL, byDegrees: 90)
        defer { try? FileManager.default.removeItem(at: outputURL) }

        XCTAssertTrue(
            outputURL.path.hasPrefix(tempMediaDir.path),
            "Rotated image should be under tempMediaDirectory, got: \(outputURL.path)"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path))
    }

    func testRotatedPhotoIsStillReadableWithSwappedDimensions() throws {
        let inputURL = try createTestPNG(size: CGSize(width: 10, height: 20))
        defer { try? FileManager.default.removeItem(at: inputURL) }

        let outputURL = try MediaEditHandler.rotateImage(at: inputURL, byDegrees: 90)
        defer { try? FileManager.default.removeItem(at: outputURL) }

        guard let rotated = UIImage(contentsOfFile: outputURL.path) else {
            XCTFail("Could not read rotated image")
            return
        }
        XCTAssertEqual(rotated.size.width, 20, accuracy: 1)
        XCTAssertEqual(rotated.size.height, 10, accuracy: 1)
    }

    func testRotationThrowsForUnreadableImage() throws {
        let dir = URL.tempMediaDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let badURL = dir.appendingPathComponent("bad-\(UUID().uuidString).png")
        try Data([0xFF, 0x00, 0x42]).write(to: badURL)
        defer { try? FileManager.default.removeItem(at: badURL) }

        let before = snapshotTempFiles()

        XCTAssertThrowsError(try MediaEditHandler.rotateImage(at: badURL, byDegrees: 90)) { error in
            XCTAssertTrue(error is MediaEditError)
        }

        let after = snapshotTempFiles()
        let newMediaFiles = after.media.subtracting(before.media)
        XCTAssertTrue(newMediaFiles.isEmpty, "No new temp files should exist after failure, found: \(newMediaFiles)")
    }

    func testRotationDoesNotWriteOutsideTempMediaDirectory() throws {
        let inputURL = try createTestPNG()
        defer { try? FileManager.default.removeItem(at: inputURL) }

        let systemBefore = snapshotTempFiles().system

        let outputURL = try MediaEditHandler.rotateImage(at: inputURL, byDegrees: 90)
        defer { try? FileManager.default.removeItem(at: outputURL) }

        let systemAfter = snapshotTempFiles().system
        let newSystemFiles = systemAfter.subtracting(systemBefore)
        XCTAssertTrue(
            newSystemFiles.isEmpty,
            "No new files should appear in the root system temp directory, found: \(newSystemFiles)"
        )
    }

    // MARK: - saveEditedPhoto Tests

    @MainActor
    func testSaveEditedPhotoReplacesBytesUnderTheSameID() async throws {
        let (handler, album, media, fileAccess) = try await createEncryptedFixture()

        let newData = try createTestPNGData(size: CGSize(width: 50, height: 60), color: .green)
        _ = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, album: album)

        let reloaded: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
        let updated = reloaded.first { $0.id == media.id }
        XCTAssertNotNil(updated, "Media with the same ID should still exist")

        let decryptedURLs = try await fileAccess.loadMediaToURLs(media: updated!) { _ in }
        let decryptedData = try Data(contentsOf: decryptedURLs.first!)
        XCTAssertEqual(decryptedData, newData, "Reloaded bytes should match the edited data")

        for url in decryptedURLs { try? FileManager.default.removeItem(at: url) }
    }

    @MainActor
    func testSaveEditedPhotoKeepsCaptureDateAndUpdatesModificationDate() async throws {
        let captureDate = Date(timeIntervalSince1970: 1_000_000)
        let (handler, album, media, fileAccess) = try await createEncryptedFixture(captureDate: captureDate)

        let newData = try createTestPNGData(size: CGSize(width: 50, height: 60), color: .green)
        let beforeSave = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        _ = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, album: album)

        let reloaded: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
        let updated = reloaded.first { $0.id == media.id }!

        let metadata = try await fileAccess.loadMetadata(for: updated)
        XCTAssertNotNil(metadata)
        XCTAssertEqual(metadata?.captureDate, captureDate, "Capture date should be preserved")
        if let modDate = metadata?.modificationDate {
            XCTAssertTrue(modDate.timeIntervalSince1970 >= beforeSave.timeIntervalSince1970 - 1.0,
                          "modificationDate should be updated to now or later (within 1s tolerance)")
        } else {
            XCTFail("modificationDate should be set")
        }
    }

    @MainActor
    func testSaveEditedPhotoRegeneratesTheThumbnail() async throws {
        let (handler, album, media, fileAccess) = try await createEncryptedFixture(imageSize: CGSize(width: 10, height: 20))

        let previewBefore = try await fileAccess.loadMediaPreview(for: media)
        let thumbnailBefore = previewBefore.thumbnailMedia.data

        let newData = try createTestPNGData(size: CGSize(width: 80, height: 120), color: .purple)
        _ = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, album: album)

        let reloaded: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
        let updated = reloaded.first { $0.id == media.id }!

        let previewAfter = try await fileAccess.loadMediaPreview(for: updated)
        let thumbnailAfter = previewAfter.thumbnailMedia.data

        XCTAssertNotNil(thumbnailBefore)
        XCTAssertNotNil(thumbnailAfter)
        XCTAssertNotEqual(thumbnailBefore, thumbnailAfter, "Thumbnail should change after editing")
    }

    @MainActor
    func testSaveEditedPhotoRejectsLivePhotoAndLeavesItUntouched() async throws {
        let key = PrivateKey(keyBytes: Array(repeating: 0x42, count: 32), creationDate: Date())
        let album = Album(name: "RejectLP-\(UUID().uuidString)", storageOption: .local, creationDate: Date(), key: key)
        let albumManager = DemoAlbumManager()
        albumManager.keyManager = DemoKeyManager(keys: [key])

        let handler = MediaEditHandler()
        handler.configure(albumManager: albumManager)

        let photoComponent = EncryptedMedia(source: .data(Data([1, 2, 3])), mediaType: .photo, id: "lp-test")
        let videoComponent = EncryptedMedia(source: .data(Data([4, 5, 6])), mediaType: .video, id: "lp-test")
        let livePhoto = try InteractableMedia(underlyingMedia: [photoComponent, videoComponent])
        XCTAssertEqual(livePhoto.mediaType, .livePhoto)

        do {
            _ = try await handler.saveEditedPhoto(media: livePhoto, encodedImageData: Data([0xFF]), album: album)
            XCTFail("Should have thrown unsupportedMediaType")
        } catch let error as MediaEditError {
            XCTAssertEqual(error, .unsupportedMediaType)
        }
    }

    @MainActor
    func testSaveEditedPhotoRejectsVideo() async throws {
        let key = PrivateKey(keyBytes: Array(repeating: 0x42, count: 32), creationDate: Date())
        let album = Album(name: "RejectVideo-\(UUID().uuidString)", storageOption: .local, creationDate: Date(), key: key)
        let albumManager = DemoAlbumManager()
        albumManager.keyManager = DemoKeyManager(keys: [key])

        let handler = MediaEditHandler()
        handler.configure(albumManager: albumManager)

        let videoComponent = EncryptedMedia(source: .data(Data([1, 2, 3])), mediaType: .video, id: "vid-test")
        let video = try InteractableMedia(underlyingMedia: [videoComponent])
        XCTAssertEqual(video.mediaType, .video)

        do {
            _ = try await handler.saveEditedPhoto(media: video, encodedImageData: Data([0xFF]), album: album)
            XCTFail("Should have thrown unsupportedMediaType")
        } catch let error as MediaEditError {
            XCTAssertEqual(error, .unsupportedMediaType)
        }
    }

    @MainActor
    func testSaveEditedPhotoWritesNoTempFiles() async throws {
        let (handler, album, media, _) = try await createEncryptedFixture()

        let before = snapshotTempFiles()
        let newData = try createTestPNGData(size: CGSize(width: 50, height: 60), color: .cyan)
        _ = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, album: album)
        let after = snapshotTempFiles()

        let newMediaFiles = after.media.subtracting(before.media)
        XCTAssertTrue(newMediaFiles.isEmpty, "No new cleartext temp files should exist, found: \(newMediaFiles)")
    }
}

#endif
