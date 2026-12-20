//
//  MediaExportPresenter.swift
//  EncameraCore
//

import Foundation
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
import Combine
#endif

/// A file to export: the plaintext at `source`, saved as `filename`.
public struct MediaExportFile: Equatable {
    public let source: URL
    public let filename: String

    public init(source: URL, filename: String) {
        self.source = source
        self.filename = filename
    }
}

/// The names exported copies are saved under.
public enum MediaExportFilename {

    /// The name for the decrypted file at `decrypted`: the item's original
    /// filename when there is one. The original extension is kept when it names
    /// the same kind of file (image or movie) as the decrypted bytes, so a Live
    /// Photo's video saves as `IMG_1.mov` next to `IMG_1.HEIC`. Without an
    /// original name, the decrypted file's own name is used.
    public static func name(forDecrypted decrypted: URL, originalFilename: String?) -> String {
        let decryptedExtension = decrypted.pathExtension
        guard let original = originalFilename.flatMap(sanitized) else {
            return decrypted.lastPathComponent
        }
        let originalExtension = (original as NSString).pathExtension
        let stem = (original as NSString).deletingPathExtension
        if !originalExtension.isEmpty, kind(of: originalExtension) == kind(of: decryptedExtension), kind(of: originalExtension) != nil {
            return original
        }
        return decryptedExtension.isEmpty ? stem : "\(stem).\(decryptedExtension)"
    }

    /// `name`, or `name` with " 2", " 3", … before its extension, whichever is
    /// first not in `taken`, compared case-insensitively as the Mac's file
    /// system does. The result is added to `taken`.
    public static func unique(_ name: String, taken: inout Set<String>) -> String {
        let stem = (name as NSString).deletingPathExtension
        let pathExtension = (name as NSString).pathExtension
        var candidate = name
        var counter = 2
        while taken.contains(candidate.lowercased()) {
            candidate = pathExtension.isEmpty ? "\(stem) \(counter)" : "\(stem) \(counter).\(pathExtension)"
            counter += 1
        }
        taken.insert(candidate.lowercased())
        return candidate
    }

    /// `filename` without path separators or a leading dot (which would hide
    /// the file), or nil when nothing usable is left.
    static func sanitized(_ filename: String) -> String? {
        var cleaned = filename
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        guard !(cleaned as NSString).deletingPathExtension.isEmpty else { return nil }
        return cleaned
    }

    private enum Kind { case image, movie }

    private static func kind(of pathExtension: String) -> Kind? {
        guard let type = UTType(filenameExtension: pathExtension) else { return nil }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .audiovisualContent) { return .movie }
        return nil
    }
}

#if canImport(UIKit)
/// Saves plaintext copies of vault items, or a ZIP, where the user picks.
///
/// Copies go into a directory of their own under `URL.tempExportDirectory`,
/// named for the user, and the exporting document picker (a save panel on a
/// Mac) copies them out. The directory is deleted when the picker reports a
/// pick or a cancel, and on `abandon()`, which the app calls when the vault
/// locks. Lock cleanup also deletes `tempExportDirectory` itself; a directory
/// that is already gone is not an error.
///
/// One presenter runs one export.
@MainActor
public final class MediaExportPresenter: NSObject {

    public enum Outcome: Equatable {
        /// Where the picker saved the copies.
        case saved([URL])
        /// Cancelled in the picker, or abandoned.
        case cancelled
    }

    public enum ExportError: Error {
        case nothingToExport
        case alreadyExporting
    }

    /// Shows the exporting picker, and returns false when there was nowhere to
    /// show it (the export then ends as cancelled). The app presents it from
    /// the view controller the action came from.
    public typealias Present = @MainActor (UIDocumentPickerViewController) -> Bool

    private let exportRoot: URL
    private let present: Present
    private var abandonSubscription: AnyCancellable?
    private var isAbandoned = false
    private var continuation: CheckedContinuation<Outcome, Never>?

    /// This export's directory under `exportRoot`, while it exists.
    public private(set) var batchDirectory: URL?
    /// The copies being offered to the picker.
    public private(set) var stagedFiles: [URL] = []
    /// The picker, while it is up.
    public private(set) var picker: UIDocumentPickerViewController?

    /// - Parameter abandonSignal: each value abandons the export (see
    ///   `abandon()`). The app passes its lock signal.
    public init(exportRoot: URL = URL.tempExportDirectory,
                abandonSignal: AnyPublisher<Void, Never>? = nil,
                present: @escaping Present) {
        self.exportRoot = exportRoot
        self.present = present
        super.init()
        abandonSubscription = abandonSignal?.sink { [weak self] in
            MainActor.assumeIsolated {
                self?.abandon()
            }
        }
    }

    /// Decrypts `media` and offers the copies for saving.
    public func export(media: [InteractableMedia<EncryptedMedia>], fileAccess: FileAccess) async throws -> Outcome {
        let files = try await Self.exportFiles(for: media, fileAccess: fileAccess)
        return try await export(files)
    }

    /// Copies `files` into a new directory under the export root, under their
    /// filenames made unique within the batch, and presents the exporting
    /// picker for them. Returns when the picker is done or the export is
    /// abandoned; the copies are deleted by then.
    public func export(_ files: [MediaExportFile]) async throws -> Outcome {
        guard continuation == nil, batchDirectory == nil else { throw ExportError.alreadyExporting }
        guard !files.isEmpty else { throw ExportError.nothingToExport }
        guard !isAbandoned else { return .cancelled }

        let batch = exportRoot.appendingPathComponent("export-\(UUID().uuidString)", isDirectory: true)
        batchDirectory = batch
        do {
            try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: true)
            var taken = Set<String>()
            for file in files {
                let destination = batch.appendingPathComponent(MediaExportFilename.unique(file.filename, taken: &taken))
                try FileManager.default.copyItem(at: file.source, to: destination)
                stagedFiles.append(destination)
            }
        } catch {
            removeBatch()
            throw error
        }

        let picker = UIDocumentPickerViewController(forExporting: stagedFiles, asCopy: true)
        picker.delegate = self
        self.picker = picker
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            if !present(picker) {
                finish(.cancelled)
            }
        }
    }

    /// Ends the export as cancelled: dismisses the picker if it is up and
    /// deletes the copies. An export that has not reached the picker yet
    /// returns `.cancelled` without presenting it.
    public func abandon() {
        isAbandoned = true
        if let picker, picker.presentingViewController != nil {
            picker.dismiss(animated: false)
        }
        finish(.cancelled)
    }

    private func finish(_ outcome: Outcome) {
        removeBatch()
        picker = nil
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(returning: outcome)
    }

    private func removeBatch() {
        if let batchDirectory {
            try? FileManager.default.removeItem(at: batchDirectory)
        }
        batchDirectory = nil
        stagedFiles = []
    }

    /// The decrypted files of `media`, named for export.
    static func exportFiles(for media: [InteractableMedia<EncryptedMedia>], fileAccess: FileAccess) async throws -> [MediaExportFile] {
        var files: [MediaExportFile] = []
        for item in media {
            try Task.checkCancellation()
            let urls = try await fileAccess.loadMediaToURLs(media: item) { _ in }
            let originalFilename = (try? await fileAccess.loadMetadata(for: item))?.displayFilename
            files += urls.map {
                MediaExportFile(source: $0, filename: MediaExportFilename.name(forDecrypted: $0, originalFilename: originalFilename))
            }
        }
        return files
    }
}

extension MediaExportPresenter: UIDocumentPickerDelegate {
    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard controller === picker else { return }
        finish(.saved(urls))
    }

    public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        guard controller === picker else { return }
        finish(.cancelled)
    }
}
#endif
