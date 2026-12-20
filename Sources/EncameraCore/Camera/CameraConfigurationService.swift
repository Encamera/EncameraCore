//
//  CameraConfigurationService.swift
//  Encamera
//
//  Created by Alexander Freas on 01.07.22.
//

import Foundation
import AVFoundation
import Combine
import os

public enum SessionSetupResult {
    case authorized
    case notAuthorized
    case setupComplete
    case configurationFailed
    case notDetermined
}

public enum SetupError: Error {
    case defaultVideoDeviceUnavailable
    case couldNotCreateVideoDeviceInput(avFoundationError: Error)
    case couldNotAddVideoOutputToSession
}

public enum MediaProcessorError: Error {
    case missingMovieOutput
    case setupIncomplete
}

// AVCapture's multi-camera, zoom and Live Photo APIs exist only on iOS.
#if os(iOS)
/// Starts and stops a capture session: `AVCaptureSession` in the app, a
/// stand-in in tests, where the simulator has no camera to run.
protocol CaptureSessionRunning: AnyObject {
    var isRunning: Bool { get }
    func startRunning()
    func stopRunning()
}

extension AVCaptureSession: CaptureSessionRunning {}

/// Finds the camera the screen opens at a position: device discovery in the
/// app, a stand-in in tests, where the simulator's answer isn't what a test
/// needs on a device.
typealias CaptureDeviceProviding = (AVCaptureDevice.Position) -> AVCaptureDevice?

public actor CameraConfigurationService: CameraConfigurationServicable, DebugPrintable {

    public var currentCameraDeviceType: AVCaptureDevice.DeviceType?
    public var currentCameraPosition: AVCaptureDevice.Position = .back {
        didSet {
            Task { @MainActor in
                await delegate?.didUpdate(cameraPosition: currentCameraPosition)
            }
        }
    }
    nonisolated private let canCaptureLivePhotoSubject: CurrentValueSubject<Bool, Never>
    nonisolated public var canCaptureLivePhoto: AnyPublisher<Bool, Never> {
        canCaptureLivePhotoSubject.eraseToAnyPublisher()
    }
    nonisolated private let supportedFlashModesSubject = CurrentValueSubject<[AVCaptureDevice.FlashMode]?, Never>(nil)
    /// The flash modes the photo output supports with the active camera,
    /// published whenever the photo output is configured.
    nonisolated public var supportedFlashModes: AnyPublisher<[AVCaptureDevice.FlashMode], Never> {
        supportedFlashModesSubject.compactMap { $0 }.removeDuplicates().eraseToAnyPublisher()
    }
    nonisolated private let photoResolutionSupportSubject: CurrentValueSubject<PhotoResolutionSupport?, Never>
    /// Which photo presets the camera position supports, published when the
    /// session is first configured for photos on a position.
    nonisolated public var photoResolutionSupport: AnyPublisher<PhotoResolutionSupport, Never> {
        photoResolutionSupportSubject.compactMap { $0 }.removeDuplicates().eraseToAnyPublisher()
    }
    /// The position whose photo presets were last published. The presets depend
    /// only on the position, so configuring the photo output again on the same
    /// position (a capture, a camera switch, a mode change) doesn't reload them.
    private var photoResolutionSupportPosition: AVCaptureDevice.Position?
    /// Which back camera photo mode is running on: the one the camera screen
    /// opens, or the single-lens camera a 48 MP choice switches to.
    public private(set) var photoCamera: PhotoResolutionCamera = .open {
        didSet {
            let forwards = photoCamera == .open
            forwardsZoomLevels.withLock { $0 = forwards }
        }
    }
    /// The single-lens camera has none of the multi-lens camera's lenses, so its
    /// zoom levels are kept from the zoom buttons: they keep offering 0.5x/2x/5x,
    /// and tapping one switches back.
    nonisolated private let forwardsZoomLevels = OSAllocatedUnfairLock(initialState: true)
    nonisolated private let videoPresetSupportSubject: CurrentValueSubject<VideoPresetSupport?, Never>
    /// Which video presets the active camera supports, republished whenever the
    /// camera or the session's outputs change.
    nonisolated public var videoPresetSupport: AnyPublisher<VideoPresetSupport, Never> {
        videoPresetSupportSubject.compactMap { $0 }.eraseToAnyPublisher()
    }
    nonisolated public let session = AVCaptureSession()
    private let model: CameraConfigurationServiceModel
    var delegate: CameraConfigurationServicableDelegate?
    private var movieOutput: AVCaptureMovieFileOutput?
    private let photoOutput = AVCapturePhotoOutput()
    private var videoDeviceInput: AVCaptureDeviceInput? {
        didSet {
            let device = videoDeviceInput?.device
            let counter = activeFormatChangeCounter
            activeFormatObservation = device?.observe(\.activeFormat) { _, _ in
                counter.increment()
            }
            Task { @MainActor in
                await delegate?.didUpdate(videoDevice: device)
            }
        }
    }
    private let activeFormatChangeCounter = ActiveFormatChangeCounter()
    private var activeFormatObservation: NSKeyValueObservation?

    /// How many times the active camera's format has changed since the camera
    /// opened. Every change resets the zoom and interrupts the preview, so UI
    /// tests check that a reconfiguration changes it no more than it must.
    @_spi(UITesting)
    nonisolated public var activeFormatChangeCount: AnyPublisher<Int, Never> {
        activeFormatChangeCounter.count
    }
    private let zoomService = ZoomService()
    /// The cameras the screen opens, most preferred first: a multi-lens back
    /// camera before a single lens, and the wide lens before the others.
    private static let openCameraPreference: [AVCaptureDevice.DeviceType] = [
        .builtInTripleCamera,
        .builtInDualWideCamera,
        .builtInDualCamera,
        .builtInWideAngleCamera,
        .builtInTelephotoCamera,
        .builtInUltraWideCamera
    ]
    private var cancellables = Set<AnyCancellable>()
    private let sessionRunnerOverride: CaptureSessionRunning?
    private let deviceProviderOverride: CaptureDeviceProviding?
    private var sessionRunner: CaptureSessionRunning { sessionRunnerOverride ?? session }
    private let lifecycleNotificationCenter: NotificationCenter

    /// Whether the app is locked. Held outside the actor so the app can set it
    /// synchronously as its lock screen goes up, before any start already
    /// queued on the actor gets to run.
    nonisolated private let isAppLocked = OSAllocatedUnfairLock(initialState: false)

    /// Whether the camera screen is using the session: set when it configures
    /// the session, cleared when it stops it for good. Unlocking restarts the
    /// session only for a camera that is still open.
    private var isCameraOpen = false

    public init(model: CameraConfigurationServiceModel) {
        self.init(model: model, sessionRunner: nil, lifecycleNotificationCenter: .default)
    }

    init(model: CameraConfigurationServiceModel,
         sessionRunner: CaptureSessionRunning?,
         lifecycleNotificationCenter: NotificationCenter,
         deviceProvider: CaptureDeviceProviding? = nil) {
        self.model = model
        self.sessionRunnerOverride = sessionRunner
        self.deviceProviderOverride = deviceProvider
        self.lifecycleNotificationCenter = lifecycleNotificationCenter
        self.canCaptureLivePhotoSubject = CurrentValueSubject(model.canCaptureLivePhoto)
        self.photoResolutionSupportSubject = CurrentValueSubject(nil)
        self.videoPresetSupportSubject = CurrentValueSubject(nil)
        self.zoomService.delegate = self
    }

    public func currentSetupResult() -> SessionSetupResult {
        model.setupResult
    }

    /// The angle the capture connection was actually left at by the most recent
    /// capture, read back off the connection. Diagnostic only — the on-device
    /// orientation suite asserts it against the camera's own horizon-level
    /// angle, which is the check that would have caught ENC-15.
    public private(set) var lastAppliedCaptureAngle: CGFloat?

    public func configure() async {
        isCameraOpen = true
        registerLifecycleObservers()
        if model.setupResult == .setupComplete {
            printDebug("Starting session from configure()")
            await start()
        } else {
            await self.initialSessionConfiguration()
        }
    }

    private func registerLifecycleObservers() {
        stopCancellables()
        lifecycleNotificationCenter.publisher(for: AppLifecycleNotification.didEnterBackground)
            .sink { _ in
                Task {
                    await self.stop(observeRestart: true)
                }
            }.store(in: &cancellables)
        lifecycleNotificationCenter.publisher(for: AppLifecycleNotification.willResignActive)
            .sink { _ in
                Task {
                    await self.stop(observeRestart: true)
                }
            }.store(in: &cancellables)
        lifecycleNotificationCenter.publisher(for: AppLifecycleNotification.didBecomeActive)
            .sink { _ in
                Task {
                    self.printDebug("Starting session from didBecomeActivePublisher")
                    await self.start()
                }
            }.store(in: &cancellables)
        lifecycleNotificationCenter.publisher(for: AppLifecycleNotification.willEnterForeground)
            .sink { _ in
                Task {
                    self.printDebug("Starting session from willEnterForegroundPublisher")
                    await self.start()
                }
            }.store(in: &cancellables)
    }

    /// Tells the service whether the app is locked. The app calls this on
    /// every lock and unlock.
    ///
    /// While locked the session is not started, and a running one is stopped.
    /// Unlocking starts it again if the camera is still open, as returning to
    /// the app would.
    nonisolated public func setAppLocked(_ locked: Bool) {
        let changed = isAppLocked.withLock { current in
            defer { current = locked }
            return current != locked
        }
        guard changed else { return }
        Task {
            await self.applyAppLockState()
        }
    }

    /// Reads the lock state when it runs rather than taking it as an argument,
    /// so a lock and unlock in quick succession settle on the latest one.
    private func applyAppLockState() async {
        if isAppLocked.withLock({ $0 }) {
            printDebug("Stopping session for app lock")
            await stop(observeRestart: true)
        } else if isCameraOpen {
            printDebug("Starting session from app unlock")
            await start()
        }
    }

    public func setDelegate(_ delegate: CameraConfigurationServicableDelegate) async {
        self.delegate = delegate
    }

    public func checkForPermissions() async {

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            self.model.setupResult = .authorized
        case .notDetermined:

            if await AVCaptureDevice.requestAccess(for: .video) == true {
                self.model.setupResult = .authorized
            } else {
                self.model.setupResult = .notAuthorized
            }

        default:
            model.setupResult = .notAuthorized
        }
    }

    public func stop(observeRestart: Bool) async {
        self.printDebug("Stopping session. ObserveRestart: \(observeRestart)")
        if !observeRestart {
            isCameraOpen = false
            stopCancellables()
        }

        guard self.sessionRunner.isRunning, self.model.setupResult == .setupComplete else {
            self.printDebug("Could not stop session, isSessionRunning: \(self.sessionRunner.isRunning), model.setupResult: \(self.model.setupResult)")
            return
        }

        self.sessionRunner.stopRunning()

    }

    public func start() async {

        guard !sessionRunner.isRunning else {
            printDebug("Session is running already")
            return
        }
        guard !isAppLocked.withLock({ $0 }) else {
            printDebug("Not starting session while the app is locked")
            return
        }
        guard model.setupResult == .setupComplete else {
            printDebug("Cannot start session, setupResult: \(model.setupResult)")
            return
        }

        printDebug("Calling startRunning, videoZoomFactor=\(zoomService.currentVideoZoomFactor())")
        sessionRunner.startRunning()
        zoomService.applyTarget()
        printDebug("Started running session, videoZoomFactor=\(zoomService.currentVideoZoomFactor())")
    }

    public func focus(at focusPoint: CGPoint) async {
        guard let device = videoDeviceInput?.device else {
            printDebug("Trying to focus, video device is nil")
            return
        }
        do {
            if device.isFocusPointOfInterestSupported {
                try device.lockForConfiguration()
                device.focusPointOfInterest = focusPoint
                device.exposurePointOfInterest = focusPoint
                device.exposureMode = .continuousAutoExposure
                device.focusMode = .continuousAutoFocus
                device.unlockForConfiguration()
            }
        }
        catch {
            printDebug(error.localizedDescription)
        }
    }

    public func setExposureTargetBias(_ bias: Float) async {
        guard let device = videoDeviceInput?.device else {
            printDebug("Trying to set exposure bias, video device is nil")
            return
        }
        do {
            try device.lockForConfiguration()
            let clampedBias = max(device.minExposureTargetBias, min(bias, device.maxExposureTargetBias))
            device.setExposureTargetBias(clampedBias, completionHandler: nil)
            device.unlockForConfiguration()
        } catch {
            printDebug("Failed to set exposure target bias: \(error)")
        }
    }

    public func resetExposureTargetBias() async {
        await setExposureTargetBias(0)
    }

    @discardableResult
    public func setContinuousZoom(factor: CGFloat) async -> CGFloat {
        zoomService.setContinuousZoom(factor: factor)
    }

    public func set(rotationAngle: CGFloat) async {
        model.rotationAngle = rotationAngle
    }

    public func set(zoom: ZoomLevel) async {
        zoomService.set(zoom: zoom)
    }

    private func performCameraTransition(to newCamera: AVCaptureDevice) throws {
        let newVideoDeviceInput = try AVCaptureDeviceInput(device: newCamera)

        // Input changes must be wrapped in a configuration transaction; swapping
        // the device input outside begin/commitConfiguration corrupts session state.
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if let videoDeviceInput = videoDeviceInput {
            session.removeInput(videoDeviceInput)
        }

        if session.canAddInput(newVideoDeviceInput) {
            session.addInput(newVideoDeviceInput)
            videoDeviceInput = newVideoDeviceInput
            zoomService.updateDevice(newVideoDeviceInput.device)
        } else if let videoDeviceInput = videoDeviceInput {
            session.addInput(videoDeviceInput)
        }

        if let connection = photoOutput.connection(with: .video) {
            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = .auto
            }
        }
    }
    /// Switches between the back and front cameras. In video mode, pass the
    /// saved `videoPreset` so the new camera changes format once; it is
    /// resolved against what the new camera supports.
    public func flipCameraDevice(videoPreset: VideoPresetSelection? = nil) async {
        
        guard let currentVideoDevice = self.videoDeviceInput?.device else {
            printDebug("Current video device is nil")
            return
        }
        let currentPosition = currentVideoDevice.position

        let preferredPosition: AVCaptureDevice.Position

        switch currentPosition {
        case .unspecified, .front:
            preferredPosition = .back

        case .back:
            preferredPosition = .front

        @unknown default:
            printDebug("Unknown capture position. Defaulting to back, dual-camera.")
            preferredPosition = .back
        }
        guard let videoDevice = openCamera(position: preferredPosition) else {
            printDebug("New video device is nil")
            return
        }

        currentCameraPosition = preferredPosition
        lowerPhotoOutputMaximumToTwelveMegapixels()

        do {
            try performCameraTransition(to: videoDevice)
        } catch {
            printDebug("Error occurred while creating video device input: \(error)")
        }
        // A session that refuses the new input keeps the previous one, so the
        // camera state follows the input actually in the session.
        if videoDeviceInput?.device == videoDevice {
            currentCameraDeviceType = videoDevice.deviceType
            photoCamera = .open
        } else {
            printDebug("The session kept the previous camera instead of flipping")
        }
        zoomService.loadAvailableZoomFactors()
        zoomService.set(zoom: .x1)
        await configureForMode(targetMode: model.cameraMode,
                               videoPreset: model.cameraMode == .video ? videoPreset : nil,
                               force: true)
    }

    /// Adds the microphone to the session so videos and Live Photos record
    /// sound. Does nothing until the user has granted microphone access, and
    /// nothing once an audio input is attached; never prompts on its own.
    public func attachAudioInputIfAuthorized() async {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            printDebug("Not attaching audio input, microphone access is not authorized")
            return
        }
        let hasAudioInput = session.inputs.contains {
            ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.audio) == true
        }
        guard !hasAudioInput else { return }
        guard let audioDevice = AVCaptureDevice.default(for: .audio),
              let audioDeviceInput = try? AVCaptureDeviceInput(device: audioDevice) else {
            printDebug("Could not create audio input")
            return
        }

        session.beginConfiguration()
        if session.canAddInput(audioDeviceInput) {
            session.addInput(audioDeviceInput)
        }
        // Live Photo support is re-evaluated when the session's inputs change,
        // so the photo output is reconfigured inside the same transaction.
        if session.outputs.contains(photoOutput) {
            configurePhotoOutput()
        }
        session.commitConfiguration()
        zoomService.applyTarget()
        printDebug("Attached audio input")
    }

    /// Reconfigures outputs and preset for `targetMode` as one transaction.
    /// A no-op when the mode is already active (unless `force`d, e.g. after a
    /// camera flip, where the outputs must be reconfigured for the new device).
    ///
    /// For video, pass the saved `videoPreset` so the switch applies it
    /// directly (with the zoom target restored inside the same device lock)
    /// instead of first going through a `.high` preset change: each format
    /// change resets videoZoomFactor to the ultra-wide default and flashes the
    /// preview.
    public func configureForMode(targetMode: CameraMode, videoPreset: VideoPresetSelection? = nil, force: Bool = false) async {

        guard force || targetMode != model.cameraMode else {
            printDebug("Already configured for mode \(targetMode)")
            return
        }
        printDebug("Configuring for mode \(targetMode), videoZoomFactor before=\(zoomService.currentVideoZoomFactor())")
        if targetMode == .video, photoCamera == .singleLensMain {
            switchBackCamera(to: .open, zoom: .x1)
        }
        session.beginConfiguration()
        do {
            switch targetMode {
            case .photo:
                try addPhotoOutputToSession()
            case .video:
                try addVideoOutputToSession(setPreset: videoPreset == nil)
            }
            model.cameraMode = targetMode
        } catch {
            printDebug("Could not switch to mode \(targetMode)", error)
            self.model.setupResult = .configurationFailed
        }
        session.commitConfiguration()
        if targetMode == .video, let videoPreset {
            applyVideoPreset(videoPreset)
        }
        // Final step of the transaction: preset/output changes reset the
        // device's videoZoomFactor to the ultra-wide default on virtual
        // multi-cam devices, so the intended zoom is applied on the way out.
        zoomService.applyTarget()
        printDebug("Configured for mode \(targetMode), videoZoomFactor after=\(zoomService.currentVideoZoomFactor())")
    }

}

extension CameraConfigurationService {

    public func createVideoProcessor(captureRotationAngle: CGFloat? = nil) async throws -> AsyncVideoCaptureProcessor {
        guard let videoOutput = self.movieOutput else {
            throw MediaProcessorError.missingMovieOutput
        }
        let connection = videoOutput.connection(with: .video)
        let angle = captureRotationAngle ?? model.rotationAngle
        if let connection {
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
            lastAppliedCaptureAngle = connection.videoRotationAngle
        }

        return AsyncVideoCaptureProcessor(videoCaptureOutput: videoOutput)
    }


    public func createPhotoProcessor(flashMode: AVCaptureDevice.FlashMode, livePhotoEnabled: Bool, captureRotationAngle: CGFloat? = nil, photoPreset: PhotoResolutionPreset? = nil) async throws -> AsyncPhotoCaptureProcessor {
        guard self.model.setupResult != .configurationFailed else {
            printDebug("Could not capture photo")
            throw MediaProcessorError.setupIncomplete
        }

        let angle = captureRotationAngle ?? model.rotationAngle
        if let photoOutputConnection = self.photoOutput.connection(with: .video) {
            if photoOutputConnection.isVideoRotationAngleSupported(angle) {
                photoOutputConnection.videoRotationAngle = angle
            }
            // Read back rather than assume: a connection handed an unsupported
            // angle keeps its previous one and raises nothing, so the requested
            // angle is not evidence of the angle the photo was taken at.
            lastAppliedCaptureAngle = photoOutputConnection.videoRotationAngle
        }
        if let photoPreset {
            selectFormat(listing: photoPreset.size)
        }
        configurePhotoOutput()

        var validatedDimensions: CMVideoDimensions?
        if let size = photoPreset?.size, let device = videoDeviceInput?.device {
            if device.activeFormat.listsPhotoSize(size) {
                validatedDimensions = CMVideoDimensions(width: size.width, height: size.height)
            } else {
                printDebug("Photo size \(size.width)x\(size.height) not supported by the active format; falling back to the photo output's maximum")
            }
        }

        return AsyncPhotoCaptureProcessor(output: photoOutput, livePhotoEnabled: livePhotoEnabled, flashMode: flashMode, maxPhotoDimensions: validatedDimensions)
    }

    /// Opens `camera` for photos on the back position and sets `zoom` on it.
    /// Photo mode only: video and the front camera always use the camera the
    /// screen opens.
    public func usePhotoCamera(_ camera: PhotoResolutionCamera, zoom: ZoomLevel) {
        guard model.cameraMode == .photo, currentCameraPosition == .back, camera != photoCamera else { return }
        switchBackCamera(to: camera, zoom: zoom)
    }

    private func switchBackCamera(to camera: PhotoResolutionCamera, zoom: ZoomLevel) {
        let device: AVCaptureDevice?
        switch camera {
        case .open: device = openCamera(position: .back)
        case .singleLensMain: device = singleLensMainCamera()
        }
        guard let device else {
            printDebug("No back camera for \(camera)")
            return
        }
        lowerPhotoOutputMaximumToTwelveMegapixels()
        do {
            try performCameraTransition(to: device)
        } catch {
            printDebug("Could not switch the back camera to \(camera): \(error)")
        }
        // A session that refuses the new input keeps the previous one, so the
        // camera state follows the input actually in the session.
        if videoDeviceInput?.device == device {
            photoCamera = camera
            currentCameraDeviceType = device.deviceType
        } else {
            printDebug("The session kept the previous back camera instead of \(camera)")
        }
        if session.outputs.contains(photoOutput) {
            session.beginConfiguration()
            configurePhotoOutput()
            session.commitConfiguration()
        }
        zoomService.loadAvailableZoomFactors()
        zoomService.set(zoom: zoom)
        printDebug("Back camera is \(photoCamera) at \(zoom.rawValue)x")
    }

    /// The camera the screen opens at `position`. Opening the camera, flipping
    /// it, and the photo presets' `.open` camera all go through here, so they
    /// name the same device.
    private func openCamera(position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        if let deviceProviderOverride {
            return deviceProviderOverride(position)
        }
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: Self.openCameraPreference,
                                                       mediaType: .video,
                                                       position: position).devices
        guard let deviceType = Self.selectOpenCameraType(among: devices.map(\.deviceType)) else { return nil }
        return devices.first { $0.deviceType == deviceType }
    }

    /// The type of camera the screen opens, given the camera types a position
    /// has: the first of them in `openCameraPreference`.
    static func selectOpenCameraType(among available: [AVCaptureDevice.DeviceType]) -> AVCaptureDevice.DeviceType? {
        openCameraPreference.first(where: available.contains)
    }

    /// The single-lens wide back camera, the `.singleLensMain` photo camera.
    private func singleLensMainCamera() -> AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    /// An input swap commits while the photo output keeps its maximum size, and
    /// a size the next camera doesn't list must not be carried into the swap.
    /// 12 MP is listed by every camera.
    private func lowerPhotoOutputMaximumToTwelveMegapixels() {
        let twelve = PhotoResolutionPreset.mp12.size
        guard PhotoSize(photoOutput.maxPhotoDimensions).pixelCount > twelve.pixelCount,
              let device = videoDeviceInput?.device,
              device.activeFormat.listsPhotoSize(twelve) else {
            return
        }
        photoOutput.maxPhotoDimensions = CMVideoDimensions(width: twelve.width, height: twelve.height)
    }

    /// Sets the active format to one listing `size` when the current one
    /// doesn't, restoring the zoom target inside the same lock.
    private func selectFormat(listing size: PhotoSize) {
        guard let device = videoDeviceInput?.device,
              !device.activeFormat.listsPhotoSize(size),
              let format = device.formats.first(where: { $0.listsPhotoSize(size) }) else { return }
        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            zoomService.applyTargetAssumingLock()
            device.unlockForConfiguration()
            printDebug("Selected a format listing \(size.width)x\(size.height)")
        } catch {
            printDebug("Could not select a format listing \(size.width)x\(size.height): \(error)")
        }
    }

    public nonisolated func toggleTorch(on: Bool) {
        // Toggle the torch on the device that is actually attached to the running
        // session. On hardware that uses a virtual multi-camera input (e.g.
        // .builtInTripleCamera / .builtInDualWideCamera), AVCaptureDevice.default(for: .video)
        // returns a *different* constituent device. Locking that constituent for the
        // torch reconfigures the session and interrupts an in-flight video recording,
        // which is why recording with flash on stopped after ~1 second.
        let device = session.inputs
            .compactMap { ($0 as? AVCaptureDeviceInput)?.device }
            .first(where: { $0.hasMediaType(.video) })
            ?? AVCaptureDevice.default(for: .video)

        guard let device, device.hasTorch else {
            printDebug("Torch is not available")
            return
        }

        do {
            try device.lockForConfiguration()
            device.torchMode = on ? .on : .off
            device.unlockForConfiguration()
        } catch {
            printDebug("Torch could not be used")
        }
    }

}

private extension CameraConfigurationService {

    //  MARK: Session Management



    /// Add photo output to session
    /// Note: must call commit() to session after this
    private func addPhotoOutputToSession() throws {

        if let movieOutput = movieOutput {
            session.removeOutput(movieOutput)
            self.movieOutput = nil
        }
        session.sessionPreset = .photo
        if session.canAddOutput(photoOutput) {
            printDebug("Calling addPhotoOutputToSession")
            session.addOutput(photoOutput)
        }
        configurePhotoOutput()
    }

    private func configurePhotoOutput() {
        photoOutput.maxPhotoQualityPrioritization = .quality
        // Set the photo output's maxPhotoDimensions to the largest supported value
        // so that AVCapturePhotoSettings can request any supported resolution without crashing.
        if let device = videoDeviceInput?.device {
            let supportedDimensions = device.activeFormat.supportedMaxPhotoDimensions
            if let largest = supportedDimensions.max(by: { PhotoSize($0).pixelCount < PhotoSize($1).pixelCount }) {
                photoOutput.maxPhotoDimensions = largest
                printDebug("Set photoOutput.maxPhotoDimensions to \(largest.width)x\(largest.height)")
            }
        }
        let canCaptureLivePhoto = photoOutput.isLivePhotoCaptureSupported
        printDebug("canCaptureLivePhoto \(canCaptureLivePhoto)")
        model.canCaptureLivePhoto = canCaptureLivePhoto
        canCaptureLivePhotoSubject.send(canCaptureLivePhoto)
        photoOutput.isLivePhotoCaptureEnabled = canCaptureLivePhoto
        let supportedFlashModes = photoOutput.supportedFlashModes
        printDebug("supportedFlashModes \(supportedFlashModes.map(\.rawValue))")
        supportedFlashModesSubject.send(supportedFlashModes)
        loadPhotoResolutionSupport()
    }

    /// Publishes the photo presets of the camera position, once per position
    /// change. Sizes are read from every format, because the single-lens camera
    /// isn't in the session when the menu is built; capture selects a format
    /// listing the size.
    private func loadPhotoResolutionSupport() {
        guard currentCameraPosition != photoResolutionSupportPosition else { return }
        photoResolutionSupportPosition = currentCameraPosition
        guard let cameraTheScreenOpens = openCamera(position: currentCameraPosition) else {
            photoResolutionSupportSubject.send(PhotoResolutionSupport(openCameraSizes: []))
            return
        }
        var singleLensMainSizes: [PhotoSize]?
        if currentCameraPosition == .back, cameraTheScreenOpens.deviceType != .builtInWideAngleCamera,
           let singleLens = singleLensMainCamera() {
            singleLensMainSizes = Self.photoSizes(of: singleLens)
        }
        let support = PhotoResolutionSupport(openCameraSizes: Self.photoSizes(of: cameraTheScreenOpens),
                                             singleLensMainSizes: singleLensMainSizes)
        printDebug("Photo presets: \(support.supportedPresets.map(\.displayName))")
        photoResolutionSupportSubject.send(support)
    }

    /// The distinct photo sizes of every format, smallest first, so two loads
    /// of the same camera compare equal.
    private static func photoSizes(of device: AVCaptureDevice) -> [PhotoSize] {
        Set(device.formats.flatMap(\.supportedMaxPhotoDimensions).map(PhotoSize.init))
            .sorted { ($0.pixelCount, $0.width) < ($1.pixelCount, $1.width) }
    }

    /// Publishes which video presets the active camera supports. Reads the
    /// session's preset acceptance too, so it runs after outputs change.
    private func loadVideoPresetSupport() {
        guard let support = currentVideoPresetSupport() else {
            videoPresetSupportSubject.send(VideoPresetSupport(formats: [], sessionPresetSupport: [:]))
            return
        }
        printDebug("Video presets: \(support.supportedResolutions.map { "\($0.displayName) \(support.supportedFrameRates(for: $0).map(\.rawValue))" })")
        videoPresetSupportSubject.send(support)
    }

    private func currentVideoPresetSupport() -> VideoPresetSupport? {
        guard let device = videoDeviceInput?.device else { return nil }
        let presetSupport = Dictionary(uniqueKeysWithValues: VideoResolutionPreset.allCases.map {
            ($0, session.canSetSessionPreset(Self.sessionPreset(for: $0)))
        })
        return VideoPresetSupport(formats: device.formats.map(Self.captureFormatSnapshot),
                                  sessionPresetSupport: presetSupport)
    }

    private static func sessionPreset(for resolution: VideoResolutionPreset) -> AVCaptureSession.Preset {
        switch resolution {
        case .hd: return .hd1920x1080
        case .uhd4K: return .hd4K3840x2160
        }
    }

    /// Copies the parts of a capture format that preset selection reads into a
    /// plain value, so the selection logic can be tested without a camera.
    private static func captureFormatSnapshot(_ format: AVCaptureDevice.Format) -> CaptureFormatSnapshot {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let pixelFormatCode = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        let frameRateRanges = format.videoSupportedFrameRateRanges.map { $0.minFrameRate...$0.maxFrameRate }
        return CaptureFormatSnapshot(width: dimensions.width,
                                     height: dimensions.height,
                                     pixelFormat: fourCharacterString(from: pixelFormatCode),
                                     frameRateRanges: frameRateRanges,
                                     isVideoBinned: format.isVideoBinned)
    }

    /// Records with `selection`, or with the nearest preset the active camera
    /// supports. The session preset picks the format; when that format doesn't
    /// reach the frame rate (60 fps on most phones), the first format of the
    /// preset's size that does is set directly. A lower rate goes back through
    /// the preset rather than staying on a format picked for a higher one: a
    /// 60 fps format locked to 30 delivers uneven frame intervals. Already-active
    /// presets are a strict no-op: re-applying a format still resets the zoom
    /// and interrupts the preview, and this runs on every mode switch.
    public func applyVideoPreset(_ selection: VideoPresetSelection) {
        guard let device = videoDeviceInput?.device,
              let support = currentVideoPresetSupport(),
              let resolved = support.resolvedSelection(for: selection) else {
            printDebug("No supported video preset for \(selection.displayName)")
            return
        }
        let nominalFrameDuration = CMTime(value: 1, timescale: CMTimeScale(resolved.frameRate.rawValue))
        func activeFormatServes() -> Bool {
            let active = Self.captureFormatSnapshot(device.activeFormat)
            return active.width == resolved.resolution.width
                && active.height == resolved.resolution.height
                && active.reaches(resolved.frameRate)
        }
        // The active format is kept only when it serves the selection and is
        // either the preset's own format or the one the fallback would pick.
        let sessionPreset = Self.sessionPreset(for: resolved.resolution)
        let activeIsFallbackFormat = support.fallbackFormatIndex(for: resolved).map {
            device.formats[$0] == device.activeFormat
        } ?? false
        let needsSessionPreset = !activeFormatServes()
            || (session.sessionPreset != sessionPreset && !activeIsFallbackFormat)
        let expectedFrameDuration = needsSessionPreset
            ? nominalFrameDuration
            : Self.frameDuration(for: resolved.frameRate, on: device.activeFormat) ?? nominalFrameDuration
        guard needsSessionPreset
                || device.activeVideoMinFrameDuration != expectedFrameDuration
                || device.activeVideoMaxFrameDuration != expectedFrameDuration else {
            printDebug("Video preset \(resolved.displayName) already active")
            return
        }

        if needsSessionPreset {
            session.beginConfiguration()
            session.sessionPreset = sessionPreset
            session.commitConfiguration()
        }
        do {
            try device.lockForConfiguration()
            if !activeFormatServes(), let index = support.fallbackFormatIndex(for: resolved) {
                device.activeFormat = device.formats[index]
            }
            // A duration outside the active format's ranges raises an
            // exception, so it is taken from a range that reaches the rate.
            if let frameDuration = Self.frameDuration(for: resolved.frameRate, on: device.activeFormat) {
                device.activeVideoMinFrameDuration = frameDuration
                device.activeVideoMaxFrameDuration = frameDuration
            } else {
                printDebug("The active format reaches no rate near \(resolved.frameRate.rawValue) fps; keeping its frame duration")
            }
            // A format change resets videoZoomFactor to the device default
            // (ultra-wide on virtual multi-cam devices); restoring it inside
            // the same lock keeps the reset off the preview.
            zoomService.applyTargetAssumingLock()
            device.unlockForConfiguration()
            printDebug("Applied video preset: \(resolved.displayName), videoZoomFactor=\(device.videoZoomFactor)")
        } catch {
            printDebug("Failed to apply video preset: \(error)")
        }
    }

    /// The frame duration for `frameRate` on `format`, within one of its
    /// ranges. Nil when no range reaches the rate.
    private static func frameDuration(for frameRate: VideoFrameRatePreset, on format: AVCaptureDevice.Format) -> CMTime? {
        switch captureFormatSnapshot(format).frameDurationChoice(for: frameRate) {
        case .nominal:
            return CMTime(value: 1, timescale: CMTimeScale(frameRate.rawValue))
        case .rangeMaximum(let index):
            return format.videoSupportedFrameRateRanges[index].minFrameDuration
        case .rangeMinimum(let index):
            return format.videoSupportedFrameRateRanges[index].maxFrameDuration
        case nil:
            return nil
        }
    }

    /// Pass `setPreset: false` when a video preset will be applied right after
    /// the transaction commits — setting the
    /// `.high` preset first would be a second format change (and a second
    /// zoom reset) for the same mode switch.
    private func addVideoOutputToSession(setPreset: Bool = true) throws {
        printDebug("Calling addVideoOutputToSession")

        // A flip reconfigures video while the movie output is still attached,
        // and a session takes only one, so the attached one is reused.
        let movieOutput: AVCaptureMovieFileOutput
        if let attached = self.movieOutput, session.outputs.contains(attached) {
            movieOutput = attached
        } else {
            movieOutput = AVCaptureMovieFileOutput()
            guard session.canAddOutput(movieOutput) else {
                throw SetupError.couldNotAddVideoOutputToSession
            }
            session.addOutput(movieOutput)
        }
        if setPreset {
            session.sessionPreset = .high
        }
        if let connection = movieOutput.connection(with: .video) {
            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = .auto
            }
        }

        self.movieOutput = movieOutput
        loadVideoPresetSupport()
    }

    private func stopCancellables() {
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    private func setupVideoCaptureDevice() throws {
        session.sessionPreset = .photo

        guard let videoDevice = openCamera(position: currentCameraPosition) else {
            throw SetupError.defaultVideoDeviceUnavailable
        }
        currentCameraDeviceType = videoDevice.deviceType

        do {
            let videoDeviceInput = try AVCaptureDeviceInput(device: videoDevice)

            if session.canAddInput(videoDeviceInput) {
                session.addInput(videoDeviceInput)
                self.videoDeviceInput = videoDeviceInput
                zoomService.updateDevice(videoDevice)
            } else {
                printDebug("Could not add input to session")
            }
        } catch {
            throw SetupError.couldNotCreateVideoDeviceInput(avFoundationError: error)
        }

    }

    private func initialSessionConfiguration() async {
        guard model.setupResult == .authorized else {
            return
        }
        do {
            session.beginConfiguration()
            defer {
                session.commitConfiguration()
            }
            // There is an unhandled case here, where if the video input
            // cannot be added to the session, it fails but does nothing
            // The audio input is attached later, by attachAudioInputIfAuthorized():
            // creating it is what raises the system microphone prompt, which
            // must wait until the user picks video or Live Photos.
            try setupVideoCaptureDevice()
            try addPhotoOutputToSession()
        } catch {
            printDebug(error)
            // Reported so the camera screen says there is no camera, rather
            // than showing a preview that never starts.
            model.setupResult = .configurationFailed
            return
        }
        model.setupResult = .setupComplete

        // Land on the wide (1x) lens before the session starts: on virtual
        // multi-cam devices the default videoZoomFactor 1.0 is the ultra-wide
        // lens, so the first preview frames would otherwise be 0.5x. Discovery
        // only reads static device/format properties, so both calls are safe
        // while the session is not yet running.
        zoomService.loadAvailableZoomFactors()
        zoomService.set(zoom: .x1)

        loadVideoPresetSupport()

        printDebug("Initial session configuration committed, videoZoomFactor=\(zoomService.currentVideoZoomFactor())")
        printDebug("Starting session from initialSessionConfiguration")
        await start()
    }

}

extension CameraConfigurationService: ZoomServiceDelegate {
    nonisolated public func zoomService(_ service: ZoomService, didUpdateZoomLevels levels: [ZoomLevel]) {
        guard forwardsZoomLevels.withLock({ $0 }) else { return }
        Task { @MainActor in
            await self.delegate?.didUpdate(zoomLevels: levels)
        }
    }

    nonisolated public func zoomService(_ service: ZoomService, didUpdateWideBaseZoomFactor factor: CGFloat) {
        Task { @MainActor in
            await self.delegate?.didUpdate(wideBaseZoomFactor: factor)
        }
    }

    nonisolated public func zoomService(_ service: ZoomService, didUpdateVideoZoomFactor factor: CGFloat) {
        Task { @MainActor in
            await self.delegate?.didUpdate(videoZoomFactor: factor)
        }
    }
}

private extension AVCaptureDevice.Format {
    /// Whether the format can deliver photos of exactly `size`.
    func listsPhotoSize(_ size: PhotoSize) -> Bool {
        supportedMaxPhotoDimensions.contains { PhotoSize($0) == size }
    }
}

private extension PhotoSize {
    init(_ dimensions: CMVideoDimensions) {
        self.init(width: dimensions.width, height: dimensions.height)
    }
}
#endif

/// Counts key-value notifications for `AVCaptureDevice.activeFormat`, which
/// arrive on whatever thread made the change.
private final class ActiveFormatChangeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private let subject = CurrentValueSubject<Int, Never>(0)

    var count: AnyPublisher<Int, Never> {
        subject.eraseToAnyPublisher()
    }

    func increment() {
        lock.withLock {
            subject.send(subject.value + 1)
        }
    }
}
