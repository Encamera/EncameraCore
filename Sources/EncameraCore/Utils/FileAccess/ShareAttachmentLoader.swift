//
//  ShareAttachmentLoader.swift
//  EncameraCore
//
//  How the share extension loads shared media on iPhone and iPad: each
//  attachment is loaded with `loadItem` for the first supported image or video
//  type, and the URL, image or data it hands back is saved through
//  `AppGroupFileAccess` into the App Group's import directory, where the app
//  finds it as a pending import. The Mac uses `ShareAttachmentStager` instead.
//

import Foundation
import UniformTypeIdentifiers

public struct ShareAttachmentLoader {

    static let supportedImageTypes: [String] = [
        UTType.image.identifier,
        UTType.jpeg.identifier,
        UTType.png.identifier,
        UTType.heic.identifier,
        UTType.heif.identifier,
        UTType.gif.identifier,
        UTType.webP.identifier,
        UTType.tiff.identifier,
        UTType.bmp.identifier
    ]

    static let supportedVideoTypes: [String] = [
        UTType.movie.identifier,
        UTType.video.identifier,
        UTType.quickTimeMovie.identifier,
        UTType.mpeg4Movie.identifier,
        UTType.mpeg2Video.identifier,
        "com.apple.m4v-video"
    ]

    private let fileAccess: AppGroupFileAccess

    public init(fileAccess: AppGroupFileAccess = .shared) {
        self.fileAccess = fileAccess
    }

    /// The attachments of the first item the host app shared.
    public static func attachments(in inputItems: [Any]) -> [NSItemProvider] {
        (inputItems.first as? NSExtensionItem)?.attachments ?? []
    }

    /// Saves every image or video attachment and returns how many were saved.
    public func saveAll(_ attachments: [NSItemProvider]) async -> Int {
        let mediaAttachments = attachments.filter { attachment in
            Self.isImageType(attachment) || Self.isVideoType(attachment)
        }

        var savedCount = 0

        for attachment in mediaAttachments {
            do {
                try await process(attachment)
                savedCount += 1
            } catch {
                print("ShareExtension: Error processing attachment: \(error)")
            }
        }

        return savedCount
    }

    // MARK: - Type Checking

    static func isImageType(_ provider: NSItemProvider) -> Bool {
        supportedImageTypes.contains { provider.hasItemConformingToTypeIdentifier($0) }
    }

    static func isVideoType(_ provider: NSItemProvider) -> Bool {
        supportedVideoTypes.contains { provider.hasItemConformingToTypeIdentifier($0) }
    }

    // MARK: - Processing

    func process(_ attachment: NSItemProvider) async throws {
        guard let typeIdentifier = Self.bestTypeIdentifier(for: attachment) else {
            throw ShareExtensionError.unsupportedMediaType
        }

        let item = try await attachment.loadItem(forTypeIdentifier: typeIdentifier)

        if let url = item as? URL {
            var media = CleartextMedia(source: url)
            media.id = UUID().uuidString
            try await fileAccess.save(media: media) { _ in }

        } else if let image = item as? PlatformImage {
            guard let data = image.jpegData(compressionQuality: 1.0) else {
                throw ShareExtensionError.imageConversionFailed
            }
            var media = CleartextMedia(source: data)
            media.id = UUID().uuidString
            try await fileAccess.save(media: media) { _ in }

        } else if let data = item as? Data {
            var media = CleartextMedia(source: data)
            media.id = UUID().uuidString
            try await fileAccess.save(media: media) { _ in }

        } else {
            throw ShareExtensionError.unableToLoadMedia
        }
    }

    static func bestTypeIdentifier(for provider: NSItemProvider) -> String? {
        for typeId in supportedImageTypes {
            if provider.hasItemConformingToTypeIdentifier(typeId) {
                return typeId
            }
        }

        for typeId in supportedVideoTypes {
            if provider.hasItemConformingToTypeIdentifier(typeId) {
                return typeId
            }
        }

        return provider.registeredTypeIdentifiers.first
    }
}

// MARK: - Errors

public enum ShareExtensionError: Error, LocalizedError {
    case unsupportedMediaType
    case imageConversionFailed
    case unableToLoadMedia
    case saveFailed

    public var errorDescription: String? {
        switch self {
        case .unsupportedMediaType:
            return "Unsupported media type"
        case .imageConversionFailed:
            return "Failed to convert image"
        case .unableToLoadMedia:
            return "Unable to load media"
        case .saveFailed:
            return "Failed to save media"
        }
    }
}
