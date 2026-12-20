import Foundation

public class TempFileAccess: DebugPrintable {

    /// Import runs in this process, from any `MediaImportHandler`, that may be
    /// loading into `tempMediaDirectory`. Cleanup leaves it alone while any run.
    @MainActor static var activeImportRuns = 0

    /// Deletes decrypted scratch no running work needs. `includingPickerInboxes`
    /// also removes the Files picker's copies (`removePickerInboxes(in:)`) and
    /// the copies of dropped items (`URL.tempDropImportDirectory`); only the
    /// launch call passes it, since later an error drawer may hold copies for
    /// Retry. Neither is removed while an import runs, since a running Files
    /// or drop import may still be reading them.
    @MainActor public static func cleanupTemporaryFiles(includingPickerInboxes: Bool = false) {
        printDebug("TempFileAccess.cleanupTemporaryFiles() called")
        if includingPickerInboxes, activeImportRuns == 0 {
            removePickerInboxes()
            deleteDirectory(at: URL.tempDropImportDirectory)
        }
        printDebug("BackgroundTaskManager.shared.isProcessing: \(BackgroundTaskManager.shared.isProcessing)")

        // Decrypted video a move to iCloud left behind when the app was killed
        // mid re-encryption. Independent of imports, and skips the directories a
        // move running in this process is still using.
        let sweptScratch = MigrationReencryptScratch.sweepLeftovers()
        printDebug("Removed \(sweptScratch) leftover migration re-encrypt directories")

        if !BackgroundTaskManager.shared.isProcessing, activeImportRuns == 0 {
            printDebug("no import running - proceeding with cleanup")
            deleteDirectory(at: URL.tempMediaDirectory)
            deleteDirectory(at: URL.tempExportDirectory)
            deleteStaleFiles(in: CKDatabaseAdapter.assetSnapshotDirectory, olderThan: 60)
            createDirectoryIfNeeded(at: URL.tempMediaDirectory)
        } else {
            printDebug("an import is running (isProcessing: \(BackgroundTaskManager.shared.isProcessing), import runs: \(activeImportRuns)) - skipping cleanup")
        }
    }

    /// The directories that held decrypted bytes directly under `tmp` before
    /// they moved under `URL.plaintextScratchRoot`.
    static let legacyPlaintextDirectoryNames = ["decrypted", "recordings", "exports"]

    /// Deletes what earlier versions left in `tmp` outside
    /// `URL.plaintextScratchRoot`: the old decrypted, recording and export
    /// directories, re-encrypt scratch directories, and edited photos and videos
    /// written under a bare UUID name. Run once at launch, before anything
    /// writes plaintext. Returns how many items it removed.
    @discardableResult
    public static func removeLegacyPlaintextLocations(
        in tempRoot: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    ) -> Int {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(at: tempRoot, includingPropertiesForKeys: nil) else {
            return 0
        }
        var removed = 0
        for entry in entries where isLegacyPlaintextEntry(entry.lastPathComponent) {
            do {
                try fileManager.removeItem(at: entry)
                removed += 1
            } catch {
                printDebug("ERROR: Could not remove legacy plaintext location \(entry.lastPathComponent): \(error)")
            }
        }
        printDebug("Removed \(removed) legacy plaintext locations from tmp")
        return removed
    }

    /// The Files picker, opened as a copy, puts its copies in
    /// `tmp/<bundle-id>-Inbox` on iOS. Any directory directly in tmp whose name
    /// ends in this is treated as one.
    static let pickerInboxSuffix = "-Inbox"

    /// Deletes the Files picker's copy directories directly in `tempRoot`, left
    /// behind by an import the app didn't finish. Returns how many it removed.
    @discardableResult
    public static func removePickerInboxes(
        in tempRoot: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    ) -> Int {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(at: tempRoot, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return 0
        }
        var removed = 0
        for entry in entries where entry.lastPathComponent.hasSuffix(pickerInboxSuffix) {
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            do {
                try fileManager.removeItem(at: entry)
                removed += 1
            } catch {
                printDebug("ERROR: Could not remove picker inbox \(entry.lastPathComponent): \(error)")
            }
        }
        printDebug("Removed \(removed) picker inboxes from tmp")
        return removed
    }

    private static let legacyEditExtensions: Set<String> = ["jpg", "jpeg", "heic", "png", "mov"]

    private static func isLegacyPlaintextEntry(_ name: String) -> Bool {
        if legacyPlaintextDirectoryNames.contains(name) { return true }
        if name.hasPrefix(MigrationReencryptScratch.directoryPrefix) { return true }
        // Rotated photos and videos were written as `tmp/<uuid>.<ext>`.
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension.lowercased()
        return legacyEditExtensions.contains(ext) && UUID(uuidString: stem) != nil
    }

    public static func cleanupRecordings() {
        deleteDirectory(at: URL.tempRecordingDirectory)
        createDirectoryIfNeeded(at: URL.tempRecordingDirectory)
    }
    
    private static func createDirectoryIfNeeded(at url: URL) {
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: nil)
                printDebug("Created directory at \(url.path)")
            }
        } catch {
            printDebug("ERROR: Could not create directory at \(url.path): \(error)")
        }
    }

    /// Deletes only those files in `directory` whose modification date is more
    /// than `age` seconds in the past. Recently-written files are left alone so
    /// an in-flight consumer can still read them.
    private static func deleteStaleFiles(in directory: URL, olderThan age: TimeInterval) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else {
            printDebug("deleteStaleFiles: directory does not exist at \(directory.path)")
            return
        }
        do {
            let contents = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
            let now = Date()
            var deleted = 0
            var skipped = 0
            for fileURL in contents {
                let values = try fileURL.resourceValues(forKeys: [.contentModificationDateKey])
                if let modDate = values.contentModificationDate, now.timeIntervalSince(modDate) > age {
                    try fm.removeItem(at: fileURL)
                    deleted += 1
                } else {
                    skipped += 1
                }
            }
            printDebug("deleteStaleFiles: \(directory.lastPathComponent) — deleted \(deleted), skipped \(skipped) (threshold \(age)s)")
        } catch {
            printDebug("ERROR: deleteStaleFiles failed for \(directory.path): \(error)")
        }
    }

    private static func deleteDirectory(at url: URL) {
        printDebug("deleteDirectory called for: \(url.path)")
        
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let contents = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                printDebug("Directory exists with \(contents.count) items")
                
                if contents.count > 0 && contents.count <= 10 {
                    printDebug("Directory contents:")
                    for item in contents {
                        printDebug("  - \(item.lastPathComponent)")
                    }
                } else if contents.count > 10 {
                    printDebug("Directory contains \(contents.count) items (showing first 10):")
                    for item in contents.prefix(10) {
                        printDebug("  - \(item.lastPathComponent)")
                    }
                }
                
                let subdirs = contents.filter { url in
                    var isDir: ObjCBool = false
                    FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                    return isDir.boolValue
                }
                if !subdirs.isEmpty {
                    printDebug("Found \(subdirs.count) subdirectories")
                }
                
                printDebug("Deleting directory at \(url.path)")
                try FileManager.default.removeItem(at: url)
                printDebug("Successfully deleted directory at \(url.path)")
            } else {
                printDebug("Directory does not exist at \(url.path), nothing to delete")
            }
        } catch let error {
            printDebug("ERROR: Could not delete directory: \(error)")
            printDebug("Error type: \(type(of: error))")
            if let nsError = error as NSError? {
                printDebug("NSError domain: \(nsError.domain), code: \(nsError.code)")
            }
        }
    }

}
