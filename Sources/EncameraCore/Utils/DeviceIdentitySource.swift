//
//  DeviceIdentitySource.swift
//  EncameraCore
//
//  The device's model identifier and display name, per platform.
//
//  On a Mac (Catalyst) `uname().machine` describes the CPU ("arm64"), not the
//  model, and `UIDevice.current.name` is a placeholder ("iPad"). There the
//  model comes from `sysctlbyname("hw.model")` ("Mac16,8", "MacBookPro18,3")
//  and the name from that model's family. The user-assigned device name is
//  deliberately not used: it needs an entitlement the app does not request.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

struct DeviceIdentitySource {
    var platform: VaultLockPolicy.Platform
    /// `uname().machine`.
    var unameMachine: () -> String
    /// A string `sysctl` value by name, or nil when it can't be read.
    var sysctlString: (String) -> String?
    /// The name UIKit (or, natively on macOS, Foundation) reports.
    var systemDeviceName: () -> String

    static var live: DeviceIdentitySource {
        DeviceIdentitySource(
            platform: .current,
            unameMachine: SystemDeviceReaders.unameMachine,
            sysctlString: SystemDeviceReaders.sysctlString,
            systemDeviceName: SystemDeviceReaders.systemDeviceName
        )
    }

    /// The model identifier: "iPhone16,1" on iOS, "Mac16,8" on a Mac.
    var machineIdentifier: String {
        switch platform {
        case .iOS:
            return unameMachine()
        case .macCatalyst:
            return sysctlString("hw.model") ?? unameMachine()
        }
    }

    /// The name other devices show for this one: the system name on iOS
    /// ("iPhone"), the model family on a Mac ("MacBook Pro", or "Mac").
    var deviceName: String {
        switch platform {
        case .iOS:
            return systemDeviceName()
        case .macCatalyst:
            return Self.macFamilyName(forHWModel: sysctlString("hw.model"))
        }
    }

    /// The family of a Mac `hw.model`. Only the first Apple silicon models
    /// carry the family in the identifier ("MacBookAir10,1"); later ones are
    /// "MacNN,N" and, like anything unrecognised, read as "Mac".
    static func macFamilyName(forHWModel model: String?) -> String {
        guard let model else { return L10n.DeviceName.mac }
        let families: [(prefix: String, name: String)] = [
            ("MacBookPro", L10n.DeviceName.macBookPro),
            ("MacBookAir", L10n.DeviceName.macBookAir),
            ("Macmini", L10n.DeviceName.macMini),
            ("iMac", L10n.DeviceName.iMac)
        ]
        for family in families where model.hasPrefix(family.prefix) {
            // The prefix must be followed by the generation number, so
            // "iMacPro1,1" is not an "iMac".
            let rest = model.dropFirst(family.prefix.count)
            if let first = rest.first, first.isNumber {
                return family.name
            }
        }
        return L10n.DeviceName.mac
    }
}

enum SystemDeviceReaders {

    static func unameMachine() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let machineMirror = Mirror(reflecting: systemInfo.machine)
        return machineMirror.children.reduce("") { identifier, element in
            guard let value = element.value as? Int8, value != 0 else { return identifier }
            return identifier + String(UnicodeScalar(UInt8(value)))
        }
    }

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let value = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return value.isEmpty ? nil : value
    }

    static func systemDeviceName() -> String {
        #if canImport(UIKit)
        return UIDevice.current.name
        #else
        return Host.current().localizedName ?? "Mac"
        #endif
    }
}
