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
        try skipUnlessAppHosted("The test images are drawn with UIGraphicsImageRenderer")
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

    // MARK: - saveEditedPhoto Tests

    @MainActor
    func testSaveEditedPhotoMakesItsOwnThumbnail() async throws {
        let (handler, album, media, fileAccess) = try await createEncryptedFixture(imageSize: CGSize(width: 10, height: 20))
        let originalBefore = try await fileAccess.loadMediaPreview(for: media).thumbnailMedia.data

        let newData = try createTestPNGData(size: CGSize(width: 80, height: 120), color: .purple)
        let saved = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, album: album)

        let editedThumbnail = try await fileAccess.loadMediaPreview(for: saved).thumbnailMedia.data
        let originalAfter = try await fileAccess.loadMediaPreview(for: media).thumbnailMedia.data
        XCTAssertNotNil(originalBefore)
        XCTAssertNotNil(editedThumbnail)
        XCTAssertNotEqual(editedThumbnail, originalBefore, "The new photo should show the edit")
        XCTAssertEqual(originalAfter, originalBefore, "The original keeps its thumbnail")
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

        do {
            _ = try await handler.saveEditedPhoto(media: video, encodedImageData: Data([0xFF]), album: album)
            XCTFail("Should have thrown unsupportedMediaType")
        } catch let error as MediaEditError {
            XCTAssertEqual(error, .unsupportedMediaType)
        }
        let all: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
        XCTAssertTrue(all.isEmpty, "Nothing should be written")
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

    @MainActor
    func testFailedSaveAddsNothing() async throws {
        let (handler, _, media, fileAccess) = try await createEncryptedFixture()
        let originalURL = await fileAccess.sourceURL(id: media.id, type: .photo)
        let original = try Data(contentsOf: originalURL)
        let folder = originalURL.deletingLastPathComponent().path
        let filesBefore = try FileManager.default.contentsOfDirectory(atPath: folder).sorted()
        let missing = tempMediaDir.appendingPathComponent("missing-\(UUID().uuidString).png")

        do {
            _ = try await handler.saveCopy(
                InteractableMedia(underlyingMedia: [CleartextMedia(source: .url(missing), mediaType: .photo, id: UUID().uuidString)]),
                metadata: EncryptedFileMetadata(),
                fileAccess: fileAccess,
                progress: { _ in }
            )
            XCTFail("Saving a missing file should fail")
        } catch {}

        XCTAssertEqual(try Data(contentsOf: originalURL), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), filesBefore)
    }

    // MARK: - The new photo

    @MainActor
    func testCopyAddsANewItemAndLeavesTheOriginalUntouched() async throws {
        let (handler, album, media, fileAccess) = try await createEncryptedFixture()
        let originalURL = await fileAccess.sourceURL(id: media.id, type: .photo)
        let originalCiphertext = try Data(contentsOf: originalURL)
        let countBefore = (await fileAccess.enumerateMedia() as [InteractableMedia<EncryptedMedia>]).count

        let newData = try createTestPNGData(size: CGSize(width: 50, height: 60), color: .green)
        let copy = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, album: album)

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
        let copy = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, album: album)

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
    func testCopyOfLivePhotoCreatesAStillPhoto() async throws {
        let (handler, album, media, fileAccess) = try await createEncryptedLivePhotoFixture()
        let photoURL = await fileAccess.sourceURL(id: media.id, type: .photo)
        let videoURL = await fileAccess.sourceURL(id: media.id, type: .video)
        let photoCiphertext = try Data(contentsOf: photoURL)
        let videoCiphertext = try Data(contentsOf: videoURL)

        let newData = try createTestPNGData(size: CGSize(width: 50, height: 60), color: .green)
        let copy = try await handler.saveEditedPhoto(media: media, encodedImageData: newData, album: album)

        XCTAssertNotEqual(copy.id, media.id)
        XCTAssertEqual(copy.mediaType, .stillPhoto, "A copy of a Live Photo is a still photo")
        XCTAssertEqual(try Data(contentsOf: photoURL), photoCiphertext, "Live Photo still should be unchanged")
        XCTAssertEqual(try Data(contentsOf: videoURL), videoCiphertext, "Live Photo video should be unchanged")

        let all: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.first { $0.id == media.id }?.mediaType, .livePhoto)
        XCTAssertEqual(all.first { $0.id == copy.id }?.mediaType, .stillPhoto)
    }

    // MARK: - Overall progress

    func testVideoPhasesCoverTheWholeProgressWithoutGaps() {
        let video = EditOperation.video(VideoEditRecipe())
        let expected: [(EditProgressPhase, Double)] = [
            (.decrypting(progress: 0), 0),
            (.decrypting(progress: 1), 1.0 / 3),
            (.rendering(progress: 0), 1.0 / 3),
            (.rendering(progress: 0.5), 0.5),
            (.rendering(progress: 1), 2.0 / 3),
            (.encrypting(progress: 0), 2.0 / 3),
            (.encrypting(progress: 1), 1),
            (.completed, 1),
        ]
        for (phase, overall) in expected {
            XCTAssertEqual(phase.overallProgress(for: video), overall, accuracy: 0.0001, "\(phase)")
        }
    }

    func testPhotoProgressIsItsEncryption() {
        XCTAssertEqual(EditProgressPhase.encrypting(progress: 0).overallProgress(for: .photo), 0)
        XCTAssertEqual(EditProgressPhase.encrypting(progress: 0.4).overallProgress(for: .photo), 0.4)
        XCTAssertEqual(EditProgressPhase.completed.overallProgress(for: .photo), 1)
    }
}

#endif
