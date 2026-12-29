//
//  RecordingElapsedTimeTests.swift
//  EncameraCoreTests
//

import XCTest
import CoreMedia
@testable import EncameraCore

final class RecordingElapsedTimeTests: XCTestCase {

    private var clock: TimeInterval = 1_000

    private func makeElapsedTime() -> RecordingElapsedTime {
        RecordingElapsedTime(now: { self.clock })
    }

    func testElapsedIsZeroBeforeRecordingStarts() {
        let elapsedTime = makeElapsedTime()
        clock += 5
        XCTAssertEqual(elapsedTime.elapsed, .zero)
    }

    func testElapsedFollowsTheClockAfterRecordingStarts() {
        var elapsedTime = makeElapsedTime()
        clock += 2
        elapsedTime.start()
        XCTAssertEqual(elapsedTime.elapsed.seconds, 0, accuracy: 0.01)

        clock += 0.9
        XCTAssertEqual(elapsedTime.elapsed.durationText, "00:00")
        clock += 0.2
        XCTAssertEqual(elapsedTime.elapsed.durationText, "00:01")
        clock += 60
        XCTAssertEqual(elapsedTime.elapsed.seconds, 61.1, accuracy: 0.01)
    }

    func testANewRecordingStartsAtZero() {
        var first = makeElapsedTime()
        first.start()
        clock += 8
        XCTAssertEqual(first.elapsed.seconds, 8, accuracy: 0.01)

        var second = makeElapsedTime()
        XCTAssertEqual(second.elapsed, .zero)
        second.start()
        clock += 1
        XCTAssertEqual(second.elapsed.seconds, 1, accuracy: 0.01)
    }
}
