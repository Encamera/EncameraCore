import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Identifies one request for extra execution time after the app leaves the
/// foreground. Mirrors `UIBackgroundTaskIdentifier`, including `invalid` for a
/// request the system refused.
public struct BackgroundTaskID: Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let invalid = BackgroundTaskID(rawValue: 0)
}

/// Identifies one hold that keeps the Mac's display from sleeping while the
/// user is idle. Returned by `BackgroundExecution.beginKeepingDisplayAwake`.
public struct DisplayAwakeID: Hashable, Sendable {
    public let rawValue: Int
}

/// Opens and closes `ProcessInfo` activities. `ProcessInfo` conforms; tests
/// substitute a spy.
public protocol ActivityAsserting: AnyObject {
    func beginActivity(options: ProcessInfo.ActivityOptions, reason: String) -> NSObjectProtocol
    func endActivity(_ activity: NSObjectProtocol)
}

extension ProcessInfo: ActivityAsserting {}

/// Begins and ends background tasks so long-running imports, moves, exports
/// and uploads can finish after the user leaves the app.
///
/// On iOS this is `UIApplication`'s background-task API. On a Mac (Mac
/// Catalyst and native macOS) a process that leaves the foreground is not
/// suspended, but App Nap throttles it, and an open UIKit background task keeps
/// a quit Catalyst app running. There every request is granted at once and
/// holds a `ProcessInfo` activity (`.userInitiated`, idle system sleep
/// disabled) until it ends.
@MainActor
public enum BackgroundExecution {

    /// How a request for background time is served.
    enum Strategy {
        /// `UIApplication.beginBackgroundTask` / `endBackgroundTask`.
        case uikitBackgroundTask
        /// A `ProcessInfo` activity per request.
        case processActivity
    }

    static let activityOptions: ProcessInfo.ActivityOptions = [.userInitiated, .idleSystemSleepDisabled]
    static let displayAwakeOptions: ProcessInfo.ActivityOptions = [.idleDisplaySleepDisabled]

    static var platformStrategy: Strategy {
        #if canImport(UIKit) && !targetEnvironment(macCatalyst)
        return .uikitBackgroundTask
        #else
        return .processActivity
        #endif
    }

    /// The strategy in use. Tests may override it and must restore it.
    static var strategy: Strategy = platformStrategy

    /// Opens and closes the activities. Tests inject a spy.
    static var activityAsserter: any ActivityAsserting = ProcessInfo.processInfo

    #if canImport(UIKit)
    /// The UIKit calls, injectable so tests can see whether they happen.
    static var uikitBegin: (String, (@MainActor @Sendable () -> Void)?) -> BackgroundTaskID = { name, expirationHandler in
        let identifier = UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expirationHandler)
        return BackgroundTaskID(rawValue: identifier.rawValue)
    }
    static var uikitEnd: (BackgroundTaskID) -> Void = { task in
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: task.rawValue))
    }
    #endif

    private static var nextActivityID = 0
    private static var openActivities: [Int: NSObjectProtocol] = [:]

    /// The number of activities this type holds open right now.
    static var openActivityCount: Int { openActivities.count }

    public static func begin(
        name: String,
        expirationHandler: (@MainActor @Sendable () -> Void)? = nil
    ) -> BackgroundTaskID {
        switch strategy {
        case .uikitBackgroundTask:
            #if canImport(UIKit)
            return uikitBegin(name, expirationHandler)
            #else
            return BackgroundTaskID(rawValue: openActivity(options: activityOptions, reason: name))
            #endif
        case .processActivity:
            return BackgroundTaskID(rawValue: openActivity(options: activityOptions, reason: name))
        }
    }

    public static func end(_ task: BackgroundTaskID) {
        guard task != .invalid else { return }
        switch strategy {
        case .uikitBackgroundTask:
            #if canImport(UIKit)
            uikitEnd(task)
            #else
            closeActivity(task.rawValue)
            #endif
        case .processActivity:
            closeActivity(task.rawValue)
        }
    }

    /// Keeps the display awake while the user is idle, for work the user
    /// watches (an import or an erase). Returns `nil` on iOS, where the caller's
    /// `isIdleTimerDisabled` already does this.
    public static func beginKeepingDisplayAwake(reason: String) -> DisplayAwakeID? {
        guard strategy == .processActivity else { return nil }
        return DisplayAwakeID(rawValue: openActivity(options: displayAwakeOptions, reason: reason))
    }

    public static func endKeepingDisplayAwake(_ hold: DisplayAwakeID) {
        closeActivity(hold.rawValue)
    }

    private static func openActivity(options: ProcessInfo.ActivityOptions, reason: String) -> Int {
        nextActivityID += 1
        openActivities[nextActivityID] = activityAsserter.beginActivity(options: options, reason: reason)
        return nextActivityID
    }

    private static func closeActivity(_ id: Int) {
        guard let activity = openActivities.removeValue(forKey: id) else { return }
        activityAsserter.endActivity(activity)
    }
}
