//
//  LocalFileRepairTests.swift
//  EncameraVideoRepairTests
//

import EncameraCore
import XCTest
@testable import EncameraVideoRepair

final class LocalFileRepairTests: VideoRepairTestCase {

    private var file: URL { directory.appendingPathComponent("1D95DA71-C92A-435B-88DF-EE775189F86D.encvideo") }

    private func writeFile(_ contents: Data) throws { try contents.write(to: file) }

    private func decryptedFile() async throws -> Data {
        let reader = try SeekableEncryptedReader.forFile(file, keyBytes: key.keyBytes)
        return try await reader.plaintext(range: 0..<reader.header.plaintextLength)
    }

    private func directoryContents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
    }

    func testLooksRepairableOnlyForAMismatchedHeader() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        let repair = LocalVideoFileRepair()
        try writeFile(committed.file(withChunks: uploaded.chunks))
        let mismatched = await repair.looksRepairable(fileAt: file, keys: [otherKey, key])
        let wrongKey = await repair.looksRepairable(fileAt: file, keys: [otherKey])
        try writeFile(committed.file())
        let healthy = await repair.looksRepairable(fileAt: file, keys: [key])
        try writeFile(Data("ENC2".utf8) + committed.file().dropFirst(4))
        let notENC3 = await repair.looksRepairable(fileAt: file, keys: [key])
        XCTAssertEqual([mismatched, wrongKey, healthy, notENC3], [true, false, false, false])
    }

    func testRepairedFileDecryptsToTheOriginal() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        try writeFile(committed.file(withChunks: uploaded.chunks))
        let damagedSize = file.fileSizeBytes()

        let outcome = try await LocalVideoFileRepair().repairFile(at: file, keys: [otherKey, key])

        XCTAssertEqual(outcome, .repaired)
        let decrypted = try await decryptedFile()
        XCTAssertEqual(decrypted, video)
        XCTAssertEqual(file.fileSizeBytes(), damagedSize)
        XCTAssertEqual(try directoryContents(), [file.lastPathComponent], "nothing is left beside the file")
        let again = try await LocalVideoFileRepair().repairFile(at: file, keys: [key])
        XCTAssertEqual(again, .alreadyHealthy)
    }

    func testRepairKeepsTheEmbeddedMetadata() async throws {
        let video = makeVideo()
        let metadata = Data(#"{"note":"from the original"}"#.utf8)
        let (committed, uploaded) = (try encrypt(video, metadata: metadata), try encrypt(video, metadata: metadata))
        try writeFile(committed.file(withChunks: uploaded.chunks))

        let outcome = try await LocalVideoFileRepair().repairFile(at: file, keys: [key])

        XCTAssertEqual(outcome, .repaired)
        XCTAssertEqual(try SeekableEncryptedReader.forFile(file, keyBytes: key.keyBytes).metadata(), metadata)
        let decrypted = try await decryptedFile()
        XCTAssertEqual(decrypted, video)
    }

    /// Here the metadata was sealed under the ID the chunks still have.
    func testAnAlteredFileIDIsRepairedWithItsMetadata() async throws {
        let video = makeVideo()
        let metadata = Data("metadata".utf8)
        let run = try encrypt(video, metadata: metadata)
        var fileID = run.header.fileID
        fileID[0] ^= 1
        try writeFile(run.header.replacingFileID(with: fileID).encoded() + run.chunks.reduce(Data(), +))

        let outcome = try await LocalVideoFileRepair().repairFile(at: file, keys: [key])

        XCTAssertEqual(outcome, .repaired)
        XCTAssertEqual(try SeekableEncryptedReader.forFile(file, keyBytes: key.keyBytes).metadata(), metadata)
    }

    func testUnreadableMetadataStopsTheRepair() async throws {
        let video = makeVideo()
        let metadata = Data("metadata".utf8)
        let (committed, uploaded) = (try encrypt(video, metadata: metadata), try encrypt(video, metadata: metadata))
        var damaged = committed.file(withChunks: uploaded.chunks)
        damaged[SeekableEncryptedHeader.fixedSize + 30] ^= 1
        try writeFile(damaged)

        await assertThrows(.metadataUnreadable) { try await LocalVideoFileRepair().repairFile(at: self.file, keys: [self.key]) }
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }

    func testChunksFromTwoRunsAreRepairedIntoOneFile() async throws {
        let video = makeVideo()
        let (committed, first, second) = (try encrypt(video), try encrypt(video), try encrypt(video))
        let mixed = Array(first.chunks[0..<4] + second.chunks[4..<6])
        try writeFile(committed.file(withChunks: mixed))

        let outcome = try await LocalVideoFileRepair().repairFile(at: file, keys: [key])

        XCTAssertEqual(outcome, .repaired)
        let decrypted = try await decryptedFile()
        XCTAssertEqual(decrypted, video)
        let header = try SeekableEncryptedHeader.read(fromFileAt: file).header
        XCTAssertEqual(header.fileID, first.header.fileID)
        let chunk = try await FileChunkProvider(fileURL: file, geometry: header.geometry).ciphertextChunk(at: 0)
        XCTAssertEqual(chunk, first.chunks[0], "chunks of the largest run are kept byte for byte")
    }

    func testRepairedFileCarriesTheKeyStamp() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        try writeFile(committed.file(withChunks: uploaded.chunks))
        XCTAssertNil(KeyStampSlot.readStamp(url: file), "precondition")
        _ = try await LocalVideoFileRepair().repairFile(at: file, keys: [key])
        XCTAssertEqual(KeyStampSlot.readStamp(url: file), key.stampPrefix)
    }

    func testDamagedChunkLeavesTheOriginalByteForByte() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        var chunks = uploaded.chunks
        chunks[2] = corrupted(chunks[2])
        let damaged = committed.file(withChunks: chunks)
        try writeFile(damaged)

        let outcome = try await LocalVideoFileRepair().repairFile(at: file, keys: [key])

        XCTAssertEqual(outcome, .damaged(unreadableChunks: [2]))
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        XCTAssertEqual(try directoryContents(), [file.lastPathComponent])
    }

    func testAKeyThatDoesNotFitLeavesTheOriginalAlone() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        let damaged = committed.file(withChunks: uploaded.chunks)
        try writeFile(damaged)
        let outcome = try await LocalVideoFileRepair().repairFile(at: file, keys: [otherKey])
        XCTAssertEqual(outcome, .noKeyFits)
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }

    func testFailureBeforeTheSwapLeavesTheOriginalAndNoTemporaryFile() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        let damaged = committed.file(withChunks: uploaded.chunks)
        try writeFile(damaged)
        let repair = LocalVideoFileRepair(availableBytes: { _ in nil }) { copy in
            var contents = try Data(contentsOf: copy)
            contents[contents.count - 50] ^= 1
            try contents.write(to: copy)
        }

        await assertThrows(.repairedCopyUnreadable) { try await repair.repairFile(at: self.file, keys: [self.key]) }

        XCTAssertEqual(try Data(contentsOf: file), damaged)
        XCTAssertEqual(try directoryContents(), [file.lastPathComponent])
    }

    func testACopyLeftByAKilledRepairIsRemoved() async throws {
        let run = try encrypt(makeVideo())
        try writeFile(run.file())
        try Data("partial".utf8).write(to: directory.appendingPathComponent(".\(file.lastPathComponent).repair-ABC"))
        _ = try await LocalVideoFileRepair().repairFile(at: file, keys: [key])
        XCTAssertEqual(try directoryContents(), [file.lastPathComponent])
    }

    func testRepairKeepsTheFilesDates() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        try writeFile(committed.file(withChunks: uploaded.chunks))
        let created = Date(timeIntervalSince1970: 1_600_000_000)
        let modified = Date(timeIntervalSince1970: 1_650_000_000)
        try FileManager.default.setAttributes([.creationDate: created, .modificationDate: modified], ofItemAtPath: file.path)
        let keyID = UUID()
        try ExtendedAttributesUtil.setKeyUUID(keyID, for: file)

        _ = try await LocalVideoFileRepair().repairFile(at: file, keys: [key])

        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.creationDate] as? Date, created)
        XCTAssertEqual(attributes[.modificationDate] as? Date, modified)
        XCTAssertEqual(try ExtendedAttributesUtil.getKeyUUID(for: file), keyID)
    }

    func testNotEnoughSpaceFailsBeforeWriting() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        let damaged = committed.file(withChunks: uploaded.chunks)
        try writeFile(damaged)
        let repair = LocalVideoFileRepair(availableBytes: { _ in Int64(damaged.count) - 1 }) { _ in
            XCTFail("no copy may be written")
        }
        await assertThrows(.notEnoughSpace(requiredBytes: Int64(damaged.count))) {
            try await repair.repairFile(at: self.file, keys: [self.key])
        }
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }

    func testATruncatedFileIsRefused() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        try writeFile(committed.file(withChunks: uploaded.chunks).dropLast(10))
        await assertThrows(.fileSizeMismatch) { try await LocalVideoFileRepair().repairFile(at: self.file, keys: [self.key]) }
    }
}
