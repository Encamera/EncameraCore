//
//  AuthManager.swift
//  Encamera
//
//  Created by Alexander Freas on 06.12.21.
//

import Foundation
import LocalAuthentication
import Combine

public enum AuthManagerError: Error {
    case passwordIncorrect
    case biometricsFailed
    case biometricsNotAvailable
    case userCancelledBiometrics
}

public enum AuthenticationMethod: Codable {
    case touchID
    case faceID
    case password
    
    public var nameForMethod: String {
        switch self {
        case .touchID:
            return L10n.touchID
        case .faceID:
            return L10n.faceID
        case .password:
            return L10n.password
        }
    }
    
    public var imageNameForMethod: String {
        switch self {
            
        case .touchID:
            return "touchid"
        case .faceID:
            return "faceid"
        case .password:
            return "rectangle.and.pencil.and.ellipsis"
        }
    }
    
    public static func methodFrom(biometryType: LABiometryType) -> AuthenticationMethod? {
        switch biometryType {
        case .none:
            return nil
        case .touchID:
            return .touchID
        case .faceID:
            return .faceID
        case .opticID:
            return nil
        @unknown default:
            return nil

        }
    }
}

public enum AuthManagerState: Equatable {
    case authenticated(with: AuthenticationMethod)
    case unauthenticated
}

/// Why biometric unlock can or cannot run on this device right now, from a
/// silent `canEvaluatePolicy` probe. Reading this NEVER asks the user
/// anything: the system Face ID consent prompt only ever comes from
/// `evaluatePolicy`.
public enum BiometricAvailability: Equatable {
    case available(AuthenticationMethod)
    /// Biometric hardware is present and set up, but the app's own Face ID
    /// permission is switched off in the system Settings app — the one
    /// failure the user can undo per-app, so the UI should say how.
    case deniedBySystemSettings
    case notEnrolled
    case lockedOut
    case noHardware
    /// Mac only: this Mac can use Touch ID only through a Magic Keyboard with
    /// Touch ID, and none is paired (LocalAuthentication code -12).
    case accessoryNotPaired
    /// Mac only: Touch ID is paired but out of reach right now, because the
    /// Magic Keyboard is disconnected or the MacBook's lid is closed (code
    /// -13, or code -6 with Touch ID reported).
    case accessoryDisconnected
    case unavailable(code: Int)

    /// Whether the Settings biometrics row should exist at all. It shows
    /// when the user could plausibly act from inside the app: biometrics is
    /// usable, a system-settings denial they can undo (the row's hint says
    /// how), or a transient lockout that clears on the next passcode unlock.
    /// States the app can do nothing about hide the row entirely.
    public var showsToggleRow: Bool {
        switch self {
        case .available, .deniedBySystemSettings, .lockedOut, .accessoryDisconnected:
            return true
        case .notEnrolled, .noHardware, .accessoryNotPaired, .unavailable:
            return false
        }
    }

    /// A locale-independent name for the state, for analytics and test
    /// markers. The `unavailable` code is dropped; `available` keeps no method.
    public var token: String {
        switch self {
        case .available: return "available"
        case .deniedBySystemSettings: return "denied"
        case .notEnrolled: return "notEnrolled"
        case .lockedOut: return "lockedOut"
        case .noHardware: return "noHardware"
        case .accessoryNotPaired: return "accessoryNotPaired"
        case .accessoryDisconnected: return "accessoryDisconnected"
        case .unavailable: return "unavailable"
        }
    }

    /// Whether to show the "enable it in Settings" hint under the row.
    public var showsSystemSettingsHint: Bool {
        self == .deniedBySystemSettings
    }

    /// Whether to show how to bring Touch ID back within reach under the row:
    /// reconnect the Magic Keyboard or open the MacBook.
    public var showsTouchIDAccessoryHint: Bool {
        self == .accessoryDisconnected
    }

    /// The biometry this state refers to, when the probe could tell. Lockout
    /// and per-app denial do not carry one, so callers that know the device's
    /// biometry type pass it to `cannotUnlockMessage(biometry:)`.
    public var method: AuthenticationMethod? {
        guard case .available(let method) = self else { return nil }
        return method
    }

    /// Why the app cannot be unlocked, for the lock screen of an account with
    /// no passcode. Every case answers, because a user staring at a screen
    /// that will not open needs to know whether to lock and unlock the phone,
    /// visit Settings, or give up and erase.
    ///
    /// `biometry` is the device's biometry type, which the probe reports even
    /// when nothing is enrolled; the states that do not carry a method take it
    /// from the caller. When it is unknown, the sentence uses a generic name.
    /// `syncEnabled` decides whether the message may send the user to another
    /// device: without sync, a passcode added elsewhere never arrives here.
    public func cannotUnlockMessage(biometry: AuthenticationMethod? = nil, syncEnabled: Bool = true) -> String {
        let biometryName = biometry?.nameForMethod ?? PlatformCopy.pick(ios: L10n.BiometricAvailability.genericName, mac: L10n.MacCopy.BiometricAvailability.genericName)
        switch self {
        case .available(let method):
            return L10n.BiometricAvailability.CannotUnlock.notEnabled(method.nameForMethod)
        case .lockedOut:
            return L10n.BiometricAvailability.CannotUnlock.lockedOut(biometryName)
        case .deniedBySystemSettings:
            return L10n.BiometricAvailability.CannotUnlock.deniedBySystemSettings(biometryName)
        case .notEnrolled:
            let name = biometry?.nameForMethod ?? PlatformCopy.pick(ios: L10n.BiometricAvailability.faceIDOrTouchID, mac: L10n.MacCopy.BiometricAvailability.faceIDOrTouchID)
            return syncEnabled
                ? PlatformCopy.pick(ios: L10n.BiometricAvailability.CannotUnlock.notEnrolled(name), mac: L10n.MacCopy.BiometricAvailability.CannotUnlock.notEnrolled(name))
                : PlatformCopy.pick(ios: L10n.BiometricAvailability.CannotUnlock.notEnrolledSyncOff(name), mac: L10n.MacCopy.BiometricAvailability.CannotUnlock.notEnrolledSyncOff(name))
        case .noHardware:
            return syncEnabled
                ? PlatformCopy.pick(ios: L10n.BiometricAvailability.CannotUnlock.noHardware, mac: L10n.MacCopy.BiometricAvailability.CannotUnlock.noHardware)
                : PlatformCopy.pick(ios: L10n.BiometricAvailability.CannotUnlock.noHardwareSyncOff, mac: L10n.MacCopy.BiometricAvailability.CannotUnlock.noHardwareSyncOff)
        case .accessoryNotPaired:
            return L10n.BiometricAvailability.CannotUnlock.accessoryNotPaired
        case .accessoryDisconnected:
            return L10n.BiometricAvailability.CannotUnlock.accessoryDisconnected
        case .unavailable:
            return syncEnabled
                ? PlatformCopy.pick(ios: L10n.BiometricAvailability.CannotUnlock.unavailable, mac: L10n.MacCopy.BiometricAvailability.CannotUnlock.unavailable)
                : PlatformCopy.pick(ios: L10n.BiometricAvailability.CannotUnlock.unavailableSyncOff, mac: L10n.MacCopy.BiometricAvailability.CannotUnlock.unavailableSyncOff)
        }
    }
}

@MainActor
public protocol AuthManager {
    var isAuthenticatedPublisher: AnyPublisher<Bool, Never> { get }
    var isAuthenticated: Bool { get }
    var biometricAvailability: BiometricAvailability { get }
    var useBiometricsForAuth: Bool { get set }
    var canAuthenticateWithBiometrics: Bool { get }
    var deviceBiometryType: AuthenticationMethod? { get }
    func authorize(with password: String, using keyManager: KeyManager) throws
    func authorizeWithBiometrics() async throws
    @discardableResult func evaluateWithBiometrics() async throws -> Bool
    func waitForAuthResponse() async -> AuthManagerState
}

public extension AuthManager {
    /// The device's biometric method name ("Face ID", "Touch ID") for
    /// user-facing copy, or a generic "Biometrics" when the device reports none.
    var biometricMethodName: String {
        deviceBiometryType?.nameForMethod ?? PlatformCopy.pick(ios: L10n.BiometricMethod.generic, mac: L10n.MacCopy.BiometricMethod.generic)
    }
}

@MainActor
public class DeviceAuthManager: AuthManager {
    
    // MARK: - LAContext Caching
    
    /// Cached LAContext instance to avoid expensive recreation on every access.
    /// Creating a new LAContext and calling canEvaluatePolicy involves significant
    /// system security framework overhead, which can cause delays during authentication.
    private var _cachedContext: LAContext?

    /// Every `LAContext` this manager uses comes from here, so tests can
    /// substitute a fake and observe how the manager treats it.
    private let makeContext: () -> LAContext
    
    /// Returns a cached LAContext, creating one only if needed.
    /// The context is invalidated on background or after certain auth events.
    private var context: LAContext {
        if let existing = _cachedContext {
            return existing
        }
        let newContext = makeContext()
        newContext.localizedCancelTitle = L10n.cancel
        _cachedContext = newContext
        return newContext
    }
    
    /// Invalidates the cached LAContext. Call this when the context may be stale
    /// (e.g., after going to background, after failed biometric attempts).
    private func invalidateContext() {
        _cachedContext?.invalidate()
        _cachedContext = nil
        _biometricAvailabilityChecked = false
        _cachedAvailableBiometric = nil
    }
    
    // MARK: - Biometric Availability Caching
    
    /// Cached result of biometric availability check
    private var _cachedAvailableBiometric: AuthenticationMethod?
    /// Flag to track if we've already checked biometric availability
    private var _biometricAvailabilityChecked = false
    
    // MARK: - Biometric Authentication Debouncing
    
    /// Timestamp of last biometric attempt for debouncing
    private var lastBiometricAttemptTime: Date?
    
    /// Minimum interval between biometric attempts (in seconds)
    private let biometricDebounceInterval: TimeInterval = 1.0
    
    /// Flag to track if biometric authentication is currently in progress
    private var isBiometricAuthInProgress = false

    // MARK: - UI Test Seams

    /// The outcome a stubbed biometric evaluation returns.
    public enum StubbedEvaluation {
        case success
        case cancel
        case fail
    }

    /// Replaces the hardware probe. Set only by the app's UI-test harness at
    /// creation, so a simulator or a rig phone can stand in for any device.
    public var availabilityOverride: BiometricAvailability?

    /// Replaces `evaluatePolicy`. Set only by the app's UI-test harness. It is
    /// device-local and writes nothing: consent still goes through
    /// `useBiometricsForAuth`, into `BiometricsDeviceConfirmation`.
    public var stubbedEvaluation: StubbedEvaluation?

    public var biometricAvailability: BiometricAvailability {
        if let availabilityOverride {
            return availabilityOverride
        }
        // Probe on a throwaway context, not the long-lived cached one: a stale
        // LAContext can report biometry unavailable even though a fresh
        // evaluation would prompt fine. canEvaluatePolicy is silent — the
        // consent prompt only ever comes from evaluatePolicy.
        let probe = makeContext()
        var probeError: NSError?
        if probe.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &probeError) {
            guard let method = AuthenticationMethod.methodFrom(biometryType: probe.biometryType) else {
                return .noHardware
            }
            return .available(method)
        }
        debugPrint("biometricAvailability: canEvaluatePolicy failed, code=\(probeError?.code ?? 0) (\(probeError?.localizedDescription ?? "no error")) biometryType=\(probe.biometryType.rawValue)")
        return Self.availability(forProbeErrorCode: probeError?.code ?? 0,
                                 biometryType: probe.biometryType,
                                 platform: platform)
    }

    /// LocalAuthentication's "biometry is not paired" (-12). It is macOS-only,
    /// so Catalyst has no `LAError.Code` case for it, but it arrives at runtime.
    nonisolated static let biometryNotPairedCode = -12
    /// LocalAuthentication's "biometry is disconnected" (-13). macOS-only, as
    /// above.
    nonisolated static let biometryDisconnectedCode = -13

    /// Maps a failed `canEvaluatePolicy` probe to an availability.
    ///
    /// The iOS table is unchanged. A Mac reaches Touch ID through its own
    /// sensor or a Magic Keyboard with Touch ID; it has no per-app Touch ID
    /// switch, so it never reports `.deniedBySystemSettings`.
    nonisolated static func availability(forProbeErrorCode code: Int,
                                         biometryType: LABiometryType,
                                         platform: VaultLockPolicy.Platform) -> BiometricAvailability {
        switch code {
        case LAError.biometryNotEnrolled.rawValue:
            return .notEnrolled
        case LAError.biometryNotAvailable.rawValue:
            if biometryType == .none {
                return .noHardware
            }
            switch platform {
            case .iOS:
                // The same code covers "no biometric hardware" and "the user
                // switched Face ID off for this app"; the reported biometry
                // type separates them.
                return .deniedBySystemSettings
            case .macCatalyst:
                // Touch ID is there but out of reach: the lid is closed or
                // the keyboard is out of range.
                return biometryType == .touchID ? .accessoryDisconnected : .unavailable(code: code)
            }
        case LAError.biometryLockout.rawValue:
            return .lockedOut
        case biometryNotPairedCode where platform == .macCatalyst:
            return .accessoryNotPaired
        case biometryDisconnectedCode where platform == .macCatalyst:
            return .accessoryDisconnected
        default:
            return .unavailable(code: code)
        }
    }

    public var availableBiometric: AuthenticationMethod? {
        if _biometricAvailabilityChecked {
            return _cachedAvailableBiometric
        }

        guard case .available(let method) = biometricAvailability else {
            return nil
        }

        _cachedAvailableBiometric = method
        _biometricAvailabilityChecked = true
        return method
    }

    public var deviceBiometryType: AuthenticationMethod? {
        if let staged = availabilityOverride?.method {
            return staged
        }
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return AuthenticationMethod.methodFrom(biometryType: context.biometryType)
    }

    var _useBiometricsForAuth: Bool?
    public var useBiometricsForAuth: Bool {
        get {
            if let _useBiometricsForAuth = self._useBiometricsForAuth {
                return _useBiometricsForAuth
            }
            let isActive = BiometricUnlockDecision.isActive(
                hasBiometricHardware: deviceBiometryType != .none,
                confirmedOnThisDevice: BiometricsDeviceConfirmation.isConfirmed
            )
            guard isActive else { return false }
            self._useBiometricsForAuth = isActive
            return isActive
        }
        set(value) {
            self._useBiometricsForAuth = value
            BiometricsDeviceConfirmation.setConfirmed(value)
            // Turning biometrics off is a device-specific setting: it clears
            // only the local consent above. Stripping .biometrics from the
            // synced configuration would disable unlock on every other
            // device that confirmed it for itself.
            guard value else { return }
            var configuration = keyManager.getAuthenticationConfiguration() ?? AuthenticationConfiguration(enabledTypes: [])
            // .biometrics goes into the synced configuration only when
            // it is the only way to auth into the app — a fresh device has to
            // know there is no pin to ask for. With a pin present, biometrics
            // is a per-device convenience and stays out of account state.
            guard configuration.passcodeType == nil else { return }
            configuration.addAuthenticationType(.biometrics)
            do {
                try keyManager.setAuthenticationConfiguration(config: configuration)
            } catch {
                debugPrint("useBiometricsForAuth: could not persist authentication configuration: \(error)")
            }
        }
    }
    
    public var isAuthenticatedPublisher: AnyPublisher<Bool, Never> {
        isAuthenticatedSubject.eraseToAnyPublisher()
    }
    
    
    public private(set) var isAuthenticated: Bool = false {
        didSet {
            isAuthenticatedSubject.send(isAuthenticated)
        }
    }
    
    @Published private var authState: AuthManagerState = .unauthenticated {
        didSet {
            guard case .authenticated = authState else {
                isAuthenticated = false
                return
            }
            isAuthenticated = true
        }
    }
    
    public var canAuthenticateWithBiometrics: Bool {
        
        return availableBiometric == .faceID || availableBiometric == .touchID
    }
    
    private var isAuthenticatedSubject: PassthroughSubject<Bool, Never> = .init()
    

    private var appStateCancellables = Set<AnyCancellable>()
    private var generalCancellables = Set<AnyCancellable>()
    private var keyManager: KeyManager

    /// Decides when the vault locks. Every request it publishes deauthorizes,
    /// except a background during a biometric evaluation, which waits for the
    /// evaluation to end.
    public let lockPolicy: VaultLockPolicy

    /// Which biometric error table applies. Injected so tests can run the
    /// Mac table natively.
    let platform: VaultLockPolicy.Platform

    /// Biometric evaluations whose system sheet may be up.
    private var evaluationsInProgress = 0
    /// Counts the lock requests applied, so an evaluation can tell that the
    /// vault was locked while its sheet was up.
    private var appliedLockCount = 0
    /// Counts the backgrounds ignored because an evaluation was in progress,
    /// so an evaluation can tell that one arrived while its sheet was up.
    private var deferredBackgroundCount = 0

    /// `lockPolicy` defaults to one for this platform on the default
    /// notification center. It is built here rather than as a default argument,
    /// because default arguments are evaluated outside the main actor.
    public init(keyManager: KeyManager,
                makeContext: @escaping () -> LAContext = { LAContext() },
                lockPolicy: VaultLockPolicy? = nil,
                platform: VaultLockPolicy.Platform = .current) {
        self.keyManager = keyManager
        self.makeContext = makeContext
        self.platform = platform
        self.lockPolicy = lockPolicy ?? VaultLockPolicy()
        setupNotificationObservers()
    }
    

    public func deauthorize() {
        authState = .unauthenticated
    }
    


    public func waitForAuthResponse() async -> AuthManagerState {
        await waitForAuthResponse(delay: AppConstants.authenticationTimeout)
    }
    
    func waitForAuthResponse(delay: RunLoop.SchedulerTimeType.Stride) async -> AuthManagerState  {
        return await withCheckedContinuation({ continuation in
            if case .authenticated(_) = authState {
                continuation.resume(returning: authState)
            } else {
                Publishers.MergeMany(
                    Just(AuthManagerState.unauthenticated)
                        .delay(for: delay, scheduler: RunLoop.main).eraseToAnyPublisher(),
                    $authState.dropFirst().eraseToAnyPublisher()
                )
                    .first()
                    .sink { value in
                        continuation.resume(returning: value)
                    }
                    .store(in: &generalCancellables)
            }
            
        })
    }
    
    public func authorize(with password: String, using keyManager: KeyManager) throws {
        let newState: AuthManagerState
        do {
            // A check that fails without throwing is still a wrong passcode,
            // and has to reach the caller's attempt limiter as one.
            guard try keyManager.checkPassword(password) else {
                throw AuthManagerError.passwordIncorrect
            }
            newState = .authenticated(with: .password)
        } catch let keyManagerError as KeyManagerError {
            if keyManagerError == .invalidPassword {
                throw AuthManagerError.passwordIncorrect
            } else {
                throw keyManagerError
            }
        } catch {
            throw error
        }
        authState = newState
    }
    
    @discardableResult public func evaluateWithBiometrics() async throws -> Bool {

        guard let method = availableBiometric else {
            throw AuthManagerError.biometricsNotAvailable
        }

        switch stubbedEvaluation {
        case .success: return true
        case .cancel: throw AuthManagerError.userCancelledBiometrics
        case .fail: throw AuthManagerError.biometricsFailed
        case nil: break
        }

        // The Touch ID sheet takes no input the policy sees, so the idle
        // timer must not run out under it.
        evaluationsInProgress += 1
        lockPolicy.suspendTimers()
        let lockCountAtStart = appliedLockCount
        // An evaluation that starts while the vault is unlocked (Settings,
        // onboarding) is not an unlock. A background during it still has to
        // lock, once the sheet is gone. One that starts while locked is the
        // unlock itself, and a background during it is ignored.
        let startedAuthenticated = isAuthenticated
        let backgroundCountAtStart = deferredBackgroundCount
        var appliedDeferredBackground = false
        func applyDeferredBackgroundIfNeeded() {
            guard startedAuthenticated, !appliedDeferredBackground,
                  deferredBackgroundCount != backgroundCountAtStart else { return }
            appliedDeferredBackground = true
            applyLock()
        }
        defer {
            applyDeferredBackgroundIfNeeded()
            evaluationsInProgress -= 1
            lockPolicy.resumeTimers()
        }

        do {
            debugPrint("Attempting LA auth")
            // Evaluate on a fresh context. A context cached since launch can
            // silently fail to present the system UI (the documented
            // global-LAContext failure mode), and Apple advises against
            // reusing a context across evaluations in any case. The cached
            // context stays for the cheap biometry-type reads.
            invalidateContext()
            let result = try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: PlatformCopy.pick(ios: L10n.keepYourEncryptedDataSafeByUsing(method.nameForMethod), mac: L10n.MacCopy.BiometricPrompt.reason))
            invalidateContext()
            applyDeferredBackgroundIfNeeded()
            // A lock applied while the sheet was up wins over its success,
            // even one that completed just before the lock cancelled it.
            guard appliedLockCount == lockCountAtStart else { return false }
            return result
        } catch let localAuthError as LAError {
            debugPrint("LAError", localAuthError)
            
            switch localAuthError.code {
            case .invalidContext, .systemCancel:
                invalidateContext()
            default:
                break
            }
            
            switch localAuthError.code {
            case .appCancel:
                break
            
            case .authenticationFailed,
                    .invalidContext,
                    .systemCancel,
                    .notInteractive:
                throw AuthManagerError.biometricsFailed
            case .userCancel, .userFallback:
                throw AuthManagerError.userCancelledBiometrics
                
            default:
                throw AuthManagerError.biometricsFailed
            }
        } catch {
            invalidateContext()
            throw AuthManagerError.biometricsFailed
        }
        return false
    }
    
    public func authorizeWithBiometrics() async throws {
        guard let method = availableBiometric else {
            throw AuthManagerError.biometricsNotAvailable
        }
        
        if let lastAttempt = lastBiometricAttemptTime,
           Date().timeIntervalSince(lastAttempt) < biometricDebounceInterval {
            debugPrint("Skipping duplicate biometric attempt - debounced")
            return
        }
        
        guard !isBiometricAuthInProgress else {
            debugPrint("Skipping biometric attempt - already in progress")
            return
        }
        
        lastBiometricAttemptTime = Date()
        isBiometricAuthInProgress = true
        
        defer {
            isBiometricAuthInProgress = false
        }
        
        let result = try await evaluateWithBiometrics()
        if result == true {
            self.authState = .authenticated(with: method)
        } else {
            self.authState = .unauthenticated
        }
    }
}

private extension DeviceAuthManager {

    func setupNotificationObservers() {
        lockPolicy.lockRequests
            .sink { reason in
                // The policy publishes on the main thread, where UIKit posts
                // the notifications behind it. Everything that touches
                // the cached LAContext has to stay on the main actor: the
                // evaluation path invalidates it too, and invalidating one
                // context from two threads at once over-releases it.
                MainActor.assumeIsolated {
                    // A background during a biometric evaluation must not
                    // tear down an unlock that is still in progress. It is
                    // recorded instead, and an evaluation that started while
                    // the vault was unlocked applies it when it ends. Every
                    // other request locks at once; invalidating the context
                    // cancels a sheet that is still up.
                    if reason == .enteredBackground, self.evaluationsInProgress > 0 {
                        self.deferredBackgroundCount += 1
                        return
                    }
                    self.applyLock()
                }
            }.store(in: &appStateCancellables)
    }

    func applyLock() {
        appliedLockCount += 1
        invalidateContext()
        deauthorize()
    }
    
}
