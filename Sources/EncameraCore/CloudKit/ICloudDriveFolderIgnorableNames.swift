//
//  ICloudDriveFolderIgnorableNames.swift
//  EncameraCore
//
//  Files the Finder writes into a folder a user browses, which never hold
//  Encamera data: `.DS_Store` (view settings), `Icon\r` (a custom folder icon;
//  the name ends in a carriage return) and `.localized` (a localized folder name).
//  A folder holding only these, besides the album marker, counts as empty when
//  deciding whether an iCloud Drive album folder can be removed, and they are
//  never residue for the erase verifier.
//

import Foundation

/// File names the Finder writes into folders, ignored when deciding whether an
/// album folder is empty. Matched exactly against a file's last path component.
public let ICloudDriveFolderIgnorableNames: Set<String> = [".DS_Store", "Icon\r", ".localized"]

/// Removes every regular file under `directory`, at any depth, whose name is in
/// `ICloudDriveFolderIgnorableNames`, leaving everything else. Errors are
/// ignored: the caller's removal of the folder removes or fails on what is left.
func removeICloudDriveFolderIgnorableFiles(under directory: URL) {
    guard let walker = FileManager.default.enumerator(at: directory,
                                                      includingPropertiesForKeys: [.isRegularFileKey],
                                                      options: []) else { return }
    for case let url as URL in walker {
        guard ICloudDriveFolderIgnorableNames.contains(url.lastPathComponent),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
        try? FileManager.default.removeItem(at: url)
    }
}
