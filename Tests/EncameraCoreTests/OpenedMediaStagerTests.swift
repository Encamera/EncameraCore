import XCTest
@testable import EncameraCore

/// Records the order of security-scoped access calls and reads.
final class RecordingSecurityScope: SecurityScopedAccessing {
    var events: [String] = []
    var grants = true

    func startAccessing(_ url: URL) -> Bool {
        events.append("start")
        return grants
    }

    func stopAccessing(_ url: URL) {
        events.append("stop")
    }
}

final class OpenedMediaStagerTests: XCTestCase {

    private var directory: URL!
    private var scratchRoot: URL!
    private let keyA = PrivateKey(keyBytes: Array(repeating: 0x42, count: 32), creationDate: Date(timeIntervalSince1970: 0))
    private let keyB = PrivateKey(keyBytes: Array(repeating: 0x24, count: 32), creationDate: Date(timeIntervalSince1970: 0))
    private let plaintext = Data((0..<50000).map { UInt8($0 % 251) })

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenedMediaStagerTests-\(UUID().uuidString)", isDirectory: true)
        scratchRoot = directory.appendingPathComponent("opened", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func encryptedFile(with key: PrivateKey, named name: String = "Opened.encimage") async throws -> URL {
        let url = directory.appendingPathComponent(name)
        let cleartext = CleartextMedia(source: plaintext, mediaType: .photo, id: "fixture")
        _ = try await SecretFileHandlerV2(keyBytes: key.keyBytes, source: cleartext, targetURL: url)
            .encryptWithMetadata(EncryptedFileMetadata())
        return url
    }

    private func keyManager(holding keys: [PrivateKey], current: PrivateKey?) -> DemoKeyManager {
        let manager = DemoKeyManager(keys: keys)
        manager.currentKey = current
        return manager
    }

    private func scratchContents() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: scratchRoot.path)) ?? []
    }

    func testFileOpenedByALibraryKeyIsCopiedIntoScratchAndTheOriginalIsUntouched() async throws {
        let original = try await encryptedFile(with: keyB)
        let originalBytes = try Data(contentsOf: original)
        let scope = RecordingSecurityScope()
        let stager = OpenedMediaStager(keyManager: keyManager(holding: [keyA, keyB], current: keyA),
                                       securityScope: scope,
                                       scratchRoot: scratchRoot)

        let opened = try await stager.stage(original)

        XCTAssertEqual(scope.events, ["start", "stop"])
        XCTAssertEqual(opened.media.mediaType, .stillPhoto)
        let copy = try XCTUnwrap(opened.media.underlyingMedia.first?.source)
        guard case .url(let copyURL) = copy else { return XCTFail("the copy is a file") }
        XCTAssertTrue(copyURL.path.hasPrefix(scratchRoot.path), "the copy is in the scratch root")
        XCTAssertNotEqual(copyURL.deletingPathExtension().lastPathComponent, "Opened",
                          "the copy gets a fresh id, so it never collides with an album item")
        XCTAssertEqual(try Data(contentsOf: copyURL), originalBytes)
        XCTAssertEqual(try Data(contentsOf: original), originalBytes, "nothing is written to the original")
        XCTAssertTrue(opened.decryptedURL.path.hasPrefix(URL.tempMediaDirectory.path))
        XCTAssertEqual(opened.decryptedURL.pathExtension, "jpg")

        opened.discard()
        XCTAssertEqual(scratchContents(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path), "discard leaves the original")
    }

    func testOpenedFileDecryptsThroughTheOpenedFileFacade() async throws {
        let original = try await encryptedFile(with: keyB)
        let manager = keyManager(holding: [keyA, keyB], current: keyA)
        let opened = try await OpenedMediaStager(keyManager: manager,
                                                 securityScope: RecordingSecurityScope(),
                                                 scratchRoot: scratchRoot).stage(original)
        defer { opened.discard() }

        let fileAccess = InteractableMediaFileAccess(readingOpenedFilesWith: manager)
        let decrypted = try await fileAccess.loadMedia(media: opened.media, progress: { _ in })

        XCTAssertEqual(decrypted.underlyingMedia.first?.data, plaintext)
        await XCTAssertThrowsErrorAsync(try await fileAccess.loadMediaPreview(for: opened.media),
                                        "no preview is made next to an opened file")
    }

    func testNoKeyInTheLibraryIsReportedAndLeavesNoCopy() async throws {
        let original = try await encryptedFile(with: keyB)
        let stager = OpenedMediaStager(keyManager: keyManager(holding: [keyA], current: keyA),
                                       securityScope: RecordingSecurityScope(),
                                       scratchRoot: scratchRoot)

        await XCTAssertThrowsErrorAsync(try await stager.stage(original)) { error in
            XCTAssertEqual(error as? OpenedMediaError, .noKnownKey)
        }
        XCTAssertEqual(scratchContents(), [])
    }

    func testBytesThatAreNotEncryptedMediaAreUnreadable() async throws {
        let original = directory.appendingPathComponent("garbage.encvideo")
        try Data(repeating: 7, count: 100).write(to: original)
        let stager = OpenedMediaStager(keyManager: keyManager(holding: [keyA], current: keyA),
                                       securityScope: RecordingSecurityScope(),
                                       scratchRoot: scratchRoot)

        await XCTAssertThrowsErrorAsync(try await stager.stage(original)) { error in
            XCTAssertEqual(error as? OpenedMediaError, .unreadable)
        }
        XCTAssertEqual(scratchContents(), [])
    }

    /// An ENC3 header whose plaintext length does not fit in `Int`.
    func testStagingMalformedENC3FailsWithoutCrash() async throws {
        var bytes = Data(SeekableEncryptedHeader.magic)
        bytes.appendLE(SeekableEncryptedHeader.version)
        bytes.appendLE(UInt16(0))
        bytes.appendLE(UInt32(1))
        bytes.appendLE(UInt64.max)
        bytes.appendLE(UInt32(1))
        bytes.appendLE(UInt32(0))
        bytes.append(Data(count: SeekableEncryptedHeader.fixedSize - bytes.count))
        let original = directory.appendingPathComponent("malformed.encvideo")
        try bytes.write(to: original)
        let stager = OpenedMediaStager(keyManager: keyManager(holding: [keyA], current: keyA),
                                       securityScope: RecordingSecurityScope(),
                                       scratchRoot: scratchRoot)

        await XCTAssertThrowsErrorAsync(try await stager.stage(original)) { error in
            XCTAssertEqual(error as? OpenedMediaError, .unreadable)
        }
        XCTAssertEqual(scratchContents(), [])
    }

    func testOtherFileTypesAreRefusedWithoutTouchingTheFile() async throws {
        let scope = RecordingSecurityScope()
        let stager = OpenedMediaStager(keyManager: keyManager(holding: [keyA], current: keyA),
                                       securityScope: scope,
                                       scratchRoot: scratchRoot)

        await XCTAssertThrowsErrorAsync(try await stager.stage(directory.appendingPathComponent("a.jpg"))) { error in
            XCTAssertEqual(error as? OpenedMediaError, .notEncryptedMedia)
        }
        XCTAssertEqual(scope.events, [])
    }

    func testFileNotDownloadedIsNotReadAndAccessIsStillReleased() async throws {
        let original = try await encryptedFile(with: keyA)
        let scope = RecordingSecurityScope()
        let stager = OpenedMediaStager(keyManager: keyManager(holding: [keyA], current: keyA),
                                       securityScope: scope,
                                       scratchRoot: scratchRoot,
                                       copyItem: { _, _ in XCTFail("an undownloaded file is not read") })

        try await UndownloadedFiles.$needsDownload.withValue({ _ in true }) {
            await XCTAssertThrowsErrorAsync(try await stager.stage(original)) { error in
                XCTAssertEqual(error as? OpenedMediaError, .notDownloaded)
            }
        }
        XCTAssertEqual(scope.events, ["start", "stop"])
        XCTAssertEqual(scratchContents(), [])
    }

    func testAccessThatWasNotGrantedIsNotStopped() async throws {
        let original = try await encryptedFile(with: keyA)
        let scope = RecordingSecurityScope()
        scope.grants = false
        let opened = try await OpenedMediaStager(keyManager: keyManager(holding: [keyA], current: keyA),
                                                 securityScope: scope,
                                                 scratchRoot: scratchRoot).stage(original)
        opened.discard()

        XCTAssertEqual(scope.events, ["start"], "a URL that is not security scoped needs no stop")
    }

    func testRemoveLeftoversDeletesTheScratchRoot() throws {
        try FileManager.default.createDirectory(at: scratchRoot.appendingPathComponent("x"), withIntermediateDirectories: true)
        XCTAssertTrue(OpenedMediaStager.removeLeftovers(in: scratchRoot))
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratchRoot.path))
    }
}
