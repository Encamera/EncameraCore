//
//  URL.swift
//  Encamera
//
//  Created by Alexander Freas on 27.10.22.
//

import Foundation

extension URL {
    
    /// `tmp/Encamera.noindex`: the one parent of every directory that holds
    /// decrypted bytes. Spotlight indexes app containers on a Mac, tmp included,
    /// and skips a folder whose name ends in `.noindex`.
    public static var plaintextScratchRoot: URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("Encamera.noindex", isDirectory: true)
    }

    public static var tempMediaDirectory: URL {
        plaintextScratchRoot.appendingPathComponent("decrypted", isDirectory: true)
    }

    public static var tempRecordingDirectory: URL {
        plaintextScratchRoot.appendingPathComponent("recordings", isDirectory: true)
    }

    public static var tempExportDirectory: URL {
        plaintextScratchRoot.appendingPathComponent("exports", isDirectory: true)
    }

    /// Where iOS puts the copy of a file another app hands over when it does
    /// not open the original in place. The user can see it in Files.
    public static var documentsInboxDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Inbox", isDirectory: true)
    }

    /// Copies of encrypted files opened from outside the app (Finder, Files,
    /// "Open in"), held while the viewer shows them. See `OpenedMediaStager`.
    public static var tempOpenedFileDirectory: URL {
        plaintextScratchRoot.appendingPathComponent("opened", isDirectory: true)
    }

    /// Copies of photos and videos dropped onto an album, held until their
    /// import's outcome is final. Only Encamera writes here, so anything in it
    /// may be deleted.
    public static var tempDropImportDirectory: URL {
        plaintextScratchRoot.appendingPathComponent("dropped", isDirectory: true)
    }

    public func fileSizeBytes() -> Int64? {
        guard let size = (try? resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return nil }
        return Int64(size)
    }

}
