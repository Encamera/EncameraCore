import Foundation
import Combine

/// Something whose idle lock timeout can change while it runs.
/// `VaultLockPolicy` is the real one.
@MainActor
public protocol IdleTimeoutSettable: AnyObject {
    func setIdleTimeout(_ timeout: Duration?)
}

extension VaultLockPolicy: IdleTimeoutSettable {}

/// The Mac's "Lock After Inactivity" setting: how long the app may sit idle
/// before the vault locks.
///
/// Stored per device under `UserDefaultKey.macAutoLockTimeout`, which is never
/// synced: an iPhone has no idle lock.
public enum MacAutoLockTimeout: Int, CaseIterable, Identifiable, Sendable {
    case oneMinute = 1
    case fiveMinutes = 5
    case fifteenMinutes = 15
    case oneHour = 60
    case never = 0

    /// What the setting is before the user changes it.
    public static let `default`: MacAutoLockTimeout = .fiveMinutes

    public var id: Int { rawValue }

    /// The value for `VaultLockPolicy.idleTimeout`; nil turns the idle lock off.
    public var idleTimeout: Duration? {
        self == .never ? nil : .seconds(rawValue * 60)
    }

    public var title: String {
        switch self {
        case .oneMinute: return L10n.Settings.MacAutoLock.oneMinute
        case .fiveMinutes: return L10n.Settings.MacAutoLock.fiveMinutes
        case .fifteenMinutes: return L10n.Settings.MacAutoLock.fifteenMinutes
        case .oneHour: return L10n.Settings.MacAutoLock.oneHour
        case .never: return L10n.Settings.MacAutoLock.never
        }
    }

    /// The stored setting, or `default` when none is stored or it is unknown.
    public static var current: MacAutoLockTimeout {
        get { stored(UserDefaultUtils.value(forKey: .macAutoLockTimeout)) }
        set { UserDefaultUtils.set(newValue.rawValue, forKey: .macAutoLockTimeout) }
    }

    /// Gives `target` the stored timeout now, and again each time the setting
    /// changes, until the returned cancellable is released.
    @MainActor
    public static func bind(to target: IdleTimeoutSettable) -> AnyCancellable {
        target.setIdleTimeout(current.idleTimeout)
        return UserDefaultUtils.publisher(for: .macAutoLockTimeout)
            .sink { [weak target] value in
                let timeout = stored(value).idleTimeout
                // Settings writes on the main thread, so the policy changes
                // before the write returns. Hop over for any other writer.
                if Thread.isMainThread {
                    MainActor.assumeIsolated { target?.setIdleTimeout(timeout) }
                } else {
                    DispatchQueue.main.async { target?.setIdleTimeout(timeout) }
                }
            }
    }

    private static func stored(_ value: Any?) -> MacAutoLockTimeout {
        (value as? Int).flatMap(MacAutoLockTimeout.init(rawValue:)) ?? .default
    }
}
