//
//  ReviewPromptEligibility.swift
//  EncameraCore
//

import Foundation

public extension Notification.Name {
    /// Posted on the main queue each time a qualifying action is recorded.
    static let reviewPromptEligibilityChanged = Notification.Name("reviewPromptEligibilityChanged")
}

/// Decides when the App Store review prompt is due.
///
/// The prompt is due once the user has finished `qualifyingActionThreshold`
/// qualifying actions in the current marketing version, it hasn't been requested
/// in that version yet, and at least `minimumIntervalBetweenRequests` has passed
/// since the last request in any version. A qualifying action is a camera session
/// that saved at least one item, or an import that brought in at least one item
/// with nothing failed and no stop for space.
///
/// The count and the "requested" flag belong to one marketing version
/// (`CFBundleShortVersionString`) and start again from zero in the next one. The
/// time of the last request survives upgrades.
public final class ReviewPromptEligibility: @unchecked Sendable {

    public static let shared = ReviewPromptEligibility()

    public static let qualifyingActionThreshold = 2
    public static let minimumIntervalBetweenRequests: TimeInterval = 14 * 24 * 60 * 60
    /// How long after the action that made it due the prompt is requested.
    public static let delayAfterQualifyingAction: Duration = .seconds(1)

    private let userDefaults: () -> UserDefaultUtils
    private let marketingVersion: () -> String
    private let now: () -> Date
    private let notificationCenter: NotificationCenter

    private let lock = NSLock()
    private var isCameraSessionOpen = false
    private var openSessionSavedCapture = false
    /// Whether the most recently ended camera session has been counted. A save that
    /// completes after the camera closes (a long video) belongs to that session.
    private var lastEndedSessionCounted: Bool?

    public init(userDefaults: @escaping () -> UserDefaultUtils = { UserDefaultUtils.current },
                marketingVersion: @escaping () -> String = ReviewPromptEligibility.bundleMarketingVersion,
                now: @escaping () -> Date = Date.init,
                notificationCenter: NotificationCenter = .default) {
        self.userDefaults = userDefaults
        self.marketingVersion = marketingVersion
        self.now = now
        self.notificationCenter = notificationCenter
    }

    public static func bundleMarketingVersion() -> String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    }

    // MARK: - State

    /// The qualifying actions finished in the current marketing version.
    public var qualifyingActionCount: Int {
        isStateForCurrentVersion ? userDefaults()._integer(forKey: .reviewPromptQualifyingActionCount) : 0
    }

    /// Whether the prompt has been requested in the current marketing version.
    public var hasBeenRequestedInCurrentVersion: Bool {
        isStateForCurrentVersion && userDefaults()._bool(forKey: .reviewPromptRequestedInVersion)
    }

    public var lastRequestedAt: Date? {
        userDefaults()._value(forKey: .reviewPromptLastRequestedAt) as? Date
    }

    /// Reads without writing, so checking it on every album visit leaves no defaults
    /// behind for a user who never captures or imports.
    public var isReviewDue: Bool {
        guard qualifyingActionCount >= Self.qualifyingActionThreshold,
              !hasBeenRequestedInCurrentVersion else {
            return false
        }
        guard let lastRequestedAt else { return true }
        return now().timeIntervalSince(lastRequestedAt) >= Self.minimumIntervalBetweenRequests
    }

    private var isStateForCurrentVersion: Bool {
        userDefaults()._string(forKey: .reviewPromptVersion) == marketingVersion()
    }

    /// Starts the count and the "requested" flag again from zero when the marketing
    /// version differs from the one they were recorded in. Leaves the last request
    /// time alone, so the minimum interval holds across upgrades.
    public func resetIfVersionChanged() {
        guard !isStateForCurrentVersion else { return }
        let defaults = userDefaults()
        defaults._set(0, forKey: .reviewPromptQualifyingActionCount)
        defaults._set(false, forKey: .reviewPromptRequestedInVersion)
        defaults._set(marketingVersion(), forKey: .reviewPromptVersion)
    }

    public func recordQualifyingAction() {
        resetIfVersionChanged()
        guard !hasBeenRequestedInCurrentVersion else { return }
        let defaults = userDefaults()
        defaults._set(defaults._integer(forKey: .reviewPromptQualifyingActionCount) + 1,
                      forKey: .reviewPromptQualifyingActionCount)
        let notificationCenter = notificationCenter
        DispatchQueue.main.async {
            notificationCenter.post(name: .reviewPromptEligibilityChanged, object: nil)
        }
    }

    public func markRequested() {
        resetIfVersionChanged()
        let defaults = userDefaults()
        defaults._set(true, forKey: .reviewPromptRequestedInVersion)
        defaults._set(now(), forKey: .reviewPromptLastRequestedAt)
    }

    // MARK: - Camera sessions

    public func cameraSessionStarted() {
        lock.withLock {
            isCameraSessionOpen = true
            openSessionSavedCapture = false
        }
    }

    public func noteCaptureSaved() {
        let countsForEndedSession: Bool = lock.withLock {
            if isCameraSessionOpen {
                openSessionSavedCapture = true
                return false
            }
            guard lastEndedSessionCounted == false else { return false }
            lastEndedSessionCounted = true
            return true
        }
        if countsForEndedSession {
            recordQualifyingAction()
        }
    }

    public func cameraSessionEnded() {
        let counts: Bool = lock.withLock {
            guard isCameraSessionOpen else { return false }
            isCameraSessionOpen = false
            lastEndedSessionCounted = openSessionSavedCapture
            let saved = openSessionSavedCapture
            openSessionSavedCapture = false
            return saved
        }
        if counts {
            recordQualifyingAction()
        }
    }

    // MARK: - Imports

    public func noteImportFinished(imported: Int, hadFailures: Bool, stoppedForSpace: Bool) {
        guard imported > 0, !hadFailures, !stoppedForSpace else { return }
        recordQualifyingAction()
    }
}
