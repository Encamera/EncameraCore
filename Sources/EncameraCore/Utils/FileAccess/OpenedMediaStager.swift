//
//  OpenedMediaStager.swift
//  EncameraCore
//
//  Readies an encrypted file handed in from outside the app (a Finder
//  double-click, Files' "Open in", a URL) for the viewer.
//

import Foundation

/// Starts and stops security-scoped access to a URL handed in from outside.
public protocol SecurityScopedAccessing {
    /// Whether access was granted and must be balanced by `stopAccessing`.
    func startAccessing(_ url: URL) -> Bool
    func stopAccessing(_ url: URL)
}

/// `URL`'s own security-scoped access calls.
public struct SystemSecurityScopedAccess: SecurityScopedAccessing {
    public init() {}

    public func startAccessing(_ url: URL) -> Bool {
        url.startAccessingSecurityScopedResource()
    }

    public func stopAccessing(_ url: URL) {
        url.stopAccessingSecurityScopedResource()
    }
}

/// Why an opened file can't be shown.
public enum OpenedMediaError: Error, Equatable {
    /// The file is not an `.encimage` or `.encvideo`.
    case notEncryptedMedia
    /// Its bytes are in iCloud and not on this device yet. A download was
    /// asked for.
    case notDownloaded
    /// No key in this device's library decrypts it.
    case noKnownKey
    /// The bytes are not readable as encrypted media.
    case unreadable
    /// The file could not be read or copied.
    case couldNotRead
}

/// An opened file, copied into `URL.tempOpenedFileDirectory` and confirmed to
/// open with a key this device holds.
public struct OpenedMediaFile: Hashable {
    public let media: InteractableMedia<EncryptedMedia>
    /// The directory holding the copy. `discard()` deletes it.
    public let scratchDirectory: URL
    /// Where viewing decrypts a video to (`DiskFileAccess` names it after the
    /// item's id). Images decrypt in memory.
    public let decryptedURL: URL

    /// Deletes the copy and anything the viewer decrypted from it.
    public func discard(fileManager: FileManager = .default) {
        try? fileManager.removeItem(at: scratchDirectory)
        try? fileManager.removeItem(at: decryptedURL)
    }
}

/// Copies an opened file into the app's scratch and finds the key that opens it.
///
/// The original is read once, inside a security-scoped access bracket and a
/// coordinated read, and only to copy it: nothing is ever written to it (no key
/// stamp, no xattr). Key discovery and every later decrypt read the copy, so the
/// viewer does not hold the bracket open or depend on the original staying put.
///
/// iOS hands some files over as a copy in the app's own `Documents/Inbox`
/// instead. Those are the app's to delete, with `removeInboxCopy(_:)`, once the
/// file has been shown or refused.
public struct OpenedMediaStager: DebugPrintable {

    private let keyManager: KeyManager
    private let securityScope: SecurityScopedAccessing
    private let scratchRoot: URL
    private let inboxDirectory: URL
    private let coordinateRead: CoordinatedRead
    private let copyItem: (URL, URL) throws -> Void

    /// Calls its second argument with the URL to read the first one at, once it
    /// is safe to, and throws whatever that throws.
    public typealias CoordinatedRead = (URL, (URL) throws -> Void) throws -> Void

    public init(keyManager: KeyManager,
                securityScope: SecurityScopedAccessing = SystemSecurityScopedAccess(),
                scratchRoot: URL = .tempOpenedFileDirectory,
                inboxDirectory: URL = .documentsInboxDirectory,
                coordinateRead: @escaping CoordinatedRead = Self.coordinateWithFileCoordinator,
                copyItem: @escaping (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) {
        self.keyManager = keyManager
        self.securityScope = securityScope
        self.scratchRoot = scratchRoot
        self.inboxDirectory = inboxDirectory
        self.coordinateRead = coordinateRead
        self.copyItem = copyItem
    }

    public func stage(_ url: URL) async throws -> OpenedMediaFile {
        let mediaType: MediaType
        switch url.pathExtension.lowercased() {
        case MediaType.photo.encryptedFileExtension: mediaType = .photo
        case MediaType.video.encryptedFileExtension: mediaType = .video
        default: throw OpenedMediaError.notEncryptedMedia
        }

        // A fresh name, so the copy and its decrypted video never collide with
        // an album item that has the original's id.
        let id = UUID().uuidString
        let directory = scratchRoot.appendingPathComponent(id, isDirectory: true)
        let copyURL = directory.appendingPathComponent(id).appendingPathExtension(mediaType.encryptedFileExtension)
        let opened = OpenedMediaFile(
            media: try InteractableMedia(underlyingMedia: [EncryptedMedia(source: copyURL, mediaType: mediaType, id: id)]),
            scratchDirectory: directory,
            decryptedURL: URL.tempMediaDirectory.appendingPathComponent(id).appendingPathExtension(mediaType.decryptedFileExtension)
        )

        try copyOriginal(url, to: copyURL, in: directory)

        let storedKeys = try? keyManager.storedKeys()
        switch await KeyDiscovery.discoverKeyOutcome(for: copyURL, keyManager: keyManager, storedKeysSnapshot: storedKeys ?? []) {
        case .resolved:
            return opened
        case .noKnownKey where storedKeys == nil:
            printDebug("stage: the key library could not be read")
            opened.discard()
            throw OpenedMediaError.couldNotRead
        case .noKnownKey:
            printDebug("stage: no known key opens the opened file")
            opened.discard()
            throw OpenedMediaError.noKnownKey
        case .unreadable:
            printDebug("stage: opened file is unreadable as encrypted media")
            opened.discard()
            throw OpenedMediaError.unreadable
        }
    }

    /// The only read of the original, bracketed by security-scoped access.
    private func copyOriginal(_ url: URL, to copyURL: URL, in directory: URL) throws {
        let isAccessing = securityScope.startAccessing(url)
        defer {
            if isAccessing {
                securityScope.stopAccessing(url)
            }
        }
        guard UndownloadedFiles.mayOpen(url) else {
            try? iCloudFileStatusUtil.startDownload(for: url)
            throw OpenedMediaError.notDownloaded
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try coordinateRead(url) { try copyItem($0, copyURL) }
        } catch {
            printDebug("stage: copying the opened file failed: \(error)")
            try? FileManager.default.removeItem(at: directory)
            throw OpenedMediaError.couldNotRead
        }
    }

    /// Reads through `NSFileCoordinator`, so iCloud Drive or another provider
    /// does not change the file while it is copied. Blocks until the read is
    /// granted.
    public static func coordinateWithFileCoordinator(_ url: URL, _ read: (URL) throws -> Void) throws {
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url,
                                                         options: [],
                                                         error: &coordinationError) { readURL in
            result = Result { try read(readURL) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        try result.get()
    }

    /// Deletes `url` if it is a copy iOS put in the app's `Documents/Inbox`. A
    /// file anywhere else is the user's own and is left alone.
    public func removeInboxCopy(_ url: URL) {
        let inbox = Self.resolvedPath(inboxDirectory)
        let parent = Self.resolvedPath(url.deletingLastPathComponent())
        guard parent == inbox || parent.hasPrefix(inbox + "/") else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func resolvedPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Deletes Encamera files that have been in `Documents/Inbox` for more than
    /// `age`, for launch: copies of files the app never got to show. Newer ones
    /// stay, since one may be the file this launch is about to open. Returns how
    /// many it removed.
    @discardableResult
    public static func removeStaleInboxCopies(in inbox: URL = .documentsInboxDirectory,
                                              olderThan age: TimeInterval = 24 * 60 * 60,
                                              now: Date = Date()) -> Int {
        // Not the modification date: a copy can keep its original's.
        let keys: Set<URLResourceKey> = [.addedToDirectoryDateKey, .attributeModificationDateKey]
        let encryptedExtensions = [MediaType.photo, .video].map(\.encryptedFileExtension)
        guard let entries = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: Array(keys)) else {
            return 0
        }
        var removed = 0
        for entry in entries where encryptedExtensions.contains(entry.pathExtension.lowercased()) {
            guard let values = try? entry.resourceValues(forKeys: keys),
                  let arrival = values.addedToDirectoryDate ?? values.attributeModificationDate,
                  now.timeIntervalSince(arrival) > age,
                  (try? FileManager.default.removeItem(at: entry)) != nil else { continue }
            removed += 1
        }
        return removed
    }

    /// Deletes every opened-file copy, for launch, when no viewer is open.
    @discardableResult
    public static func removeLeftovers(in root: URL = .tempOpenedFileDirectory) -> Bool {
        guard FileManager.default.fileExists(atPath: root.path) else { return false }
        return (try? FileManager.default.removeItem(at: root)) != nil
    }
}
