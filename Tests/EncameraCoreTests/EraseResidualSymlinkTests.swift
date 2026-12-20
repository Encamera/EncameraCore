//
//  EraseResidualSymlinkTests.swift
//  EncameraCoreTests
//
//  A Mac app container holds symbolic links the container manager puts there
//  (`Desktop`, `Downloads`, `.CFUserTextEncoding`, `Library/Keychains`, ...)
//  that point into the user's real home folder, and folders the system keeps
//  there (`Library/WebKit`, `Library/Application Scripts`, ...). The residual
//  sweep must leave the links, everything they point at and those folders
//  alone, while still deleting every regular file Encamera left beside them.
//  Native `swift test` on macOS has the same symlink semantics as the container.
//

import XCTest
@testable import EncameraCore

final class EraseResidualSymlinkTests: XCTestCase {

    private var root: URL!
    /// Stands in for the user's real home folder: outside every sweep root.
    private var outside: URL!
    private let eraser = DefaultLocalDataEraser(keyManager: DemoKeyManager(),
                                                fileAccess: InteractableMediaFileAccess())
    private let verifier = DefaultLocalDataVerifier(keyManager: DemoKeyManager(),
                                                    fileAccess: InteractableMediaFileAccess())
    private let fileManager = FileManager.default

    override func setUpWithError() throws {
        let base = fileManager.temporaryDirectory
            .appendingPathComponent("erase-symlink-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("Data", isDirectory: true)
        outside = base.appendingPathComponent("home", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fileManager.removeItem(at: root.deletingLastPathComponent())
    }

    // MARK: - Helpers

    @discardableResult
    private func seed(_ relativePath: String, in base: URL? = nil, contents: String = "payload") throws -> URL {
        let url = (base ?? root).appendingPathComponent(relativePath)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func link(_ relativePath: String, to destination: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(at: url, withDestinationURL: destination)
        return url
    }

    /// The link itself exists (not resolved) and still points at `destination`.
    private func assertLink(_ url: URL, pointsAt destination: URL, file: StaticString = #filePath, line: UInt = #line) {
        let target = try? fileManager.destinationOfSymbolicLink(atPath: url.path)
        XCTAssertEqual(target, destination.path, "\(url.lastPathComponent) is gone or no longer a link",
                       file: file, line: line)
    }

    private func exists(_ url: URL) -> Bool {
        fileManager.fileExists(atPath: url.path)
    }

    // MARK: - Eraser

    func testResidualSweepKeepsSymlinkAndItsTarget() throws {
        // root/Desktop -> outside/dir, which holds file.txt.
        let targetFile = try seed("dir/file.txt", in: outside, contents: "user's desktop file")
        let targetDir = targetFile.deletingLastPathComponent()
        let desktop = try link("Desktop", to: targetDir)
        // A link to a single file at the top level.
        let encodingTarget = try seed("CFUserTextEncoding", in: outside, contents: "0x0:0:0")
        let encoding = try link(".CFUserTextEncoding", to: encodingTarget)
        // A link nested below a real directory the sweep recurses into.
        let keychainFile = try seed("Keychains/login.keychain-db", in: outside, contents: "keychain")
        let keychains = try link("Library/Keychains", to: keychainFile.deletingLastPathComponent())
        // A link whose target is gone is still not the app's to remove.
        let dangling = try link("Library/Mail", to: outside.appendingPathComponent("missing"))

        eraser.eraseResidualContainerFiles(roots: [root])

        assertLink(desktop, pointsAt: targetDir)
        assertLink(encoding, pointsAt: encodingTarget)
        assertLink(keychains, pointsAt: keychainFile.deletingLastPathComponent())
        assertLink(dangling, pointsAt: outside.appendingPathComponent("missing"))
        XCTAssertEqual(try String(contentsOf: targetFile, encoding: .utf8), "user's desktop file",
                       "the sweep followed Desktop into the real home folder")
        XCTAssertEqual(try String(contentsOf: encodingTarget, encoding: .utf8), "0x0:0:0")
        XCTAssertEqual(try String(contentsOf: keychainFile, encoding: .utf8), "keychain",
                       "the sweep followed the nested Library/Keychains link")
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: targetDir.path), ["file.txt"])
    }

    func testResidualSweepDeletesRegularFilesBesideSymlinks() throws {
        let desktopTarget = try seed("Desktop/keep.txt", in: outside).deletingLastPathComponent()
        let keychainsTarget = try seed("Keychains/keep.db", in: outside).deletingLastPathComponent()
        _ = try link("Desktop", to: desktopTarget)
        _ = try link("Library/Keychains", to: keychainsTarget)
        let planted = [
            "loose-file-at-the-root.bin",
            "Library/beside-the-link.bin",
            "Library/Caches/CloudKitBlobs/blob#1",
            "Documents/album/photo.encrypted",
            "tmp/Encamera.noindex/decrypted/movie.mov"
        ].map { try? seed($0) }.compactMap { $0 }
        XCTAssertEqual(planted.count, 5)

        eraser.eraseResidualContainerFiles(roots: [root])

        for url in planted {
            XCTAssertFalse(exists(url), "\(url.path) survived the sweep")
        }
        XCTAssertEqual(Set(try fileManager.contentsOfDirectory(atPath: root.path)), ["Desktop", "Library"],
                       "only the link and the directory still holding a link should remain")
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: root.appendingPathComponent("Library").path),
                       ["Keychains"])
        XCTAssertTrue(exists(desktopTarget.appendingPathComponent("keep.txt")))
        XCTAssertTrue(exists(keychainsTarget.appendingPathComponent("keep.db")))
    }

    func testResidualSweepLeavesMacSystemFoldersAloneOnAMac() throws {
        try XCTSkipUnless(EraserUtils.runsOnMac, "macSystemOwnedNames only apply on a Mac")
        let systemFiles = try [
            "Library/Application Scripts/me.freas.encamera/script.scpt",
            "Library/HTTPStorages/me.freas.encamera/httpstorages.sqlite",
            "Library/WebKit/WebsiteData/LocalStorage/file.db",
            "Library/Saved Application State/me.freas.encamera.savedState/data.data"
        ].map { try seed($0) }
        let ours = try seed("Library/Application Support/encamera.sqlite")

        eraser.eraseResidualContainerFiles(roots: [root])

        for url in systemFiles {
            XCTAssertTrue(exists(url), "\(url.path) is system-owned and must survive on a Mac")
        }
        XCTAssertFalse(exists(ours), "Encamera's own file beside the system folders must go")
    }

    /// iOS erase scope does not change: off a Mac only the existing preserved
    /// names are skipped, so the iOS sweep still empties `Library/WebKit` and the rest.
    func testMacSystemFoldersAreOnlySkippedOnAMac() {
        XCTAssertEqual(EraserUtils.residualSweepSkippedNames(onMac: false), EraserUtils.preservedNames)
        XCTAssertEqual(EraserUtils.residualSweepSkippedNames(onMac: true),
                       EraserUtils.preservedNames.union(["Application Scripts", "HTTPStorages",
                                                         "WebKit", "Saved Application State"]))
        XCTAssertEqual(EraserUtils.macSystemOwnedNames,
                       ["Application Scripts", "HTTPStorages", "WebKit", "Saved Application State"])
    }

    // MARK: - Verifier

    func testVerifierIgnoresSymlinksAndMacSystemFolders() throws {
        let desktopTarget = try seed("dir/file.txt", in: outside).deletingLastPathComponent()
        _ = try link("Desktop", to: desktopTarget)
        let encodingTarget = try seed("CFUserTextEncoding", in: outside)
        _ = try link(".CFUserTextEncoding", to: encodingTarget)
        _ = try link("Library/Keychains", to: try seed("Keychains/login.keychain-db", in: outside)
            .deletingLastPathComponent())
        if EraserUtils.runsOnMac {
            try seed("Library/WebKit/WebsiteData/file.db")
            try seed("Library/Application Scripts/me.freas.encamera/script.scpt")
        }

        let clean = verifier.verifyResidualContainerFiles(roots: [root])
        XCTAssertTrue(clean.passed, "links and system folders are not residue: \(clean.detail)")

        // The verifier still catches a regular file the sweep did not delete,
        // and names it alone: never the links or anything behind them.
        try seed("Library/Caches/left-behind.bin")
        let dirty = verifier.verifyResidualContainerFiles(roots: [root])
        XCTAssertFalse(dirty.passed)
        XCTAssertTrue(dirty.detail.contains("Library/Caches/left-behind.bin"), dirty.detail)
        XCTAssertTrue(dirty.summary.hasPrefix("1 "), "exactly one survivor expected: \(dirty.summary)")
        for name in ["Desktop", "file.txt", "CFUserTextEncoding", "Keychains", "login.keychain-db",
                     "WebKit", "Application Scripts"] {
            XCTAssertFalse(dirty.detail.contains(name), "the verifier reported \(name): \(dirty.detail)")
        }
    }

    func testVerifierIgnoresFinderMetadataFiles() throws {
        for name in ICloudDriveFolderIgnorableNames {
            try seed("Documents/album/\(name)")
        }

        let clean = verifier.verifyResidualContainerFiles(roots: [root])
        XCTAssertTrue(clean.passed, "the Finder's files are not residue: \(clean.detail)")

        try seed("Documents/album/Icon")
        let dirty = verifier.verifyResidualContainerFiles(roots: [root])
        XCTAssertFalse(dirty.passed, "a name close to the Finder's is residue")
        XCTAssertTrue(dirty.summary.hasPrefix("1 "), "exactly one survivor expected: \(dirty.summary)")
    }

    /// End to end: the sweep and its verifier agree on a Mac-shaped container.
    func testSweepThenVerifyPassesAndKeepsTheLinks() throws {
        let desktopTarget = try seed("Desktop/photo.jpg", in: outside).deletingLastPathComponent()
        let desktop = try link("Desktop", to: desktopTarget)
        try seed("Documents/album/photo.encrypted")
        try seed("Library/Caches/blob")

        eraser.eraseResidualContainerFiles(roots: [root])
        let verdict = verifier.verifyResidualContainerFiles(roots: [root])

        XCTAssertTrue(verdict.passed, verdict.detail)
        assertLink(desktop, pointsAt: desktopTarget)
        XCTAssertTrue(exists(desktopTarget.appendingPathComponent("photo.jpg")))
    }
}
