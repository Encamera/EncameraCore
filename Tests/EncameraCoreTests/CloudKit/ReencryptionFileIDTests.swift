//
//  ReencryptionFileIDTests.swift
//  EncameraCoreTests
//
//  The derived ENC3 file ID of a migration's re-encryption. Every device and every
//  app version has to derive the same one for the same video.
//

import CryptoKit
import XCTest
@testable import EncameraCore

final class ReencryptionFileIDTests: XCTestCase {

    private let key = [UInt8](0..<32)
    private let mediaID = "1D95DA71-C92A-435B-88DF-EE775189F86D"

    private func deriveFileID(key: [UInt8]? = nil,
                              mediaID: String? = nil,
                              plaintext: String = "abc",
                              chunkSize: Int = SeekableEncryptedFormat.defaultChunkSize) -> Data {
        let digest = PlaintextDigest()
        digest.append(Data(plaintext.utf8))
        let result = digest.result
        return MigrationReencryptionFileID.deriveFileID(keyBytes: key ?? self.key,
                                                        mediaID: mediaID ?? self.mediaID,
                                                        plaintextSHA256: result.sha256,
                                                        plaintextLength: result.length,
                                                        chunkSize: chunkSize)
    }

    // These vectors are frozen. If this test fails, the derivation has changed, and
    // devices on different versions would write chunks that do not open under each
    // other's headers. Do not regenerate them; revert the change.
    // Computed independently with Python's hashlib (sha256, and blake2b with key and digest_size=16).
    func testGoldenVectors() {
        let vectors: [(key: String, mediaID: String, plaintext: String, chunkSize: Int, fileID: String)] = [
            ("0000000000000000000000000000000000000000000000000000000000000000", "", "", 4194304,
             "5189dd12ab76fe0f910ac77e8ed9b95f"),
            ("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "1D95DA71-C92A-435B-88DF-EE775189F86D", "abc", 4194304,
             "ecc299f819dba9ef6c66469af924c1c1"),
            ("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "1D95DA71-C92A-435B-88DF-EE775189F86D", "abc", 65536,
             "bfafb2352eaf4295b2ab0618204fdddd"),
            ("8f3a1c5db02e47698a4dfe12c7b3055e9d6420fbca1837245f0e9b6d13c8a7f4", "vidéo-ü", "Encamera", 4194304,
             "498dbeb371789bc8553a689fb6eb7466"),
        ]
        for vector in vectors {
            let fileID = deriveFileID(key: Self.bytes(fromHex: vector.key), mediaID: vector.mediaID,
                                      plaintext: vector.plaintext, chunkSize: vector.chunkSize)
            XCTAssertEqual(fileID.map { String(format: "%02x", $0) }.joined(), vector.fileID)
        }
    }

    func testSameInputsGiveTheSameFileID() {
        XCTAssertEqual(deriveFileID(), deriveFileID())
        XCTAssertEqual(deriveFileID().count, SeekableEncryptedHeader.fileIDBytes)
    }

    func testKeyMediaIDPlaintextAndChunkSizeEachChangeTheFileID() {
        let ids = [deriveFileID(),
                   deriveFileID(key: [UInt8](1..<33)),
                   deriveFileID(mediaID: "2D95DA71-C92A-435B-88DF-EE775189F86D"),
                   deriveFileID(plaintext: "abd"),
                   deriveFileID(chunkSize: 1024)]
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testDigestDoesNotDependOnHowThePlaintextWasSplit() {
        let whole = PlaintextDigest()
        whole.append(Data("a longer plaintext".utf8))
        let pieces = PlaintextDigest()
        for byte in "a longer plaintext".utf8 { pieces.append(Data([byte])) }
        XCTAssertEqual(whole.result.sha256, pieces.result.sha256)
        XCTAssertEqual(whole.result.length, pieces.result.length)
    }

    private static func bytes(fromHex hex: String) -> [UInt8] {
        let characters = Array(hex)
        return stride(from: 0, to: characters.count, by: 2).map { UInt8(String(characters[$0...$0 + 1]), radix: 16)! }
    }
}
