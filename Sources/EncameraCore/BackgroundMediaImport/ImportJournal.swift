//
//  ImportJournal.swift
//  EncameraCore
//
//  Durable record of the imports this device has started, so an import the
//  system killed part-way through can be resumed on the next launch.
//
//  Each job lists every item the user picked, in order, with its state. A job is
//  unfinished while any item is still `pending`. The journal lives under
//  Application Support and is rewritten atomically after every change, so a kill
//  at any point leaves either the old or the new file, never a torn one.
//

import Foundation

/// One import the user started: the items they picked for one album.
public struct ImportJob: Codable, Sendable, Equatable {
    /// The `ImportTask.id` of the first run of this import.
    public let jobId: String
    /// Reused by every resumed run, so the resumed runs group with the first.
    public let userBatchId: String
    public let albumId: String
    public let source: ImportSource
    public let createdAt: Date
    public var items: [ImportJobItem]

    public init(jobId: String,
                userBatchId: String,
                albumId: String,
                source: ImportSource,
                createdAt: Date,
                items: [ImportJobItem]) {
        self.jobId = jobId
        self.userBatchId = userBatchId
        self.albumId = albumId
        self.source = source
        self.createdAt = createdAt
        self.items = items
    }

    /// True while any item is still `pending`.
    public var isUnfinished: Bool {
        items.contains { $0.state == .pending }
    }
}

/// One picked item of an `ImportJob`.
///
/// Persisted flat: `index`, `reference`, `mediaId`, `state` (a string) and, for a
/// failed item, `reason`.
public struct ImportJobItem: Codable, Sendable, Equatable {

    /// Where the item's original can be read from again.
    ///
    /// Persisted as an object with a `kind` key (`photoAsset` or `stagedFile`)
    /// beside the case's own keys.
    public enum Reference: Codable, Sendable, Equatable {
        /// A Photos library asset.
        case photoAsset(localIdentifier: String)
        /// A copy of the original held by the journal. `relativePath` is relative
        /// to the journal folder, never absolute: the app container path changes
        /// between installs.
        case stagedFile(relativePath: String, originalFilename: String?)

        private enum Kind: String, Codable {
            case photoAsset, stagedFile
        }

        private enum CodingKeys: String, CodingKey {
            case kind, localIdentifier, relativePath, originalFilename
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            switch try c.decode(Kind.self, forKey: .kind) {
            case .photoAsset:
                self = .photoAsset(localIdentifier: try c.decode(String.self, forKey: .localIdentifier))
            case .stagedFile:
                self = .stagedFile(relativePath: try c.decode(String.self, forKey: .relativePath),
                                   originalFilename: try c.decodeIfPresent(String.self, forKey: .originalFilename))
            }
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .photoAsset(let localIdentifier):
                try c.encode(Kind.photoAsset, forKey: .kind)
                try c.encode(localIdentifier, forKey: .localIdentifier)
            case .stagedFile(let relativePath, let originalFilename):
                try c.encode(Kind.stagedFile, forKey: .kind)
                try c.encode(relativePath, forKey: .relativePath)
                try c.encodeIfPresent(originalFilename, forKey: .originalFilename)
            }
        }
    }

    public enum State: Sendable, Equatable {
        case pending
        case imported
        case failed(reason: String)
    }

    public let index: Int
    public let reference: Reference
    public let mediaId: String
    public var state: State

    public init(index: Int, reference: Reference, mediaId: String, state: State = .pending) {
        self.index = index
        self.reference = reference
        self.mediaId = mediaId
        self.state = state
    }

    private enum StateName: String, Codable {
        case pending, imported, failed
    }

    private enum CodingKeys: String, CodingKey {
        case index, reference, mediaId, state, reason
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = try c.decode(Int.self, forKey: .index)
        reference = try c.decode(Reference.self, forKey: .reference)
        mediaId = try c.decode(String.self, forKey: .mediaId)
        switch try c.decode(StateName.self, forKey: .state) {
        case .pending:
            state = .pending
        case .imported:
            state = .imported
        case .failed:
            state = .failed(reason: try c.decodeIfPresent(String.self, forKey: .reason) ?? "")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(index, forKey: .index)
        try c.encode(reference, forKey: .reference)
        try c.encode(mediaId, forKey: .mediaId)
        switch state {
        case .pending:
            try c.encode(StateName.pending, forKey: .state)
        case .imported:
            try c.encode(StateName.imported, forKey: .state)
        case .failed(let reason):
            try c.encode(StateName.failed, forKey: .state)
            try c.encode(reason, forKey: .reason)
        }
    }
}

public enum ImportJournalError: Error, Equatable {
    /// A staged file name must be a single path component.
    case invalidStagedFileName(String)
}

public actor ImportJournal: DebugPrintable {

    /// One instance per process: the journal has a single on-disk copy, and two
    /// in-memory owners writing it from divergent snapshots would clobber each
    /// other — the same reasoning as `CloudKitUploadQueue.shared`.
    public static let shared = ImportJournal()

    /// The on-disk format version written in `journal.json`.
    static let formatVersion = 1
    static let stagedFolderName = "staged"

    private let baseDir: URL
    private var jobs: [String: ImportJob] = [:]
    private var loaded = false
    /// Set when the journal existed but could not be (fully) decoded. While true,
    /// `remove(jobId:)` leaves staged files in place: a job whose entry was lost
    /// may still need them.
    private var manifestUnreadable = false

    private var journalURL: URL { baseDir.appendingPathComponent("journal.json") }
    private var stagedRoot: URL { baseDir.appendingPathComponent(Self.stagedFolderName, isDirectory: true) }

    /// `~/Library/Application Support/ImportJournal/`.
    public static var defaultBaseDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("ImportJournal", isDirectory: true)
    }

    public init(baseDir: URL = ImportJournal.defaultBaseDir) {
        self.baseDir = baseDir
    }

    // MARK: - Persistence

    private struct JournalFile: Codable {
        let version: Int
        let jobs: [ImportJob]
    }

    /// Tolerates jobs that fail to decode individually, so one corrupt or
    /// schema-drifted job costs that job, not the whole journal.
    private struct LenientJournalFile: Decodable {
        let version: Int
        let jobs: [LenientJob]
    }

    private struct LenientJob: Decodable {
        let value: ImportJob?
        init(from decoder: Decoder) {
            value = try? ImportJob(from: decoder)
        }
    }

    /// Only a missing `journal.json` reads as an empty journal. Any other read
    /// failure (such as a file still protected before first unlock) marks the
    /// journal unreadable and leaves `loaded` false, so the next call reads it
    /// again. Jobs recorded in the meantime are kept over the disk copy.
    private func loadIfNeeded() {
        guard !loaded else { return }
        let data: Data
        do {
            data = try Data(contentsOf: journalURL)
        } catch where Self.isFileMissing(error) {
            loaded = true
            manifestUnreadable = false
            return
        } catch {
            manifestUnreadable = true
            printDebug("loadIfNeeded READ FAILED will retry — staged files are left in place raw=\(error)")
            return
        }
        loaded = true
        if let decoded = try? JSONDecoder().decode(JournalFile.self, from: data) {
            adoptLoadedJobs(decoded.jobs)
            manifestUnreadable = false
            printDebug("loadIfNeeded ok jobs=\(jobs.count)")
            return
        }
        if let lenient = try? JSONDecoder().decode(LenientJournalFile.self, from: data) {
            let items = lenient.jobs.compactMap(\.value)
            adoptLoadedJobs(items)
            manifestUnreadable = items.count != lenient.jobs.count
            printDebug("loadIfNeeded SALVAGED jobs=\(jobs.count) dropped=\(lenient.jobs.count - items.count) — staged file deletion disabled this launch")
            return
        }
        manifestUnreadable = true
        printDebug("loadIfNeeded FAILED journal unreadable file=\(journalURL.lastPathComponent) — starting empty; staged files are left in place")
    }

    private func adoptLoadedJobs(_ loadedJobs: [ImportJob]) {
        let onDisk = Dictionary(loadedJobs.map { ($0.jobId, $0) }, uniquingKeysWith: { _, newer in newer })
        jobs = onDisk.merging(jobs, uniquingKeysWith: { _, inMemory in inMemory })
    }

    private static func isFileMissing(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOENT)
        }
        return false
    }

    /// Writes `candidate` to disk and, only once the write succeeds, makes it the
    /// in-memory copy. A failed write throws and leaves the in-memory copy as the
    /// last committed journal.
    ///
    /// Until the journal has been read, `candidate` is kept in memory only and
    /// written by a later call: writing from a partial in-memory copy would
    /// replace jobs that are on disk but not yet loaded.
    private func commit(_ candidate: [String: ImportJob]) throws {
        guard loaded else {
            jobs = candidate
            printDebug("commit DEFERRED journal not yet readable jobs=\(jobs.count)")
            return
        }
        do {
            try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
            let sorted = candidate.values.sorted { ($0.createdAt, $0.jobId) < ($1.createdAt, $1.jobId) }
            let data = try JSONEncoder().encode(JournalFile(version: Self.formatVersion, jobs: sorted))
            try data.write(to: journalURL, options: .atomic)
        } catch {
            printDebug("commit FAILED jobs=\(candidate.count) raw=\(error)")
            throw error
        }
        jobs = candidate
    }

    // MARK: - Writes

    /// Records a job, replacing any job with the same id.
    public func record(_ job: ImportJob) throws {
        loadIfNeeded()
        var candidate = jobs
        candidate[job.jobId] = job
        try commit(candidate)
        printDebug("record ok jobId=\(job.jobId) items=\(job.items.count) jobs=\(jobs.count)")
    }

    public func markImported(jobId: String, index: Int) throws {
        try setState(.imported, jobId: jobId, index: index)
    }

    public func markFailed(jobId: String, index: Int, reason: String) throws {
        try setState(.failed(reason: reason), jobId: jobId, index: index)
    }

    private func setState(_ state: ImportJobItem.State, jobId: String, index: Int) throws {
        loadIfNeeded()
        guard var job = jobs[jobId],
              let position = job.items.firstIndex(where: { $0.index == index }) else {
            printDebug("setState MISS jobId=\(jobId) index=\(index)")
            return
        }
        job.items[position].state = state
        var candidate = jobs
        candidate[jobId] = job
        try commit(candidate)
    }

    /// Drops a job and deletes its staged files. While the journal could not be
    /// fully read this launch, the staged files are kept. If the journal cannot be
    /// written, this throws and the job and its staged files are kept.
    public func remove(jobId: String) throws {
        loadIfNeeded()
        if jobs[jobId] != nil {
            var candidate = jobs
            candidate.removeValue(forKey: jobId)
            try commit(candidate)
        }
        guard !manifestUnreadable else {
            printDebug("remove jobId=\(jobId) staged files KEPT reason=manifestUnreadable")
            return
        }
        let dir = stagedRoot.appendingPathComponent(jobId, isDirectory: true)
        do {
            if FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.removeItem(at: dir)
            }
        } catch {
            printDebug("remove WARNING jobId=\(jobId) staged folder remove failed raw=\(error)")
        }
        printDebug("remove ok jobId=\(jobId) jobs=\(jobs.count)")
    }

    /// Drops everything, staged files included. For the erase flows, which must
    /// not leave user media behind.
    public func clearAll() throws {
        loadIfNeeded()
        if FileManager.default.fileExists(atPath: baseDir.path) {
            try FileManager.default.removeItem(at: baseDir)
        }
        jobs.removeAll()
        loaded = true
        manifestUnreadable = false
        printDebug("clearAll ok")
    }

    // MARK: - Staging

    /// `staged/<jobId>/`, created if missing. The folder and `staged/` are
    /// excluded from backup and, on iOS, use `FileProtectionType.complete`:
    /// staged files are unencrypted user media.
    public func stagingDirectory(jobId: String) -> URL {
        let dir = stagingPath(jobId: jobId)
        do {
            try ensureProtectedDirectory(stagedRoot)
            try ensureProtectedDirectory(dir)
        } catch {
            printDebug("stagingDirectory WARNING jobId=\(jobId) create failed raw=\(error)")
        }
        return dir
    }

    /// Moves `source` into `staged/<jobId>/<fileName>`, replacing any file
    /// already there, and returns its path relative to the journal folder.
    /// `source` must be a temporary copy the caller owns: it is moved, not copied.
    public func stage(fileAt source: URL, jobId: String, as fileName: String) throws -> String {
        guard !fileName.isEmpty, fileName != ".", fileName != "..", !fileName.contains("/") else {
            throw ImportJournalError.invalidStagedFileName(fileName)
        }
        let dir = stagingPath(jobId: jobId)
        try ensureProtectedDirectory(stagedRoot)
        try ensureProtectedDirectory(dir)
        let destination = dir.appendingPathComponent(fileName, isDirectory: false)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: source, to: destination)
        // A moved file keeps the protection class it had at its source, so
        // set it on the file as well as on the folder.
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: destination.path)
        #endif
        let relativePath = "\(Self.stagedFolderName)/\(jobId)/\(fileName)"
        printDebug("stage ok jobId=\(jobId) file=\(fileName)")
        return relativePath
    }

    /// The staged copy of `item`, or nil if the item is not a staged file, its
    /// path lies outside `staged/<jobId>/`, or the file is missing.
    public func stagedFileURL(for item: ImportJobItem, jobId: String) -> URL? {
        guard case .stagedFile(let relativePath, _) = item.reference else { return nil }
        let url = baseDir.appendingPathComponent(relativePath, isDirectory: false).standardizedFileURL
        let jobDir = stagingPath(jobId: jobId).standardizedFileURL.path
        guard url.path.hasPrefix(jobDir.hasSuffix("/") ? jobDir : jobDir + "/") else { return nil }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// Deletes the staged copy of the item at `index`, if it has one. The item
    /// stays in the job.
    public func removeStagedFile(jobId: String, index: Int) {
        loadIfNeeded()
        guard let item = jobs[jobId]?.items.first(where: { $0.index == index }),
              let url = stagedFileURL(for: item, jobId: jobId) else { return }
        do {
            try FileManager.default.removeItem(at: url)
            printDebug("removeStagedFile ok jobId=\(jobId) index=\(index)")
        } catch {
            printDebug("removeStagedFile WARNING jobId=\(jobId) index=\(index) raw=\(error)")
        }
    }

    /// Deletes every `staged/<jobId>/` folder whose job is not in the journal.
    /// Does nothing while the journal could not be fully read this launch, since
    /// a job whose entry was lost may still need its files.
    public func sweepOrphanedStaging() {
        loadIfNeeded()
        guard !manifestUnreadable else {
            printDebug("sweepOrphanedStaging SKIPPED reason=manifestUnreadable")
            return
        }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: stagedRoot, includingPropertiesForKeys: nil) else {
            return
        }
        var swept = 0
        for entry in entries where jobs[entry.lastPathComponent] == nil {
            do {
                try fm.removeItem(at: entry)
                swept += 1
            } catch {
                printDebug("sweepOrphanedStaging WARNING entry=\(entry.lastPathComponent) remove failed raw=\(error)")
            }
        }
        printDebug("sweepOrphanedStaging ok swept=\(swept) kept=\(entries.count - swept)")
    }

    private func stagingPath(jobId: String) -> URL {
        stagedRoot.appendingPathComponent(jobId, isDirectory: true)
    }

    private func ensureProtectedDirectory(_ url: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(values)
        #if os(iOS)
        try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
    }

    // MARK: - Reads

    /// Jobs with at least one `pending` item, oldest first.
    public func unfinishedJobs() -> [ImportJob] {
        loadIfNeeded()
        return jobs.values
            .filter(\.isUnfinished)
            .sorted { ($0.createdAt, $0.jobId) < ($1.createdAt, $1.jobId) }
    }

    public func job(id: String) -> ImportJob? {
        loadIfNeeded()
        return jobs[id]
    }
}
