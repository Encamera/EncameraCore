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
    nonisolated private let availableResolutionsSubject: CurrentValueSubject<[PhotoResolution], Never>
    nonisolated public var availableResolutions: AnyPublisher<[PhotoResolution], Never> {
        availableResolutionsSubject.eraseToAnyPublisher()
    }
    nonisolated private let availableVideoQualitiesSubject: CurrentValueSubject<[VideoQualityOption], Never>
    nonisolated public var availableVideoQualities: AnyPublisher<[VideoQualityOption], Never> {
        availableVideoQualitiesSubject.eraseToAnyPublisher()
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
    private let deviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInTripleCamera,
        .builtInDualWideCamera,
        .builtInDualCamera,
        .builtInWideAngleCamera,
        .builtInTelephotoCamera,
        .builtInUltraWideCamera
    ]
    private var cancellables = Set<AnyCancellable>()
    private let sessionRunnerOverride: CaptureSessionRunning?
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
         lifecycleNotificationCenter: NotificationCenter) {
        self.model = model
        self.sessionRunnerOverride = sessionRunner
        self.lifecycleNotificationCenter = lifecycleNotificationCenter
        self.canCaptureLivePhotoSubject = CurrentValueSubject(model.canCaptureLivePhoto)
        self.availableResolutionsSubject = CurrentValueSubject([])
        self.availableVideoQualitiesSubject = CurrentValueSubject([])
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
    /// selected `videoQuality` so the new camera changes format once.
    public func flipCameraDevice(videoQuality: VideoQualityOption? = nil) async {
        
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
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .video,
            position: preferredPosition).devices
        var newVideoDevice: AVCaptureDevice? = nil

        let prioritizedTypes: [AVCaptureDevice.DeviceType] = preferredPosition == .back
            ? [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
            : [.builtInWideAngleCamera]

        for deviceType in prioritizedTypes {
            if let device = devices.first(where: { $0.deviceType == deviceType }) {
                newVideoDevice = device
                break
            }
        }
        if newVideoDevice == nil {
            newVideoDevice = devices.first
        }

        guard let videoDevice = newVideoDevice else {
            printDebug("New video device is nil")
            return
        }

        currentCameraDeviceType = videoDevice.deviceType
        currentCameraPosition = preferredPosition

        do {
            try performCameraTransition(to: videoDevice)
        } catch {
            printDebug("Error occurred while creating video device input: \(error)")
        }
        zoomService.loadAvailableZoomFactors()
        zoomService.set(zoom: .x1)
        await configureForMode(targetMode: model.cameraMode,
                               videoQuality: model.cameraMode == .video ? videoQuality : nil,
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
    /// For video, pass the desired `videoQuality` so the switch performs a
    /// single format change: the quality's activeFormat is applied directly
    /// (with the zoom target restored inside the same device lock) instead of
    /// first going through a `.high` preset change — each format change resets
    /// videoZoomFactor to the ultra-wide default and flashes the preview.
    public func configureForMode(targetMode: CameraMode, videoQuality: VideoQualityOption? = nil, force: Bool = false) async {

        guard force || targetMode != model.cameraMode else {
            printDebug("Already configured for mode \(targetMode)")
            return
        }
        printDebug("Configuring for mode \(targetMode), videoZoomFactor before=\(zoomService.currentVideoZoomFactor())")
        // A quality the camera has no format for (the other camera's, after a
        // flip) falls back to the preset; the quality sink then picks one.
        let videoQuality = videoQuality.flatMap { videoFormat(for: $0) == nil ? nil : $0 }
        session.beginConfiguration()
        do {
            switch targetMode {
            case .photo:
                try addPhotoOutputToSession()
            case .video:
                try addVideoOutputToSession(setPreset: videoQuality == nil)
            }
            model.cameraMode = targetMode
        } catch {
            printDebug("Could not switch to mode \(targetMode)", error)
            self.model.setupResult = .configurationFailed
        }
        session.commitConfiguration()
        if targetMode == .video, let videoQuality {
            applyVideoQuality(videoQuality)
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


    public func createPhotoProcessor(flashMode: AVCaptureDevice.FlashMode, livePhotoEnabled: Bool, captureRotationAngle: CGFloat? = nil, maxPhotoDimensions: CMVideoDimensions? = nil) async throws -> AsyncPhotoCaptureProcessor {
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
        configurePhotoOutput()

        var validatedDimensions = maxPhotoDimensions
        if let requested = maxPhotoDimensions, let device = videoDeviceInput?.device {
            let supported = device.activeFormat.supportedMaxPhotoDimensions
            let isSupported = supported.contains(where: { $0.width == requested.width && $0.height == requested.height })
            if !isSupported {
                validatedDimensions = nil
                printDebug("Requested maxPhotoDimensions \(requested.width)x\(requested.height) not supported by current device; falling back to photoOutput default")
            }
        }

        return AsyncPhotoCaptureProcessor(output: photoOutput, livePhotoEnabled: livePhotoEnabled, flashMode: flashMode, maxPhotoDimensions: validatedDimensions)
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
            if let largest = supportedDimensions.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) {
                photoOutput.maxPhotoDimensions = largest
                printDebug("Set photoOutput.maxPhotoDimensions to \(largest.width)x\(largest.height)")
            }
        }
        let canCaptureLivePhoto = photoOutput.isLivePhotoCaptureSupported
        printDebug("canCaptureLivePhoto \(canCaptureLivePhoto)")
        model.canCaptureLivePhoto = canCaptureLivePhoto
        canCaptureLivePhotoSubject.send(canCaptureLivePhoto)
        photoOutput.isLivePhotoCaptureEnabled = canCaptureLivePhoto
        loadAvailablePhotoResolutions()
    }

    private func loadAvailablePhotoResolutions() {
        guard let device = videoDeviceInput?.device else {
            availableResolutionsSubject.send([])
            return
        }
        let supportedDimensions = device.activeFormat.supportedMaxPhotoDimensions
        let resolutions = supportedDimensions
            .map { PhotoResolution(dimensions: $0) }
            .sorted { $0.megapixels < $1.megapixels }
        printDebug("Available photo resolutions: \(resolutions.map { $0.displayLabel })")
        availableResolutionsSubject.send(resolutions)
    }

    private func loadAvailableVideoQualities() {
        guard let device = videoDeviceInput?.device else {
            availableVideoQualitiesSubject.send([])
            return
        }

        var seen = Set<String>()
        var options: [VideoQualityOption] = []

        let targetHeights: Set<Int32> = [720, 1080, 2160]

        for format in device.formats {
            let desc = format.formatDescription
            let dimensions = CMVideoFormatDescriptionGetDimensions(desc)
            let mediaSubType = CMFormatDescriptionGetMediaSubType(desc)

            // Only consider video-range formats (420v = video range YCbCr)
            guard mediaSubType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                  mediaSubType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                  mediaSubType == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange else {
                continue
            }

            guard targetHeights.contains(dimensions.height) else { continue }

            for range in format.videoSupportedFrameRateRanges {
                let maxFPS = Int(range.maxFrameRate)
                for fps in [24, 30, 60, 120, 240] {
                    if fps <= maxFPS {
                        let key = "\(dimensions.width)x\(dimensions.height)@\(fps)"
                        if !seen.contains(key) {
                            seen.insert(key)
                            options.append(VideoQualityOption(
                                width: dimensions.width,
                                height: dimensions.height,
                                frameRate: fps
                            ))
                        }
                    }
                }
            }
        }

        options.sort {
            if $0.pixelCount != $1.pixelCount {
                return $0.pixelCount < $1.pixelCount
            }
            return $0.frameRate < $1.frameRate
        }

        printDebug("Available video qualities: \(options.map { $0.displayLabel })")
        availableVideoQualitiesSubject.send(options)
    }

    /// The active camera's first format of `option`'s size that reaches its
    /// frame rate, or nil when the camera has none.
    private func videoFormat(for option: VideoQualityOption) -> AVCaptureDevice.Format? {
        videoDeviceInput?.device.formats.first { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width == option.width && dims.height == option.height else { return false }
            return format.videoSupportedFrameRateRanges.contains { range in
                Int(range.maxFrameRate) >= option.frameRate
            }
        }
    }

    public func applyVideoQuality(_ option: VideoQualityOption?) {
        guard let device = videoDeviceInput?.device, let option else { return }

        guard let format = videoFormat(for: option) else {
            printDebug("No matching format found for \(option.displayLabel)")
            return
        }

        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(option.frameRate))
        // Re-applying the active format still resets videoZoomFactor and
        // interrupts the preview; the quality sinks fire on every mode switch,
        // so an already-active quality must be a strict no-op.
        guard device.activeFormat != format || device.activeVideoMinFrameDuration != frameDuration else {
            printDebug("Video quality \(option.displayLabel) already active")
            return
        }

        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            device.activeVideoMinFrameDuration = frameDuration
            device.activeVideoMaxFrameDuration = frameDuration
            // The activeFormat change resets videoZoomFactor to the device
            // default (ultra-wide on virtual multi-cam devices); restoring it
            // inside the same lock keeps the reset off the preview.
            zoomService.applyTargetAssumingLock()
            device.unlockForConfiguration()
            printDebug("Applied video quality: \(option.displayLabel), videoZoomFactor after activeFormat change=\(device.videoZoomFactor)")
        } catch {
            printDebug("Failed to apply video quality: \(error)")
        }
    }

    /// Pass `setPreset: false` when a specific video quality's activeFormat
    /// will be applied right after the transaction commits — setting the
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
        loadAvailableVideoQualities()
    }

    private func stopCancellables() {
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    private func setupVideoCaptureDevice() throws {
        session.sessionPreset = .photo

        var defaultVideoDevice: AVCaptureDevice?


        for cameraType in deviceTypes {
            if let device = AVCaptureDevice.default(cameraType, for: .video, position: currentCameraPosition) {
                defaultVideoDevice = device
                currentCameraDeviceType = cameraType
                break
            }
        }

        guard let videoDevice = defaultVideoDevice else {
            throw SetupError.defaultVideoDeviceUnavailable
        }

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

        loadAvailableVideoQualities()

        printDebug("Initial session configuration committed, videoZoomFactor=\(zoomService.currentVideoZoomFactor())")
        printDebug("Starting session from initialSessionConfiguration")
        await start()
    }

}

extension CameraConfigurationService: ZoomServiceDelegate {
    nonisolated public func zoomService(_ service: ZoomService, didUpdateZoomLevels levels: [ZoomLevel]) {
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
