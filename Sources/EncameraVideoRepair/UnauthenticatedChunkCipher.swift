//
//  UnauthenticatedChunkCipher.swift
//  EncameraVideoRepair
//

import Clibsodium
import EncameraCore

/// The XChaCha20 key stream of one ENC3 chunk, without the authentication around it.
///
/// swift-sodium ships libsodium's minimal build, which leaves out
/// `crypto_stream_xchacha20`. XChaCha20 is HChaCha20 over the first 16 bytes of the
/// nonce, giving a key for ChaCha20 with the last 8, and both of those are there.
struct UnauthenticatedChunkCipher {
    private let subkey: [UInt8]
    private let nonce: [UInt8]

    /// - Parameter chunkNonce: the chunk's first 24 bytes.
    init?(chunkNonce: [UInt8], keyBytes: [UInt8]) {
        guard chunkNonce.count == SeekableChunkGeometry.nonceBytes, keyBytes.count == 32 else { return nil }
        var subkey = [UInt8](repeating: 0, count: 32)
        guard crypto_core_hchacha20(&subkey, chunkNonce, keyBytes, nil) == 0 else { return nil }
        self.subkey = subkey
        nonce = Array(chunkNonce[16...])
    }

    /// The chunk's Poly1305 key: the start of the key stream's block 0.
    func oneTimeAuthenticationKey() -> [UInt8]? {
        applyKeyStream(to: [UInt8](repeating: 0, count: 32)[...], startingAtBlock: 0)
    }

    /// What `ciphertext` decrypts to, whether or not the key is right. The text
    /// starts at block 1 of the key stream.
    func decryptWithoutAuthenticating(_ ciphertext: ArraySlice<UInt8>) -> [UInt8]? {
        applyKeyStream(to: ciphertext, startingAtBlock: 1)
    }

    private func applyKeyStream(to input: ArraySlice<UInt8>, startingAtBlock block: UInt64) -> [UInt8]? {
        guard !input.isEmpty else { return [] }
        var output = [UInt8](repeating: 0, count: input.count)
        let status = input.withUnsafeBufferPointer { bytes in
            crypto_stream_chacha20_xor_ic(&output, bytes.baseAddress!, UInt64(bytes.count), nonce, block, subkey)
        }
        return status == 0 ? output : nil
    }
}
