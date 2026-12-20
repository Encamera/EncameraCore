//
//  KeyDiscovery.swift
//  EncameraCore
//
//  Resolves which key encrypted a file (see Documentation/plans/stamp-on-open-local-files.md).
//

import Foundation
import Sodium

/// A confirmed answer to "which key encrypted this file?".
public struct KeyDiscoveryResult: Equatable {
    public let key: PrivateKey
    /// True iff the file's stamp slot already held this key's `stampPrefix` —
    /// the stamping integration uses this to decide whether to (re)write the slot.
    public let stampMatched: Bool
}

/// Why a file did not open, when it did not open.
///
/// Splits the single `nil` that `discoverKey` used to return into the two cases
/// the user needs told apart: "you are missing a key" (actionable — add it) and
/// "these bytes are not readable media" (not actionable by adding a key).
/// Sending someone hunting for a key phrase because their file is damaged is its
/// own harm, so the split is deliberately conservative — see `noKnownKey`.
///
/// How far the split actually reaches: damage that breaks the *structure* is
/// always caught, on every file. Damage confined to the ciphertext body is only
/// caught on a file that names a key this device holds, because AEAD failure is
/// the same event for a wrong key and for altered bytes — the file's own claim
/// about which key wrote it is the only thing that tells them apart. Today that
/// claim is the in-file stamp, and `DiskFileAccess.shouldStampFile` writes it
/// for local files only, so an iCloud Drive file (and any local file not opened
/// since stamping shipped) carries none. Body damage there reports as
/// `noKnownKey`. Widening this needs a trustworthy required-key record for
/// non-local files, not a change to the logic below: the key-UUID xattr does not
/// qualify, since `setKeyUUIDForExistingFiles` speculatively writes the *current*
/// key onto any file missing one, foreign-key media included.
public enum KeyDiscoveryOutcome: Equatable {

    /// A stored key authenticated the first ciphertext block.
    case resolved(KeyDiscoveryResult)

    /// The file parses as encrypted media and has a complete first block, but no
    /// key in the library authenticates it. The overwhelmingly likely cause is a
    /// key this device does not hold — though on an unstamped file this is also
    /// where first-block ciphertext damage lands, since nothing on such a file
    /// names the key that wrote it.
    ///
    /// `requiredStampPrefix` is the file's own stamp when it carries one, for
    /// display via `KeyFingerprint.displayLabel(stampPrefix:)`. An unstamped file
    /// yields nil — the required key is genuinely unknown and must not be named.
    case noKnownKey(requiredStampPrefix: UInt32?)

    /// The bytes are not readable as encrypted media. Either the prologue does
    /// not parse / the first block is incomplete, or the file's own stamp names a
    /// key this device holds and that key still fails to authenticate — which the
    /// AEAD only does when the ciphertext changed under it.
    ///
    /// The second half requires a stamp, so it reaches local files only. See the
    /// note on this enum.
    case unreadable
}

/// Which key opens a piece of ciphertext, when the answer is not `resolved`.
///
/// The two failures need opposite handling. `noKnownKey` means the ciphertext is
/// well-formed and no key in the library authenticates it — the album is LOCKED, and
/// must not be handed the current key. `notProvable` means the input carries no
/// authentication to test at all, so nothing was learned and the caller's existing
/// default is as good as it gets.
public enum KeyResolution: Equatable {

    /// A key in the library authenticated the ciphertext. Definitive.
    case resolved(PrivateKey)

    /// Well-formed ciphertext that no held key opens.
    case noKnownKey

    /// Nothing here can prove a key: a legacy plaintext album name, or bytes too
    /// short to be this format. Every key "succeeds" against such an input, so
    /// reporting a winner would pin a meaningless one.
    case notProvable
}

public struct KeyDiscovery: DebugPrintable {

    private let keyManager: KeyManager

    public init(keyManager: KeyManager) {
        self.keyManager = keyManager
    }

    // MARK: - Resolving a key by proof

    /// The primitive every affordance below is written in terms of: walk the candidate
    /// keys and return the first that `prove` accepts.
    ///
    /// `prove` must be an authenticated decrypt and nothing weaker. `hint` is a
    /// fingerprint to try first — an ordering optimization only, never the answer,
    /// because the things that supply one (a CloudKit record field, a file's stamp
    /// slot) are not covered by the AEAD and can be stale or rewritten. A wrong hint
    /// costs one failed AEAD op and falls through to the rest of the library.
    ///
    /// `storedKeysSnapshot` lets a caller sweeping many items read the key library once
    /// rather than once per item; `KeychainManager.storedKeys()` is a full
    /// `SecItemCopyMatching` with `kSecReturnData` and is the expensive part here.
    func resolveKey(hint: String?,
                    storedKeysSnapshot: [PrivateKey]? = nil,
                    prove: (PrivateKey) -> Bool) -> KeyResolution {
        let storedKeys = storedKeysSnapshot ?? (try? keyManager.storedKeys()) ?? []

        var candidates: [PrivateKey] = []
        var seen = Set<String>()
        func addCandidate(_ key: PrivateKey?) {
            guard let key, seen.insert(key.keyFingerprint).inserted else { return }
            candidates.append(key)
        }

        if let hint {
            addCandidate(storedKeys.first { $0.keyFingerprint == hint })
        }
        addCandidate(keyManager.currentKey)
        for key in storedKeys {
            addCandidate(key)
        }

        for candidate in candidates where prove(candidate) {
            return .resolved(candidate)
        }
        return .noKnownKey
    }

    /// The key that encrypted an album's directory name.
    ///
    /// A name without the `Album_` prefix predates name encryption and is returned
    /// verbatim by every key, so it proves nothing and reports `.notProvable`.
    public func key(forEncryptedAlbumName encryptedName: String,
                    hint: String? = nil,
                    storedKeysSnapshot: [PrivateKey]? = nil) -> KeyResolution {
        guard encryptedName.hasPrefix("Album_") else {
            return .notProvable
        }
        return resolveKey(hint: hint, storedKeysSnapshot: storedKeysSnapshot) { candidate in
            Album.decryptedAlbumName(encryptedName, key: candidate) != nil
        }
    }

    /// The key that encrypted a stream blob — the shape `MediaIndexStore` writes.
    public func key(forCiphertextBlob blob: Data,
                    hint: String? = nil,
                    storedKeysSnapshot: [PrivateKey]? = nil) -> KeyResolution {
        guard blob.count > EncryptedFileFormat.streamHeaderSize else {
            return .notProvable
        }
        return resolveKey(hint: hint, storedKeysSnapshot: storedKeysSnapshot) { candidate in
            (try? MediaIndexStore.decrypt(blob, keyBytes: candidate.keyBytes)) != nil
        }
    }


    /// Resolves the key that encrypted the file at `sourceURL`, or nil when no
    /// stored key decrypts it. Never throws; performs no writes (no stamping,
    /// no xattr, no memo — that's the caller's job).
    ///
    /// Candidate order: stamp matches → xattr hint → current key → remaining
    /// stored keys, deduplicated by uuid. Every candidate — including the
    /// xattr one, which today's open paths trust without verification — is
    /// confirmed by authenticating the first ciphertext block. The file's
    /// prologue and first block are read once; only the AEAD attempt repeats
    /// per candidate.
    public static func discoverKey(for sourceURL: URL, keyManager: KeyManager) async -> KeyDiscoveryResult? {
        await discoverKey(for: sourceURL, keyManager: keyManager, onAttempt: nil)
    }

    /// Internal variant with an attempt observer so tests can assert
    /// candidate ordering.
    static func discoverKey(
        for sourceURL: URL,
        keyManager: KeyManager,
        onAttempt: ((PrivateKey) -> Void)?
    ) async -> KeyDiscoveryResult? {
        guard case .resolved(let result) = await discoverKeyOutcome(for: sourceURL, keyManager: keyManager, onAttempt: onAttempt) else {
            return nil
        }
        return result
    }

    /// The same sweep as `discoverKey`, reporting *why* it failed when it fails.
    ///
    /// Same candidate order, same proof (authenticating the first ciphertext
    /// block), same guarantees: never throws, performs no writes.
    ///
    /// `storedKeysSnapshot` lets a caller sweeping a whole album read the key
    /// library once instead of once per file. `KeychainManager.storedKeys()` is
    /// a `SecItemCopyMatching` over every stored key with `kSecReturnData`, so
    /// on the per-image path it was the single most expensive thing here —
    /// measured at ~0.39ms per call on an iPhone 12 Pro holding ONE key, and it
    /// grows with the library. Pass nil to keep the old read-it-yourself
    /// behavior.
    public static func discoverKeyOutcome(
        for sourceURL: URL,
        keyManager: KeyManager,
        storedKeysSnapshot: [PrivateKey]? = nil
    ) async -> KeyDiscoveryOutcome {
        await discoverKeyOutcome(for: sourceURL,
                                 keyManager: keyManager,
                                 storedKeysSnapshot: storedKeysSnapshot,
                                 onAttempt: nil)
    }

    static func discoverKeyOutcome(
        for sourceURL: URL,
        keyManager: KeyManager,
        storedKeysSnapshot: [PrivateKey]? = nil,
        onAttempt: ((PrivateKey) -> Void)?
    ) async -> KeyDiscoveryOutcome {
        // A file whose bytes are not on this device is not opened (`FirstBlockProbe`)
        // and reports `.unreadable`, as a file that cannot be opened always has. It is
        // never `.noKnownKey`. Callers that must not read it as damage check the
        // download status first, as `DiskFileAccess.resolveKey` and
        // `CloudKitKeyStamp.proveKey` do, or never pass one, as the locked-album
        // probes do.
        guard let probe = FirstBlockProbe(url: sourceURL) else {
            printDebug("discoverKey UNREADABLE url=\(sourceURL.lastPathComponent) reason=prologueOrBlockUnparseableOrNotDownloaded")
            return .unreadable
        }
        let storedKeys = storedKeysSnapshot ?? (try? keyManager.storedKeys()) ?? []
        let stamp = probe.stamp

        var candidates: [PrivateKey] = []
        var seenUUIDs = Set<UUID>()
        func addCandidate(_ key: PrivateKey?) {
            guard let key, seenUUIDs.insert(key.uuid).inserted else {
                return
            }
            candidates.append(key)
        }

        if let stamp {
            for key in storedKeys where key.stampPrefix == stamp {
                addCandidate(key)
            }
        }
        if let xattrUUID = (try? ExtendedAttributesUtil.getKeyUUID(for: sourceURL)) ?? nil {
            addCandidate(storedKeys.first { $0.uuid == xattrUUID })
        }
        addCandidate(keyManager.currentKey)
        for key in storedKeys {
            addCandidate(key)
        }

        for candidate in candidates {
            onAttempt?(candidate)
            if probe.authenticates(keyBytes: candidate.keyBytes) {
                return .resolved(KeyDiscoveryResult(key: candidate, stampMatched: stamp != nil && stamp == candidate.stampPrefix))
            }
        }

        if let stamp, storedKeys.contains(where: { $0.stampPrefix == stamp }) {
            printDebug("discoverKey UNREADABLE url=\(sourceURL.lastPathComponent) reason=stampedKeyHeldButFailedToAuthenticate")
            return .unreadable
        }

        printDebug("discoverKey NO KNOWN KEY url=\(sourceURL.lastPathComponent) stamped=\(stamp != nil) keysTried=\(candidates.count)")
        return .noKnownKey(requiredStampPrefix: stamp)
    }

    /// Whether the candidate key authenticates the first ciphertext block of
    /// the file. This is the unit of verification for all key discovery: a
    /// bounded read (headers + one ~20KB block) and one AEAD op. Any I/O
    /// error, malformed prologue, or short read returns false — never throws.
    ///
    /// Collapses `.disproved` and `.indeterminate` into a single false, which is
    /// right for the discovery sweep (it moves on to the next candidate either
    /// way) and wrong for anything that reports the result to a user. Those
    /// callers want `proveFirstBlock`.
    public static func canDecryptFirstBlock(of url: URL, with key: PrivateKey) async -> Bool {
        await proveFirstBlock(of: url, with: key) == .proved
    }

    /// The same bounded check as `canDecryptFirstBlock`, keeping "this key is
    /// wrong" and "these bytes could not be read at all" apart.
    public static func proveFirstBlock(of url: URL, with key: PrivateKey) async -> KeyProofOutcome {
        await proveFirstBlockReadingStamp(of: url, with: key).outcome
    }

    /// Both questions the open paths ask about a file, from one read: does this
    /// key authenticate the first block, and what stamp does the file carry.
    ///
    /// Asking them separately — `proveFirstBlock` then
    /// `KeyStampSlot.readStamp(url:)` — opens and re-parses the file twice for
    /// data a single pass already has. `stamp` is nil for an unstamped file and
    /// for one that could not be probed at all.
    ///
    /// A file whose bytes are not on this device is `.indeterminate`: it is not
    /// opened, so the key was never tested.
    public static func proveFirstBlockReadingStamp(
        of url: URL,
        with key: PrivateKey
    ) async -> (outcome: KeyProofOutcome, stamp: UInt32?) {
        guard let probe = FirstBlockProbe(url: url) else {
            return (.indeterminate, nil)
        }
        return (probe.authenticates(keyBytes: key.keyBytes) ? .proved : .disproved, probe.stamp)
    }
}

/// The result of testing one key against one file's first ciphertext block.
///
/// The distinction exists because a bare Bool made an unreadable file look like
/// a wrong key. An iCloud Drive placeholder, a CloudKit blob that is not in the
/// cache yet, and a damaged prologue all fail to probe — and none of them says
/// anything about the key that was passed in.
public enum KeyProofOutcome: Equatable {

    /// The key authenticated the block. Definitive.
    case proved

    /// The block was read and the key failed to authenticate it. Definitive,
    /// short of ciphertext damage.
    case disproved

    /// The block could not be read, so the key was never actually tested.
    case indeterminate
}

/// The stream header and first ciphertext block of an encrypted file, read
/// once so multiple candidate keys can be tried without re-reading the file.
struct FirstBlockProbe {

    /// What the probe authenticates against, by file format.
    private enum Payload {
        /// v1/v2: the secretstream header plus the first ciphertext block.
        case secretStream(streamHeader: [UInt8], firstBlock: [UInt8])
        /// ENC3: the decoded header plus chunk 0's AEAD ciphertext.
        case seekable(header: SeekableEncryptedHeader, chunk0: [UInt8])
        /// ENC3 with no chunk in hand: the header's sealed metadata section.
        case seekableMetadata(header: SeekableEncryptedHeader)
    }

    /// The file's key stamp, or nil when the slot is zero ("unstamped").
    ///
    /// Read here rather than through `KeyStampSlot.readStamp(url:)` because the
    /// bytes are already in hand: v1/v2 parse from the block-size field, ENC3
    /// reads from `mutablePlaintext[0..<4]` in the already-decoded header.
    let stamp: UInt32?

    var streamHeader: [UInt8] {
        switch payload {
        case .secretStream(let h, _): return h
        case .seekable, .seekableMetadata: return []
        }
    }

    var firstBlock: [UInt8] {
        switch payload {
        case .secretStream(_, let b): return b
        case .seekable(_, let b): return b
        case .seekableMetadata: return []
        }
    }

    /// Upper bound for a plausible first-block length. Both shipped encoders
    /// write 20480-byte plaintext blocks (~20KB ciphertext); anything much
    /// larger means a corrupt block-size field, not a real file.
    private static let maxPlausibleBlockSize: UInt32 = 16 * 1024 * 1024

    private let payload: Payload

    /// Nil, without opening the file, when its bytes are not on this device
    /// (`UndownloadedFiles`): a read would wait on an iCloud download. Callers
    /// already treat nil as "nothing was tested".
    init?(url: URL) {
        guard UndownloadedFiles.mayOpen(url),
              let fileHandle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? fileHandle.close() }
        do {
            guard let magicData = try fileHandle.read(upToCount: EncryptedFileFormat.magicSize),
                  magicData.count == EncryptedFileFormat.magicSize else {
                return nil
            }

            if Array(magicData) == SeekableEncryptedHeader.magic {
                guard let header = (try? SeekableEncryptedHeader.read(fromFileAt: url))?.header,
                      header.geometry.chunkCount > 0 else {
                    return nil
                }
                try fileHandle.seek(toOffset: UInt64(header.geometry.ciphertextOffset(ofChunk: 0)))
                let want = header.geometry.ciphertextSize(ofChunk: 0)
                guard let chunk0 = try fileHandle.read(upToCount: want), chunk0.count == want else {
                    return nil
                }
                self.payload = .seekable(header: header, chunk0: Array(chunk0))
                self.stamp = Self.stamp(of: header)
                return
            }

            let contentStart: UInt64
            if Array(magicData) == EncryptedFileFormat.magic {
                try fileHandle.seek(toOffset: UInt64(EncryptedFileFormat.metadataLengthOffset))
                guard let lengthData = try fileHandle.read(upToCount: EncryptedFileFormat.metadataLengthSize),
                      lengthData.count == EncryptedFileFormat.metadataLengthSize else {
                    return nil
                }
                let metadataLength = lengthData.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
                guard metadataLength <= EncryptedFileFormat.maxMetadataSize else {
                    return nil
                }
                contentStart = UInt64(EncryptedFileFormat.metadataLengthOffset + EncryptedFileFormat.metadataLengthSize) + UInt64(metadataLength)
            } else {
                contentStart = 0
            }

            try fileHandle.seek(toOffset: contentStart)
            let headerSize = EncryptedFileFormat.streamHeaderSize
            guard let headerData = try fileHandle.read(upToCount: headerSize),
                  headerData.count == headerSize else {
                return nil
            }

            // Block-size field: 8 bytes on disk, but only bytes 0–3 are the
            // block size — bytes 4–7 are the stamp slot and must be ignored
            // here, exactly as the shipped readers do.
            guard let blockSizeData = try fileHandle.read(upToCount: 8),
                  blockSizeData.count == 8 else {
                return nil
            }
            let blockSize = UInt32(littleEndian: blockSizeData.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
            guard blockSize > 0, blockSize <= Self.maxPlausibleBlockSize else {
                return nil
            }
            let rawStamp = UInt32(littleEndian: blockSizeData.dropFirst(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })

            guard let blockData = try fileHandle.read(upToCount: Int(blockSize)),
                  blockData.count == Int(blockSize) else {
                return nil
            }

            self.payload = .secretStream(streamHeader: Array(headerData), firstBlock: Array(blockData))
            self.stamp = rawStamp == 0 ? nil : rawStamp
        } catch {
            return nil
        }
    }

    /// An ENC3 probe over bytes a streaming reader already holds: the header from
    /// the record and chunk 0 from the first fetch. Nil when chunk 0 is not the
    /// length the header's geometry says it must be.
    init?(seekableHeader header: SeekableEncryptedHeader, chunk0: [UInt8]) {
        guard header.geometry.chunkCount > 0,
              chunk0.count == header.geometry.ciphertextSize(ofChunk: 0) else {
            return nil
        }
        self.payload = .seekable(header: header, chunk0: chunk0)
        self.stamp = Self.stamp(of: header)
    }

    /// An ENC3 probe over the header alone, for a reader that wants only the
    /// metadata: its sealed metadata section stands in for chunk 0. Nil when the
    /// header carries no metadata section, so there is nothing to prove against.
    init?(seekableMetadataOf header: SeekableEncryptedHeader) {
        guard !header.encryptedMetadata.isEmpty else { return nil }
        self.payload = .seekableMetadata(header: header)
        self.stamp = Self.stamp(of: header)
    }

    /// Whether the key authenticates the first block.
    ///
    /// v1/v2: initPull succeeds with a WRONG key — only pull authenticates.
    /// Returning true from initPull alone would defeat the whole verification;
    /// the pull is the proof. ENC3: the AEAD open of chunk 0 with the
    /// position-bound AAD is the proof, or of the metadata section when that is
    /// all the probe holds.
    func authenticates(keyBytes: KeyBytes) -> Bool {
        let sodium = Sodium()
        switch payload {
        case .secretStream(let streamHeader, let firstBlock):
            guard let stream = sodium.secretStream.xchacha20poly1305.initPull(secretKey: keyBytes, header: streamHeader) else {
                return false
            }
            return stream.pull(cipherText: firstBlock) != nil
        case .seekable(let header, let chunk0):
            let aad = SeekableEncryptedFormat.chunkAAD(fileID: header.fileID,
                                                      index: 0,
                                                      chunkCount: header.chunkCount,
                                                      plaintextLength: header.plaintextLength)
            return sodium.aead.xchacha20poly1305ietf.decrypt(nonceAndAuthenticatedCipherText: chunk0,
                                                             secretKey: keyBytes,
                                                             additionalData: aad) != nil
        case .seekableMetadata(let header):
            return header.openMetadata(keyBytes: keyBytes) != nil
        }
    }
}

private extension FirstBlockProbe {

    /// The stamp an ENC3 header carries in the first bytes of its mutable plaintext.
    static func stamp(of header: SeekableEncryptedHeader) -> UInt32? {
        let mp = header.mutablePlaintext
        guard mp.count >= SeekableEncryptedHeader.keyStampSize else { return nil }
        let raw: UInt32 = mp.readLE(at: 0)
        return raw == 0 ? nil : raw
    }
}
