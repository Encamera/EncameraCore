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

/// A key library that can't be read, as when the vault has just locked.
private final class UnreadableKeyManager: DemoKeyManager {
    override func storedKeys() throws -> [PrivateKey] { throw KeyManagerError.notAuthenticated }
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

    /// Both video formats: ENC2, and the chunked ENC3 that long videos use.
    func testVideoOpenedByANonCurrentLibraryKeyDecrypts() async throws {
        let enc2 = directory.appendingPathComponent("Short.encvideo")
        _ = try await SecretFileHandlerV2(keyBytes: keyB.keyBytes,
                                          source: CleartextMedia(source: plaintext, mediaType: .video, id: "short"),
                                          targetURL: enc2)
            .encryptWithMetadata(EncryptedFileMetadata())
        let source = directory.appendingPathComponent("source.mov")
        try plaintext.write(to: source)
        let enc3 = directory.appendingPathComponent("Long.encvideo")
        _ = try SeekableEncryptedWriter(keyBytes: keyB.keyBytes, chunkSize: 1_000)
            .encrypt(source: source, destination: enc3, metadata: nil)
        XCTAssertFalse(SeekableEncryptedHeader.isSeekableFormat(fileURL: enc2))
        XCTAssertTrue(SeekableEncryptedHeader.isSeekableFormat(fileURL: enc3))

        let manager = keyManager(holding: [keyA, keyB], current: keyA)
        let fileAccess = InteractableMediaFileAccess(readingOpenedFilesWith: manager)
        for original in [enc2, enc3] {
            let opened = try await OpenedMediaStager(keyManager: manager,
                                                     securityScope: RecordingSecurityScope(),
                                                     scratchRoot: scratchRoot).stage(original)
            defer { opened.discard() }
            XCTAssertEqual(opened.media.mediaType, .video)

            let urls = try await fileAccess.loadMediaToURLs(media: opened.media, progress: { _ in })

            XCTAssertEqual(try urls.map { try Data(contentsOf: $0) }, [plaintext], original.lastPathComponent)
        }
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

    func testUnreadableKeyLibraryIsNotReportedAsNoKnownKey() async throws {
        let original = try await encryptedFile(with: keyB)
        let manager = UnreadableKeyManager(keys: [keyB])
        manager.currentKey = keyA
        let stager = OpenedMediaStager(keyManager: manager, securityScope: RecordingSecurityScope(), scratchRoot: scratchRoot)

        await XCTAssertThrowsErrorAsync(try await stager.stage(original)) { error in
            XCTAssertEqual(error as? OpenedMediaError, .couldNotRead)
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

    func testUndownloadedFileIsNotCoordinated() async throws {
        let original = try await encryptedFile(with: keyA)
        let stager = OpenedMediaStager(keyManager: keyManager(holding: [keyA], current: keyA),
                                       securityScope: RecordingSecurityScope(),
                                       scratchRoot: scratchRoot,
                                       coordinateRead: { _, _ in XCTFail("coordinating would wait for the download") })

        try await UndownloadedFiles.$needsDownload.withValue({ _ in true }) {
            await XCTAssertThrowsErrorAsync(try await stager.stage(original)) { error in
                XCTAssertEqual(error as? OpenedMediaError, .notDownloaded)
            }
        }
    }

    /// The copy is read from the URL the coordinator hands over, inside the
    /// security scope.
    func testCopyReadsTheCoordinatedURLInsideTheScope() async throws {
        let original = try await encryptedFile(with: keyA)
        let moved = try await encryptedFile(with: keyA, named: "Moved.encimage")
        let scope = RecordingSecurityScope()
        var copied: [URL] = []
        let opened = try await OpenedMediaStager(keyManager: keyManager(holding: [keyA], current: keyA),
                                                 securityScope: scope,
                                                 scratchRoot: scratchRoot,
                                                 coordinateRead: { _, read in
                                                     scope.events.append("coordinate")
                                                     try read(moved)
                                                 },
                                                 copyItem: {
                                                     copied.append($0)
                                                     try FileManager.default.copyItem(at: $0, to: $1)
                                                 }).stage(original)
        opened.discard()

        XCTAssertEqual(scope.events, ["start", "coordinate", "stop"])
        XCTAssertEqual(copied, [moved])
    }

    func testCoordinatorFailureIsReportedAndReleasesAccess() async throws {
        let original = try await encryptedFile(with: keyA)
        let scope = RecordingSecurityScope()
        let stager = OpenedMediaStager(keyManager: keyManager(holding: [keyA], current: keyA),
                                       securityScope: scope,
                                       scratchRoot: scratchRoot,
                                       coordinateRead: { _, _ in throw CocoaError(.fileReadUnknown) })

        await XCTAssertThrowsErrorAsync(try await stager.stage(original)) { error in
            XCTAssertEqual(error as? OpenedMediaError, .couldNotRead)
        }
        XCTAssertEqual(scope.events, ["start", "stop"])
        XCTAssertEqual(scratchContents(), [])
    }

    // MARK: - Documents/Inbox

    private func makeFolder(_ name: String) throws -> URL {
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func inboxStager(_ inbox: URL, holding key: PrivateKey) -> OpenedMediaStager {
        OpenedMediaStager(keyManager: keyManager(holding: [key], current: key),
                          securityScope: RecordingSecurityScope(),
                          scratchRoot: scratchRoot,
                          inboxDirectory: inbox)
    }

    /// Staging leaves the Inbox copy, since a lock can mean staging it again.
    func testInboxCopyIsDeletedAfterStaging() async throws {
        let inbox = try makeFolder("Inbox")
        let copy = try await encryptedFile(with: keyA, named: "Inbox/Mailed.encimage")
        let stager = inboxStager(inbox, holding: keyA)

        let opened = try await stager.stage(copy)
        defer { opened.discard() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        stager.removeInboxCopy(copy)

        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: opened.scratchDirectory.path), "the viewer's copy stays")
    }

    func testInboxCopyIsDeletedWhenNoKeyOpensIt() async throws {
        let inbox = try makeFolder("Inbox")
        let copy = try await encryptedFile(with: keyB, named: "Inbox/Mailed.encimage")
        let stager = inboxStager(inbox, holding: keyA)

        await XCTAssertThrowsErrorAsync(try await stager.stage(copy)) { error in
            XCTAssertEqual(error as? OpenedMediaError, .noKnownKey)
        }
        stager.removeInboxCopy(copy)

        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    func testOriginalOutsideTheInboxIsNeverDeleted() async throws {
        let inbox = try makeFolder("Inbox")
        _ = try makeFolder("Inbox-old")
        let originals = [
            try await encryptedFile(with: keyA, named: "Desktop.encimage"),
            try await encryptedFile(with: keyA, named: "Inbox-old/Sibling.encimage")
        ]
        let throughParent = inbox.appendingPathComponent("../Desktop.encimage")
        let stager = inboxStager(inbox, holding: keyA)

        for original in originals + [throughParent, inbox] {
            stager.removeInboxCopy(original)
        }

        for original in originals {
            XCTAssertTrue(FileManager.default.fileExists(atPath: original.path), original.lastPathComponent)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.path))
    }

    func testStaleInboxFilesAreRemovedAndRecentOnesKept() async throws {
        let inbox = try makeFolder("Inbox")
        let copy = try await encryptedFile(with: keyA, named: "Inbox/Mailed.ENCIMAGE")
        let other = inbox.appendingPathComponent("notes.txt")
        try Data("notes".utf8).write(to: other)
        // A copy can keep the dates of an original from long ago.
        let longAgo = Date(timeIntervalSince1970: 0)
        try FileManager.default.setAttributes([.modificationDate: longAgo, .creationDate: longAgo], ofItemAtPath: copy.path)

        XCTAssertEqual(OpenedMediaStager.removeStaleInboxCopies(in: inbox), 0, "it only just arrived")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))

        let twoDaysLater = Date().addingTimeInterval(2 * 24 * 60 * 60)
        XCTAssertEqual(OpenedMediaStager.removeStaleInboxCopies(in: inbox, now: twoDaysLater), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "only Encamera files are removed")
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
