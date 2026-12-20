//
//  UndownloadedFileReadTests.swift
//  EncameraCoreTests
//
//  No bounded probe of an encrypted file opens one whose bytes are not on this
//  device. On macOS and iOS 27 an evicted iCloud Drive file keeps its real name,
//  and a read of it waits on the download. Each test stands a local file in for
//  an evicted one through `UndownloadedFiles.needsDownload`, checks that the
//  probe answers "unknown" without opening it, and checks the same probe does
//  open the file once it is reported downloaded.
//

import XCTest
@testable import EncameraCore

/// Collects values from `@Sendable` closures.
private final class OpenedFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(url)
    }

    var values: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class UndownloadedFileReadTests: XCTestCase {

    private var tempDirectory: URL!
    private let key = PrivateKey(keyBytes: Array(repeating: 0x42, count: 32),
                                 creationDate: Date(timeIntervalSince1970: 0))
    private let plaintext = Data((0..<50000).map { UInt8($0 % 251) })

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UndownloadedFileReadTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDirectory)
    }

    // MARK: - Helpers

    /// A V2 photo encrypted under `key`, carrying `key`'s stamp.
    private func encryptedPhoto(named name: String = "photo") async throws -> URL {
        let cleartext = CleartextMedia(source: plaintext, mediaType: .photo, id: name)
        let url = tempDirectory.appendingPathComponent("\(name).\(MediaType.photo.encryptedFileExtension)")
        _ = try await SecretFileHandlerV2(keyBytes: key.keyBytes, source: cleartext, targetURL: url)
            .encryptWithMetadata(EncryptedFileMetadata())
        KeyStampSlot.writeStamp(key.stampPrefix, url: url)
        return url
    }

    private func keyManager() -> DemoKeyManager {
        let manager = DemoKeyManager(keys: [key])
        manager.currentKey = key
        return manager
    }

    /// Runs `body` with every file reported as needing download (`evicted`) or as
    /// downloaded, and returns what it returned with every file a probe opened.
    private func run<T>(evicted: Bool, _ body: () async throws -> T) async rethrows -> (T, [URL]) {
        let opened = OpenedFiles()
        let result = try await UndownloadedFiles.$needsDownload.withValue({ _ in evicted }) {
            try await UndownloadedFiles.$onFileOpened.withValue({ opened.append($0) }) {
                try await body()
            }
        }
        return (result, opened.values)
    }

    // MARK: - Key discovery (FirstBlockProbe)

    /// A file that needs download is not opened, and is never reported as
    /// missing a key.
    func testKeyDiscoverySkipsFilesNeedingDownload() async throws {
        let url = try await encryptedPhoto()
        let manager = keyManager()

        let (evicted, openedEvicted) = await run(evicted: true) {
            await KeyDiscovery.discoverKeyOutcome(for: url, keyManager: manager, storedKeysSnapshot: [key])
        }
        XCTAssertEqual(evicted, .unreadable, "not tested, and never .noKnownKey")
        XCTAssertEqual(openedEvicted, [])

        let (downloaded, openedDownloaded) = await run(evicted: false) {
            await KeyDiscovery.discoverKeyOutcome(for: url, keyManager: manager, storedKeysSnapshot: [key])
        }
        XCTAssertEqual(downloaded, .resolved(KeyDiscoveryResult(key: key, stampMatched: true)))
        XCTAssertEqual(openedDownloaded, [url])
    }

    func testFirstBlockProofSkipsFilesNeedingDownload() async throws {
        let url = try await encryptedPhoto()

        let (evicted, openedEvicted) = await run(evicted: true) {
            await KeyDiscovery.proveFirstBlockReadingStamp(of: url, with: key)
        }
        XCTAssertEqual(evicted.outcome, .indeterminate, "the key was never tested, so it is not disproved")
        XCTAssertNil(evicted.stamp)
        XCTAssertEqual(openedEvicted, [])

        let (downloaded, openedDownloaded) = await run(evicted: false) {
            await KeyDiscovery.proveFirstBlockReadingStamp(of: url, with: key)
        }
        XCTAssertEqual(downloaded.outcome, .proved)
        XCTAssertEqual(downloaded.stamp, key.stampPrefix)
        XCTAssertEqual(openedDownloaded, [url])
    }

    // MARK: - KeyStampSlot.readStamp

    func testKeyStampReadSkipsFilesNeedingDownload() async throws {
        let url = try await encryptedPhoto()

        let (evicted, openedEvicted) = await run(evicted: true) {
            (KeyStampSlot.readStamp(url: url), KeyFingerprintDisplay.label(for: url), KeyStampSlot.stampOffset(for: url))
        }
        XCTAssertNil(evicted.0)
        XCTAssertNil(evicted.1)
        XCTAssertNil(evicted.2)
        XCTAssertEqual(openedEvicted, [])

        let (downloaded, openedDownloaded) = await run(evicted: false) { KeyStampSlot.readStamp(url: url) }
        XCTAssertEqual(downloaded, key.stampPrefix)
        XCTAssertEqual(openedDownloaded, [url])
    }

    // MARK: - EncryptedFormatVersion.sniff

    func testFormatSniffSkipsFilesNeedingDownload() async throws {
        let url = try await encryptedPhoto()

        let (evicted, openedEvicted) = await run(evicted: true) { EncryptedFormatVersion.sniff(fileURL: url) }
        XCTAssertNil(evicted, "an unknown format, not a guess")
        XCTAssertEqual(openedEvicted, [])

        let (downloaded, openedDownloaded) = await run(evicted: false) { EncryptedFormatVersion.sniff(fileURL: url) }
        XCTAssertEqual(downloaded, .v2)
        XCTAssertEqual(openedDownloaded, [url])
    }

    // MARK: - FileFingerprint.describe (diagnostic logs)

    func testFileFingerprintSkipsFilesNeedingDownload() async throws {
        let url = try await encryptedPhoto()

        let (evicted, openedEvicted) = await run(evicted: true) { FileFingerprint.describe(url) }
        XCTAssertTrue(evicted.contains("needsDownload=true"), evicted)
        XCTAssertFalse(evicted.contains("magic="), evicted)
        XCTAssertEqual(openedEvicted, [])

        let (downloaded, openedDownloaded) = await run(evicted: false) { FileFingerprint.describe(url) }
        XCTAssertTrue(downloaded.contains("magic="), downloaded)
        XCTAssertEqual(openedDownloaded, [url])
    }

    // MARK: - DuplicateMediaUtil content hash

    /// A file that needs download joins no duplicate group, so a merge can never
    /// delete it on the strength of a hash nobody computed.
    func testDuplicateContentHashSkipsFilesNeedingDownload() async throws {
        let first = try await encryptedPhoto(named: "first")
        let second = try await encryptedPhoto(named: "second")
        let items = [first, second].map { url in
            MediaWithMetadata(media: EncryptedMedia(source: .url(url), mediaType: .photo,
                                                    id: url.deletingPathExtension().lastPathComponent),
                              metadata: nil, dateTaken: nil, dateEncrypted: nil, mediaSubtype: [])
        }

        let (evicted, openedEvicted) = await run(evicted: true) {
            await DuplicateMediaUtil.findDuplicatesByContentHash(in: items, keyBytes: key.keyBytes)
        }
        XCTAssertEqual(evicted.count, 0)
        XCTAssertEqual(openedEvicted, [])

        let (downloaded, openedDownloaded) = await run(evicted: false) {
            await DuplicateMediaUtil.findDuplicatesByContentHash(in: items, keyBytes: key.keyBytes)
        }
        XCTAssertEqual(downloaded.count, 1, "the same plaintext under one key hashes alike")
        XCTAssertEqual(Set(openedDownloaded), [first, second])
    }

    // MARK: - DiskFileAccess open (resolveKey)

    /// An open that reaches key resolution with a file that needs download fails
    /// as not downloaded: not a missing key, not damaged bytes, nothing read.
    func testOpeningMediaSkipsFilesNeedingDownload() async throws {
        let album = Album(name: "undownloaded-open-\(UUID().uuidString.prefix(8))",
                          storageOption: .local, creationDate: Date(), key: key)
        let model = album.storageOption.modelForType.init(album: album)
        try model.initializeDirectories()
        let mediaID = "undownloaded-open-\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: model.baseURL)
            try? FileManager.default.removeItem(at: model.previewURLForMedia(withID: mediaID))
            DiskFileAccess.removeCachedPreview(forMediaID: mediaID)
        }
        let access = DiskFileAccess()
        await access.configure(for: album, albumManager: AlbumManager(keyManager: keyManager()))
        let cleartext = CleartextMedia(source: .data(TestImageData.png()), mediaType: .photo, id: mediaID)
        let savedMedia = try await access.save(media: cleartext, progress: { _ in })
        let saved = try XCTUnwrap(savedMedia)
        guard case .url(let url) = saved.source else { return XCTFail("saved media has no file") }

        let (evicted, openedEvicted) = await run(evicted: true) { () -> Error? in
            do {
                _ = try await access.loadMediaInMemory(media: saved, progress: { _ in })
                return nil
            } catch {
                return error
            }
        }
        guard case FileAccessError.iCloudFileNotDownloaded = try XCTUnwrap(evicted) else {
            return XCTFail("expected iCloudFileNotDownloaded, got \(String(describing: evicted))")
        }
        XCTAssertEqual(openedEvicted, [])

        let (downloaded, openedDownloaded) = try await run(evicted: false) {
            try await access.loadMediaInMemory(media: saved, progress: { _ in })
        }
        XCTAssertEqual(downloaded.mediaType, .photo)
        XCTAssertEqual(openedDownloaded.map(\.standardizedFileURL), [url.standardizedFileURL])
    }

    // MARK: - CloudKitKeyStamp.proveKey (uploads)

    /// The upload proof reports a file that needs download as not downloaded,
    /// never as a missing key or unreadable bytes.
    func testUploadKeyProofSkipsFilesNeedingDownload() async throws {
        let url = try await encryptedPhoto()
        let manager = keyManager()

        let (evicted, openedEvicted) = await run(evicted: true) { () -> Error? in
            do {
                _ = try await CloudKitKeyStamp.proveKey(forCiphertextAt: url, keyManager: manager,
                                                        storedKeysSnapshot: [key])
                return nil
            } catch {
                return error
            }
        }
        let error = try XCTUnwrap(evicted)
        XCTAssertNil(error as? CloudKitKeyStamp.Failure, "neither missingKey nor unreadable")
        guard case FileAccessError.iCloudFileNotDownloaded = error else {
            return XCTFail("expected iCloudFileNotDownloaded, got \(error)")
        }
        XCTAssertEqual(openedEvicted, [])

        let (downloaded, openedDownloaded) = try await run(evicted: false) {
            try await CloudKitKeyStamp.proveKey(forCiphertextAt: url, keyManager: manager, storedKeysSnapshot: [key])
        }
        XCTAssertEqual(downloaded.key, key)
        XCTAssertEqual(openedDownloaded, [url])
    }

    // MARK: - ICloudDriveAlbumMarkerFile.resolveConflict (coordinated read)

    /// The coordinated write that resolves a marker conflict compares the current
    /// bytes first; with the marker evicted it touches nothing.
    func testMarkerConflictResolutionSkipsFilesNeedingDownload() throws {
        let current = ICloudDriveAlbumMarkerFile(albumID: UUID().uuidString)
        let kept = ICloudDriveAlbumMarkerFile(albumID: UUID().uuidString)
        try current.write(toAlbumDirectory: tempDirectory)
        let url = ICloudDriveAlbumMarkerFile.url(inAlbumDirectory: tempDirectory)
        let before = try Data(contentsOf: url)

        ICloudPlaceholderName.testEvictedURLs = [url.standardizedFileURL]
        defer { ICloudPlaceholderName.testEvictedURLs = nil }
        XCTAssertThrowsError(try ICloudDriveAlbumMarkerFile.resolveConflict(at: url, keeping: kept))
        XCTAssertEqual(try Data(contentsOf: url), before, "an evicted marker is left as it is")

        ICloudPlaceholderName.testEvictedURLs = nil
        try ICloudDriveAlbumMarkerFile.resolveConflict(at: url, keeping: kept)
        XCTAssertEqual(ICloudDriveAlbumMarkerFile.decode(try Data(contentsOf: url)), kept)
    }
}
