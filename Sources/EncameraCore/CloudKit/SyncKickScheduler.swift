import Foundation
import Combine

/// Posts `.cloudKitZoneChanged` on a Mac, so a window that stays open for
/// hours still picks up what other devices changed.
///
/// On a Mac, switching to another app does not change the scene phase, and
/// silent CloudKit pushes are unreliable, so the scene-active kick alone can
/// leave the album list stale until a relaunch. On Mac Catalyst this posts a
/// kick:
/// - on `didBecomeActive`;
/// - every `interval` while the app is not in the background.
///
/// Nothing is posted while the app is in the background or the vault is
/// locked. The timer starts over from each `didBecomeActive` kick, from a
/// return to the foreground and from an unlock. An unlock posts nothing
/// itself: the app syncs once the key is loaded after every unlock.
///
/// On iOS it does nothing; the app keeps its single kick when the scene
/// becomes active. `CloudKitAlbumsSync` coalesces kicks that arrive during a
/// sync into one more pass.
@MainActor
public final class SyncKickScheduler {

    public typealias Platform = VaultLockPolicy.Platform

    /// How often a foreground, unlocked Mac checks for changes.
    nonisolated public static let defaultInterval: Duration = .seconds(5 * 60)

    public let platform: Platform
    public let interval: Duration

    private let notificationCenter: NotificationCenter
    private var observers: [NSObjectProtocol] = []
    private var authenticationSubscription: AnyCancellable?

    private var isInBackground = false
    private var isLocked: Bool
    private var timerTask: Task<Void, Never>?

    /// Time elapsed on the injected clock since this scheduler was created.
    private let elapsed: () -> Duration
    /// Sleeps until the injected clock reaches the given elapsed time.
    private let sleepUntilElapsed: (Duration) async throws -> Void

    /// - Parameters:
    ///   - notificationCenter: where UIKit posts the lifecycle notifications
    ///     (`AppLifecycleNotification`) and where the kicks are posted.
    ///   - clock: drives the interval timer.
    ///   - platform: on `.iOS` nothing is observed or posted.
    ///   - interval: time between kicks while foreground and unlocked.
    ///   - isAuthenticated: the auth manager's `isAuthenticatedPublisher`;
    ///     false means the vault is locked.
    ///   - initiallyAuthenticated: the auth state now, since the publisher
    ///     does not replay it.
    public init(notificationCenter: NotificationCenter = .default,
                clock: any Clock<Duration> = ContinuousClock(),
                platform: Platform = .current,
                interval: Duration = SyncKickScheduler.defaultInterval,
                isAuthenticated: AnyPublisher<Bool, Never>,
                initiallyAuthenticated: Bool) {
        self.notificationCenter = notificationCenter
        self.platform = platform
        self.interval = interval
        self.isLocked = !initiallyAuthenticated
        (elapsed, sleepUntilElapsed) = VaultLockPolicy.timeline(of: clock)
        guard platform == .macCatalyst else { return }
        observe(AppLifecycleNotification.didBecomeActive) { $0.didBecomeActive() }
        observe(AppLifecycleNotification.willEnterForeground) { $0.willEnterForeground() }
        observe(AppLifecycleNotification.didEnterBackground) { $0.didEnterBackground() }
        authenticationSubscription = isAuthenticated.sink { [weak self] authenticated in
            Self.onMain { self?.authenticationChanged(authenticated) }
        }
        armTimer()
    }

    deinit {
        for observer in observers { notificationCenter.removeObserver(observer) }
        timerTask?.cancel()
    }

    // MARK: - Triggers

    private func observe(_ name: Notification.Name, _ handler: @escaping @MainActor (SyncKickScheduler) -> Void) {
        let observer = notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            // UIKit posts these on the main thread.
            MainActor.assumeIsolated {
                guard let self else { return }
                handler(self)
            }
        }
        observers.append(observer)
    }

    private func didBecomeActive() {
        isInBackground = false
        guard !isLocked else { return }
        kick()
        armTimer()
    }

    private func willEnterForeground() {
        guard isInBackground else { return }
        isInBackground = false
        armTimer()
    }

    private func didEnterBackground() {
        isInBackground = true
        armTimer()
    }

    private func authenticationChanged(_ authenticated: Bool) {
        let locked = !authenticated
        guard locked != isLocked else { return }
        isLocked = locked
        armTimer()
    }

    private func kick() {
        notificationCenter.post(name: .cloudKitZoneChanged, object: nil)
    }

    // MARK: - Timer

    /// Starts the interval over from now, or stops it while in the background
    /// or locked.
    private func armTimer() {
        timerTask?.cancel()
        timerTask = nil
        guard platform == .macCatalyst, !isInBackground, !isLocked else { return }
        let start = elapsed()
        timerTask = Task { [weak self, sleepUntilElapsed, interval] in
            var deadline = start + interval
            while !Task.isCancelled {
                do { try await sleepUntilElapsed(deadline) } catch { return }
                // Not holding self across the sleep keeps deinit reachable.
                guard let self, !Task.isCancelled else { return }
                self.kick()
                deadline += interval
            }
        }
    }

    /// Runs `body` on the main actor: at once when already on the main
    /// thread, as the auth managers publish, otherwise on the next main-queue
    /// turn.
    nonisolated private static func onMain(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(body) }
        }
    }
}
