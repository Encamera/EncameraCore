//
//  Poly1305EquationTests.swift
//  EncameraVideoRepairTests
//

import EncameraCore
import XCTest
@testable import EncameraVideoRepair

final class Poly1305EquationTests: VideoRepairTestCase {

    /// Reference values computed with Python's integers.
    func testFieldArithmeticMatchesReferenceValues() {
        let a = Poly1305Field(low: 0x2233_4455_6677_8899, high: 0xaabb_ccdd_eeff_0011, top: 3)
        let b = Poly1305Field(low: 0x0123_4567_89ab_cdef, high: 0xfedc_ba98_7654_3210, top: 1)
        assertEqual(a, 0x2233445566778899, 0xaabbccddeeff0011, 3)
        assertEqual(a + b, 0x235689bcf023568d, 0xa998877665533221, 1)
        assertEqual(b - a, 0xdef0011223344551, 0x5420edba875531fe, 2)
        assertEqual(a * b, 0xddd109170bf8d539, 0x53bef66905b9f483, 1)
        assertEqual(a.raised(to: 262_149), 0x8a55fe1937f7fd8a, 0x34f8bd4da8514971, 1)
        assertEqual(a.inverse!, 0x3a2418ad3cb3e40, 0x756da72f9584027c, 3)
    }

    func testFieldArithmeticAtTheModulus() {
        let largest = Poly1305Field(low: .max - 5, high: .max, top: 3)
        assertEqual(largest, .max - 5, .max, 3)
        assertEqual(largest + .one, 0, 0, 0)
        assertEqual(Poly1305Field.zero - .one, .max - 5, .max, 3)
        assertEqual(largest * largest, 1, 0, 0)
        XCTAssertNil(Poly1305Field.zero.inverse)
    }

    func testTagEquationHoldsForAKnownFileID() throws {
        let run = try encrypt(makeVideo())
        let equations = try run.chunks.enumerated().map { index, chunk in
            try XCTUnwrap(ChunkTagEquation(ciphertext: [UInt8](chunk), index: index, header: run.header, keyBytes: key.keyBytes))
        }
        for other in equations.dropFirst() {
            XCTAssertEqual(ChunkTagEquation.solveForSharedFileID(equations[0], other), run.header.fileID)
        }
    }

    func testChunksOfDifferentRunsShareNoFileID() throws {
        let video = makeVideo()
        let (first, second) = (try encrypt(video), try encrypt(video))
        let a = try XCTUnwrap(ChunkTagEquation(ciphertext: [UInt8](first.chunks[0]), index: 0,
                                               header: first.header, keyBytes: key.keyBytes))
        let b = try XCTUnwrap(ChunkTagEquation(ciphertext: [UInt8](second.chunks[1]), index: 1,
                                               header: first.header, keyBytes: key.keyBytes))
        XCTAssertNil(ChunkTagEquation.solveForSharedFileID(a, b))
    }

    // Two chunks encrypted with libsodium from Python, under the key 00 01 … 1f. Do not
    // regenerate them; if this fails, revert the change that broke it.
    func testRecoversTheFileIDFromCommittedChunks() throws {
        let chunks = [
            "404142434445464748494a4b4c4d4e4f5051525354555657d7331468cfc65422b4b6ceeef8c200fee1c02c4c9ccfce3ec1834485cecaf64cf513f396aa948904e490dd7c3de49fbdc8311c8000f3c9183d6e9154b41cf9e86d5f4d55bcd0afc5f7ac8e8c1c0874de",
            "58595a5b5c5d5e5f606162636465666768696a6b6c6d6e6f559f9351ed04d763ab43bb6193b2903ac79613d8acd99a0754eeec35a570c893c2090dcfd6bf2a7d870e"
        ].map(Self.bytes(fromHex:))
        let header = SeekableEncryptedHeader(chunkSize: 64, plaintextLength: 90, chunkCount: 2,
                                             fileID: Data(count: 16), encryptedMetadata: Data())
        let equations = try chunks.enumerated().map { index, chunk in
            try XCTUnwrap(ChunkTagEquation(ciphertext: chunk, index: index, header: header, keyBytes: [UInt8](0..<32)))
        }
        XCTAssertEqual(ChunkTagEquation.solveForSharedFileID(equations[0], equations[1]),
                       Data(Self.bytes(fromHex: "9f143a09fe98a095a2f819d236324b3e")))
    }

    private func assertEqual(_ value: Poly1305Field, _ low: UInt64, _ high: UInt64, _ top: UInt64,
                             file: StaticString = #filePath, line: UInt = #line) {
        let canonical = value.canonical
        XCTAssertEqual([canonical.low, canonical.high, canonical.top], [low, high, top], file: file, line: line)
    }

    private static func bytes(fromHex hex: String) -> [UInt8] {
        let characters = Array(hex)
        return stride(from: 0, to: characters.count, by: 2).map { UInt8(String(characters[$0...$0 + 1]), radix: 16)! }
    }
}
