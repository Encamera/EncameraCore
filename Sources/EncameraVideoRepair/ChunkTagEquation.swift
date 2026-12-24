//
//  ChunkTagEquation.swift
//  EncameraVideoRepair
//

import EncameraCore
import Foundation

/// One ENC3 chunk's authentication tag, read as a linear equation in the file ID
/// the chunk was encrypted with.
///
/// Poly1305 evaluates a polynomial whose coefficients are the message's 16-byte
/// blocks. With the key known, everything in that message is known except the file
/// ID in the additional data, `"ENC3" || fileID || index || chunkCount ||
/// plaintextLength`. The ID's first 12 bytes fall in the first block and its last 4
/// in the second, so the tag gives one equation in two unknowns, and two chunks
/// encrypted under the same ID determine it.
///
/// A solution is only a candidate. It counts once a chunk authenticates under it.
struct ChunkTagEquation {
    /// Coefficients of the ID's first 12 bytes and last 4 bytes, as little-endian
    /// integers.
    private let firstPartCoefficient: Poly1305Field
    private let lastPartCoefficient: Poly1305Field
    /// The polynomial with the file ID set to zero.
    private let constant: Poly1305Field
    /// The tag less the one-time pad, modulo 2^128. The polynomial's value is this
    /// plus 0, 1, 2 or 3 times 2^128, because the tag drops the bits above it.
    private let remainder: (low: UInt64, high: UInt64)

    /// - Parameters:
    ///   - ciphertext: the whole chunk: nonce, ciphertext and tag.
    ///   - header: supplies the chunk count and plaintext length. Its file ID is
    ///     not used.
    init?(ciphertext: [UInt8], index: Int, header: SeekableEncryptedHeader, keyBytes: [UInt8]) {
        let nonceBytes = SeekableChunkGeometry.nonceBytes
        let tagBytes = SeekableChunkGeometry.tagBytes
        guard ciphertext.count >= nonceBytes + tagBytes else { return nil }
        let sealed = ciphertext[nonceBytes..<(ciphertext.count - tagBytes)]

        let nonce = Array(ciphertext[0..<nonceBytes])
        guard let oneTimeKey = UnauthenticatedChunkCipher(chunkNonce: nonce, keyBytes: keyBytes)?
            .oneTimeAuthenticationKey() else { return nil }
        let r = Poly1305Field(low: oneTimeKey.littleEndianUInt64(at: 0) & 0x0FFF_FFFC_0FFF_FFFF,
                              high: oneTimeKey.littleEndianUInt64(at: 8) & 0x0FFF_FFFC_0FFF_FFFC)

        var additionalData = SeekableEncryptedHeader.magic
        additionalData += [UInt8](repeating: 0, count: SeekableEncryptedHeader.fileIDBytes)
        for value in [index, header.chunkCount, header.plaintextLength] {
            additionalData += withUnsafeBytes(of: UInt64(value).bigEndian, Array.init)
        }

        var total = Poly1305Field.zero
        var blockCount = 0
        // Each section is padded to a whole block with zeros.
        func absorb(_ bytes: UnsafeRawBufferPointer) {
            var offset = 0
            while offset < bytes.count {
                var low: UInt64 = 0
                var high: UInt64 = 0
                if bytes.count - offset >= 16 {
                    low = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                    high = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self))
                } else {
                    for position in 0..<(bytes.count - offset) {
                        let byte = UInt64(bytes[offset + position])
                        if position < 8 { low |= byte << (8 * position) } else { high |= byte << (8 * (position - 8)) }
                    }
                }
                total = (total + Poly1305Field(low: low, high: high, top: 1)) * r
                blockCount += 1
                offset += 16
            }
        }
        additionalData.withUnsafeBytes(absorb)
        sealed.withUnsafeBytes(absorb)
        let lengths = [UInt64(additionalData.count).littleEndian, UInt64(sealed.count).littleEndian]
        lengths.withUnsafeBytes(absorb)

        constant = total
        firstPartCoefficient = r.raised(to: blockCount) * Poly1305Field(low: 1 << 32)
        lastPartCoefficient = r.raised(to: blockCount - 1)

        let tagStart = ciphertext.count - tagBytes
        let (low, borrow) = ciphertext.littleEndianUInt64(at: tagStart)
            .subtractingReportingOverflow(oneTimeKey.littleEndianUInt64(at: 16))
        let high = ciphertext.littleEndianUInt64(at: tagStart + 8)
            &- oneTimeKey.littleEndianUInt64(at: 24) &- (borrow ? 1 : 0)
        remainder = (low, high)
    }

    /// The file ID both chunks were encrypted with, or nil when they have none in
    /// common. Two unrelated chunks give a false ID with a chance of about 2^-94.
    static func solveForSharedFileID(_ first: ChunkTagEquation, _ second: ChunkTagEquation) -> Data? {
        let (a1, b1) = (first.firstPartCoefficient, first.lastPartCoefficient)
        let (a2, b2) = (second.firstPartCoefficient, second.lastPartCoefficient)
        guard let inverse = (a1 * b2 - a2 * b1).inverse else { return nil }
        for top1 in 0..<UInt64(4) {
            let e1 = Poly1305Field(low: first.remainder.low, high: first.remainder.high, top: top1) - first.constant
            for top2 in 0..<UInt64(4) {
                let e2 = Poly1305Field(low: second.remainder.low, high: second.remainder.high, top: top2) - second.constant
                let firstPart = ((e1 * b2 - e2 * b1) * inverse).canonical
                let lastPart = ((a1 * e2 - a2 * e1) * inverse).canonical
                guard firstPart.top == 0, firstPart.high < 1 << 32,
                      lastPart.top == 0, lastPart.high == 0, lastPart.low < 1 << 32 else { continue }
                var fileID = Data()
                withUnsafeBytes(of: firstPart.low.littleEndian) { fileID.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt32(firstPart.high).littleEndian) { fileID.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt32(lastPart.low).littleEndian) { fileID.append(contentsOf: $0) }
                return fileID
            }
        }
        return nil
    }
}

private extension Array where Element == UInt8 {
    func littleEndianUInt64(at offset: Int) -> UInt64 {
        withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }
}
