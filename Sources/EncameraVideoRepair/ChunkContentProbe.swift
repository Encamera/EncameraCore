//
//  ChunkContentProbe.swift
//  EncameraVideoRepair
//

import EncameraCore
import Foundation

/// Tells whether a key decrypts a chunk to real content without authenticating it,
/// so without needing the file ID. The right key gives video data, whose bytes are
/// unevenly distributed; a wrong one gives uniform noise.
///
/// Says which key to go on with, and nothing more: the bytes are unauthenticated.
enum ChunkContentProbe {

    /// How far the byte distribution has to be from uniform, in standard deviations.
    /// Noise stays within about 3.
    private static let contentThreshold = 12.0

    /// The fewest bytes whose distribution says anything.
    private static let minimumLength = 4096

    /// - Parameter isFirstChunk: whether the chunk holds the start of the file,
    ///   where a movie's `ftyp` box is conclusive on its own.
    static func holdsContent(ciphertext: [UInt8], keyBytes: [UInt8], isFirstChunk: Bool) -> Bool {
        let nonceBytes = SeekableChunkGeometry.nonceBytes
        let length = ciphertext.count - SeekableChunkGeometry.chunkOverhead
        guard length > 0,
              let cipher = UnauthenticatedChunkCipher(chunkNonce: Array(ciphertext[0..<nonceBytes]), keyBytes: keyBytes),
              let plaintext = cipher.decryptWithoutAuthenticating(ciphertext[nonceBytes..<(nonceBytes + length)]) else {
            return false
        }
        if isFirstChunk, length >= 8, plaintext[4..<8].elementsEqual("ftyp".utf8) { return true }
        guard length >= minimumLength else { return false }
        return deviationFromUniform(plaintext) > contentThreshold
    }

    /// The chi-square statistic of the byte histogram, in standard deviations from
    /// what uniform bytes give (255 degrees of freedom).
    static func deviationFromUniform(_ bytes: [UInt8]) -> Double {
        var counts = [Int](repeating: 0, count: 256)
        for byte in bytes { counts[Int(byte)] += 1 }
        let expected = Double(bytes.count) / 256
        let chiSquare = counts.reduce(0.0) { $0 + (Double($1) - expected) * (Double($1) - expected) } / expected
        return (chiSquare - 255) / 510.0.squareRoot()
    }
}
