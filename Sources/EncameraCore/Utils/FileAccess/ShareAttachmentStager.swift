//
//  ShareAttachmentStager.swift
//  EncameraCore
//
//  Copies what another app shared or dropped into a staging directory: the App
//  Group's import directory, where the app picks it up as a pending import, or
//  a scratch directory the app imports from straight away.
//

import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Stages shared or dropped `NSItemProvider`s as files in a staging
/// directory: `AppGroupFileAccess`'s import directory (the share extension), or
/// any other directory (`init(stagingDirectory:)`, used for drops onto an
/// album).
///
/// Each provider is tried in this order, and the first copy that holds an image
/// or a movie wins:
/// 1. `loadFileRepresentation` for a concrete type: HEIC, JPEG, PNG, QuickTime,
///    MPEG-4, then `public.movie`, then any other image or movie type the
///    provider registered, then a Live Photo bundle (its still is staged).
///    `public.image` is never asked for first: a provider may then convert the
///    original instead of handing it over.
/// 2. `loadObject(ofClass: URL.self)`. Photos on macOS can hand out a `.jpg`
///    URL for a temporary file named `.jpeg` (FB13531865), so a missing file is
///    looked up by its name without the extension.
/// 3. `loadDataRepresentation`.
///
/// Movies are recognised by a QuickTime or MPEG-4 atom, or an MPEG-1/MPEG-2
/// start code. AVI and other RIFF files are refused.
///
/// Files are copied inside the load callback, because the provider may delete
/// them once it returns, and they are copied straight into the staging
/// directory, never anywhere else. A staged file is named by the type sniffed
/// from its bytes, not by the extension it arrived with. Encamera's own
/// encrypted files are refused.
///
/// `@unchecked Sendable`: its only state is the immutable `destination`, used
/// from the providers' load callbacks.
public final class ShareAttachmentStager: @unchecked Sendable {

    public enum StagingError: Error, Equatable {
        /// The provider holds an `.encimage` or `.encvideo` file.
        case encryptedEncameraFile
        /// The bytes are not an image or a movie this stager recognizes.
        case unsupportedContent
        /// No representation could be loaded.
        case noLoadableRepresentation
    }

    public struct Outcome {
        public let stagedURLs: [URL]
        public let failures: [Error]

        public init(stagedURLs: [URL], failures: [Error]) {
            self.stagedURLs = stagedURLs
            self.failures = failures
        }
    }

    /// The concrete types asked for first, in order.
    static let preferredFileTypes: [String] = [
        UTType.heic.identifier,
        UTType.jpeg.identifier,
        UTType.png.identifier,
        UTType.quickTimeMovie.identifier,
        UTType.mpeg4Movie.identifier,
        UTType.movie.identifier
    ]

    static let livePhotoBundleType = "com.apple.live-photo-bundle"
    static let livePhotoType = "com.apple.live-photo"

    /// Encamera's ciphertext types and extensions, which are never staged.
    static let encameraCiphertextTypes: Set<String> = ["me.freas.encamera.image", "me.freas.encamera.video"]
    static let encameraCiphertextExtensions: Set<String> = ["encimage", "encvideo"]

    private let destination: StagingDestination

    /// Stages into the App Group's import directory, as pending imports.
    public init(fileAccess: AppGroupFileAccess = .shared) {
        self.destination = fileAccess
    }

    /// Stages into `stagingDirectory`, created when the first file arrives.
    /// Nothing there is a pending import; the caller owns the staged files.
    public init(stagingDirectory: URL) {
        self.destination = DirectoryStagingDestination(directory: stagingDirectory)
    }

    /// Stages every provider it can, one at a time.
    public func stage(_ providers: [NSItemProvider]) async -> Outcome {
        var staged: [URL] = []
        var failures: [Error] = []
        for provider in providers {
            do {
                staged.append(try await stage(provider))
            } catch {
                failures.append(error)
            }
        }
        return Outcome(stagedURLs: staged, failures: failures)
    }

    /// Stages one provider and returns the staged file.
    public func stage(_ provider: NSItemProvider) async throws -> URL {
        if Self.carriesEncameraCiphertext(provider) {
            throw StagingError.encryptedEncameraFile
        }

        var lastError: Error?

        for typeIdentifier in Self.fileRepresentationTypes(for: provider) {
            do {
                return try await stageFileRepresentation(of: provider, typeIdentifier: typeIdentifier)
            } catch {
                lastError = error
            }
        }

        if provider.canLoadObject(ofClass: URL.self) {
            do {
                return try await stageURLObject(of: provider)
            } catch {
                lastError = error
            }
        }

        for typeIdentifier in Self.dataRepresentationTypes(for: provider) {
            do {
                return try await stageDataRepresentation(of: provider, typeIdentifier: typeIdentifier)
            } catch {
                lastError = error
            }
        }

        throw lastError ?? StagingError.noLoadableRepresentation
    }

    // MARK: - Load steps

    private func stageFileRepresentation(of provider: NSItemProvider, typeIdentifier: String) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? StagingError.noLoadableRepresentation)
                    return
                }
                continuation.resume(with: Result { try self.copyIntoStaging(from: url) })
            }
        }
    }

    private func stageURLObject(of provider: NSItemProvider) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            _ = provider.loadObject(ofClass: URL.self) { url, error in
                guard let url, url.isFileURL else {
                    continuation.resume(throwing: error ?? StagingError.noLoadableRepresentation)
                    return
                }
                continuation.resume(with: Result {
                    let accessing = url.startAccessingSecurityScopedResource()
                    defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                    guard let existing = Self.existingFile(for: url) else {
                        throw StagingError.noLoadableRepresentation
                    }
                    return try self.copyIntoStaging(from: existing)
                })
            }
        }
    }

    private func stageDataRepresentation(of provider: NSItemProvider, typeIdentifier: String) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            _ = provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, error in
                guard let data else {
                    continuation.resume(throwing: error ?? StagingError.noLoadableRepresentation)
                    return
                }
                continuation.resume(with: Result {
                    let incoming = try self.destination.reserveIncomingFileURL()
                    try data.write(to: incoming)
                    return try self.finishStaging(incoming)
                })
            }
        }
    }

    // MARK: - Copying

    /// Copies `source` (or, for a Live Photo bundle, the still inside it) into
    /// the staging directory and names it by its sniffed type.
    private func copyIntoStaging(from source: URL) throws -> URL {
        var file = source
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue {
            guard let still = Self.stillImage(inBundle: source) else {
                throw StagingError.unsupportedContent
            }
            file = still
        }
        if Self.encameraCiphertextExtensions.contains(file.pathExtension.lowercased()) {
            throw StagingError.encryptedEncameraFile
        }
        let incoming = try destination.reserveIncomingFileURL()
        do {
            try FileManager.default.copyItem(at: file, to: incoming)
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            throw error
        }
        return try finishStaging(incoming)
    }

    private func finishStaging(_ incoming: URL) throws -> URL {
        guard let type = Self.sniffedType(ofFileAt: incoming),
              let fileExtension = type.preferredFilenameExtension else {
            try? FileManager.default.removeItem(at: incoming)
            throw StagingError.unsupportedContent
        }
        do {
            return try destination.finishIncomingFile(incoming, id: UUID().uuidString, fileExtension: fileExtension)
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            throw error
        }
    }

    // MARK: - Type selection

    static func carriesEncameraCiphertext(_ provider: NSItemProvider) -> Bool {
        if provider.registeredTypeIdentifiers.contains(where: encameraCiphertextTypes.contains) {
            return true
        }
        if let name = provider.suggestedName,
           encameraCiphertextExtensions.contains((name as NSString).pathExtension.lowercased()) {
            return true
        }
        return false
    }

    static func fileRepresentationTypes(for provider: NSItemProvider) -> [String] {
        var types = preferredFileTypes.filter { provider.hasItemConformingToTypeIdentifier($0) }
        for identifier in provider.registeredTypeIdentifiers where isMedia(identifier) && !types.contains(identifier) {
            types.append(identifier)
        }
        for identifier in provider.registeredTypeIdentifiers where isLivePhotoBundle(identifier) && !types.contains(identifier) {
            types.append(identifier)
        }
        return types
    }

    static func dataRepresentationTypes(for provider: NSItemProvider) -> [String] {
        provider.registeredTypeIdentifiers.filter(isMedia)
    }

    private static func isMedia(_ identifier: String) -> Bool {
        guard let type = UTType(identifier) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie)
    }

    private static func isLivePhotoBundle(_ identifier: String) -> Bool {
        if identifier == livePhotoBundleType { return true }
        guard let type = UTType(identifier), let livePhoto = UTType(livePhotoType) else { return false }
        return type.conforms(to: livePhoto)
    }

    // MARK: - Files

    /// `url` if a file is there, else a file in the same folder with the same
    /// name and a different extension (FB13531865: `x.jpg` for `x.jpeg`).
    static func existingFile(for url: URL) -> URL? {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) {
            return url
        }
        let baseName = url.deletingPathExtension().lastPathComponent
        let folder = url.deletingLastPathComponent()
        guard let siblings = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return nil
        }
        return siblings
            .filter { $0.deletingPathExtension().lastPathComponent == baseName }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .first
    }

    /// The still image in a Live Photo bundle.
    static func stillImage(inBundle bundle: URL) -> URL? {
        guard let contents = try? FileManager.default.contentsOfDirectory(at: bundle, includingPropertiesForKeys: nil) else {
            return nil
        }
        return contents
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .first { UTType(filenameExtension: $0.pathExtension.lowercased())?.conforms(to: .image) == true }
    }

    // MARK: - Sniffing

    /// The image or movie type of the file's bytes, ignoring its name. `nil` for
    /// anything else, including Encamera ciphertext.
    static func sniffedType(ofFileAt url: URL) -> UTType? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        let head = (try? handle.read(upToCount: 16)) ?? Data()
        try? handle.close()
        guard head.count >= 12 else { return nil }

        if let version = EncryptedFormatVersion.sniff(headerBytes: head), version != .v1 {
            return nil
        }

        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        if let source = CGImageSourceCreateWithURL(url as CFURL, options),
           CGImageSourceGetCount(source) > 0,
           let identifier = CGImageSourceGetType(source) as String?,
           let type = UTType(identifier), type.conforms(to: .image) {
            return type
        }

        return movieType(ofHeader: head)
    }

    /// QuickTime and MPEG-4 files start with an atom: a 4-byte size, then its
    /// 4-character type. MPEG-1 and MPEG-2 files start with a start code
    /// (`00 00 01`): a pack header (`BA`) for a program stream, or a sequence
    /// header (`B3`) for a bare video stream.
    static func movieType(ofHeader head: Data) -> UTType? {
        let bytes = [UInt8](head)
        guard bytes.count >= 12 else { return nil }
        if bytes[0] == 0x00, bytes[1] == 0x00, bytes[2] == 0x01 {
            switch bytes[3] {
            case 0xBA: return .mpeg
            case 0xB3: return .mpeg2Video
            default: return nil
            }
        }
        let atom = String(decoding: bytes[4..<8], as: UTF8.self)
        if atom == "ftyp" {
            let brand = String(decoding: bytes[8..<12], as: UTF8.self)
            if brand == "qt  " { return .quickTimeMovie }
            if brand.hasPrefix("M4V") { return UTType("com.apple.m4v-video") ?? .mpeg4Movie }
            return .mpeg4Movie
        }
        if ["moov", "mdat", "wide", "free", "skip", "pnot"].contains(atom) {
            return .quickTimeMovie
        }
        return nil
    }
}

// MARK: - Destinations

/// Where `ShareAttachmentStager` puts a file: a hidden name to copy into while
/// its type is unknown, then its final `<id>.<extension>` name.
protocol StagingDestination {
    func reserveIncomingFileURL() throws -> URL
    func finishIncomingFile(_ incomingURL: URL, id: String, fileExtension: String) throws -> URL
}

extension AppGroupFileAccess: StagingDestination {}

/// A plain directory. Unlike the App Group's import directory, nothing scans
/// it for pending imports.
struct DirectoryStagingDestination: StagingDestination {
    let directory: URL

    func reserveIncomingFileURL() throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(".incoming-\(UUID().uuidString)")
    }

    func finishIncomingFile(_ incomingURL: URL, id: String, fileExtension: String) throws -> URL {
        let destinationURL = directory.appendingPathComponent("\(id).\(fileExtension.lowercased())")
        try FileManager.default.moveItem(at: incomingURL, to: destinationURL)
        return destinationURL
    }
}
