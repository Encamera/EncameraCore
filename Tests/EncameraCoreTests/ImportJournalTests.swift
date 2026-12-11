//
//  ImportJournalTests.swift
//  EncameraCoreTests
//

import XCTest
@testable import EncameraCore

final class ImportJournalTests: XCTestCase {

    private var baseDir: URL!

    override func setUpWithError() throws {
        baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImportJournalTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: baseDir)
    }

    private var journalURL: URL { baseDir.appendingPathComponent("journal.json") }

    private func stagedDir(_ jobId: String) -> URL {
        baseDir.appendingPathComponent("staged", isDirectory: true)
            .appendingPathComponent(jobId, isDirectory: true)
    }

    private func makeJob(id: String = UUID().uuidString,
                         createdAt: Date = Date(timeIntervalSinceReferenceDate: 700_000_000),
                         states: [ImportJobItem.State] = [.pending, .pending]) -> ImportJob {
        let items = states.enumerated().map { offset, state in
            ImportJobItem(index: offset,
                          reference: .photoAsset(localIdentifier: "asset-\(offset)"),
                          mediaId: "media-\(offset)",
                          state: state)
        }
        return ImportJob(jobId: id,
                         userBatchId: "batch-\(id)",
                         albumId: "album",
                         source: .photos,
                         createdAt: createdAt,
                         items: items)
    }

    /// Writes one staged file for `jobId` and returns its URL.
    private func writeStagedFile(jobId: String) throws -> URL {
        let dir = stagedDir(jobId)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("0000.mov")
        try Data("staged".utf8).write(to: file)
        return file
    }

    /// The committed fixture as shipped in the test bundle. The app-hosted Xcode
    /// target flattens `Fixtures/` to the bundle root; `swift test` copies the
    /// folder into the test target's `Bundle.module`.
    private func fixtureData(_ name: String) throws -> Data {
        let testBundle = Bundle(for: Self.self)
        let candidates = [
            testBundle.url(forResource: name, withExtension: "json"),
            testBundle.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"),
            Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")
        ]
        let url = try XCTUnwrap(candidates.compactMap { $0 }.first, "Missing fixture \(name).json")
        return try Data(contentsOf: url)
    }

    // MARK: - Tests

    func testRecordedJobSurvivesNewInstance() async throws {
        let job = makeJob(states: [.pending, .imported, .failed(reason: "boom")])
        try await ImportJournal(baseDir: baseDir).record(job)

        let reloaded = ImportJournal(baseDir: baseDir)
        let loaded = await reloaded.job(id: job.jobId)
        XCTAssertEqual(loaded, job)
        let unfinished = await reloaded.unfinishedJobs()
        XCTAssertEqual(unfinished, [job])
    }

    func testMarkImportedUpdatesOnlyThatItem() async throws {
        let job = makeJob(states: [.pending, .pending, .pending])
        let journal = ImportJournal(baseDir: baseDir)
        try await journal.record(job)

        try await journal.markImported(jobId: job.jobId, index: 1)

        let reloaded = await ImportJournal(baseDir: baseDir).job(id: job.jobId)
        XCTAssertEqual(reloaded?.items.map(\.state), [.pending, .imported, .pending])
        XCTAssertEqual(reloaded?.items.map(\.mediaId), job.items.map(\.mediaId))
    }

    func testJobWithNoPendingItemsIsNotUnfinished() async throws {
        let journal = ImportJournal(baseDir: baseDir)
        let job = makeJob(states: [.pending, .pending])
        try await journal.record(job)

        try await journal.markImported(jobId: job.jobId, index: 0)
        var unfinished = await journal.unfinishedJobs()
        XCTAssertEqual(unfinished.map(\.jobId), [job.jobId], "one item is still pending")

        try await journal.markFailed(jobId: job.jobId, index: 1, reason: "unreadable")
        unfinished = await journal.unfinishedJobs()
        XCTAssertTrue(unfinished.isEmpty)

        let stored = await ImportJournal(baseDir: baseDir).job(id: job.jobId)
        XCTAssertEqual(stored?.items.map(\.state), [.imported, .failed(reason: "unreadable")],
                       "a finished job stays in the journal until removed")
    }

    func testOneCorruptJobIsDroppedOthersSurvive() async throws {
        let first = makeJob(id: "job-a", createdAt: Date(timeIntervalSinceReferenceDate: 1))
        let second = makeJob(id: "job-b", createdAt: Date(timeIntervalSinceReferenceDate: 2))
        let journal = ImportJournal(baseDir: baseDir)
        try await journal.record(first)
        try await journal.record(second)

        // Corrupt job-a's first item state so that job alone fails to decode.
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journalURL)) as? [String: Any])
        var jobs = try XCTUnwrap(root["jobs"] as? [[String: Any]])
        let corruptIndex = try XCTUnwrap(jobs.firstIndex { $0["jobId"] as? String == "job-a" })
        var items = try XCTUnwrap(jobs[corruptIndex]["items"] as? [[String: Any]])
        items[0]["state"] = "not-a-state"
        jobs[corruptIndex]["items"] = items
        root["jobs"] = jobs
        try JSONSerialization.data(withJSONObject: root).write(to: journalURL)

        let reloaded = ImportJournal(baseDir: baseDir)
        let survivorA = await reloaded.job(id: "job-a")
        let survivorB = await reloaded.job(id: "job-b")
        XCTAssertNil(survivorA)
        XCTAssertEqual(survivorB, second)
        let unfinished = await reloaded.unfinishedJobs()
        XCTAssertEqual(unfinished, [second])

        // A partly lost journal keeps the dropped job's staged files.
        let staged = try writeStagedFile(jobId: "job-a")
        try await reloaded.remove(jobId: "job-a")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
    }

    func testUnreadableJournalLoadsEmptyAndRemoveKeepsStagedFiles() async throws {
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        let garbage = Data("{ this is not json".utf8)
        try garbage.write(to: journalURL)
        let staged = try writeStagedFile(jobId: "job-x")

        let journal = ImportJournal(baseDir: baseDir)
        let unfinished = await journal.unfinishedJobs()
        XCTAssertTrue(unfinished.isEmpty)

        try await journal.remove(jobId: "job-x")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path),
                      "staged files must survive while the journal is unreadable")
        XCTAssertEqual(try Data(contentsOf: journalURL), garbage,
                       "the unreadable journal is left as it was")
    }

    func testRemoveDeletesStagedFilesWhenJournalIsReadable() async throws {
        let job = makeJob(id: "job-r")
        let journal = ImportJournal(baseDir: baseDir)
        try await journal.record(job)
        let staged = try writeStagedFile(jobId: job.jobId)

        try await journal.remove(jobId: job.jobId)

        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().path))
        let reloaded = await ImportJournal(baseDir: baseDir).job(id: job.jobId)
        XCTAssertNil(reloaded)
    }

    func testWriteFailureThrowsAndKeepsCommittedStateAndStagedFiles() async throws {
        let job = makeJob(id: "job-w", states: [.pending, .pending])
        let journal = ImportJournal(baseDir: baseDir)
        try await journal.record(job)
        let staged = try writeStagedFile(jobId: job.jobId)

        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: baseDir.path)
        addTeardownBlock { [baseDir] in
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: baseDir!.path)
        }

        do {
            try await journal.record(makeJob(id: "job-new"))
            XCTFail("record must throw when the journal cannot be written")
        } catch {}
        let unrecorded = await journal.job(id: "job-new")
        XCTAssertNil(unrecorded)

        do {
            try await journal.markImported(jobId: job.jobId, index: 0)
            XCTFail("markImported must throw when the journal cannot be written")
        } catch {}
        let unchanged = await journal.job(id: job.jobId)
        XCTAssertEqual(unchanged, job)

        do {
            try await journal.remove(jobId: job.jobId)
            XCTFail("remove must throw when the journal cannot be written")
        } catch {}
        let kept = await journal.job(id: job.jobId)
        XCTAssertEqual(kept, job)
        XCTAssertTrue(fm.fileExists(atPath: staged.path),
                      "staged files must survive a failed journal write")
    }

    /// Pins the v1 on-disk format. The fixture was written by hand: do not
    /// regenerate it from the code under test. If this fails, the code changed the
    /// format — revert the code instead, or add a new versioned fixture and keep
    /// this one decoding.
    func testGoldenFixtureV1Decodes() async throws {
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        try fixtureData("import-journal-v1").write(to: journalURL)

        let journal = ImportJournal(baseDir: baseDir)

        let photosJob = ImportJob(
            jobId: "6F1C2A40-0B5E-4C1A-9C3D-1A2B3C4D5E01",
            userBatchId: "B7D0E9F1-2C3A-4B5C-8D6E-7F8091A2B302",
            albumId: "album-photos_local",
            source: .photos,
            createdAt: Date(timeIntervalSinceReferenceDate: 786_000_000),
            items: [
                ImportJobItem(index: 0,
                              reference: .photoAsset(localIdentifier: "AAAA1111-0000-0000-0000-000000000001/L0/001"),
                              mediaId: "media-p0",
                              state: .imported),
                ImportJobItem(index: 1,
                              reference: .photoAsset(localIdentifier: "AAAA1111-0000-0000-0000-000000000002/L0/001"),
                              mediaId: "media-p1",
                              state: .failed(reason: "asset unavailable")),
                ImportJobItem(index: 2,
                              reference: .photoAsset(localIdentifier: "AAAA1111-0000-0000-0000-000000000003/L0/001"),
                              mediaId: "media-p2",
                              state: .pending)
            ])
        let filesJob = ImportJob(
            jobId: "9A8B7C6D-5E4F-4A3B-8C2D-1E0F9A8B7C03",
            userBatchId: "C1D2E3F4-A5B6-4C7D-9E8F-0A1B2C3D4E04",
            albumId: "album-files_local",
            source: .files,
            createdAt: Date(timeIntervalSinceReferenceDate: 786_000_060.5),
            items: [
                ImportJobItem(index: 0,
                              reference: .stagedFile(relativePath: "staged/9A8B7C6D-5E4F-4A3B-8C2D-1E0F9A8B7C03/0000.mov",
                                                     originalFilename: "Holiday.mov"),
                              mediaId: "media-f0",
                              state: .pending),
                ImportJobItem(index: 1,
                              reference: .stagedFile(relativePath: "staged/9A8B7C6D-5E4F-4A3B-8C2D-1E0F9A8B7C03/0001.jpg",
                                                     originalFilename: nil),
                              mediaId: "media-f1",
                              state: .imported)
            ])

        let decodedPhotos = await journal.job(id: photosJob.jobId)
        let decodedFiles = await journal.job(id: filesJob.jobId)
        XCTAssertEqual(decodedPhotos, photosJob)
        XCTAssertEqual(decodedFiles, filesJob)
        let unfinished = await journal.unfinishedJobs()
        XCTAssertEqual(unfinished, [photosJob, filesJob])

        // The fixture decoded in full, so staged-file deletion is allowed.
        let staged = try writeStagedFile(jobId: filesJob.jobId)
        try await journal.remove(jobId: filesJob.jobId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }

    func testClearAllRemovesJournalAndStaging() async throws {
        let job = makeJob()
        let journal = ImportJournal(baseDir: baseDir)
        try await journal.record(job)
        _ = try writeStagedFile(jobId: job.jobId)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))

        try await journal.clearAll()

        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: baseDir.appendingPathComponent("staged").path))
        let unfinished = await journal.unfinishedJobs()
        XCTAssertTrue(unfinished.isEmpty)
        let reloaded = await ImportJournal(baseDir: baseDir).unfinishedJobs()
        XCTAssertTrue(reloaded.isEmpty)
    }

    // MARK: - Staging

    /// Writes a temporary source file outside the journal, as the picker copy would be.
    private func makeSourceFile(contents: String = "picked") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImportJournalTests-source-\(UUID().uuidString).mov")
        try Data(contents.utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func stagedJob(id: String, relativePath: String) -> ImportJob {
        ImportJob(jobId: id,
                  userBatchId: "batch-\(id)",
                  albumId: "album",
                  source: .files,
                  createdAt: Date(timeIntervalSinceReferenceDate: 700_000_000),
                  items: [ImportJobItem(index: 0,
                                        reference: .stagedFile(relativePath: relativePath,
                                                               originalFilename: "Holiday.mov"),
                                        mediaId: "media-0")])
    }

    func testStagedFileSurvivesNewInstance() async throws {
        let source = try makeSourceFile(contents: "holiday")
        let journal = ImportJournal(baseDir: baseDir)
        let relativePath = try await journal.stage(fileAt: source, jobId: "job-s", as: "0000.mov")
        XCTAssertEqual(relativePath, "staged/job-s/0000.mov")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path), "the source is moved, not copied")
        let job = stagedJob(id: "job-s", relativePath: relativePath)
        try await journal.record(job)

        let reloaded = ImportJournal(baseDir: baseDir)
        let maybeJob = await reloaded.job(id: "job-s")
        let storedJob = try XCTUnwrap(maybeJob)
        let maybeURL = await reloaded.stagedFileURL(for: storedJob.items[0], jobId: "job-s")
        let url = try XCTUnwrap(maybeURL)
        XCTAssertEqual(try Data(contentsOf: url), Data("holiday".utf8))

        try FileManager.default.removeItem(at: url)
        let missing = await reloaded.stagedFileURL(for: storedJob.items[0], jobId: "job-s")
        XCTAssertNil(missing, "a missing staged file resolves to nil")
    }

    func testRemoveStagedFileDeletesOnlyThatFileAndKeepsTheJob() async throws {
        let journal = ImportJournal(baseDir: baseDir)
        let relativePath = try await journal.stage(fileAt: try makeSourceFile(), jobId: "job-d", as: "0000.mov")
        let job = stagedJob(id: "job-d", relativePath: relativePath)
        try await journal.record(job)

        await journal.removeStagedFile(jobId: "job-d", index: 0)

        XCTAssertFalse(FileManager.default.fileExists(atPath: baseDir.appendingPathComponent(relativePath).path))
        let stored = await journal.job(id: "job-d")
        XCTAssertEqual(stored, job, "the job and its item stay")
    }

    func testStagingDirectoryIsExcludedFromBackup() async throws {
        let journal = ImportJournal(baseDir: baseDir)
        let dir = await journal.stagingDirectory(jobId: "job-b")

        XCTAssertEqual(dir.standardizedFileURL, stagedDir("job-b").standardizedFileURL)
        for url in [dir, dir.deletingLastPathComponent()] {
            let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey, .isDirectoryKey])
            XCTAssertEqual(values.isDirectory, true, url.path)
            XCTAssertEqual(values.isExcludedFromBackup, true, url.path)
        }
    }

    func testRemoveJobDeletesItsStagingFolder() async throws {
        let journal = ImportJournal(baseDir: baseDir)
        let relativePath = try await journal.stage(fileAt: try makeSourceFile(), jobId: "job-r", as: "0000.mov")
        try await journal.record(stagedJob(id: "job-r", relativePath: relativePath))
        let otherPath = try await journal.stage(fileAt: try makeSourceFile(), jobId: "job-o", as: "0000.mov")
        try await journal.record(stagedJob(id: "job-o", relativePath: otherPath))

        try await journal.remove(jobId: "job-r")

        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedDir("job-r").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: baseDir.appendingPathComponent(otherPath).path),
                      "another job's staged file is untouched")
    }

    func testSweepDeletesOnlyOrphanedStaging() async throws {
        let journal = ImportJournal(baseDir: baseDir)
        let claimedPath = try await journal.stage(fileAt: try makeSourceFile(), jobId: "job-claimed", as: "0000.mov")
        try await journal.record(stagedJob(id: "job-claimed", relativePath: claimedPath))
        _ = try await journal.stage(fileAt: try makeSourceFile(), jobId: "job-orphan", as: "0000.mov")

        await ImportJournal(baseDir: baseDir).sweepOrphanedStaging()

        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedDir("job-orphan").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: baseDir.appendingPathComponent(claimedPath).path))
    }

    func testSweepIsNoOpWhenJournalUnreadable() async throws {
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        try Data("{ this is not json".utf8).write(to: journalURL)
        let orphan = try writeStagedFile(jobId: "job-lost")

        await ImportJournal(baseDir: baseDir).sweepOrphanedStaging()

        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path),
                      "staged files must survive while the journal is unreadable")
    }

    /// A journal that exists but cannot be read (here a directory in its place,
    /// standing in for a file still protected before first unlock) is not an
    /// empty journal: staged files survive, and the next call reads it again.
    func testJournalReadFailureKeepsStagingAndRetriesLoad() async throws {
        try FileManager.default.createDirectory(at: journalURL, withIntermediateDirectories: true)
        let staged = try writeStagedFile(jobId: "job-a")

        let journal = ImportJournal(baseDir: baseDir)
        await journal.sweepOrphanedStaging()
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path),
                      "staged files must survive a journal read failure")

        try FileManager.default.removeItem(at: journalURL)
        try await ImportJournal(baseDir: baseDir).record(makeJob(id: "job-a"))

        let unfinished = await journal.unfinishedJobs()
        XCTAssertEqual(unfinished.map(\.jobId), ["job-a"], "the load is retried once the journal is readable")
        await journal.sweepOrphanedStaging()
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
    }
}
