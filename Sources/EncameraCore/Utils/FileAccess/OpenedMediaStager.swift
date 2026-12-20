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
/// The original is read once, inside a security-scoped access bracket, and only
/// to copy it: nothing is ever written to it (no key stamp, no xattr). Key
/// discovery and every later decrypt read the copy, so the viewer does not hold
/// the bracket open or depend on the original staying put.
public struct OpenedMediaStager: DebugPrintable {

    private let keyManager: KeyManager
    private let securityScope: SecurityScopedAccessing
    private let scratchRoot: URL
    private let copyItem: (URL, URL) throws -> Void

    public init(keyManager: KeyManager,
                securityScope: SecurityScopedAccessing = SystemSecurityScopedAccess(),
                scratchRoot: URL = .tempOpenedFileDirectory,
                copyItem: @escaping (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) {
        self.keyManager = keyManager
        self.securityScope = securityScope
        self.scratchRoot = scratchRoot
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

        switch await KeyDiscovery.discoverKeyOutcome(for: copyURL, keyManager: keyManager) {
        case .resolved:
            return opened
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
            try copyItem(url, copyURL)
        } catch {
            printDebug("stage: copying the opened file failed: \(error)")
            try? FileManager.default.removeItem(at: directory)
            throw OpenedMediaError.couldNotRead
        }
    }

    /// Deletes every opened-file copy, for launch, when no viewer is open.
    @discardableResult
    public static func removeLeftovers(in root: URL = .tempOpenedFileDirectory) -> Bool {
        guard FileManager.default.fileExists(atPath: root.path) else { return false }
        return (try? FileManager.default.removeItem(at: root)) != nil
    }
}
