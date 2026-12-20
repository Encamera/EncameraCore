//
//  AsyncPhotoCaptureProcessor.swift
//  Encamera
//
//  Created by Alexander Freas on 01.07.22.
//

import Foundation

import Foundation
import AVFoundation
import CoreImage
import Combine

public enum PhotoCaptureError: Error {
    case noConnections
}

// AVCapture's multi-camera, zoom and Live Photo APIs exist only on iOS.
#if os(iOS)
public class AsyncPhotoCaptureProcessor: NSObject {
    
    private typealias PhotoCaptureProcessorContinuation = CheckedContinuation<InteractableMedia<CleartextMedia>, Error>

    private(set) var requestedPhotoSettings: AVCapturePhotoSettings
    private weak var photoOutput: AVCapturePhotoOutput?

    private var photoId: String = NSUUID().uuidString
    private var maxPhotoProcessingTime: CMTime?
    private var continuation: PhotoCaptureProcessorContinuation?
    private var currentOutput: InteractableMedia<CleartextMedia>
    private var tempFileUrl: URL {
        URL.tempMediaDirectory
            .appendingPathComponent(photoId)
            .appendingPathExtension("mov")
    }

    /// `flashMode` and `livePhotoEnabled` are what the user asked for. The
    /// output raises an exception for a flash mode it doesn't support and for
    /// a Live Photo while Live Photo capture is disabled, so an unsupported
    /// flash mode becomes off and an unavailable Live Photo a still photo.
    init(output photoOutput: AVCapturePhotoOutput, livePhotoEnabled requestedLivePhoto: Bool, flashMode requestedFlashMode: AVCaptureDevice.FlashMode, maxPhotoDimensions: CMVideoDimensions? = nil) {
        self.photoOutput = photoOutput
        let livePhotoEnabled = CaptureConfigurationSafety.effectiveLivePhotoEnabled(requested: requestedLivePhoto,
                                                                                    outputEnabled: photoOutput.isLivePhotoCaptureEnabled)
        self.currentOutput = InteractableMedia<CleartextMedia>(emptyWithType: livePhotoEnabled ? .livePhoto : .stillPhoto, id: photoId)
        let photoSettings = AVCapturePhotoSettings()

        photoSettings.flashMode = CaptureConfigurationSafety.resolvedFlashMode(requested: requestedFlashMode,
                                                                               supported: photoOutput.supportedFlashModes)
        // Larger sizes are only delivered at quality prioritization. Deferred
        // photo delivery must never be enabled: deferred photos are finished
        // through the Photos library, where encrypted photos must never land.
        photoSettings.photoQualityPrioritization = .quality

        if let maxDimensions = maxPhotoDimensions {
            photoSettings.maxPhotoDimensions = maxDimensions
        } else {
            photoSettings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        }

        self.requestedPhotoSettings = photoSettings
        super.init()

        if livePhotoEnabled {
            photoSettings.livePhotoMovieFileURL = tempFileUrl
        }
    }
    
    public func takePhoto() async throws -> InteractableMedia<CleartextMedia> {
        return try await withCheckedThrowingContinuation({ (continuation: PhotoCaptureProcessorContinuation) in
            guard let photoOutput, photoOutput.connections.count > 0 else {
                continuation.resume(throwing: PhotoCaptureError.noConnections)
                return
            }
            self.continuation = continuation
            photoOutput.capturePhoto(with: self.requestedPhotoSettings, delegate: self)
            
        })
    }

}

extension AsyncPhotoCaptureProcessor: AVCapturePhotoCaptureDelegate {
    
    
    
    /// - Tag: WillBeginCapture
    public func photoOutput(_ output: AVCapturePhotoOutput, willBeginCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings) {

        maxPhotoProcessingTime = resolvedSettings.photoProcessingTimeRange.start + resolvedSettings.photoProcessingTimeRange.duration
    }
    
    
    /// - Tag: DidFinishProcessingPhoto
    public func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        debugPrint("didFinishProcessingPhoto: \(photoId)")
        if let error = error {
            debugPrint("Error capturing photo: \(error)")
        } else if let photoData = photo.fileDataRepresentation() {
            currentOutput.appendToUnderlyingMedia(media: CleartextMedia(source: .data(photoData), mediaType: .photo, id: photoId))
        }
    }

    public func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL, duration: CMTime, photoDisplayTime: CMTime, resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        debugPrint("didFinishProcessingLivePhotoToMovieFile: \(photoId)")
        let media = CleartextMedia(source: .url(outputFileURL), mediaType: .video, id: photoId)
        currentOutput.appendToUnderlyingMedia(media: media)
    }
    
    
    
    /// - Tag: DidFinishCapture
    public func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        debugPrint("didFinishCaptureFor: \(photoId)")
        if let error = error {
            continuation?.resume(throwing: error)
            return
        } else {
            continuation?.resume(returning: currentOutput)
        }
    }
}
#endif
