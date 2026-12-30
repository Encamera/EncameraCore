//
//  CloudKitAlbumMarkerConcurrencyTests.swift
//  EncameraCoreTests
//
//  `album.json` is written by the user's changes and, off the main thread, by
//  the album record's save when it clears the dirty flag. Neither may overwrite
//  the other: a change made while a save finishes stays, and stays dirty.
//

import XCTest
@testable import EncameraCore

final class CloudKitAlbumMarkerConcurrencyTests: XCTestCase {

    private var previousMakeStore: (@Sendable (String) -> CloudKitMediaStoring)!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let store = MockCloudKitMediaStore()
        // The save each change starts fails, so only the test clears the flag.
        store.accountAvailableValue = false
        previousMakeStore = CloudKitStoreProvider.makeStore
        CloudKitStoreProvider.makeStore = { _ in store }
    }

    override func tearDownWithError() throws {
        CloudKitStoreProvider.makeStore = previousMakeStore
        try super.tearDownWithError()
    }

    func testCoverChangeSurvivesASaveFinishingAtTheSameTime() throws {
        let key = PrivateKey(keyBytes: (0..<32).map { _ in UInt8.random(in: 0...255) }, creationDate: Date())
        let keyManager = DemoKeyManager(keys: [key])
        keyManager.currentKey = key
        let albumManager = AlbumManager(keyManager: keyManager, syncedDataStore: nil)
        let albumID = UUID().uuidString
        let album = Album(name: "marker-race", storageOption: .cloudKit, creationDate: Date(), key: key, albumID: albumID)
        defer { try? CloudKitAlbumMarker.remove(albumID: albumID) }

        var lost = 0
        for _ in 0..<500 {
            let pushed = CloudKitAlbumMarker(album: album, isHidden: false, dirty: true)
            try pushed.write(albumID: albumID)
            let cover = UUID().uuidString
            DispatchQueue.concurrentPerform(iterations: 2) { side in
                if side == 0 {
                    try? CloudKitAlbumMarker.clearDirty(albumID: albumID, ifUnchangedFrom: pushed)
                } else {
                    albumManager.updateCloudKitAlbumMarker(album) { $0.coverMediaID = cover }
                }
            }
            if CloudKitAlbumMarker.read(albumID: albumID)?.coverMediaID != cover { lost += 1 }
        }

        XCTAssertEqual(lost, 0, "a save finishing overwrote the cover the user had just set")
    }
}
