//
//  PlaintextScratchLocationTests.swift
//  EncameraCoreTests
//
//  Spotlight indexes app containers on a Mac, tmp and Group Containers
//  included, and skips any folder whose name ends in `.noindex`. Every directory
//  that holds decrypted bytes has to sit under one.
//

import XCTest
@testable import EncameraCore

final class PlaintextScratchLocationTests: XCTestCase {

    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlaintextScratchLocationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    func testEveryPlaintextDirectoryIsUnderNoindex() throws {
        let reencryptScratch = try MigrationReencryptScratch.makeDirectory()
        defer { MigrationReencryptScratch.release(reencryptScratch) }
        let groupContainer = scratch.appendingPathComponent("group", isDirectory: true)
        let staging = try XCTUnwrap(AppGroupFileAccess(groupContainerURL: groupContainer).importDirectoryURL)

        let directories: [(String, URL)] = [
            ("tempMediaDirectory", .tempMediaDirectory),
            ("tempExportDirectory", .tempExportDirectory),
            ("tempRecordingDirectory", .tempRecordingDirectory),
            ("tempOpenedFileDirectory", .tempOpenedFileDirectory),
            ("tempDropImportDirectory", .tempDropImportDirectory),
            ("MigrationReencryptScratch", reencryptScratch),
            ("AppGroupFileAccess.importDirectoryURL", staging),
            ("AppGroupFileAccess.importDirectoryURL(inGroupContainer:)",
             AppGroupFileAccess.importDirectoryURL(inGroupContainer: groupContainer)),
        ]
        for (name, url) in directories {
            XCTAssertTrue(hasNoindexAncestor(url), "\(name) is not under a .noindex directory: \(url.path)")
        }
        XCTAssertEqual(URL.plaintextScratchRoot.deletingLastPathComponent().standardizedFileURL.path,
                       URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.path,
                       "the scratch root sits directly in tmp")
    }

    func testShareStagingIsExcludedFromBackup() throws {
        let groupContainer = scratch.appendingPathComponent("group", isDirectory: true)

        let staging = try XCTUnwrap(AppGroupFileAccess(groupContainerURL: groupContainer).importDirectoryURL)

        XCTAssertEqual(staging.lastPathComponent, "ImportImages.noindex")
        let values = try staging.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testCleanupRemovesLegacyRoots() throws {
        let tmp = scratch.appendingPathComponent("tmp", isDirectory: true)
        let legacyDecrypted = try seed(tmp.appendingPathComponent("decrypted/photo.jpeg"))
        let legacyExports = try seed(tmp.appendingPathComponent("exports/album.zip"))
        let legacyRecordings = try seed(tmp.appendingPathComponent("recordings/clip.mov"))
        let legacyReencrypt = try seed(tmp.appendingPathComponent(
            "\(MigrationReencryptScratch.directoryPrefix)\(UUID().uuidString)/video.plain"))
        let legacyEdit = try seed(tmp.appendingPathComponent("\(UUID().uuidString).jpg"))
        let unrelated = try seed(tmp.appendingPathComponent("ckassets/\(UUID().uuidString)"))
        let unrelatedFile = try seed(tmp.appendingPathComponent("notes.jpg"))

        let groupContainer = scratch.appendingPathComponent("group", isDirectory: true)
        let legacyStaging = groupContainer.appendingPathComponent("ImportImages", isDirectory: true)
        let pending = try seed(legacyStaging.appendingPathComponent("pending.jpeg"))
        let sharedAt = Date(timeIntervalSinceNow: -3600)
        try FileManager.default.setAttributes([.modificationDate: sharedAt], ofItemAtPath: pending.path)

        XCTAssertEqual(TempFileAccess.removeLegacyPlaintextLocations(in: tmp), 5)
        let fileAccess = AppGroupFileAccess(groupContainerURL: groupContainer)

        for gone in [legacyDecrypted, legacyExports, legacyRecordings, legacyReencrypt] {
            XCTAssertFalse(exists(gone.deletingLastPathComponent()), "\(gone.deletingLastPathComponent().lastPathComponent) survived")
        }
        XCTAssertFalse(exists(legacyEdit))
        XCTAssertTrue(exists(unrelated), "ciphertext locations stay where they are")
        XCTAssertTrue(exists(unrelatedFile), "only UUID-named edit output is swept")
        XCTAssertFalse(exists(legacyStaging), "the old ImportImages directory survived")

        // A pending import is moved, never dropped, and keeps its staged time.
        let moved = try XCTUnwrap(fileAccess.pendingMediaURLs().first)
        XCTAssertEqual(fileAccess.pendingMediaURLs().map(\.lastPathComponent), ["pending.jpeg"])
        XCTAssertEqual(moved.deletingLastPathComponent().lastPathComponent, "ImportImages.noindex")
        let stagedAt = try XCTUnwrap(moved.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        XCTAssertEqual(stagedAt.timeIntervalSince1970, sharedAt.timeIntervalSince1970, accuracy: 1)
    }

    func testCleanupRemovesPickerInbox() throws {
        let tmp = scratch.appendingPathComponent("tmp", isDirectory: true)
        let iosInbox = try seed(tmp.appendingPathComponent("com.encamera.Encamera-Inbox/picked.heic"))
        let otherInbox = try seed(tmp.appendingPathComponent("com.example.other-Inbox/clip.mov"))
        let emptyInbox = tmp.appendingPathComponent("empty-Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyInbox, withIntermediateDirectories: true)
        let nestedInbox = try seed(tmp.appendingPathComponent("ckassets/nested-Inbox/asset"))
        let fileNamedLikeInbox = try seed(tmp.appendingPathComponent("notes-Inbox"))
        let scratchRoot = try seed(tmp.appendingPathComponent("Encamera.noindex/decrypted/photo.jpeg"))

        XCTAssertEqual(TempFileAccess.removePickerInboxes(in: tmp), 3)

        XCTAssertFalse(exists(iosInbox.deletingLastPathComponent()), "the iOS tmp/<bundle-id>-Inbox survived")
        XCTAssertFalse(exists(otherInbox.deletingLastPathComponent()), "another -Inbox directory in tmp survived")
        XCTAssertFalse(exists(emptyInbox))
        XCTAssertTrue(exists(nestedInbox), "only directories directly in tmp are swept")
        XCTAssertTrue(exists(fileNamedLikeInbox), "a file is not a picker inbox")
        XCTAssertTrue(exists(scratchRoot))
        XCTAssertEqual(TempFileAccess.removePickerInboxes(in: tmp), 0, "a second sweep finds nothing")
    }

    @MainActor
    func testOnlyTheLaunchCleanupRemovesDropCopies() throws {
        let dropped = URL.tempDropImportDirectory.appendingPathComponent("\(UUID().uuidString).jpeg")
        try FileManager.default.createDirectory(at: URL.tempDropImportDirectory, withIntermediateDirectories: true)
        try Data([0xFF, 0xD8]).write(to: dropped)
        defer { try? FileManager.default.removeItem(at: dropped) }

        TempFileAccess.cleanupTemporaryFiles()
        XCTAssertTrue(exists(dropped), "a later cleanup leaves copies a Retry drawer may hold")

        TempFileAccess.cleanupTemporaryFiles(includingPickerInboxes: true)
        XCTAssertFalse(exists(dropped), "the launch cleanup removes drop copies left by an unfinished import")
    }

    /// The launch cleanup deletes nothing an import run may still read, and
    /// never touches the copies the import journal resumes from.
    @MainActor
    func testLaunchCleanupSkipsDuringActiveImportRun() async throws {
        let decrypted = try seed(URL.tempMediaDirectory.appendingPathComponent("\(UUID().uuidString).jpeg"))
        let dropped = try seed(URL.tempDropImportDirectory.appendingPathComponent("\(UUID().uuidString).mov"))
        let inboxDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("PlaintextScratchLocationTests-\(UUID().uuidString)\(TempFileAccess.pickerInboxSuffix)",
                                    isDirectory: true)
        let inbox = try seed(inboxDirectory.appendingPathComponent("picked.mov"))
        // The journal at its real location, where a Files or drop import
        // stages each file it may resume.
        let journal = ImportJournal()
        let jobId = "PlaintextScratchLocationTests-\(UUID().uuidString)"
        let relativePath = try await journal.stage(fileAt: try seed(scratch.appendingPathComponent("clip.mov")),
                                                   jobId: jobId, as: "clip.mov")
        let item = ImportJobItem(index: 0, reference: .stagedFile(relativePath: relativePath, originalFilename: "clip.mov"),
                                 mediaId: UUID().uuidString)
        let stagedURL = await journal.stagedFileURL(for: item, jobId: jobId)
        let staged = try XCTUnwrap(stagedURL)
        defer {
            for url in [decrypted, dropped, inboxDirectory, staged.deletingLastPathComponent()] {
                try? FileManager.default.removeItem(at: url)
            }
        }
        XCTAssertFalse(staged.path.hasPrefix(URL.plaintextScratchRoot.standardizedFileURL.path),
                       "resumable copies are kept outside the scratch the launch cleanup clears")

        TempFileAccess.activeImportRuns += 1
        TempFileAccess.cleanupTemporaryFiles(includingPickerInboxes: true)
        TempFileAccess.activeImportRuns -= 1

        XCTAssertTrue(exists(decrypted), "decrypted scratch stays while an import runs")
        XCTAssertTrue(exists(dropped), "drop copies stay while an import may be reading them")
        XCTAssertTrue(exists(inbox), "Files picker copies stay while an import may be reading them")
        XCTAssertTrue(exists(staged), "the journal's staged copy stays for resume")

        TempFileAccess.removeLegacyPlaintextLocations()
        TempFileAccess.cleanupTemporaryFiles(includingPickerInboxes: true)

        XCTAssertFalse(exists(dropped), "with no import running the launch cleanup removes drop copies")
        XCTAssertFalse(exists(inbox), "and the Files picker's copies")
        XCTAssertTrue(exists(staged), "the launch sweeps never touch the journal's staged copies")
    }

    func testLegacyStagedMediaWithAClashingNameIsKeptUnderANewName() throws {
        let groupContainer = scratch.appendingPathComponent("group", isDirectory: true)
        let existing = try seed(AppGroupFileAccess.importDirectoryURL(inGroupContainer: groupContainer)
            .appendingPathComponent("same.jpeg"))
        _ = try seed(groupContainer.appendingPathComponent("ImportImages/same.jpeg"))

        let fileAccess = AppGroupFileAccess(groupContainerURL: groupContainer)

        XCTAssertTrue(exists(existing))
        XCTAssertEqual(fileAccess.pendingMediaCount(), 2, "both files are still pending")
        XCTAssertFalse(exists(groupContainer.appendingPathComponent("ImportImages")))
    }

    // MARK: - Helpers

    private func hasNoindexAncestor(_ url: URL) -> Bool {
        var current = url.standardizedFileURL
        while current.pathComponents.count > 1 {
            if current.lastPathComponent.hasSuffix(".noindex") { return true }
            current = current.deletingLastPathComponent()
        }
        return false
    }

    @discardableResult
    private func seed(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x2A, count: 32).write(to: url)
        return url
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }
}
