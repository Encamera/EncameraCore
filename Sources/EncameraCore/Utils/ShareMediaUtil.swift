//
//  ShareMediaUtil.swift
//  EncameraCore
//
//  Created by Alexander Freas on 23.10.24.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif
import LinkPresentation
import UniformTypeIdentifiers

public enum SharingError: Error {
    case errorSharing(internalError: Error)
}

public class ShareMediaUtil: NSObject, DebugPrintable {

    let targetMedia: [InteractableMedia<EncryptedMedia>]
    let fileAccess: FileAccess
    var currentSharingPreview: PreviewModel?
    var preparedMediaURLs: [URL] = []
    /// Which share sheet to build: iPhone and iPad pass every URL plus `self`
    /// and centre the popover; the Mac passes each URL once and anchors the
    /// popover to the button that asked for it.
    var platform: VaultLockPolicy.Platform = .current

    public init(fileAccess: FileAccess, targetMedia: [InteractableMedia<EncryptedMedia>]) {
        self.targetMedia = targetMedia
        self.fileAccess = fileAccess
        super.init()
    }
    
    public func prepareSharingData(progress: @escaping (FileLoadingStatus) -> Void) async throws {

        guard let firstMedia = targetMedia.first else {
            return
        }
        currentSharingPreview = try await fileAccess.loadMediaPreview(for: firstMedia)

        let totalMediaToLoad = targetMedia
            .map({$0.underlyingMedia.count})
            .reduce(0, +)

        guard totalMediaToLoad > 0 else {
            progress(.loaded)
            return
        }

        var overallProgress: Double = 0.0
        let progressLock = NSLock()

        for target in targetMedia {
            do {
                let media = try await self.fileAccess.loadMediaToURLs(media: target) { status in
                    self.printDebug("Status: \(status), overallstatus: \(overallProgress), totalMedia: \(totalMediaToLoad)")
                    progressLock.lock()
                    defer { progressLock.unlock() }

                    switch status {
                    case .downloading(let percent):
                        overallProgress += (percent / Double(totalMediaToLoad))
                    case .decrypting(let percent):
                        overallProgress += (percent / Double(totalMediaToLoad))
                    case .loaded:
                        break
                    case .notLoaded:
                        break
                    }

                    overallProgress = min(max(overallProgress, 0.0), 1.0)

                    progress(.downloading(progress: overallProgress))
                }
                let slowMotion = try? await fileAccess.loadMetadata(for: target)?.video?.slowMotion
                for url in media {
                    preparedMediaURLs.append(await Self.shareableURL(for: url, slowMotion: slowMotion))
                }
            } catch {
                print("Error loading media: \(error)")
            }
        }

        progress(.loaded)
    }

    /// A slow-motion video is shared slowed, under its own filename. A video
    /// without a ramp, or one that fails to render, is shared as it is.
    static func shareableURL(for decrypted: URL, slowMotion: SlowMotionRamp?) async -> URL {
        guard let slowMotion else { return decrypted }
        let directory = decrypted.deletingLastPathComponent()
            .appendingPathComponent("slow-motion-\(UUID().uuidString)", isDirectory: true)
        let destination = directory
            .appendingPathComponent(decrypted.deletingPathExtension().lastPathComponent)
            .appendingPathExtension("mov")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await SlowMotionComposer.render(decrypted, ramp: slowMotion, to: destination)
            return destination
        } catch {
            debugPrint("Sharing slow-motion video at normal speed, render failed: \(error)")
            return decrypted
        }
    }
}

// MARK: - Share sheet

#if canImport(UIKit)
extension ShareMediaUtil: UIActivityItemSource {

    /// Configures popover presentation for iPad
    /// - Parameters:
    ///   - activityController: The activity view controller to configure
    ///   - sourceView: The view to use as the anchor for the popover
    public static func configurePopoverForIPad(
        activityController: UIActivityViewController,
        sourceView: UIView
    ) {
        if let popoverController = activityController.popoverPresentationController {
            popoverController.sourceView = sourceView
            popoverController.sourceRect = CGRect(
                x: sourceView.bounds.midX,
                y: sourceView.bounds.midY,
                width: 0,
                height: 0
            )
            popoverController.permittedArrowDirections = []
        }
    }

    /// Points the popover (iPad, Mac) at `button`, the control that opened it.
    public static func configurePopover(
        for controller: UIViewController,
        anchoredTo button: UIView
    ) {
        guard let popoverController = controller.popoverPresentationController else { return }
        popoverController.sourceView = button
        popoverController.sourceRect = button.bounds
        popoverController.permittedArrowDirections = .any
    }

    /// The share sheet's items. On iPhone and iPad: every prepared URL, then
    /// `self`, which adds the preview metadata. On a Mac: each prepared URL
    /// once, the first served by `self`.
    var activityItems: [Any] {
        guard !preparedMediaURLs.isEmpty else { return [] }
        switch platform {
        case .iOS:
            return preparedMediaURLs + [self]
        case .macCatalyst:
            return [self] + preparedMediaURLs.dropFirst().map { $0 as Any }
        }
    }

    /// Positions the share sheet's popover. On iPhone and iPad it is centred
    /// on `hostView` with no arrow. On a Mac it points at `sourceView` when
    /// that is on screen, and is centred on `hostView` otherwise.
    static func configureSharePopover(
        for controller: UIActivityViewController,
        sourceView: UIView?,
        hostView: UIView,
        platform: VaultLockPolicy.Platform = .current
    ) {
        if platform == .macCatalyst, let sourceView, sourceView.window != nil {
            configurePopover(for: controller, anchoredTo: sourceView)
        } else {
            configurePopoverForIPad(activityController: controller, sourceView: hostView)
        }
    }

    /// - Parameter sourceView: the button that asked for the sheet. On a Mac
    ///   the popover anchors to it; on iPhone and iPad, or without one, it is
    ///   centred on the top view.
    @MainActor
    public func showShareSheet(from sourceView: UIView? = nil) async throws {
        guard !preparedMediaURLs.isEmpty else {
            printDebug("No media loaded")
            return
        }

        let activityView = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            activityView.completionWithItemsHandler = { activityType, completed, returnedItems, error in
                if let error = error {
                    self.printDebug("Share error: \(error.localizedDescription)")
                    continuation.resume(throwing: SharingError.errorSharing(internalError: error))
                } else {
                    continuation.resume()
                }
            }

            let allScenes = UIApplication.shared.connectedScenes
            let scene = allScenes.first { $0.activationState == .foregroundActive }

            if let windowScene = scene as? UIWindowScene, let currentVC = windowScene.topmostApplicationViewController {
                ShareMediaUtil.configureSharePopover(
                    for: activityView,
                    sourceView: sourceView,
                    hostView: currentVC.view,
                    platform: platform
                )

                currentVC.present(activityView, animated: true, completion: nil)
            }
        }
    }


    public func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        switch platform {
        case .iOS:
            return "Encamera Media"
        case .macCatalyst:
            return preparedMediaURLs.first ?? "Encamera Media"
        }
    }

    public func activityViewController(_ activityViewController: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        switch platform {
        case .iOS:
            return preparedMediaURLs
        case .macCatalyst:
            return preparedMediaURLs.first
        }
    }


    public func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()

        if let firstMedia = targetMedia.first, let thumbnailData = currentSharingPreview?.thumbnailMedia.data {
            let imageProvider = NSItemProvider(item: thumbnailData as NSData, typeIdentifier: UTType.png.identifier)
            metadata.imageProvider = imageProvider
            metadata.title = targetMedia.count > 1 ? "Multiple Media Items" : "Media Item"
        } else {
            return nil
        }

        return metadata
    }
}
#endif
