//
//  MediaLoaderService.swift
//  EncameraCore
//
//  Created for separation of concerns refactoring
//

import Foundation
import Photos
import PhotosUI
import AVFoundation
import UniformTypeIdentifiers

/// Result of loading a single media item from the photo library
public struct LoadedMediaItem {
    public let media: [CleartextMedia]
    public let metadata: EncryptedFileMetadata?
    public let assetIdentifier: String?
    
    public init(media: [CleartextMedia], metadata: EncryptedFileMetadata?, assetIdentifier: String?) {
        self.media = media
        self.metadata = metadata
        self.assetIdentifier = assetIdentifier
    }
}

/// Service responsible for loading media from the Photos library into temporary storage
/// This handles extraction of PHAssets and PHPickerResults into CleartextMedia objects.
/// Not main-actor isolated: its async methods run off the main thread, and it
/// holds no mutable state.
public final class MediaLoaderService: DebugPrintable, @unchecked Sendable {
    
    /// Metadata extractor for extracting media metadata
    private let metadataExtractor = MediaMetadataExtractor()
    
    public init() {}
    
    // MARK: - Public API
    
    /// Loads media from a single MediaSelectionResult
    /// Returns the loaded media, metadata, and optional asset ID. `progress`
    /// reports 0...1 while iCloud downloads the original, on any queue.
    ///
    /// `mediaId` becomes the id of every component (both halves of a Live
    /// Photo share it) and names the temp files, so loading the same item
    /// again under the same id replaces its earlier temp files. When nil, a
    /// fresh UUID is used.
    public func loadSingleMedia(from result: MediaSelectionResult,
                                mediaId: String? = nil,
                                progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> LoadedMediaItem {
        try await ensureTempDirectoryExists()
        let id = mediaId ?? UUID().uuidString

        switch result {
        case .phAsset(let asset):
            let (media, slowMotion) = try await loadMediaFromAsset(asset, id: id, progress: progress)
            guard MediaMetadataExtractor.isImportMetadataEnabled else {
                // The slow-motion ramp is playback data, not capture metadata:
                // without it the video plays back at the wrong speed.
                return LoadedMediaItem(media: media,
                                       metadata: slowMotion.map { Self.playbackOnlyMetadata(duration: asset.duration, slowMotion: $0) },
                                       assetIdentifier: asset.localIdentifier)
            }
            var metadata = await metadataExtractor.extractMetadata(from: asset)
            if let originalFilename = media.compactMap(\.originalFilename).first {
                metadata.originalFilename = originalFilename
            }
            if let slowMotion {
                metadata.video = metadata.video ?? .init(duration: asset.duration)
                metadata.video?.slowMotion = slowMotion
            }
            return LoadedMediaItem(media: media, metadata: metadata, assetIdentifier: asset.localIdentifier)
            
        case .phPickerResult(let pickerResult):
            let media = try await loadMediaAsync(result: pickerResult, id: id, progress: progress)
            guard MediaMetadataExtractor.isImportMetadataEnabled else {
                return LoadedMediaItem(media: media, metadata: nil, assetIdentifier: pickerResult.assetIdentifier)
            }
            var metadata: EncryptedFileMetadata?
            if let assetId = pickerResult.assetIdentifier {
                let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
                if let asset = fetchResult.firstObject {
                    metadata = await metadataExtractor.extractMetadata(from: asset)
                }
            }
            if metadata == nil, let firstMedia = media.first, let url = firstMedia.url {
                metadata = await metadataExtractor.extractMetadata(from: url, mediaType: firstMedia.mediaType)
            }
            if let originalFilename = media.compactMap(\.originalFilename).first {
                metadata?.originalFilename = originalFilename
            }
            return LoadedMediaItem(media: media, metadata: metadata, assetIdentifier: pickerResult.assetIdentifier)
        }
    }
    
    /// Metadata carrying only what playback needs, for imports made with
    /// metadata extraction turned off.
    static func playbackOnlyMetadata(duration: TimeInterval, slowMotion: SlowMotionRamp) -> EncryptedFileMetadata {
        var metadata = EncryptedFileMetadata()
        metadata.video = .init(duration: duration)
        metadata.video?.slowMotion = slowMotion
        return metadata
    }

    // MARK: - Private Implementation
    
    // MARK: - PHPickerResult Loading
    
    private func loadMediaAsync(result: PHPickerResult, id: String, progress: @escaping @Sendable (Double) -> Void) async throws -> [CleartextMedia] {
        let isLivePhoto = result.itemProvider.canLoadObject(ofClass: PHLivePhoto.self)
        if isLivePhoto {
            return try await loadLivePhoto(result: result, id: id, progress: progress)
        } else {
            return [try await loadMedia(result: result, id: id, progress: progress)]
        }
    }
    
    private func loadMedia(result: PHPickerResult, id: String, progress: @escaping @Sendable (Double) -> Void) async throws -> CleartextMedia {
        let isVideo = result.itemProvider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
        let preferredType = isVideo ? UTType.movie.identifier : UTType.image.identifier
        let suggestedName = result.itemProvider.suggestedName

        var observation: NSKeyValueObservation?
        defer { observation?.invalidate() }
        let loaded: (url: URL, originalFilename: String)? = try await withCheckedThrowingContinuation { continuation in
            let loadProgress = result.itemProvider.loadFileRepresentation(forTypeIdentifier: preferredType) { url, error in
                guard let url = url else {
                    debugPrint("Error loading file representation: \(String(describing: error))")
                    continuation.resume(returning: nil)
                    return
                }

                let originalFilename = url.lastPathComponent

                do {
                    let destinationURL = try Self.tempFileURL(named: id + (isVideo ? ".mov" : ".jpeg"))
                    try FileManager.default.copyItem(at: url, to: destinationURL)
                    debugPrint("File copied to: \(destinationURL)")
                    continuation.resume(returning: (destinationURL, originalFilename))
                } catch {
                    debugPrint("Error copying file: \(error)")
                    continuation.resume(throwing: error)
                }
            }
            observation = Self.forward(loadProgress, to: progress)
        }

        guard let loaded = loaded else {
            printDebug("Error loading file representation, url is nil")
            throw BackgroundImportError.mismatchedType
        }

        let originalFilename = loaded.originalFilename.isEmpty ? suggestedName : loaded.originalFilename
        return CleartextMedia(
            source: loaded.url,
            mediaType: isVideo ? .video : .photo,
            id: id,
            originalFilename: originalFilename
        )
    }
    
    /// The picker hands over a Live Photo in two steps, fetching the object and
    /// then writing its resources; each takes half of the item's progress.
    private func loadLivePhoto(result: PHPickerResult, id: String, progress: @escaping @Sendable (Double) -> Void) async throws -> [CleartextMedia] {
        var observation: NSKeyValueObservation?
        defer { observation?.invalidate() }
        let assetResources = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[PHAssetResource], Error>) in
            let loadProgress = result.itemProvider.loadObject(ofClass: PHLivePhoto.self) { (object, error) in
                if let error = error {
                    continuation.resume(throwing: error)
                    return
                }
                
                guard let livePhoto = object as? PHLivePhoto else {
                    continuation.resume(throwing: NSError(domain: "LivePhotoErrorDomain", code: -1, userInfo: [NSLocalizedDescriptionKey: "Could not load PHLivePhoto from the result"]))
                    return
                }
                
                continuation.resume(returning: PHAssetResource.assetResources(for: livePhoto))
            }
            observation = Self.forward(loadProgress) { progress($0 * 0.5) }
        }
        observation?.invalidate()

        return try await processAssetResources(assetResources, id: id) { progress(0.5 + $0 * 0.5) }
    }
    
    // MARK: - PHAsset Loading
    
    private func loadMediaFromAsset(_ asset: PHAsset, id: String, progress: @escaping @Sendable (Double) -> Void) async throws -> (media: [CleartextMedia], slowMotion: SlowMotionRamp?) {
        if asset.mediaSubtypes.contains(.photoLive) {
            return (try await loadLivePhotoFromAsset(asset, id: id, progress: progress), nil)
        } else if asset.mediaType == .video {
            let (media, slowMotion) = try await loadVideoFromAsset(asset, id: id, progress: progress)
            return ([media], slowMotion)
        } else {
            return ([try await loadRegularMediaFromAsset(asset, id: id, progress: progress)], nil)
        }
    }

    private func loadVideoFromAsset(_ asset: PHAsset, id: String, progress: @escaping @Sendable (Double) -> Void) async throws -> (media: CleartextMedia, slowMotion: SlowMotionRamp?) {
        let destinationURL = try Self.tempFileURL(named: id + ".mov")
        let slowMotion = try await PhotoKitVideoLoader.load(asset, to: destinationURL, progress: progress)
        if let slowMotion {
            printDebug("Kept slow-motion original with \(slowMotion.segments.count) ramp segment(s)")
        }
        let media = CleartextMedia(source: destinationURL,
                                   mediaType: .video,
                                   id: id,
                                   originalFilename: MediaMetadataExtractor.primaryResourceFilename(for: asset))
        return (media, slowMotion)
    }
    
    private func loadRegularMediaFromAsset(_ asset: PHAsset, id: String, progress: @escaping @Sendable (Double) -> Void) async throws -> CleartextMedia {
        let originalFilename = MediaMetadataExtractor.primaryResourceFilename(for: asset)
        
        // PhotoKit calls this handler on the main queue, so it only hands the
        // bytes over. They are written to disk after the await, off main.
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            options.version = .current
            options.progressHandler = { fraction, _, _, _ in progress(fraction) }
            
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                guard let data = data else {
                    continuation.resume(throwing: BackgroundImportError.fromPhotoKitInfo(info))
                    return
                }
                continuation.resume(returning: data)
            }
        }

        let destinationURL = try Self.tempFileURL(named: id + ".jpeg")
        try await Self.persistImageData(data, to: destinationURL)
        return CleartextMedia(source: destinationURL, mediaType: .photo, id: id, originalFilename: originalFilename)
    }

    /// Writes a photo's bytes to `url`. Nonisolated and async, so it runs off
    /// the main thread even when called from main. On a failed write any
    /// partial file is removed.
    nonisolated static func persistImageData(
        _ data: Data,
        to url: URL,
        writer: @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1) }
    ) async throws {
        do {
            try writer(data, url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
    
    private func loadLivePhotoFromAsset(_ asset: PHAsset, id: String, progress: @escaping @Sendable (Double) -> Void) async throws -> [CleartextMedia] {
        let resources = PHAssetResource.assetResources(for: asset)
        return try await processAssetResources(resources, id: id, progress: progress)
    }
    
    // MARK: - Helper Methods
    
    /// Writes a Live Photo's photo and paired video out, each taking an equal
    /// share of `progress` — their sizes are not known until they download.
    /// Both components carry `id`.
    private func processAssetResources(_ resources: [PHAssetResource],
                                       id: String,
                                       progress: @escaping @Sendable (Double) -> Void) async throws -> [CleartextMedia] {
        var cleartextMediaArray: [CleartextMedia] = []
        let resources = resources.filter { $0.type == .photo || $0.type == .pairedVideo }
        let weights = ComponentProgressWeights(byteCounts: resources.map { _ in nil })

        for (index, resource) in resources.enumerated() {
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            options.progressHandler = { fraction in progress(weights.overall(component: index, fraction: fraction)) }
            
            var mediaType: MediaType
            switch resource.type {
            case .pairedVideo:
                mediaType = .video
            case .photo:
                mediaType = .photo
            default:
                printDebug("Error, could not handle media type \(resource.type)")
                continue
            }

            // The two components share `id`, so the file name also carries
            // which component it is.
            let fileExtension = (resource.originalFilename as NSString).pathExtension
            let component = mediaType == .video ? "video" : "photo"
            let fileURL = try Self.tempFileURL(named: "\(id)-\(component).\(fileExtension.isEmpty ? "data" : fileExtension)")

            try await PHAssetResourceManager.default().writeData(for: resource, toFile: fileURL, options: options)
            // Only the still-photo component carries the name — it drives the
            // group's metadata, and the paired video must not overwrite it.
            let media = CleartextMedia(
                source: fileURL,
                mediaType: mediaType,
                id: id,
                originalFilename: resource.type == .photo ? resource.originalFilename : nil
            )
            cleartextMediaArray.append(media)
        }
        
        return cleartextMediaArray
    }
    
    /// A temp media file URL named `fileName`. Any file already there, left by
    /// an earlier load of the same item, is removed so the new load can write.
    private static func tempFileURL(named fileName: String) throws -> URL {
        let url = URL.tempMediaDirectory.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        return url
    }

    /// Forwards a `Progress`'s fraction until the returned observation is invalidated.
    private static func forward(_ loadProgress: Progress, to progress: @escaping @Sendable (Double) -> Void) -> NSKeyValueObservation {
        loadProgress.observe(\.fractionCompleted, options: [.new]) { observed, _ in
            progress(observed.fractionCompleted)
        }
    }

    /// Creates the temp media directory if it is missing. Cheap when it
    /// exists, and safe to call from any thread.
    private func ensureTempDirectoryExists() async throws {
        try FileManager.default.createDirectory(at: URL.tempMediaDirectory, withIntermediateDirectories: true, attributes: nil)
    }
}
