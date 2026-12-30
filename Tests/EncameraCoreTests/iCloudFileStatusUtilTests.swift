//
//  iCloudFileStatusUtilTests.swift
//  EncameraCoreTests
//

import XCTest
@testable import EncameraCore

/// Reading a file's iCloud values waits on the FileProvider daemon, so the app must
/// not do it for the files in its own container, which are never in iCloud Drive.
final class iCloudFileStatusUtilTests: XCTestCase {

    private let phoneHome = "/var/mobile/Containers/Data/Application/6A2F9D0B-F7B0-4E9B-AFE5-A214796D3943"
    private let macContainerHome = "/Users/someone/Library/Containers/me.freas.encamera/Data"

    private func readsICloudValues(of path: String, home: String) -> Bool {
        var didRead = false
        _ = iCloudFileStatusUtil.getStatus(for: URL(fileURLWithPath: path), home: home) { _ in
            didRead = true
            return URLResourceValues()
        }
        return didRead
    }

    func testAFileInTheAppContainerIsAnsweredWithoutReadingItsICloudValues() {
        let file = "/Library/Caches/CloudKitBlobs/photo.encimage"
        XCTAssertFalse(readsICloudValues(of: phoneHome + file, home: phoneHome))
        XCTAssertFalse(readsICloudValues(of: "/private" + phoneHome + file, home: phoneHome))
        XCTAssertFalse(readsICloudValues(of: phoneHome + file, home: "/private" + phoneHome))
        XCTAssertFalse(readsICloudValues(of: macContainerHome + file, home: macContainerHome))

        let status = iCloudFileStatusUtil.getStatus(for: URL(fileURLWithPath: phoneHome + file), home: phoneHome) { _ in
            URLResourceValues()
        }
        XCTAssertEqual(status.downloadState, .notUbiquitous)
        XCTAssertFalse(status.needsDownload)
    }

    func testAFileOutsideTheAppContainerIsStillAskedAbout() {
        let iCloudDrive = "/private/var/mobile/Library/Mobile Documents/iCloud~me~freas~encamera/Documents/photo.encimage"
        XCTAssertTrue(readsICloudValues(of: iCloudDrive, home: phoneHome))
        XCTAssertTrue(readsICloudValues(of: phoneHome + "-other/photo.encimage", home: phoneHome))
        XCTAssertTrue(readsICloudValues(of: "/var/mobile/Containers/Shared/AppGroup/1/File Provider Storage/a.mov", home: phoneHome))
    }

    func testListingPrefetchesICloudValuesOnlyOutsideTheAppContainer() {
        let local = URL(fileURLWithPath: phoneHome + "/Documents/Album")
        let iCloudDrive = URL(fileURLWithPath: "/private/var/mobile/Library/Mobile Documents/iCloud~me~freas~encamera/Album")
        XCTAssertTrue(iCloudFileStatusUtil.resourceKeys(forListing: local, home: phoneHome).isEmpty)
        XCTAssertEqual(iCloudFileStatusUtil.resourceKeys(forListing: iCloudDrive, home: phoneHome),
                       iCloudFileStatusUtil.resourceKeys)
    }

    /// An unsandboxed process has the user's home folder, which holds iCloud Drive.
    func testAMacUsersHomeFolderIsNotAnAppContainer() {
        let home = "/Users/someone"
        XCTAssertTrue(readsICloudValues(of: home + "/Library/Mobile Documents/com~apple~CloudDocs/a.mov", home: home))
        XCTAssertTrue(readsICloudValues(of: home + "/Desktop/a.mov", home: home))
    }
}
