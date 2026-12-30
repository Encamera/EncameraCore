//
//  DeviceAuthManagerThreadConfinementTests.swift
//  EncameraCoreTests
//

import XCTest
import LocalAuthentication
import Combine
@testable import EncameraCore

/// `DeviceAuthManager` keeps one cached `LAContext` that both the biometric
/// evaluation path and the did-enter-background handler invalidate. If those two
/// paths run on different threads, invalidating the same context from both at
/// once over-releases it inside `-[LAContext invalidate]` (TestFlight 3.0.0 (1516),
/// EXC_BAD_ACCESS in objc_release). Every touch of the context has to happen on
/// the main thread, where UIKit posts the background notification.
final class DeviceAuthManagerThreadConfinementTests: XCTestCase {

    func testBiometricEvaluationTouchesContextOnMainThreadOnly() async throws {
        let probe = ContextProbe()
        let manager = await MainActor.run { DeviceAuthManager(keyManager: DemoKeyManager(), makeContext: { probe.makeContext() }) }

        try await Task.detached { try await manager.authorizeWithBiometrics() }.value

        let events = probe.events
        XCTAssertFalse(events.isEmpty, "the fake context was never used")
        XCTAssertTrue(events.allSatisfy(\.onMainThread), "context touched off the main thread: \(events)")
    }

    func testBackgroundInvalidationNeverOverlapsBiometricEvaluation() async throws {
        let probe = ContextProbe(invalidateHoldTime: 0.3)
        // Not the default center: every observer in the process would take the
        // app for backgrounded, for the rest of the run.
        let center = NotificationCenter()
        let manager = await MainActor.run {
            DeviceAuthManager(keyManager: DemoKeyManager(), makeContext: { probe.makeContext() },
                              lockPolicy: VaultLockPolicy(notificationCenter: center, platform: .iOS))
        }
        await MainActor.run { _ = manager.deviceBiometryType }

        let handlerInsideInvalidate = expectation(description: "background handler entered invalidate()")
        probe.onFirstInvalidateEntry = { handlerInsideInvalidate.fulfill() }
        DispatchQueue.main.async {
            center.post(name: AppLifecycleNotification.didEnterBackground, object: nil)
        }

        try await Task.detached {
            await self.fulfillment(of: [handlerInsideInvalidate], timeout: 2)
            try await manager.authorizeWithBiometrics()
        }.value

        XCTAssertFalse(probe.sawOverlappingInvalidate,
                       "invalidate() was entered from a second thread while another call was still inside it")
    }

    @MainActor
    func testLockRequestDeauthorizes() throws {
        let policy = VaultLockPolicy(notificationCenter: NotificationCenter(), platform: .macCatalyst, idleTimeout: nil)
        let keyManager = DemoKeyManager()
        keyManager.password = "correct horse"
        let manager = DeviceAuthManager(keyManager: keyManager, makeContext: { ContextProbe().makeContext() }, lockPolicy: policy)
        try manager.authorize(with: "correct horse", using: keyManager)
        XCTAssertTrue(manager.isAuthenticated)

        var published: [Bool] = []
        let subscription = manager.isAuthenticatedPublisher.sink { published.append($0) }
        defer { subscription.cancel() }

        policy.requestLock()

        XCTAssertEqual(published, [false])
        XCTAssertFalse(manager.isAuthenticated)
    }

    /// The Touch ID sheet takes no input the policy can see, so the idle
    /// timer is paused for the evaluation and starts over when it ends.
    @MainActor
    func testIdleTimerDoesNotFireDuringBiometricEvaluation() async throws {
        let clock = ManualTestClock()
        let policy = VaultLockPolicy(notificationCenter: NotificationCenter(), clock: clock,
                                     platform: .macCatalyst, idleTimeout: .seconds(300))
        let probe = ContextProbe()
        let evaluationStarted = expectation(description: "evaluatePolicy called")
        probe.holdEvaluation = { evaluationStarted.fulfill() }
        let manager = DeviceAuthManager(keyManager: DemoKeyManager(), makeContext: { probe.makeContext() }, lockPolicy: policy)
        var requests: [VaultLockReason] = []
        let subscription = policy.lockRequests.sink { requests.append($0) }
        defer { subscription.cancel() }
        await Self.settle()

        let evaluation = Task { try await manager.evaluateWithBiometrics() }
        await fulfillment(of: [evaluationStarted], timeout: 2)

        clock.advance(by: .seconds(600))
        await Self.settle()
        XCTAssertEqual(requests, [], "the idle timer fired under the Touch ID sheet")

        probe.finishEvaluation(success: true)
        let result = try await evaluation.value
        XCTAssertTrue(result)
        await Self.settle()

        clock.advance(by: .seconds(299))
        await Self.settle()
        XCTAssertEqual(requests, [], "the idle timeout starts over after the evaluation")
        clock.advance(by: .seconds(1))
        await Self.settle()
        XCTAssertEqual(requests, [.idleTimeout])
    }

    /// Closing the last window, protected data going away and the Lock
    /// command each lock the vault even while a Touch ID sheet is up, here the
    /// one Settings shows while the vault is unlocked.
    @MainActor
    func testLockRequestDuringBiometricEvaluationIsNotDropped() async throws {
        let triggers: [(VaultLockReason, (NotificationCenter, VaultLockPolicy) -> Void)] = [
            (.lastWindowClosed, { center, _ in center.post(name: AppLifecycleNotification.sceneDidDisconnect, object: nil) }),
            (.protectedDataUnavailable, { center, _ in center.post(name: AppLifecycleNotification.protectedDataWillBecomeUnavailable, object: nil) }),
            (.userRequested, { _, policy in policy.requestLock() }),
        ]
        for (reason, trigger) in triggers {
            let center = NotificationCenter()
            let harness = try await EvaluationHarness(center: center, platform: .macCatalyst, unlocked: true)
            var requests: [VaultLockReason] = []
            let subscription = harness.policy.lockRequests.sink { requests.append($0) }
            defer { subscription.cancel() }

            let evaluation = try await harness.startEvaluation(test: self)
            trigger(center, harness.policy)
            XCTAssertEqual(requests, [reason])
            XCTAssertFalse(harness.manager.isAuthenticated, "\(reason) during the evaluation left the vault unlocked")

            harness.probe.finishEvaluation(success: true)
            let granted = try await evaluation.value
            XCTAssertFalse(granted, "\(reason): the evaluation outlived a lock and still reported success")
            XCTAssertFalse(harness.manager.isAuthenticated, "\(reason): the vault is unlocked once the evaluation ended")
        }
    }

    /// The lock screen's Touch ID sheet succeeds just as a lock arrives. The
    /// lock wins: the success must not unlock the vault.
    @MainActor
    func testEvaluationSuccessAfterLockRequestDoesNotUnlock() async throws {
        let harness = try await EvaluationHarness(center: NotificationCenter(), platform: .macCatalyst, unlocked: false)
        let evaluationStarted = expectation(description: "evaluatePolicy called")
        harness.probe.holdEvaluation = { evaluationStarted.fulfill() }

        let unlock = Task { try await harness.manager.authorizeWithBiometrics() }
        await fulfillment(of: [evaluationStarted], timeout: 2)

        harness.policy.requestLock()
        harness.probe.finishEvaluation(success: true)
        try await unlock.value

        XCTAssertFalse(harness.manager.isAuthenticated, "a successful evaluation overrode a lock requested during it")
    }

    /// The lock screen's Face ID sheet is the unlock itself. A background
    /// that arrives while it is up is ignored, so the unlock is not torn
    /// down, and its success unlocks the vault, exactly as before.
    @MainActor
    func testBackgroundDuringUnlockEvaluationKeepsCurrentBehaviour() async throws {
        let center = NotificationCenter()
        let harness = try await EvaluationHarness(center: center, platform: .iOS, unlocked: false)
        var requests: [VaultLockReason] = []
        let subscription = harness.policy.lockRequests.sink { requests.append($0) }
        defer { subscription.cancel() }
        let evaluationStarted = expectation(description: "evaluatePolicy called")
        harness.probe.holdEvaluation = { evaluationStarted.fulfill() }

        let unlock = Task { try await harness.manager.authorizeWithBiometrics() }
        await fulfillment(of: [evaluationStarted], timeout: 2)
        center.post(name: AppLifecycleNotification.didEnterBackground, object: nil)
        XCTAssertEqual(requests, [.enteredBackground])

        harness.probe.finishEvaluation(success: true)
        try await unlock.value
        XCTAssertTrue(harness.manager.isAuthenticated, "a background during the unlock's own sheet blocked the unlock")
        XCTAssertEqual(requests, [.enteredBackground], "the unlock re-emitted a lock request")

        // Once the sheet is gone a background locks again.
        center.post(name: AppLifecycleNotification.didEnterBackground, object: nil)
        XCTAssertFalse(harness.manager.isAuthenticated)
    }

    /// Settings shows a Face ID sheet while the vault is unlocked. Leaving the
    /// app while it is up has to lock the vault once the sheet is gone, or the
    /// app comes back unlocked.
    @MainActor
    func testBackgroundDuringSettingsEvaluationLocksAfterEvaluationEnds() async throws {
        let center = NotificationCenter()
        let harness = try await EvaluationHarness(center: center, platform: .iOS, unlocked: true)
        var requests: [VaultLockReason] = []
        let subscription = harness.policy.lockRequests.sink { requests.append($0) }
        defer { subscription.cancel() }

        let evaluation = try await harness.startEvaluation(test: self)
        center.post(name: AppLifecycleNotification.didEnterBackground, object: nil)
        XCTAssertEqual(requests, [.enteredBackground])
        XCTAssertTrue(harness.manager.isAuthenticated, "the background locked before the sheet was gone")

        harness.probe.finishEvaluation(success: true)
        let granted = try await evaluation.value
        XCTAssertFalse(harness.manager.isAuthenticated, "the app came back unlocked after a background during the sheet")
        XCTAssertFalse(granted, "the evaluation reported success over the lock it applied")
        XCTAssertEqual(requests, [.enteredBackground], "applying the recorded background published a second request")
    }

    /// Leaving the app usually cancels the sheet. The recorded background
    /// still locks when the evaluation fails or is cancelled.
    @MainActor
    func testBackgroundDuringSettingsEvaluationLocksWhenEvaluationFailsOrIsCancelled() async throws {
        for code in [LAError.Code.systemCancel, .userCancel, .appCancel, .authenticationFailed] {
            let center = NotificationCenter()
            let harness = try await EvaluationHarness(center: center, platform: .iOS, unlocked: true)

            let evaluation = try await harness.startEvaluation(test: self)
            center.post(name: AppLifecycleNotification.didEnterBackground, object: nil)
            XCTAssertTrue(harness.manager.isAuthenticated, "\(code): the background locked before the sheet was gone")

            harness.probe.finishEvaluation(failingWith: code)
            _ = try? await evaluation.value
            XCTAssertFalse(harness.manager.isAuthenticated, "\(code): the app came back unlocked after a background during the sheet")
        }
    }

    /// A Settings sheet the user answers without leaving the app leaves the
    /// vault unlocked, whether it succeeds or is cancelled.
    @MainActor
    func testSettingsEvaluationWithoutBackgroundStaysUnlocked() async throws {
        for outcome in [nil, LAError.Code.userCancel] {
            let harness = try await EvaluationHarness(center: NotificationCenter(), platform: .iOS, unlocked: true)

            let evaluation = try await harness.startEvaluation(test: self)
            if let outcome {
                harness.probe.finishEvaluation(failingWith: outcome)
                _ = try? await evaluation.value
            } else {
                harness.probe.finishEvaluation(success: true)
                let granted = try await evaluation.value
                XCTAssertTrue(granted)
            }
            XCTAssertTrue(harness.manager.isAuthenticated, "\(String(describing: outcome)): the vault locked without a background")
        }
    }

    /// The Face ID sheet makes the app resign active and become active again.
    /// Neither is a lock request, during the sheet or after it.
    @MainActor
    func testResignActiveDuringEvaluationDoesNotLock() async throws {
        let center = NotificationCenter()
        let harness = try await EvaluationHarness(center: center, platform: .iOS, unlocked: true)
        var requests: [VaultLockReason] = []
        let subscription = harness.policy.lockRequests.sink { requests.append($0) }
        defer { subscription.cancel() }

        let evaluation = try await harness.startEvaluation(test: self)
        center.post(name: AppLifecycleNotification.willResignActive, object: nil)
        center.post(name: AppLifecycleNotification.didBecomeActive, object: nil)
        harness.probe.finishEvaluation(success: true)
        let granted = try await evaluation.value

        XCTAssertTrue(granted)
        XCTAssertEqual(requests, [])
        XCTAssertTrue(harness.manager.isAuthenticated, "resigning active during the sheet locked the vault")
    }

    /// On a Mac the background lock waits out a grace period, which pauses
    /// under the Touch ID sheet and starts over in full when it ends.
    @MainActor
    func testMacBackgroundDuringSettingsEvaluationKeepsGracePeriod() async throws {
        for returnsInTime in [false, true] {
            let clock = ManualTestClock()
            let center = NotificationCenter()
            let harness = try await EvaluationHarness(center: center, platform: .macCatalyst, unlocked: true, clock: clock)

            let evaluation = try await harness.startEvaluation(test: self)
            center.post(name: AppLifecycleNotification.didEnterBackground, object: nil)
            clock.advance(by: .seconds(60))
            await Self.settle()
            XCTAssertTrue(harness.manager.isAuthenticated, "the grace period ran under the Touch ID sheet")

            harness.probe.finishEvaluation(success: true)
            let granted = try await evaluation.value
            XCTAssertTrue(granted)
            XCTAssertTrue(harness.manager.isAuthenticated, "the Mac locked as the sheet closed, inside its grace period")
            await Self.settle()

            clock.advance(by: .seconds(29))
            await Self.settle()
            XCTAssertTrue(harness.manager.isAuthenticated, "the Mac locked before the grace period ended")
            if returnsInTime {
                center.post(name: AppLifecycleNotification.didBecomeActive, object: nil)
            }
            clock.advance(by: .seconds(1))
            await Self.settle()
            XCTAssertEqual(harness.manager.isAuthenticated, returnsInTime,
                           returnsInTime ? "returning inside the grace period still locked" : "the Mac stayed unlocked after the grace period")
        }
    }

    private static func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

/// A manager on an injected policy, with an evaluation that waits for
/// `probe.finishEvaluation(success:)`.
@MainActor
private struct EvaluationHarness {
    let probe = ContextProbe()
    let policy: VaultLockPolicy
    let manager: DeviceAuthManager

    init(center: NotificationCenter, platform: VaultLockPolicy.Platform, unlocked: Bool,
         clock: any Clock<Duration> = ContinuousClock()) async throws {
        policy = VaultLockPolicy(notificationCenter: center, clock: clock, platform: platform, idleTimeout: nil,
                                 connectedWindowSceneCount: { 0 })
        let keyManager = DemoKeyManager()
        keyManager.password = "correct horse"
        let probe = self.probe
        manager = DeviceAuthManager(keyManager: keyManager, makeContext: { probe.makeContext() }, lockPolicy: policy)
        if unlocked {
            try manager.authorize(with: "correct horse", using: keyManager)
        }
        for _ in 0..<20 { await Task.yield() }
    }

    /// Starts a Settings-style evaluation and returns once the sheet is up.
    func startEvaluation(test: XCTestCase) async throws -> Task<Bool, Error> {
        let evaluationStarted = test.expectation(description: "evaluatePolicy called")
        probe.holdEvaluation = { evaluationStarted.fulfill() }
        let evaluation = Task { try await manager.evaluateWithBiometrics() }
        await test.fulfillment(of: [evaluationStarted], timeout: 2)
        return evaluation
    }
}

/// Records every call the manager makes on the contexts it hands out, plus the
/// thread each call arrived on. `invalidateHoldTime` keeps `invalidate()` busy
/// long enough for a second thread to collide with it.
private final class ContextProbe: @unchecked Sendable {
    struct Event: CustomStringConvertible {
        let name: String
        let onMainThread: Bool
        var description: String { "\(name)(main: \(onMainThread))" }
    }

    private let lock = NSLock()
    private var _events: [Event] = []
    private var invalidateInProgress = false
    private var _sawOverlappingInvalidate = false
    private var firstInvalidateSeen = false
    private let invalidateHoldTime: TimeInterval
    var onFirstInvalidateEntry: (() -> Void)?
    /// When set, `evaluatePolicy` calls it and waits for `finishEvaluation`.
    var holdEvaluation: (() -> Void)?
    private var pendingReply: ((Bool, (any Error)?) -> Void)?

    func evaluate(reply: @escaping (Bool, (any Error)?) -> Void) {
        guard let holdEvaluation else {
            reply(true, nil)
            return
        }
        lock.withLock { pendingReply = reply }
        holdEvaluation()
    }

    func finishEvaluation(success: Bool) {
        let reply = lock.withLock { () -> ((Bool, (any Error)?) -> Void)? in
            defer { pendingReply = nil }
            return pendingReply
        }
        reply?(success, nil)
    }

    func finishEvaluation(failingWith code: LAError.Code) {
        let reply = lock.withLock { () -> ((Bool, (any Error)?) -> Void)? in
            defer { pendingReply = nil }
            return pendingReply
        }
        reply?(false, LAError(code))
    }

    init(invalidateHoldTime: TimeInterval = 0) {
        self.invalidateHoldTime = invalidateHoldTime
    }

    var events: [Event] { lock.withLock { _events } }
    var sawOverlappingInvalidate: Bool { lock.withLock { _sawOverlappingInvalidate } }

    func makeContext() -> LAContext { ProbeContext(probe: self) }

    func record(_ name: String) {
        lock.withLock { _events.append(Event(name: name, onMainThread: Thread.isMainThread)) }
    }

    func beginInvalidate() {
        record("invalidate")
        var entryCallback: (() -> Void)?
        lock.withLock {
            if invalidateInProgress { _sawOverlappingInvalidate = true }
            invalidateInProgress = true
            if !firstInvalidateSeen {
                firstInvalidateSeen = true
                entryCallback = onFirstInvalidateEntry
            }
        }
        entryCallback?()
        if invalidateHoldTime > 0 {
            Thread.sleep(forTimeInterval: invalidateHoldTime)
        }
    }

    func endInvalidate() {
        lock.withLock { invalidateInProgress = false }
    }
}

/// An `LAContext` that reports Face ID as available and succeeds immediately, so
/// the manager's evaluation path runs end to end without a system prompt.
private final class ProbeContext: LAContext {
    private let probe: ContextProbe

    init(probe: ContextProbe) {
        self.probe = probe
        super.init()
    }

    override var biometryType: LABiometryType { .faceID }

    override func canEvaluatePolicy(_ policy: LAPolicy, error: NSErrorPointer) -> Bool {
        probe.record("canEvaluatePolicy")
        return true
    }

    override func evaluatePolicy(_ policy: LAPolicy, localizedReason: String, reply: @escaping (Bool, (any Error)?) -> Void) {
        probe.record("evaluatePolicy")
        probe.evaluate(reply: reply)
    }

    override func invalidate() {
        probe.beginInvalidate()
        super.invalidate()
        probe.endInvalidate()
    }
}
