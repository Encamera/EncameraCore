import XCTest
import Combine
@testable import EncameraCore

/// Drives `SyncKickScheduler` through a private notification center, a manual
/// clock and a hand-fed auth publisher, and counts the `.cloudKitZoneChanged`
/// posts on that center. The lifecycle names come from
/// `AppLifecycleNotification`, plain strings under `swift test`.
@MainActor
final class SyncKickSchedulerTests: XCTestCase {

    private let interval: Duration = SyncKickScheduler.defaultInterval
    private var center: NotificationCenter!
    private var clock: ManualTestClock!
    private var authentication: PassthroughSubject<Bool, Never>!
    private var kicks = 0
    private var kickObserver: NSObjectProtocol?
    /// Held so a test that ignores the returned scheduler keeps it alive.
    private var scheduler: SyncKickScheduler?

    override func setUp() async throws {
        try await super.setUp()
        center = NotificationCenter()
        clock = ManualTestClock()
        authentication = PassthroughSubject()
        kicks = 0
        kickObserver = center.addObserver(forName: .cloudKitZoneChanged, object: nil, queue: nil) { [unowned self] _ in
            MainActor.assumeIsolated { self.kicks += 1 }
        }
    }

    override func tearDown() async throws {
        if let kickObserver { center.removeObserver(kickObserver) }
        scheduler = nil
        try await super.tearDown()
    }

    @discardableResult
    private func makeScheduler(_ platform: SyncKickScheduler.Platform = .macCatalyst,
                               authenticated: Bool = true) -> SyncKickScheduler {
        let scheduler = SyncKickScheduler(notificationCenter: center,
                                          clock: clock,
                                          platform: platform,
                                          interval: interval,
                                          isAuthenticated: authentication.eraseToAnyPublisher(),
                                          initiallyAuthenticated: authenticated)
        self.scheduler = scheduler
        return scheduler
    }

    private func post(_ name: Notification.Name) {
        center.post(name: name, object: nil)
    }

    /// Moves the clock and lets the timer task run.
    private func advance(by duration: Duration) async {
        clock.advance(by: duration)
        await settle()
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    // MARK: - Ticket tests

    func testKicksOnDidBecomeActive() async {
        makeScheduler()
        await settle()
        XCTAssertEqual(kicks, 0, "creating the scheduler posts nothing")

        post(AppLifecycleNotification.didBecomeActive)
        XCTAssertEqual(kicks, 1)

        post(AppLifecycleNotification.didBecomeActive)
        XCTAssertEqual(kicks, 2, "every activation kicks")
    }

    func testKicksEveryIntervalWhileForeground() async {
        makeScheduler()
        await settle()

        await advance(by: interval - .seconds(1))
        XCTAssertEqual(kicks, 0, "nothing before the first interval")

        await advance(by: .seconds(1))
        XCTAssertEqual(kicks, 1)

        await advance(by: interval * 3)
        XCTAssertEqual(kicks, 4, "three more intervals, three more kicks")
    }

    func testNoKicksWhileBackgroundOrLocked() async {
        makeScheduler()
        await settle()

        // Background: no timer kicks, and a lone willEnterForeground posts
        // nothing but restarts the timer.
        post(AppLifecycleNotification.didEnterBackground)
        await advance(by: interval * 3)
        XCTAssertEqual(kicks, 0, "no kicks in the background")

        post(AppLifecycleNotification.willEnterForeground)
        await settle()
        XCTAssertEqual(kicks, 0, "returning to the foreground posts nothing by itself")
        await advance(by: interval)
        XCTAssertEqual(kicks, 1, "the timer runs again once foreground")

        // Locked: neither activation nor the timer kicks.
        authentication.send(false)
        await settle()
        post(AppLifecycleNotification.didBecomeActive)
        await advance(by: interval * 3)
        XCTAssertEqual(kicks, 1, "no kicks while locked")

        // Unlocked: the timer starts over; the unlock itself posts nothing.
        authentication.send(true)
        await settle()
        XCTAssertEqual(kicks, 1, "the unlock does not kick here")
        await advance(by: interval)
        XCTAssertEqual(kicks, 2)
    }

    func testIOSPlatformDoesNotStartTimer() async {
        makeScheduler(.iOS)
        await settle()

        post(AppLifecycleNotification.didBecomeActive)
        post(AppLifecycleNotification.willEnterForeground)
        authentication.send(false)
        authentication.send(true)
        await advance(by: interval * 3)

        XCTAssertEqual(kicks, 0, "iOS keeps its own scene-active kick only")
    }

    // MARK: - Edges

    func testStartsLockedWhenNotYetAuthenticated() async {
        makeScheduler(authenticated: false)
        await settle()

        post(AppLifecycleNotification.didBecomeActive)
        await advance(by: interval * 2)
        XCTAssertEqual(kicks, 0, "a launch onto the lock screen posts nothing")

        authentication.send(true)
        await advance(by: interval)
        XCTAssertEqual(kicks, 1)
    }

    func testActivationKickRestartsTheInterval() async {
        makeScheduler()
        await settle()

        await advance(by: interval - .seconds(10))
        post(AppLifecycleNotification.didBecomeActive)
        XCTAssertEqual(kicks, 1)

        await advance(by: .seconds(10))
        XCTAssertEqual(kicks, 1, "no timer kick right after an activation kick")

        await advance(by: interval - .seconds(10))
        XCTAssertEqual(kicks, 2, "the next kick is one interval after the activation")
    }

    func testBackgroundAfterLockStaysPausedUntilBothClear() async {
        makeScheduler()
        await settle()

        authentication.send(false)
        await settle()
        post(AppLifecycleNotification.didEnterBackground)
        authentication.send(true)
        await advance(by: interval * 2)
        XCTAssertEqual(kicks, 0, "unlocked but still in the background")

        post(AppLifecycleNotification.didBecomeActive)
        XCTAssertEqual(kicks, 1)
        await advance(by: interval)
        XCTAssertEqual(kicks, 2)
    }

    func testReleasedSchedulerStopsKicking() async {
        makeScheduler()
        await settle()
        scheduler = nil
        await settle()

        post(AppLifecycleNotification.didBecomeActive)
        await advance(by: interval * 3)
        XCTAssertEqual(kicks, 0)
    }
}
