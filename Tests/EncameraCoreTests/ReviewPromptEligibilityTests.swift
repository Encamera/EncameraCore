//
//  ReviewPromptEligibilityTests.swift
//  EncameraCoreTests
//

import XCTest
@testable import EncameraCore

/// When the App Store review prompt becomes due: two qualifying actions per
/// marketing version, once per version, and never within 14 days of the last request.
final class ReviewPromptEligibilityTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaultUtils!
    private var version = "3.0.2"
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var eligibility: ReviewPromptEligibility!

    override func setUp() {
        super.setUp()
        suiteName = "ReviewPromptEligibilityTests-\(UUID().uuidString)"
        defaults = UserDefaultUtils(defaults: UserDefaults(suiteName: suiteName)!)
        version = "3.0.2"
        clock = Date(timeIntervalSince1970: 1_800_000_000)
        eligibility = makeEligibility()
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suiteName)
        eligibility = nil
        defaults = nil
        super.tearDown()
    }

    private func makeEligibility() -> ReviewPromptEligibility {
        ReviewPromptEligibility(userDefaults: { [unowned self] in self.defaults },
                                marketingVersion: { [unowned self] in self.version },
                                now: { [unowned self] in self.clock },
                                notificationCenter: NotificationCenter())
    }

    private func importClean() {
        eligibility.noteImportFinished(imported: 3, hadFailures: false, stoppedForSpace: false)
    }

    private func cameraSession(saves: Int) {
        eligibility.cameraSessionStarted()
        for _ in 0..<saves { eligibility.noteCaptureSaved() }
        eligibility.cameraSessionEnded()
    }

    private func advance(days: Double) {
        clock = clock.addingTimeInterval(days * 24 * 60 * 60)
    }

    func testFreshInstallStartsAtZero() {
        XCTAssertEqual(eligibility.qualifyingActionCount, 0)
        XCTAssertFalse(eligibility.hasBeenRequestedInCurrentVersion)
        XCTAssertNil(eligibility.lastRequestedAt)
        XCTAssertFalse(eligibility.isReviewDue)
    }

    func testCheckingDueWritesNothing() {
        _ = eligibility.isReviewDue
        XCTAssertNil(defaults.defaults.persistentDomain(forName: suiteName)?.keys.first)
    }

    func testOneQualifyingActionIsNotEnough() {
        importClean()
        XCTAssertEqual(eligibility.qualifyingActionCount, 1)
        XCTAssertFalse(eligibility.isReviewDue)
    }

    func testSecondQualifyingActionMakesReviewDue() {
        importClean()
        cameraSession(saves: 1)
        XCTAssertEqual(eligibility.qualifyingActionCount, 2)
        XCTAssertTrue(eligibility.isReviewDue)
    }

    func testCameraSessionWithoutSaveDoesNotCount() {
        cameraSession(saves: 2)
        cameraSession(saves: 0)
        XCTAssertEqual(eligibility.qualifyingActionCount, 1)
        XCTAssertFalse(eligibility.isReviewDue)

        cameraSession(saves: 1)
        XCTAssertTrue(eligibility.isReviewDue)
    }

    func testCameraSessionCountsOnceRegardlessOfCaptureCount() {
        cameraSession(saves: 30)
        XCTAssertEqual(eligibility.qualifyingActionCount, 1)
    }

    func testTwoImportsIntoDifferentAlbumsMakeReviewDue() {
        eligibility.noteImportFinished(imported: 4, hadFailures: false, stoppedForSpace: false)
        eligibility.noteImportFinished(imported: 5, hadFailures: false, stoppedForSpace: false)
        XCTAssertTrue(eligibility.isReviewDue)
    }

    func testImportWithFailuresOrStopForSpaceDoesNotCount() {
        importClean()
        eligibility.noteImportFinished(imported: 4, hadFailures: true, stoppedForSpace: false)
        eligibility.noteImportFinished(imported: 4, hadFailures: false, stoppedForSpace: true)
        XCTAssertEqual(eligibility.qualifyingActionCount, 1)
        XCTAssertFalse(eligibility.isReviewDue)
    }

    func testImportWithZeroItemsDoesNotCount() {
        eligibility.noteImportFinished(imported: 0, hadFailures: false, stoppedForSpace: false)
        XCTAssertEqual(eligibility.qualifyingActionCount, 0)
    }

    func testCaptureSavedAfterSessionEndedCountsForThatSession() {
        eligibility.cameraSessionStarted()
        eligibility.cameraSessionEnded()
        XCTAssertEqual(eligibility.qualifyingActionCount, 0)

        eligibility.noteCaptureSaved()
        XCTAssertEqual(eligibility.qualifyingActionCount, 1)

        eligibility.noteCaptureSaved()
        XCTAssertEqual(eligibility.qualifyingActionCount, 1, "A second late save belongs to the same session")
    }

    func testLateSaveAfterCountedSessionDoesNotCountAgain() {
        cameraSession(saves: 1)
        eligibility.noteCaptureSaved()
        XCTAssertEqual(eligibility.qualifyingActionCount, 1)
    }

    func testSaveWithoutAnySessionDoesNotCount() {
        eligibility.noteCaptureSaved()
        XCTAssertEqual(eligibility.qualifyingActionCount, 0)
    }

    func testNotDueAgainAfterMarkedRequestedInSameVersion() {
        importClean()
        importClean()
        eligibility.markRequested()
        XCTAssertFalse(eligibility.isReviewDue)

        for _ in 0..<10 { importClean() }
        advance(days: 30)
        XCTAssertFalse(eligibility.isReviewDue)
    }

    func testNewBuildOfSameVersionKeepsState() {
        importClean()
        eligibility = makeEligibility()
        XCTAssertEqual(eligibility.qualifyingActionCount, 1)
    }

    func testMarketingVersionChangeResetsCountAndRequested() {
        importClean()
        importClean()
        eligibility.markRequested()
        advance(days: 30)

        version = "3.0.3"
        XCTAssertEqual(eligibility.qualifyingActionCount, 0)
        XCTAssertFalse(eligibility.hasBeenRequestedInCurrentVersion)

        importClean()
        XCTAssertEqual(eligibility.qualifyingActionCount, 1)
        XCTAssertFalse(eligibility.isReviewDue)
        importClean()
        XCTAssertTrue(eligibility.isReviewDue)
    }

    func testMarketingVersionChangeKeepsLastRequestedAt() {
        eligibility.markRequested()
        let requestedAt = clock

        version = "3.0.3"
        eligibility.resetIfVersionChanged()
        XCTAssertEqual(eligibility.lastRequestedAt, requestedAt)
    }

    func testNotDueWithin14DaysOfLastRequestEvenInNewVersion() {
        importClean()
        importClean()
        eligibility.markRequested()

        advance(days: 7)
        version = "3.0.3"
        importClean()
        importClean()
        XCTAssertFalse(eligibility.isReviewDue)

        advance(days: 6.9)
        XCTAssertFalse(eligibility.isReviewDue)
    }

    func testDueOnceFourteenDaysHavePassed() {
        eligibility.markRequested()
        version = "3.0.3"
        importClean()
        importClean()

        advance(days: 14)
        XCTAssertTrue(eligibility.isReviewDue)
    }

    func testRecordingPostsEligibilityChangedOnMainQueue() {
        let center = NotificationCenter()
        eligibility = ReviewPromptEligibility(userDefaults: { [unowned self] in self.defaults },
                                              marketingVersion: { [unowned self] in self.version },
                                              now: { [unowned self] in self.clock },
                                              notificationCenter: center)
        let posted = expectation(forNotification: .reviewPromptEligibilityChanged, object: nil, notificationCenter: center) { _ in
            Thread.isMainThread
        }
        importClean()
        wait(for: [posted], timeout: 2)
    }

    func testKeysAreLocalOnly() {
        for key: UserDefaultKey in [.reviewPromptVersion, .reviewPromptQualifyingActionCount,
                                    .reviewPromptRequestedInVersion, .reviewPromptLastRequestedAt] {
            XCTAssertFalse(key.shouldSyncToiCloud, "\(key.rawValue) should not sync")
        }
    }
}
