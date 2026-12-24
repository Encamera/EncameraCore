//
//  HeaderMismatchDiagnosisTests.swift
//  EncameraVideoRepairTests
//

import EncameraCore
import XCTest
@testable import EncameraVideoRepair

final class HeaderMismatchDiagnosisTests: VideoRepairTestCase {

    private func diagnose(_ header: SeekableEncryptedHeader, _ chunks: [Data],
                          keys: [PrivateKey]? = nil) async throws -> HeaderMismatchDiagnosis {
        try await HeaderMismatchDiagnosis.diagnose(header: header, chunks: RecordingChunkProvider(chunks), keys: keys ?? [key])
    }

    private func assertRepairable(_ diagnosis: HeaderMismatchDiagnosis, runs expected: [EncryptionRun],
                                  file: StaticString = #filePath, line: UInt = #line) {
        guard case .repairable(let foundKey, let runs) = diagnosis else {
            return XCTFail("expected repairable, got \(diagnosis)", file: file, line: line)
        }
        XCTAssertEqual(foundKey, key, file: file, line: line)
        XCTAssertEqual(runs, expected, file: file, line: line)
    }

    private func assertUnknown(_ diagnosis: HeaderMismatchDiagnosis, file: StaticString = #filePath, line: UInt = #line) {
        guard case .unknown = diagnosis else { return XCTFail("expected unknown, got \(diagnosis)", file: file, line: line) }
    }

    func testHealthyFileIsReportedHealthyAfterOneChunk() async throws {
        let run = try encrypt(makeVideo())
        let provider = RecordingChunkProvider(run.chunks)
        let diagnosis = try await HeaderMismatchDiagnosis.diagnose(header: run.header, chunks: provider, keys: [otherKey, key])
        guard case .healthy = diagnosis else { return XCTFail("expected healthy, got \(diagnosis)") }
        XCTAssertEqual(provider.readIndices, [0])
    }

    func testHeaderFromAnotherRunIsRepairable() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        let diagnosis = try await diagnose(committed.header, uploaded.chunks)
        assertRepairable(diagnosis, runs: [EncryptionRun(fileID: uploaded.header.fileID, chunkIndices: Array(0..<6))])
    }

    /// One pass over the chunks, plus the one that has to be proven under the ID it
    /// helped find: over CloudKit every read is a download.
    func testRecoveryReadsEachChunkAboutOnce() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        let provider = RecordingChunkProvider(uploaded.chunks)
        _ = try await HeaderMismatchDiagnosis.diagnose(header: committed.header, chunks: provider, keys: [key])
        XCTAssertLessThanOrEqual(provider.readIndices.count, uploaded.chunks.count + 1)
    }

    func testChunksFromTwoRunsAreGroupedByFileID() async throws {
        let video = makeVideo()
        let (committed, first, second) = (try encrypt(video), try encrypt(video), try encrypt(video))
        let mixed = [second.chunks[0]] + first.chunks[1...3] + second.chunks[4...4] + first.chunks[5...5]
        let diagnosis = try await diagnose(committed.header, Array(mixed))
        assertRepairable(diagnosis, runs: [EncryptionRun(fileID: first.header.fileID, chunkIndices: [1, 2, 3, 5]),
                                           EncryptionRun(fileID: second.header.fileID, chunkIndices: [0, 4])])
    }

    /// A single chunk gives one equation, which is not enough to find an unknown ID,
    /// but one that belongs to the header needs none.
    func testALoneChunkOfTheHeadersOwnRunIsRecognized() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        var chunks = uploaded.chunks
        chunks[3] = committed.chunks[3]
        let diagnosis = try await diagnose(committed.header, chunks)
        assertRepairable(diagnosis, runs: [EncryptionRun(fileID: uploaded.header.fileID, chunkIndices: [0, 1, 2, 4, 5]),
                                           EncryptionRun(fileID: committed.header.fileID, chunkIndices: [3])])
    }

    /// One chunk gives one equation in two unknowns, so its run's file ID cannot be
    /// found, and the video is reported damaged rather than guessed at.
    func testALoneChunkOfAnUnknownRunIsReportedAsDamaged() async throws {
        let video = makeVideo()
        let (committed, first, second) = (try encrypt(video), try encrypt(video), try encrypt(video))
        var chunks = first.chunks
        chunks[5] = second.chunks[5]
        guard case .damaged(_, let runs, let unreadable) = try await diagnose(committed.header, chunks) else {
            return XCTFail("expected damaged")
        }
        XCTAssertEqual(unreadable, [5])
        XCTAssertEqual(runs, [EncryptionRun(fileID: first.header.fileID, chunkIndices: Array(0..<5))])
    }

    func testRunsOfEqualSizeAreOrderedByFileID() async throws {
        let video = makeVideo()
        let (committed, first, second) = (try encrypt(video), try encrypt(video), try encrypt(video))
        let mixed = Array(first.chunks[0..<3] + second.chunks[3..<6])
        guard case .repairable(_, let runs) = try await diagnose(committed.header, mixed) else {
            return XCTFail("expected repairable")
        }
        let ids = runs.map(\.fileID)
        XCTAssertEqual(Set(ids), [first.header.fileID, second.header.fileID])
        XCTAssertTrue(ids[0].lexicographicallyPrecedes(ids[1]))
    }

    func testFlippedBitInTheFileIDIsRepairable() async throws {
        let run = try encrypt(makeVideo())
        var fileID = run.header.fileID
        fileID[5] ^= 0b0001_0000
        let diagnosis = try await diagnose(run.header.replacingFileID(with: fileID), run.chunks)
        assertRepairable(diagnosis, runs: [EncryptionRun(fileID: run.header.fileID, chunkIndices: Array(0..<6))])
    }

    func testWrongKeysGiveUnknown() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        let thirdKey = PrivateKey(keyBytes: [UInt8](repeating: 0x07, count: 32), creationDate: Date())
        assertUnknown(try await diagnose(committed.header, uploaded.chunks, keys: [otherKey, thirdKey]))
        assertUnknown(try await diagnose(committed.header, uploaded.chunks, keys: []))
    }

    func testRightKeyIsFoundAmongSeveral() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        let diagnosis = try await diagnose(committed.header, uploaded.chunks, keys: [otherKey, key])
        assertRepairable(diagnosis, runs: [EncryptionRun(fileID: uploaded.header.fileID, chunkIndices: Array(0..<6))])
    }

    func testOneCorruptedChunkIsReportedAsDamaged() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        for corruptedIndex in [0, 2, 5] {
            var chunks = uploaded.chunks
            chunks[corruptedIndex] = corrupted(chunks[corruptedIndex])
            guard case .damaged(let foundKey, let runs, let unreadable) = try await diagnose(committed.header, chunks) else {
                return XCTFail("expected damaged for chunk \(corruptedIndex)")
            }
            XCTAssertEqual(foundKey, key)
            XCTAssertEqual(unreadable, [corruptedIndex])
            XCTAssertEqual(runs.map(\.chunkIndices.count), [5])
        }
    }

    func testAShortLastChunkIsHandled() async throws {
        let video = makeVideo(byteCount: 2 * Self.chunkSize + 1)
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        XCTAssertEqual(uploaded.chunks.last?.count, 1 + SeekableChunkGeometry.chunkOverhead, "precondition")
        let diagnosis = try await diagnose(committed.header, uploaded.chunks)
        assertRepairable(diagnosis, runs: [EncryptionRun(fileID: uploaded.header.fileID, chunkIndices: [0, 1, 2])])
    }

    func testInconsistentSizesGiveUnknown() async throws {
        let run = try encrypt(makeVideo())
        let header = SeekableEncryptedHeader(chunkSize: run.header.chunkSize, plaintextLength: run.header.plaintextLength,
                                             chunkCount: run.header.chunkCount + 1, fileID: run.header.fileID,
                                             encryptedMetadata: Data())
        assertUnknown(try await diagnose(header, run.chunks))
    }

    func testCancellationStopsTheDiagnosis() async throws {
        let video = makeVideo()
        let (committed, uploaded) = (try encrypt(video), try encrypt(video))
        let task = Task { [key] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await HeaderMismatchDiagnosis.diagnose(header: committed.header,
                                                              chunks: RecordingChunkProvider(uploaded.chunks), keys: [key])
        }
        do {
            _ = try await task.value
            XCTFail("a cancelled diagnosis must throw")
        } catch is CancellationError {}
    }

    func testNoiseIsNotTakenForContent() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<50 {
            let noise = (0..<65_536).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
            XCTAssertLessThan(ChunkContentProbe.deviationFromUniform(noise), 8)
        }
    }
}
