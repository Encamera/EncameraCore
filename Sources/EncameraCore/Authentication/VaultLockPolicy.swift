import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#endif

/// Why the vault was asked to lock.
public enum VaultLockReason: Equatable, Sendable {
    /// The app went to the background. On a Mac only after it stayed there
    /// for the grace period.
    case enteredBackground
    /// The app's last window closed while the process keeps running (Mac).
    case lastWindowClosed
    /// The device is about to make protected data unreadable (Mac).
    case protectedDataUnavailable
    /// Nobody touched the app for the idle timeout (Mac).
    case idleTimeout
    /// The user asked to lock, from a command (Mac).
    case userRequested
}

/// Decides when the vault locks, and publishes each decision on `lockRequests`.
///
/// On iOS the only trigger is `didEnterBackground`, which locks at once.
///
/// On Mac Catalyst a window can be closed, hidden or left alone while the
/// process keeps running, so there are more triggers:
/// - `didEnterBackground` (minimise, ⌘H, a Space switch, leaving full screen)
///   starts a grace period. Becoming active again before it ends cancels the
///   lock; otherwise `.enteredBackground` is published when it ends.
/// - the last application window scene disconnecting;
/// - `protectedDataWillBecomeUnavailable`;
/// - no user activity (`noteUserActivity()`) for `idleTimeout`;
/// - `requestLock()`.
///
/// Every request is published synchronously on the main actor, on the thread
/// UIKit posts the triggering notification on.
@MainActor
public final class VaultLockPolicy {

    public enum Platform: Equatable, Sendable {
        case iOS
        case macCatalyst

        /// The platform this build runs on. A native macOS build (the
        /// package's own tests) behaves as iOS.
        public static var current: Platform {
            #if targetEnvironment(macCatalyst)
            .macCatalyst
            #else
            .iOS
            #endif
        }
    }

    /// How long the Mac may sit idle before the vault locks.
    nonisolated public static let defaultIdleTimeout: Duration = .seconds(5 * 60)
    /// How long the Mac app may stay in the background before the vault locks.
    nonisolated public static let defaultBackgroundGracePeriod: Duration = .seconds(30)

    public let platform: Platform
    /// How long the Mac may sit idle before the vault locks; nil turns the
    /// idle lock off. Change it with `setIdleTimeout(_:)`.
    public private(set) var idleTimeout: Duration?
    public let backgroundGracePeriod: Duration

    /// Every lock decision, delivered on the main actor.
    public var lockRequests: AnyPublisher<VaultLockReason, Never> {
        lockRequestSubject.eraseToAnyPublisher()
    }

    private let lockRequestSubject = PassthroughSubject<VaultLockReason, Never>()
    private let notificationCenter: NotificationCenter
    private let connectedWindowSceneCount: @MainActor () -> Int
    private var observers: [NSObjectProtocol] = []

    /// Time elapsed on the injected clock since this policy was created.
    private let elapsed: () -> Duration
    /// Sleeps until the injected clock reaches the given elapsed time.
    private let sleepUntilElapsed: (Duration) async throws -> Void

    /// Elapsed time of the latest user activity, or of the latest re-arm.
    private var lastActivity: Duration = .zero
    private var idleTask: Task<Void, Never>?
    /// When the pending background lock fires; nil when none is pending.
    private var backgroundLockDeadline: Duration?
    private var graceTask: Task<Void, Never>?
    /// Nested `suspendTimers()` calls still open.
    private var suspensionCount = 0

    /// - Parameters:
    ///   - notificationCenter: where UIKit posts the lifecycle and scene
    ///     notifications (`AppLifecycleNotification`).
    ///   - clock: drives the idle timer and the background grace period.
    ///   - platform: which set of triggers applies.
    ///   - idleTimeout: Mac only; nil turns the idle lock off.
    ///   - backgroundGracePeriod: Mac only; how long the app may stay in the
    ///     background before it locks.
    ///   - connectedWindowSceneCount: Mac only; the application window scenes
    ///     still connected, read as a scene disconnects. Defaults to the app's
    ///     own. The default is built here rather than as a default argument,
    ///     because default arguments are evaluated outside the main actor.
    public init(notificationCenter: NotificationCenter = .default,
                clock: any Clock<Duration> = ContinuousClock(),
                platform: Platform = .current,
                idleTimeout: Duration? = VaultLockPolicy.defaultIdleTimeout,
                backgroundGracePeriod: Duration = VaultLockPolicy.defaultBackgroundGracePeriod,
                connectedWindowSceneCount: (@MainActor () -> Int)? = nil) {
        self.notificationCenter = notificationCenter
        self.platform = platform
        self.idleTimeout = idleTimeout
        self.backgroundGracePeriod = backgroundGracePeriod
        self.connectedWindowSceneCount = connectedWindowSceneCount ?? Self.applicationWindowSceneCount
        (elapsed, sleepUntilElapsed) = Self.timeline(of: clock)
        observeTriggers()
        armIdleTimer()
    }

    deinit {
        for observer in observers { notificationCenter.removeObserver(observer) }
        idleTask?.cancel()
        graceTask?.cancel()
    }

    // MARK: - Inputs

    /// Restarts the idle timeout. Cheap enough to call on every event.
    public func noteUserActivity() {
        guard platform == .macCatalyst else { return }
        lastActivity = elapsed()
    }

    /// Replaces the idle timeout and restarts the idle timer, so the new value
    /// counts in full from now. nil turns the idle lock off.
    public func setIdleTimeout(_ timeout: Duration?) {
        idleTimeout = timeout
        lastActivity = elapsed()
        armIdleTimer()
    }

    /// Locks now, for the Lock command.
    public func requestLock() {
        emit(.userRequested)
    }

    /// Pauses the idle timer and the background grace period, for a modal
    /// biometric evaluation. Calls nest; each needs a matching `resumeTimers()`.
    public func suspendTimers() {
        suspensionCount += 1
        guard suspensionCount == 1 else { return }
        idleTask?.cancel()
        idleTask = nil
        graceTask?.cancel()
        graceTask = nil
    }

    /// Ends a `suspendTimers()`. When the last one ends, the idle timeout
    /// starts again in full, and a background lock still pending gets a full
    /// grace period from now.
    public func resumeTimers() {
        guard suspensionCount > 0 else { return }
        suspensionCount -= 1
        guard suspensionCount == 0 else { return }
        lastActivity = elapsed()
        armIdleTimer()
        if backgroundLockDeadline != nil {
            backgroundLockDeadline = elapsed() + backgroundGracePeriod
            armGraceTimer()
        }
    }

    // MARK: - Triggers

    private func observeTriggers() {
        observe(AppLifecycleNotification.didEnterBackground) { $0.didEnterBackground() }
        guard platform == .macCatalyst else { return }
        // didBecomeActive, not willEnterForeground: it is the one that means
        // the window is on screen, frontmost and taking input again, so the
        // user is back. willEnterForeground also arrives for a window that
        // comes back behind another app's, and before it is drawn.
        observe(AppLifecycleNotification.didBecomeActive) { $0.cancelBackgroundLock() }
        observe(AppLifecycleNotification.sceneDidDisconnect) { policy in
            // UIKit has already dropped the scene from connectedScenes here.
            guard policy.connectedWindowSceneCount() == 0 else { return }
            policy.emit(.lastWindowClosed)
        }
        observe(AppLifecycleNotification.protectedDataWillBecomeUnavailable) { $0.emit(.protectedDataUnavailable) }
    }

    private func observe(_ name: Notification.Name, _ handler: @escaping @MainActor (VaultLockPolicy) -> Void) {
        let observer = notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            // UIKit posts these on the main thread.
            MainActor.assumeIsolated {
                guard let self else { return }
                handler(self)
            }
        }
        observers.append(observer)
    }

    private func didEnterBackground() {
        switch platform {
        case .iOS:
            emit(.enteredBackground)
        case .macCatalyst:
            // A second background before the app came back keeps the first
            // deadline, so it cannot push the lock out.
            guard backgroundLockDeadline == nil else { return }
            backgroundLockDeadline = elapsed() + backgroundGracePeriod
            armGraceTimer()
        }
    }

    private func cancelBackgroundLock() {
        backgroundLockDeadline = nil
        graceTask?.cancel()
        graceTask = nil
    }

    private func emit(_ reason: VaultLockReason) {
        lockRequestSubject.send(reason)
    }

    // MARK: - Timers

    private func armGraceTimer() {
        graceTask?.cancel()
        graceTask = nil
        guard suspensionCount == 0, let deadline = backgroundLockDeadline else { return }
        graceTask = Task { [weak self, sleepUntilElapsed] in
            do { try await sleepUntilElapsed(deadline) } catch { return }
            guard let self, !Task.isCancelled, self.backgroundLockDeadline == deadline else { return }
            self.backgroundLockDeadline = nil
            self.graceTask = nil
            self.emit(.enteredBackground)
        }
    }

    /// Runs for the policy's lifetime, outside suspensions. It fires each time
    /// `idleTimeout` passes with no activity, then waits a full timeout again,
    /// so a vault unlocked without any UI event (Touch ID) still locks.
    private func armIdleTimer() {
        idleTask?.cancel()
        idleTask = nil
        guard platform == .macCatalyst, suspensionCount == 0, idleTimeout != nil else { return }
        idleTask = Task { [weak self, sleepUntilElapsed] in
            while !Task.isCancelled {
                // Not holding self across the sleep keeps deinit reachable.
                guard let deadline = self?.idleDeadline else { return }
                do { try await sleepUntilElapsed(deadline) } catch { return }
                guard let self, !Task.isCancelled, let deadline = self.idleDeadline else { return }
                // Activity since the sleep started moved the deadline out.
                guard deadline <= self.elapsed() else { continue }
                self.lastActivity = self.elapsed()
                self.emit(.idleTimeout)
            }
        }
    }

    /// When the idle lock is due, or nil when it is off.
    private var idleDeadline: Duration? {
        idleTimeout.map { lastActivity + $0 }
    }

    // MARK: - Clock

    /// Elapsed time and sleep, measured from now on `clock`. Generic so the
    /// clock's own instant type can be used without a cast. Also used by
    /// `SyncKickScheduler`.
    static func timeline<C: Clock>(of clock: C) -> (() -> Duration, (Duration) async throws -> Void) where C.Duration == Duration {
        let start = clock.now
        return (
            { start.duration(to: clock.now) },
            { try await clock.sleep(until: start.advanced(by: $0), tolerance: nil) }
        )
    }

    private static func applicationWindowSceneCount() -> Int {
        #if canImport(UIKit)
        UIApplication.shared.connectedScenes
            .filter { $0 is UIWindowScene && $0.session.role == .windowApplication }
            .count
        #else
        0
        #endif
    }
}
