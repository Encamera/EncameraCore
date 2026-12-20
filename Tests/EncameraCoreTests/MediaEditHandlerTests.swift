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
    func testOverwriteReplacesBytesUnderTheSameID() async throws {
        let (handler, album, media, fileAccess) = try await createEncryptedFixture()

        let newData = try createTestPNGData(size: CGSize(width: 50, height: 60), color: .green)
        _ = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, mode: .overwrite, album: album)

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
        _ = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, mode: .overwrite, album: album)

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
        _ = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, mode: .overwrite, album: album)

        let reloaded: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
        let updated = reloaded.first { $0.id == media.id }!

        let previewAfter = try await fileAccess.loadMediaPreview(for: updated)
        let thumbnailAfter = previewAfter.thumbnailMedia.data

        XCTAssertNotNil(thumbnailBefore)
        XCTAssertNotNil(thumbnailAfter)
        XCTAssertNotEqual(thumbnailBefore, thumbnailAfter, "Thumbnail should change after editing")
    }

    @MainActor
    func testSaveEditedPhotoRejectsVideo() async throws {
        let key = PrivateKey(keyBytes: Array(repeating: 0x42, count: 32), creationDate: Date())
        let album = Album(name: "RejectVideo-\(UUID().uuidString)", storageOption: .local, creationDate: Date(), key: key)
        let albumManager = DemoAlbumManager()
        albumManager.keyManager = DemoKeyManager(keys: [key])

        let handler = MediaEditHandler()
        handler.configure(albumManager: albumManager)
        let fileAccess = await InteractableMediaFileAccess(for: album, albumManager: albumManager)

        let videoComponent = EncryptedMedia(source: .data(Data([1, 2, 3])), mediaType: .video, id: "vid-test")
        let video = try InteractableMedia(underlyingMedia: [videoComponent])
        XCTAssertEqual(video.mediaType, .video)

        for mode in [EditSaveMode.overwrite, .copy] {
            do {
                _ = try await handler.saveEditedPhoto(media: video, encodedImageData: Data([0xFF]), mode: mode, album: album)
                XCTFail("Should have thrown unsupportedMediaType for \(mode)")
            } catch let error as MediaEditError {
                XCTAssertEqual(error, .unsupportedMediaType)
            }
            let all: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
            XCTAssertTrue(all.isEmpty, "Nothing should be written for \(mode)")
        }
    }

    @MainActor
    func testSaveEditedPhotoWritesNoTempFiles() async throws {
        for mode in [EditSaveMode.overwrite, .copy] {
            let (handler, album, media, _) = try await createEncryptedFixture()

            let before = snapshotTempFiles()
            let newData = try createTestPNGData(size: CGSize(width: 50, height: 60), color: .cyan)
            _ = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, mode: mode, album: album)
            let after = snapshotTempFiles()

            let newMediaFiles = after.media.subtracting(before.media)
            XCTAssertTrue(newMediaFiles.isEmpty, "No new cleartext temp files should exist for \(mode), found: \(newMediaFiles)")
        }
    }

    // MARK: - Copy Tests

    @MainActor
    func testCopyAddsANewItemAndLeavesTheOriginalUntouched() async throws {
        let (handler, album, media, fileAccess) = try await createEncryptedFixture()
        let originalURL = await fileAccess.sourceURL(id: media.id, type: .photo)
        let originalCiphertext = try Data(contentsOf: originalURL)
        let countBefore = (await fileAccess.enumerateMedia() as [InteractableMedia<EncryptedMedia>]).count

        let newData = try createTestPNGData(size: CGSize(width: 50, height: 60), color: .green)
        let copy = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, mode: .copy, album: album)

        XCTAssertNotEqual(copy.id, media.id, "The copy should get a new ID")
        XCTAssertEqual(try Data(contentsOf: originalURL), originalCiphertext, "Original ciphertext should be unchanged")

        let all: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
        XCTAssertEqual(all.count, countBefore + 1, "Exactly one item should be added")
        let reloadedCopy = try XCTUnwrap(all.first { $0.id == copy.id })
        let urls = try await fileAccess.loadMediaToURLs(media: reloadedCopy) { _ in }
        defer { for url in urls { try? FileManager.default.removeItem(at: url) } }
        XCTAssertEqual(try Data(contentsOf: urls.first!), newData, "The copy should decrypt to the edited bytes")
    }

    @MainActor
    func testCopyKeepsCaptureDateAndSetsModificationDate() async throws {
        let captureDate = Date(timeIntervalSince1970: 1_000_000)
        let (handler, album, media, fileAccess) = try await createEncryptedFixture(captureDate: captureDate)

        let newData = try createTestPNGData(size: CGSize(width: 50, height: 60), color: .green)
        let beforeSave = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let copy = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, mode: .copy, album: album)

        let all: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
        let reloadedCopy = try XCTUnwrap(all.first { $0.id == copy.id })
        let metadata = try await fileAccess.loadMetadata(for: reloadedCopy)
        XCTAssertEqual(metadata?.captureDate, captureDate, "The copy should carry the original's capture date")
        let modDate = try XCTUnwrap(metadata?.modificationDate)
        XCTAssertGreaterThanOrEqual(modDate.timeIntervalSince1970, beforeSave.timeIntervalSince1970 - 1.0)
    }

    // MARK: - Live Photo Tests

    /// Encrypts a real Live Photo (PNG still + tiny movie) into a fresh local album.
    @MainActor
    private func createEncryptedLivePhotoFixture() async throws -> (handler: MediaEditHandler, album: Album, media: InteractableMedia<EncryptedMedia>, fileAccess: InteractableMediaFileAccess) {
        let key = PrivateKey(keyBytes: Array(repeating: 0x42, count: 32), creationDate: Date())
        let album = Album(name: "EditLiveTest-\(UUID().uuidString)", storageOption: .local, creationDate: Date(), key: key)
        let albumManager = DemoAlbumManager()
        albumManager.keyManager = DemoKeyManager(keys: [key])
        let fileAccess = await InteractableMediaFileAccess(for: album, albumManager: albumManager)

        let movieURL = URL.tempMediaDirectory.appendingPathComponent("live-\(UUID().uuidString).mov")
        try await EncryptedStreamResourceLoaderTests.writeTinyMovie(to: movieURL, seconds: 1)
        defer { try? FileManager.default.removeItem(at: movieURL) }

        let id = UUID().uuidString
        let photo = CleartextMedia(source: .data(try createTestPNGData(color: .red)), mediaType: .photo, id: id)
        let video = CleartextMedia(source: .url(movieURL), mediaType: .video, id: id)
        let live = try InteractableMedia(underlyingMedia: [photo, video])
        XCTAssertEqual(live.mediaType, .livePhoto)

        var metadata = EncryptedFileMetadata()
        metadata.captureDate = Date(timeIntervalSince1970: 1_000_000)
        _ = try await fileAccess.save(media: live, metadata: metadata, progress: { _ in })

        let all: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
        let saved = try XCTUnwrap(all.first { $0.id == id })
        XCTAssertEqual(saved.mediaType, .livePhoto, "precondition: enumerates as a Live Photo")

        let handler = MediaEditHandler()
        handler.configure(albumManager: albumManager)
        return (handler, album, saved, fileAccess)
    }

    @MainActor
    func testOverwriteOfLivePhotoReplacesStillAndKeepsVideo() async throws {
        let (handler, album, media, fileAccess) = try await createEncryptedLivePhotoFixture()
        let videoURL = await fileAccess.sourceURL(id: media.id, type: .video)
        let videoCiphertext = try Data(contentsOf: videoURL)

        let newData = try createTestPNGData(size: CGSize(width: 50, height: 60), color: .green)
        let result = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, mode: .overwrite, album: album)
        XCTAssertEqual(result.id, media.id)

        XCTAssertEqual(try Data(contentsOf: videoURL), videoCiphertext, "Video ciphertext should be byte-for-byte unchanged")

        let all: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
        XCTAssertEqual(all.count, 1)
        let reloaded = try XCTUnwrap(all.first { $0.id == media.id })
        XCTAssertEqual(reloaded.mediaType, .livePhoto, "The item should still be a Live Photo")

        let photoOnly = try InteractableMedia(underlyingMedia: reloaded.underlyingMedia.filter { $0.mediaType == .photo })
        let urls = try await fileAccess.loadMediaToURLs(media: photoOnly) { _ in }
        defer { for url in urls { try? FileManager.default.removeItem(at: url) } }
        XCTAssertEqual(try Data(contentsOf: urls.first!), newData, "The still should decrypt to the edited bytes")
    }

    @MainActor
    func testCopyOfLivePhotoCreatesAStillPhoto() async throws {
        let (handler, album, media, fileAccess) = try await createEncryptedLivePhotoFixture()
        let photoURL = await fileAccess.sourceURL(id: media.id, type: .photo)
        let videoURL = await fileAccess.sourceURL(id: media.id, type: .video)
        let photoCiphertext = try Data(contentsOf: photoURL)
        let videoCiphertext = try Data(contentsOf: videoURL)

        let newData = try createTestPNGData(size: CGSize(width: 50, height: 60), color: .green)
        let copy = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, mode: .copy, album: album)

        XCTAssertNotEqual(copy.id, media.id)
        XCTAssertEqual(copy.mediaType, .stillPhoto, "A copy of a Live Photo is a still photo")
        XCTAssertEqual(try Data(contentsOf: photoURL), photoCiphertext, "Live Photo still should be unchanged")
        XCTAssertEqual(try Data(contentsOf: videoURL), videoCiphertext, "Live Photo video should be unchanged")

        let all: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.first { $0.id == media.id }?.mediaType, .livePhoto)
        XCTAssertEqual(all.first { $0.id == copy.id }?.mediaType, .stillPhoto)
    }
}

#endif
