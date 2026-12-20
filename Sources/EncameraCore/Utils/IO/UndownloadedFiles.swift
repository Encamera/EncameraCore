//
//  UndownloadedFiles.swift
//  EncameraCore
//
//  The download-status check every bounded probe of an encrypted file makes
//  before opening it.
//

import Foundation

/// Whether a file's bytes are on this device, judged by its iCloud download
/// status and never by its name.
///
/// On macOS 14 and later, and on iOS 27, an evicted iCloud Drive file keeps its
/// real name and path as an APFS dataless file; there is no `.icloud` brick to
/// see. Opening and reading one pauses the read while FileProvider fetches the
/// bytes, which can take as long as the network does, or never finish offline.
///
/// The probes that read a few bytes to learn a stamp, a format, a first block or
/// a content hash must not start or wait on such a download. Each asks
/// `mayOpen(_:)` first and, for a file that needs a download, answers what it
/// already answers when nothing could be read: unknown, never "no key" and
/// never "damaged".
enum UndownloadedFiles {

    /// Whether the file's bytes are not on this device: not downloaded, still
    /// downloading, or a failed download. Reads resource values only. Tests
    /// replace it to stand a local file in for an evicted one.
    @TaskLocal static var needsDownload: @Sendable (URL) -> Bool = { iCloudFileStatusUtil.needsDownload(url: $0) }

    /// Called when a probe is about to open a file, for tests. Task-local, so a
    /// probe running on its own detached task does not report to it.
    @TaskLocal static var onFileOpened: (@Sendable (URL) -> Void)?

    /// Whether a probe may open `url`. False when its bytes would have to be
    /// downloaded first; otherwise reports the open to `onFileOpened`.
    static func mayOpen(_ url: URL) -> Bool {
        guard !needsDownload(url) else { return false }
        onFileOpened?(url)
        return true
    }
}
