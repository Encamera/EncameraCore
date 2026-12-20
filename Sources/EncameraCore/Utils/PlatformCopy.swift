import Foundation

/// Picks between iPhone copy and its Mac variant. The Mac variant says
/// "click" for "tap", names System Settings, Touch ID and Wi-Fi or Ethernet,
/// and is keyed "MacCopy." followed by the key it replaces.
public enum PlatformCopy {

    /// `mac` on a Mac Catalyst build, `ios` everywhere else (a native macOS
    /// build of the package included). Only the chosen string is built.
    public static func pick(ios: @autoclosure () -> String,
                            mac: @autoclosure () -> String,
                            platform: VaultLockPolicy.Platform = .current) -> String {
        switch platform {
        case .iOS: ios()
        case .macCatalyst: mac()
        }
    }
}
