//
//  BackgroundExecutionActivityTests.swift
//  EncameraCoreTests
//
//  On a Mac, background time is a ProcessInfo activity rather than a UIKit
//  background task, which would keep a quit Catalyst app running. These tests
//  swap in a spy for the activity calls and check every begin is paired with
//  exactly one end, and that iOS still goes through UIKit.
//

import XCTest
@testable import EncameraCore

@MainActor
final class BackgroundExecutionActivityTests: XCTestCase {

    private final class SpyActivityAsserter: ActivityAsserting {
        private(set) var begun: [(options: ProcessInfo.ActivityOptions, reason: String, token: NSObject)] = []
        private(set) var ended: [NSObject] = []

        var openCount: Int { begun.count - ended.count }

        func beginActivity(options: ProcessInfo.ActivityOptions, reason: String) -> NSObjectProtocol {
            let token = NSObject()
            begun.append((options, reason, token))
            return token
        }

        func endActivity(_ activity: NSObjectProtocol) {
            ended.append(activity as! NSObject)
        }
    }

    private var spy: SpyActivityAsserter!
    private var savedStrategy: BackgroundExecution.Strategy!
    private var savedAsserter: (any ActivityAsserting)!

    override func setUp() async throws {
        try await super.setUp()
        spy = SpyActivityAsserter()
        savedStrategy = BackgroundExecution.strategy
        savedAsserter = BackgroundExecution.activityAsserter
        BackgroundExecution.activityAsserter = spy
    }

    override func tearDown() async throws {
        BackgroundExecution.strategy = savedStrategy
        BackgroundExecution.activityAsserter = savedAsserter
        try await super.tearDown()
    }

    func testPlatformStrategyIsUIKitOnlyOnIOS() {
        #if canImport(UIKit) && !targetEnvironment(macCatalyst)
        XCTAssertEqual(BackgroundExecution.platformStrategy, .uikitBackgroundTask)
        #else
        XCTAssertEqual(BackgroundExecution.platformStrategy, .processActivity)
        #endif
    }

    func testBeginEndPairsActivityAssertion() {
        BackgroundExecution.strategy = .processActivity

        let task = BackgroundExecution.begin(name: "MediaImport")

        XCTAssertNotEqual(task, .invalid, "A Mac grants every request")
        XCTAssertEqual(spy.begun.count, 1)
        XCTAssertEqual(spy.begun.first?.reason, "MediaImport")
        XCTAssertEqual(spy.begun.first?.options, [.userInitiated, .idleSystemSleepDisabled])
        XCTAssertTrue(spy.ended.isEmpty, "The activity stays open until the task ends")

        BackgroundExecution.end(task)

        XCTAssertEqual(spy.ended.count, 1)
        XCTAssertTrue(spy.ended.first === spy.begun.first?.token, "End closes the activity begin opened")

        BackgroundExecution.end(task)
        XCTAssertEqual(spy.ended.count, 1, "Ending the same task twice closes nothing more")
    }

    func testNestedBeginsEndIndependently() {
        BackgroundExecution.strategy = .processActivity

        let outer = BackgroundExecution.begin(name: "MediaImport")
        let inner = BackgroundExecution.begin(name: "ICloudDriveDownloadAhead")
        XCTAssertNotEqual(outer, inner)
        XCTAssertEqual(spy.openCount, 2)

        BackgroundExecution.end(inner)
        XCTAssertEqual(spy.openCount, 1)
        XCTAssertTrue(spy.ended.last === spy.begun[1].token, "Ending the inner task closes only its activity")

        BackgroundExecution.end(outer)
        XCTAssertEqual(spy.openCount, 0)
        XCTAssertTrue(spy.ended.last === spy.begun[0].token)
    }

    func testEndingInvalidTaskClosesNothing() {
        BackgroundExecution.strategy = .processActivity
        _ = BackgroundExecution.begin(name: "MediaImport")

        BackgroundExecution.end(.invalid)

        XCTAssertTrue(spy.ended.isEmpty)
    }

    func testKeepingDisplayAwakeHoldsIdleDisplaySleepActivity() throws {
        BackgroundExecution.strategy = .processActivity

        let hold = try XCTUnwrap(BackgroundExecution.beginKeepingDisplayAwake(reason: "Erase"))

        XCTAssertEqual(spy.begun.count, 1)
        XCTAssertEqual(spy.begun.first?.options, [.idleDisplaySleepDisabled])

        BackgroundExecution.endKeepingDisplayAwake(hold)
        XCTAssertEqual(spy.openCount, 0)
    }

    #if canImport(UIKit)
    func testIOSRequestsAndEndsUIKitBackgroundTask() {
        let savedBegin = BackgroundExecution.uikitBegin
        let savedEnd = BackgroundExecution.uikitEnd
        defer {
            BackgroundExecution.uikitBegin = savedBegin
            BackgroundExecution.uikitEnd = savedEnd
        }
        var begunNames: [String] = []
        var ended: [BackgroundTaskID] = []
        BackgroundExecution.uikitBegin = { name, _ in
            begunNames.append(name)
            return BackgroundTaskID(rawValue: 42)
        }
        BackgroundExecution.uikitEnd = { ended.append($0) }
        BackgroundExecution.strategy = .uikitBackgroundTask

        let task = BackgroundExecution.begin(name: "MediaImport")
        BackgroundExecution.end(task)

        XCTAssertEqual(begunNames, ["MediaImport"])
        XCTAssertEqual(ended, [BackgroundTaskID(rawValue: 42)])
        XCTAssertTrue(spy.begun.isEmpty, "iOS holds no ProcessInfo activity")
        XCTAssertNil(BackgroundExecution.beginKeepingDisplayAwake(reason: "Erase"),
                     "iOS keeps the display awake through isIdleTimerDisabled instead")
        XCTAssertTrue(spy.begun.isEmpty)
    }
    #endif

    #if targetEnvironment(macCatalyst)
    func testCatalystDoesNotRequestUIKitBackgroundTask() {
        let savedBegin = BackgroundExecution.uikitBegin
        let savedEnd = BackgroundExecution.uikitEnd
        defer {
            BackgroundExecution.uikitBegin = savedBegin
            BackgroundExecution.uikitEnd = savedEnd
        }
        var uikitCalls = 0
        BackgroundExecution.uikitBegin = { _, _ in
            uikitCalls += 1
            return .invalid
        }
        BackgroundExecution.uikitEnd = { _ in uikitCalls += 1 }
        BackgroundExecution.strategy = BackgroundExecution.platformStrategy

        let task = BackgroundExecution.begin(name: "MediaImport")
        BackgroundExecution.end(task)

        XCTAssertEqual(uikitCalls, 0, "A UIKit background task keeps a quit Catalyst app running")
        XCTAssertEqual(spy.begun.count, 1)
        XCTAssertEqual(spy.ended.count, 1)
    }
    #endif
}
