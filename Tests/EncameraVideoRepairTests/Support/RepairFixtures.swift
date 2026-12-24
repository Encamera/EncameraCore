//
//  RepairFixtures.swift
//  EncameraVideoRepairTests
//
//  ENC3 files damaged the way two devices re-encrypting one video damage them.
//

import EncameraCore
import XCTest
@testable import EncameraVideoRepair

/// One encryption of a video: its header and its chunks.
struct EncryptedRun {
    let header: SeekableEncryptedHeader
    let chunks: [Data]

    func file(withChunks chunks: [Data]? = nil) -> Data {
        header.encoded() + (chunks ?? self.chunks).reduce(Data(), +)
    }
}

class VideoRepairTestCase: XCTestCase {

    static let chunkSize = 16 * 1024

    let key = PrivateKey(keyBytes: [UInt8](0..<32), creationDate: Date(timeIntervalSince1970: 0))
    let otherKey = PrivateKey(keyBytes: [UInt8](repeating: 0x42, count: 32), creationDate: Date(timeIntervalSince1970: 0))
    private(set) var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("video-repair-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A movie-like plaintext: an `ftyp` box, then bytes that are not uniform. Six
    /// chunks, the last one short.
    func makeVideo(byteCount: Int = 5 * chunkSize + 1234) -> Data {
        var video = Data([0, 0, 0, 0x18]) + Data("ftypqt  ".utf8)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        while video.count < byteCount {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let random = UInt8(truncatingIfNeeded: state >> 33)
            video.append(random & 0b1000_0001 == 0 ? 0 : random)
        }
        return video
    }

    /// Encrypts `video` under a file ID of its own, as each device did.
    func encrypt(_ video: Data, key: PrivateKey? = nil, metadata: Data? = nil) throws -> EncryptedRun {
        let source = directory.appendingPathComponent(UUID().uuidString)
        let destination = directory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        try video.write(to: source)
        let header = try SeekableEncryptedWriter(keyBytes: (key ?? self.key).keyBytes, chunkSize: Self.chunkSize)
            .encrypt(source: source, destination: destination, metadata: metadata)
        let file = try Data(contentsOf: destination)
        let geometry = header.geometry
        let chunks = (0..<header.chunkCount).map { index -> Data in
            let start = geometry.ciphertextOffset(ofChunk: index)
            return file.subdata(in: start..<(start + geometry.ciphertextSize(ofChunk: index)))
        }
        return EncryptedRun(header: header, chunks: chunks)
    }

    func assertThrows<Value>(_ expected: VideoRepairError, file: StaticString = #filePath, line: UInt = #line,
                             _ body: () async throws -> Value) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? VideoRepairError, expected, file: file, line: line)
        }
    }

    func corrupted(_ chunk: Data) -> Data {
        var chunk = chunk
        chunk[chunk.startIndex + 100] ^= 1
        return chunk
    }
}

/// Serves chunks from memory and records which were read.
final class RecordingChunkProvider: SeekableChunkProviding, @unchecked Sendable {
    private let chunks: [Data]
    private let lock = NSLock()
    private var reads: [Int] = []

    init(_ chunks: [Data]) { self.chunks = chunks }

    var readIndices: [Int] { lock.withLock { reads } }

    func ciphertextChunk(at index: Int) async throws -> Data {
        lock.withLock { reads.append(index) }
        return chunks[index]
    }
}
