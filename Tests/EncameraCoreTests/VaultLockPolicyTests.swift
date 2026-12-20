import XCTest
import Combine
@testable import EncameraCore

/// Drives `VaultLockPolicy` through a private notification center and a manual
/// clock. The notification names come from `AppLifecycleNotification`, which
/// are plain strings under `swift test` and UIKit's own names in the app host.
@MainActor
final class VaultLockPolicyTests: XCTestCase {

    private var center: NotificationCenter!
    private var clock: ManualTestClock!
    private var windowSceneCount = 1
    private var received: [VaultLockReason] = []
    private var cancellables = Set<AnyCancellable>()
    /// Held so a test that ignores the returned policy still keeps it alive.
    private var policy: VaultLockPolicy?

    override func setUp() async throws {
        try await super.setUp()
        center = NotificationCenter()
        clock = ManualTestClock()
        windowSceneCount = 1
        received = []
        cancellables = []
    }

    override func tearDown() async throws {
        cancellables = []
        policy = nil
        try await super.tearDown()
    }

    private func makePolicy(_ platform: VaultLockPolicy.Platform,
                            idleTimeout: Duration? = VaultLockPolicy.defaultIdleTimeout,
                            gracePeriod: Duration = VaultLockPolicy.defaultBackgroundGracePeriod) -> VaultLockPolicy {
        let policy = VaultLockPolicy(notificationCenter: center,
                                     clock: clock,
                                     platform: platform,
                                     idleTimeout: idleTimeout,
                                     backgroundGracePeriod: gracePeriod,
                                     connectedWindowSceneCount: { [unowned self] in self.windowSceneCount })
        policy.lockRequests
            .sink { [unowned self] in self.received.append($0) }
            .store(in: &cancellables)
        self.policy = policy
        return policy
    }

    private func post(_ name: Notification.Name) {
        center.post(name: name, object: nil)
    }

    /// Moves the clock and lets the policy's timer tasks run.
    private func advance(by duration: Duration) async {
        clock.advance(by: duration)
        await settle()
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    // MARK: - iOS

    func testIOSLocksOnlyOnDidEnterBackground() async {
        let policy = makePolicy(.iOS)
        await settle()

        windowSceneCount = 0
        post(AppLifecycleNotification.sceneDidDisconnect)
        post(AppLifecycleNotification.protectedDataWillBecomeUnavailable)
        policy.noteUserActivity()
        await advance(by: .seconds(60 * 60))
        XCTAssertEqual(received, [], "iOS locks on nothing but didEnterBackground")

        post(AppLifecycleNotification.didEnterBackground)
        XCTAssertEqual(received, [.enteredBackground])
    }

    func testIOSBackgroundLocksImmediately() async {
        _ = makePolicy(.iOS)

        post(AppLifecycleNotification.didEnterBackground)

        XCTAssertEqual(received, [.enteredBackground], "no grace period on iOS")
        post(AppLifecycleNotification.didBecomeActive)
        await advance(by: VaultLockPolicy.defaultBackgroundGracePeriod)
        XCTAssertEqual(received, [.enteredBackground])
    }

    // MARK: - Mac Catalyst

    func testCatalystLocksWhenLastWindowSceneDisconnects() {
        _ = makePolicy(.macCatalyst)

        windowSceneCount = 0
        post(AppLifecycleNotification.sceneDidDisconnect)

        XCTAssertEqual(received, [.lastWindowClosed])
    }

    func testCatalystDoesNotLockWhenAnotherWindowRemains() {
        windowSceneCount = 2
        _ = makePolicy(.macCatalyst)

        windowSceneCount = 1
        post(AppLifecycleNotification.sceneDidDisconnect)

        XCTAssertEqual(received, [])
    }

    func testCatalystLocksOnProtectedDataUnavailable() {
        _ = makePolicy(.macCatalyst)

        post(AppLifecycleNotification.protectedDataWillBecomeUnavailable)

        XCTAssertEqual(received, [.protectedDataUnavailable])
    }

    func testCatalystBackgroundLocksAfterGracePeriod() async {
        _ = makePolicy(.macCatalyst, idleTimeout: nil, gracePeriod: .seconds(30))
        await settle()

        post(AppLifecycleNotification.didEnterBackground)
        XCTAssertEqual(received, [], "a background on the Mac starts the grace period")

        await advance(by: .seconds(29))
        XCTAssertEqual(received, [])

        await advance(by: .seconds(1))
        XCTAssertEqual(received, [.enteredBackground])

        await advance(by: .seconds(120))
        XCTAssertEqual(received, [.enteredBackground], "one lock per background")
    }

    func testCatalystForegroundWithinGraceCancelsLock() async {
        _ = makePolicy(.macCatalyst, idleTimeout: nil, gracePeriod: .seconds(30))
        await settle()

        post(AppLifecycleNotification.didEnterBackground)
        await advance(by: .seconds(20))
        post(AppLifecycleNotification.didBecomeActive)
        await advance(by: .seconds(120))

        XCTAssertEqual(received, [], "coming back within the grace period cancels the lock")

        post(AppLifecycleNotification.didEnterBackground)
        await advance(by: .seconds(30))
        XCTAssertEqual(received, [.enteredBackground], "the next background gets a full grace period of its own")
    }

    func testCatalystWillEnterForegroundAloneDoesNotCancelLock() async {
        _ = makePolicy(.macCatalyst, idleTimeout: nil, gracePeriod: .seconds(30))
        await settle()

        post(AppLifecycleNotification.didEnterBackground)
        post(AppLifecycleNotification.willEnterForeground)
        await advance(by: .seconds(30))

        XCTAssertEqual(received, [.enteredBackground])
    }

    func testCatalystRepeatedBackgroundDoesNotExtendTheGracePeriod() async {
        _ = makePolicy(.macCatalyst, idleTimeout: nil, gracePeriod: .seconds(30))
        await settle()

        post(AppLifecycleNotification.didEnterBackground)
        await advance(by: .seconds(20))
        post(AppLifecycleNotification.didEnterBackground)
        await advance(by: .seconds(10))

        XCTAssertEqual(received, [.enteredBackground])
    }

    func testIdleTimeoutFiresAfterInterval() async {
        _ = makePolicy(.macCatalyst, idleTimeout: .seconds(300))
        await settle()

        await advance(by: .seconds(299))
        XCTAssertEqual(received, [])

        await advance(by: .seconds(1))
        XCTAssertEqual(received, [.idleTimeout])

        await advance(by: .seconds(300))
        XCTAssertEqual(received, [.idleTimeout, .idleTimeout],
                       "the timer re-arms, so a vault unlocked without a UI event still locks")
    }

    func testUserActivityResetsIdleTimer() async {
        let policy = makePolicy(.macCatalyst, idleTimeout: .seconds(300))
        await settle()

        await advance(by: .seconds(240))
        policy.noteUserActivity()
        await advance(by: .seconds(240))
        XCTAssertEqual(received, [], "activity at 4 min pushes the lock to 9 min")

        await advance(by: .seconds(60))
        XCTAssertEqual(received, [.idleTimeout])
    }

    func testNoIdleLockWhenIdleTimeoutIsOff() async {
        _ = makePolicy(.macCatalyst, idleTimeout: nil)
        await settle()

        await advance(by: .seconds(24 * 60 * 60))

        XCTAssertEqual(received, [])
    }

    // MARK: - Changing the idle timeout

    func testSetIdleTimeoutRestartsTimerWithNewValue() async {
        let policy = makePolicy(.macCatalyst, idleTimeout: .seconds(300))
        await settle()

        await advance(by: .seconds(240))
        policy.setIdleTimeout(.seconds(60))
        await settle()
        XCTAssertEqual(policy.idleTimeout, .seconds(60))

        await advance(by: .seconds(59))
        XCTAssertEqual(received, [], "the new timeout counts in full from the change")
        await advance(by: .seconds(1))
        XCTAssertEqual(received, [.idleTimeout])

        await advance(by: .seconds(60))
        XCTAssertEqual(received, [.idleTimeout, .idleTimeout], "the timer re-arms with the new value")
    }

    func testLongerIdleTimeoutPushesTheLockOut() async {
        let policy = makePolicy(.macCatalyst, idleTimeout: .seconds(60))
        await settle()

        await advance(by: .seconds(30))
        policy.setIdleTimeout(.seconds(900))
        await settle()

        await advance(by: .seconds(899))
        XCTAssertEqual(received, [], "the old 60 s deadline no longer applies")
        await advance(by: .seconds(1))
        XCTAssertEqual(received, [.idleTimeout])
    }

    func testSetIdleTimeoutNilTurnsIdleLockOff() async {
        let policy = makePolicy(.macCatalyst, idleTimeout: .seconds(300))
        await settle()

        await advance(by: .seconds(200))
        policy.setIdleTimeout(nil)
        await settle()
        XCTAssertNil(policy.idleTimeout)

        await advance(by: .seconds(24 * 60 * 60))
        XCTAssertEqual(received, [], "Never disables the idle lock")
    }

    func testSetIdleTimeoutTurnsIdleLockBackOn() async {
        let policy = makePolicy(.macCatalyst, idleTimeout: nil)
        await settle()

        await advance(by: .seconds(600))
        policy.setIdleTimeout(.seconds(300))
        await settle()

        await advance(by: .seconds(299))
        XCTAssertEqual(received, [])
        await advance(by: .seconds(1))
        XCTAssertEqual(received, [.idleTimeout])
    }

    func testSetIdleTimeoutWhileSuspendedWaitsForResume() async {
        let policy = makePolicy(.macCatalyst, idleTimeout: .seconds(300))
        await settle()

        policy.suspendTimers()
        policy.setIdleTimeout(.seconds(60))
        await advance(by: .seconds(600))
        XCTAssertEqual(received, [], "no idle lock during a Touch ID evaluation")

        policy.resumeTimers()
        await settle()
        await advance(by: .seconds(60))
        XCTAssertEqual(received, [.idleTimeout], "resuming uses the new timeout")
    }

    func testSetIdleTimeoutOnIOSNeverLocks() async {
        let policy = makePolicy(.iOS)
        await settle()

        policy.setIdleTimeout(.seconds(60))
        await advance(by: .seconds(60 * 60))

        XCTAssertEqual(received, [], "iOS has no idle lock")
    }

    func testPolicyIsReleasedWhileIdleTimerSleeps() async {
        weak var weakPolicy: VaultLockPolicy?
        do {
            let policy = VaultLockPolicy(notificationCenter: center, clock: clock,
                                         platform: .macCatalyst, idleTimeout: .seconds(300))
            policy.setIdleTimeout(.seconds(60))
            weakPolicy = policy
            await settle()
        }
        await settle()
        XCTAssertNil(weakPolicy, "a sleeping idle timer must not keep the policy alive")
    }

    func testRequestLockEmitsUserRequested() {
        let policy = makePolicy(.macCatalyst)

        policy.requestLock()

        XCTAssertEqual(received, [.userRequested])
    }

    // MARK: - Suspension (modal biometric evaluation)

    func testIdleTimerDoesNotFireWhileSuspended() async {
        let policy = makePolicy(.macCatalyst, idleTimeout: .seconds(300))
        await settle()

        await advance(by: .seconds(200))
        policy.suspendTimers()
        await advance(by: .seconds(600))
        XCTAssertEqual(received, [], "the idle timer must not fire during a Touch ID evaluation")

        policy.resumeTimers()
        await settle()
        await advance(by: .seconds(299))
        XCTAssertEqual(received, [], "resuming starts a full idle timeout")
        await advance(by: .seconds(1))
        XCTAssertEqual(received, [.idleTimeout])
    }

    func testNestedSuspensionsResumeOnlyAfterTheLast() async {
        let policy = makePolicy(.macCatalyst, idleTimeout: .seconds(300))
        await settle()

        policy.suspendTimers()
        policy.suspendTimers()
        policy.resumeTimers()
        await advance(by: .seconds(600))
        XCTAssertEqual(received, [])

        policy.resumeTimers()
        await settle()
        await advance(by: .seconds(300))
        XCTAssertEqual(received, [.idleTimeout])
    }

    func testPendingBackgroundLockSurvivesSuspension() async {
        let policy = makePolicy(.macCatalyst, idleTimeout: nil, gracePeriod: .seconds(30))
        await settle()

        post(AppLifecycleNotification.didEnterBackground)
        policy.suspendTimers()
        await advance(by: .seconds(60))
        XCTAssertEqual(received, [])

        policy.resumeTimers()
        await settle()
        await advance(by: .seconds(30))
        XCTAssertEqual(received, [.enteredBackground], "a background lock still owed fires after the evaluation")
    }

    func testImmediateTriggersStillPublishWhileSuspended() {
        let policy = makePolicy(.macCatalyst)
        policy.suspendTimers()

        policy.requestLock()
        post(AppLifecycleNotification.protectedDataWillBecomeUnavailable)

        XCTAssertEqual(received, [.userRequested, .protectedDataUnavailable])
        policy.resumeTimers()
    }
}

/// A `Clock` that only moves when the test advances it. Sleepers whose
/// deadline is reached resume on `advance(by:)`.
final class ManualTestClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct Sleeper {
        let id: UUID
        let deadline: Instant
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var _now = Instant(offset: .zero)
    private var sleepers: [Sleeper] = []

    var now: Instant { lock.withLock { _now } }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let resumeNow: Bool = lock.withLock {
                    if deadline <= _now || Task.isCancelled { return true }
                    sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                    return false
                }
                if resumeNow {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume()
                    }
                }
            }
        } onCancel: {
            let sleeper: Sleeper? = lock.withLock {
                guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return nil }
                return sleepers.remove(at: index)
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due: [Sleeper] = lock.withLock {
            _now = _now.advanced(by: duration)
            let due = sleepers.filter { $0.deadline <= _now }
            sleepers.removeAll { $0.deadline <= _now }
            return due
        }
        due.forEach { $0.continuation.resume() }
    }
}
