//
//  MediaEditHandlerVideoEditTests.swift
//  EncameraCoreTests
//
//  Edits an encrypted copy of `Fixtures/landscape.mov` (160×120, 2 s, with sound)
//  in a fresh local album.
//

#if os(iOS)

import AVFoundation
import XCTest
@testable import EncameraCore

@MainActor
final class MediaEditHandlerVideoEditTests: XCTestCase {

    private struct Fixture {
        let handler: MediaEditHandler
        let taskManager: BackgroundTaskManager
        let album: Album
        let media: InteractableMedia<EncryptedMedia>
        let fileAccess: InteractableMediaFileAccess
        let key: PrivateKey
    }

    private let captureDate = Date(timeIntervalSince1970: 1_000_000)
    private let trim = VideoEditRecipe(timeRange: CMTimeRange(
        start: CMTime(value: 300, timescale: 600),
        end: CMTime(value: 900, timescale: 600)
    ))

    override func setUpWithError() throws {
        try skipUnlessAppHosted("MediaEditHandler is exercised as the app runs it")
    }

    private func makeFixture(slowMotion: SlowMotionRamp? = nil) async throws -> Fixture {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "landscape", withExtension: "mov")
            ?? Bundle.module.url(forResource: "landscape", withExtension: "mov", subdirectory: "Fixtures"))
        var metadata = await MediaMetadataExtractor().extractMetadata(from: source, mediaType: .video)
        XCTAssertEqual(metadata.video?.hasAudio, true, "precondition: the original records its sound")
        metadata.captureDate = captureDate
        metadata.modificationDate = captureDate
        metadata.video?.slowMotion = slowMotion
        return try await makeFixture(
            components: [CleartextMedia(source: .url(source), mediaType: .video, id: UUID().uuidString)],
            metadata: metadata
        )
    }

    private func makeFixture(components: [CleartextMedia], metadata: EncryptedFileMetadata) async throws -> Fixture {
        let key = PrivateKey(keyBytes: Array(repeating: 0x42, count: 32), creationDate: Date())
        let album = Album(name: "VideoEditTest-\(UUID().uuidString)", storageOption: .local, creationDate: Date(), key: key)
        let albumManager = DemoAlbumManager()
        albumManager.keyManager = DemoKeyManager(keys: [key])
        let fileAccess = await InteractableMediaFileAccess(for: album, albumManager: albumManager)
        let media = try InteractableMedia(underlyingMedia: components)
        _ = try await fileAccess.save(media: media, metadata: metadata, progress: { _ in })

        let handler = MediaEditHandler(taskManager: .shared)
        handler.configure(albumManager: albumManager)
        let stored: [InteractableMedia<EncryptedMedia>] = await fileAccess.enumerateMedia()
        let saved = try XCTUnwrap(stored.first { $0.id == media.id })
        return Fixture(handler: handler, taskManager: .shared, album: album, media: saved, fileAccess: fileAccess, key: key)
    }

    private func items(_ fixture: Fixture) async -> [InteractableMedia<EncryptedMedia>] {
        await fixture.fileAccess.enumerateMedia()
    }

    private func storedBytes(_ fixture: Fixture, id: String? = nil) async throws -> Data {
        try Data(contentsOf: await fixture.fileAccess.sourceURL(id: id ?? fixture.media.id, type: .video))
    }

    /// Every file in the album folder, which also shows partly written ones.
    private func albumFiles(_ fixture: Fixture) async throws -> Set<String> {
        let folder = await fixture.fileAccess.sourceURL(id: fixture.media.id, type: .video).deletingLastPathComponent()
        return Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
    }

    private func tempFiles() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: URL.tempMediaDirectory.path)) ?? [])
    }

    /// Decrypts `id` and hands the movie to `check`.
    private func withDecrypted(_ fixture: Fixture, id: String, _ check: (AVURLAsset) async throws -> Void) async throws {
        let stored = await items(fixture)
        let item = try XCTUnwrap(stored.first { $0.id == id })
        let urls = try await fixture.fileAccess.loadMediaToURLs(media: item) { _ in }
        defer { urls.forEach { try? FileManager.default.removeItem(at: $0) } }
        try await check(AVURLAsset(url: try XCTUnwrap(urls.first)))
    }

    private func metadata(_ fixture: Fixture, id: String) async throws -> EncryptedFileMetadata {
        let url = await fixture.fileAccess.sourceURL(id: id, type: .video)
        let stored = try await EncryptedMetadataHandler().readMetadata(from: url, keyBytes: fixture.key.keyBytes)
        return try XCTUnwrap(stored)
    }

    // MARK: - Saving

    func testVideoEditOverwriteReplacesOriginalWithTrimmedFile() async throws {
        let fixture = try await makeFixture()
        let original = try await storedBytes(fixture)
        let tempBefore = tempFiles()

        let saved = try await fixture.handler.startVideoEdit(media: fixture.media, recipe: trim, mode: .overwrite, album: fixture.album)

        XCTAssertEqual(saved.id, fixture.media.id)
        let stored = await items(fixture)
        XCTAssertEqual(stored.map(\.id), [fixture.media.id])
        let edited = try await storedBytes(fixture)
        XCTAssertNotEqual(edited, original)
        XCTAssertEqual(tempFiles().subtracting(tempBefore), [], "no cleartext or backup should be left behind")
        try await withDecrypted(fixture, id: saved.id) { asset in
            let duration = try await asset.load(.duration).seconds
            XCTAssertEqual(duration, 1, accuracy: 0.1)
        }
    }

    func testVideoEditCopyAddsNewItemAndLeavesOriginalUntouched() async throws {
        let fixture = try await makeFixture()
        let original = try await storedBytes(fixture)
        let tempBefore = tempFiles()

        let saved = try await fixture.handler.startVideoEdit(media: fixture.media, recipe: trim, mode: .copy, album: fixture.album)

        XCTAssertNotEqual(saved.id, fixture.media.id)
        let stored = await items(fixture)
        XCTAssertEqual(Set(stored.map(\.id)), [fixture.media.id, saved.id])
        let after = try await storedBytes(fixture)
        XCTAssertEqual(after, original)
        XCTAssertEqual(tempFiles().subtracting(tempBefore), [])
        try await withDecrypted(fixture, id: saved.id) { asset in
            let duration = try await asset.load(.duration).seconds
            XCTAssertEqual(duration, 1, accuracy: 0.1)
        }
    }

    // MARK: - Metadata

    func testVideoEditCopyKeepsCaptureDate() async throws {
        let fixture = try await makeFixture()
        let saved = try await fixture.handler.startVideoEdit(media: fixture.media, recipe: trim, mode: .copy, album: fixture.album)
        let copied = try await metadata(fixture, id: saved.id)
        XCTAssertEqual(copied.captureDate, captureDate)
        XCTAssertGreaterThan(try XCTUnwrap(copied.modificationDate), captureDate)
    }

    func testVideoEditPreservesCaptureDateAndV2Format() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.handler.startVideoEdit(media: fixture.media, recipe: trim, mode: .overwrite, album: fixture.album)
        let edited = try await metadata(fixture, id: fixture.media.id)
        XCTAssertEqual(edited.captureDate, captureDate)
        XCTAssertGreaterThan(try XCTUnwrap(edited.modificationDate), captureDate)
        let bytes = try await storedBytes(fixture)
        XCTAssertEqual(Array(bytes.prefix(4)), EncryptedFileFormat.magic)
    }

    func testRemoveAudioUpdatesMetadata() async throws {
        for mode in [EditSaveMode.overwrite, .copy] {
            let fixture = try await makeFixture()
            let saved = try await fixture.handler.startVideoEdit(
                media: fixture.media, recipe: VideoEditRecipe(removesAudio: true), mode: mode, album: fixture.album
            )
            let video = try await metadata(fixture, id: saved.id).video
            XCTAssertEqual(video?.hasAudio, false, "\(mode)")
            XCTAssertNil(video?.audioCodec, "\(mode)")
            try await withDecrypted(fixture, id: saved.id) { asset in
                let audio = try await asset.loadTracks(withMediaType: .audio)
                XCTAssertTrue(audio.isEmpty, "\(mode)")
            }
        }
    }

    func testMetadataDescribesTheEditedVideo() async throws {
        let fixture = try await makeFixture()
        var recipe = trim
        recipe.quarterTurns = 1
        let saved = try await fixture.handler.startVideoEdit(media: fixture.media, recipe: recipe, mode: .copy, album: fixture.album)
        let edited = try await metadata(fixture, id: saved.id)
        XCTAssertEqual(edited.dimensions?.width, 120)
        XCTAssertEqual(edited.dimensions?.height, 160)
        XCTAssertEqual(try XCTUnwrap(edited.video?.duration), 1, accuracy: 0.1)
        XCTAssertEqual(edited.video?.hasAudio, true)
    }

    func testTrimMovesTheSlowMotionSpanWithThePicture() async throws {
        // 0.75–1.25 s plays for 2 s. The trim keeps 0.5–1.5 s, so it starts at 0.25 s.
        let ramp = SlowMotionRamp(segments: [.init(
            sourceStart: CMTime(value: 450, timescale: 600),
            sourceDuration: CMTime(value: 300, timescale: 600),
            targetDuration: CMTime(value: 1200, timescale: 600)
        )])
        let fixture = try await makeFixture(slowMotion: ramp)
        let saved = try await fixture.handler.startVideoEdit(media: fixture.media, recipe: trim, mode: .copy, album: fixture.album)
        let video = try await metadata(fixture, id: saved.id).video
        let segment = try XCTUnwrap(video?.slowMotion?.segments.first)
        XCTAssertEqual(segment.sourceRange.start.seconds, 0.25, accuracy: 0.001)
        XCTAssertEqual(segment.sourceRange.duration.seconds, 0.5, accuracy: 0.001)
        XCTAssertEqual(segment.targetDuration.cmTime.seconds, 2, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(video?.duration), 2.5, accuracy: 0.1)
    }

    // MARK: - Refusing, cancelling and failing

    func testVideoEditRejectsPhoto() async throws {
        let movie = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "landscape", withExtension: "mov")
            ?? Bundle.module.url(forResource: "landscape", withExtension: "mov", subdirectory: "Fixtures"))
        let png = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).pngData { $0.fill(CGRect(x: 0, y: 0, width: 10, height: 10)) }
        let id = UUID().uuidString
        let photo = CleartextMedia(source: .data(png), mediaType: .photo, id: id)
        let video = CleartextMedia(source: .url(movie), mediaType: .video, id: id)

        for components in [[photo], [photo, video]] {
            let fixture = try await makeFixture(components: components, metadata: EncryptedFileMetadata())
            let before = try await albumFiles(fixture)
            for mode in [EditSaveMode.overwrite, .copy] {
                do {
                    _ = try await fixture.handler.startVideoEdit(media: fixture.media, recipe: trim, mode: mode, album: fixture.album)
                    XCTFail("\(fixture.media.mediaType) should be refused")
                } catch {
                    XCTAssertEqual(error as? MediaEditError, .unsupportedMediaForVideoEdit)
                }
            }
            let after = try await albumFiles(fixture)
            XCTAssertEqual(after, before)
        }
    }

    func testCancelVideoEditKeepsOriginal() async throws {
        try await assertCancelKeepsOriginal(recipe: VideoEditRecipe(brightness: 0.2)) { phase in
            if case .rendering = phase { return true }
            return false
        }
    }

    func testCancelWhileEncryptingKeepsOriginal() async throws {
        try await assertCancelKeepsOriginal(recipe: trim) { phase in
            if case .encrypting = phase { return true }
            return false
        }
    }

    /// Cancels through the task manager, as the app does, at the first phase
    /// `isTimeToCancel` accepts.
    private func assertCancelKeepsOriginal(
        recipe: VideoEditRecipe,
        isTimeToCancel: @escaping (EditProgressPhase) -> Bool,
        line: UInt = #line
    ) async throws {
        for mode in [EditSaveMode.overwrite, .copy] {
            let fixture = try await makeFixture()
            let original = try await storedBytes(fixture)
            let filesBefore = try await albumFiles(fixture)
            let tempBefore = tempFiles()
            let isMine: (any BackgroundFileTask) -> Bool = { ($0 as? EditTask)?.mediaToEdit.id == fixture.media.id }
            var taskID: String?

            do {
                _ = try await fixture.handler.startVideoEdit(media: fixture.media, recipe: recipe, mode: mode, album: fixture.album) { phase in
                    guard isTimeToCancel(phase) else { return }
                    MainActor.assumeIsolated {
                        guard taskID == nil, let task = fixture.taskManager.currentTasks.first(where: isMine) else { return }
                        taskID = task.id
                        fixture.taskManager.cancelTask(taskId: task.id)
                    }
                }
                XCTFail("\(mode) should have been cancelled", line: line)
            } catch {
                XCTAssertTrue(error is CancellationError, "\(mode) threw \(error)", line: line)
            }

            XCTAssertNotNil(taskID, "\(mode) never reached the phase to cancel in", line: line)
            let task = fixture.taskManager.currentTasks.first(where: isMine)
            XCTAssertEqual(task?.progress.state, .cancelled, "\(mode)", line: line)
            let bytes = try await storedBytes(fixture)
            XCTAssertEqual(bytes, original, "\(mode)", line: line)
            let filesAfter = try await albumFiles(fixture)
            XCTAssertEqual(filesAfter, filesBefore, "\(mode)", line: line)
            XCTAssertEqual(tempFiles().subtracting(tempBefore), [], "\(mode)", line: line)
        }
    }

    func testFailedOverwriteRestoresOriginal() async throws {
        let fixture = try await makeFixture()
        let original = try await storedBytes(fixture)
        let filesBefore = try await albumFiles(fixture)
        let missing = URL.tempMediaDirectory.appendingPathComponent("missing-\(UUID().uuidString).mov")
        let edited = CleartextMedia(source: .url(missing), mediaType: .video, id: fixture.media.id)

        do {
            try await fixture.handler.overwriteOriginals(
                with: InteractableMedia(underlyingMedia: [edited]),
                metadata: EncryptedFileMetadata(),
                fileAccess: fixture.fileAccess,
                progress: { _ in }
            )
            XCTFail("Saving a missing file should fail")
        } catch {}

        let after = try await storedBytes(fixture)
        XCTAssertEqual(after, original)
        let filesAfter = try await albumFiles(fixture)
        XCTAssertEqual(filesAfter, filesBefore)
    }

    // MARK: - Rotation

    func testRotateStillWorksViaConvenienceInit() async throws {
        let fixture = try await makeFixture()
        XCTAssertEqual(EditTask(mediaToEdit: fixture.media, rotationAngle: 90).operation, .rotate(degrees: 90))

        try await fixture.handler.startEdit(media: fixture.media, rotationAngle: 90, album: fixture.album)

        let stored = await items(fixture)
        XCTAssertEqual(stored.map(\.id), [fixture.media.id])
        try await withDecrypted(fixture, id: fixture.media.id) { asset in
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let (size, transform) = try await XCTUnwrap(tracks.first).load(.naturalSize, .preferredTransform)
            let displayed = CGRect(origin: .zero, size: size).applying(transform)
            XCTAssertEqual(displayed.width, 120, accuracy: 1)
            XCTAssertEqual(displayed.height, 160, accuracy: 1)
        }
        let rotated = try await metadata(fixture, id: fixture.media.id)
        XCTAssertEqual(rotated.captureDate, captureDate)
    }
}

#endif
