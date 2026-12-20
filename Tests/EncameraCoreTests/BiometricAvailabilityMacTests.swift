//
//  BiometricAvailabilityMacTests.swift
//  EncameraCoreTests
//

import XCTest
import LocalAuthentication
@testable import EncameraCore

/// How `DeviceAuthManager.biometricAvailability` reads a failed
/// `canEvaluatePolicy` probe. A Mac reaches Touch ID through its own sensor or
/// a Magic Keyboard with Touch ID and has no per-app Touch ID switch, so its
/// errors get their own states. The iOS table must not change.
@MainActor
final class BiometricAvailabilityMacTests: XCTestCase {

    func testCode12MapsToAccessoryNotPaired() {
        XCTAssertEqual(availability(code: -12, biometryType: .touchID, platform: .macCatalyst), .accessoryNotPaired)
        XCTAssertEqual(availability(code: -12, biometryType: .none, platform: .macCatalyst), .accessoryNotPaired)
    }

    func testCode13MapsToAccessoryDisconnected() {
        XCTAssertEqual(availability(code: -13, biometryType: .touchID, platform: .macCatalyst), .accessoryDisconnected)
        XCTAssertEqual(availability(code: -13, biometryType: .none, platform: .macCatalyst), .accessoryDisconnected)
    }

    /// A closed lid or a keyboard out of range reports -6 with Touch ID. On
    /// iOS that pair means "Face ID is off for this app"; a Mac has no such
    /// switch, so it must never send the user to Settings.
    func testBiometryNotAvailableWithTouchIDOnCatalystIsDisconnectedNotDenied() {
        let state = availability(code: LAError.biometryNotAvailable.rawValue, biometryType: .touchID, platform: .macCatalyst)
        XCTAssertEqual(state, .accessoryDisconnected)
    }

    func testCatalystNeverReportsDeniedBySystemSettings() {
        let codes = [-1, -2, -3, -4, -5, -6, -7, -8, -9, -10, -11, -12, -13, -1000, 0]
        let types: [LABiometryType] = [.none, .touchID, .faceID, .opticID]
        for code in codes {
            for type in types {
                XCTAssertNotEqual(availability(code: code, biometryType: type, platform: .macCatalyst),
                                  .deniedBySystemSettings, "code \(code), biometryType \(type.rawValue)")
            }
        }
    }

    /// Without any Touch ID the Mac keeps the existing no-hardware state.
    func testBiometryNotAvailableWithoutBiometryOnCatalystIsNoHardware() {
        XCTAssertEqual(availability(code: LAError.biometryNotAvailable.rawValue, biometryType: .none, platform: .macCatalyst),
                       .noHardware)
    }

    /// Each Mac state has its own message and none sends the user to Settings,
    /// with sync on or off.
    func testMacStatesNeverSendTheUserToSettings() {
        for state in [BiometricAvailability.accessoryNotPaired, .accessoryDisconnected] {
            for syncEnabled in [true, false] {
                let lockScreen = LockScreenState.resolve(passcodeType: .none, biometricsEnabled: true,
                                                         availability: state, syncEnabled: syncEnabled)
                XCTAssertNotEqual(lockScreen.recoveryAction, .openSettings, "\(state), sync \(syncEnabled)")
                XCTAssertFalse(state.showsSystemSettingsHint, "\(state)")
            }
        }
        XCTAssertEqual(BiometricAvailability.accessoryNotPaired.cannotUnlockMessage(biometry: .touchID),
                       L10n.BiometricAvailability.CannotUnlock.accessoryNotPaired)
        XCTAssertEqual(BiometricAvailability.accessoryDisconnected.cannotUnlockMessage(biometry: .touchID),
                       L10n.BiometricAvailability.CannotUnlock.accessoryDisconnected)
        XCTAssertNotEqual(L10n.BiometricAvailability.CannotUnlock.accessoryNotPaired,
                          L10n.BiometricAvailability.CannotUnlock.accessoryDisconnected)
    }

    func testIOSMappingUnchanged() {
        let notAvailable = LAError.biometryNotAvailable.rawValue
        let table: [(code: Int, type: LABiometryType, expected: BiometricAvailability)] = [
            (LAError.biometryNotEnrolled.rawValue, .faceID, .notEnrolled),
            (LAError.biometryNotEnrolled.rawValue, .touchID, .notEnrolled),
            (LAError.biometryNotEnrolled.rawValue, .none, .notEnrolled),
            (notAvailable, .none, .noHardware),
            (notAvailable, .faceID, .deniedBySystemSettings),
            (notAvailable, .touchID, .deniedBySystemSettings),
            (LAError.biometryLockout.rawValue, .faceID, .lockedOut),
            (LAError.biometryLockout.rawValue, .touchID, .lockedOut),
            (LAError.passcodeNotSet.rawValue, .faceID, .unavailable(code: LAError.passcodeNotSet.rawValue)),
            (LAError.systemCancel.rawValue, .faceID, .unavailable(code: LAError.systemCancel.rawValue)),
            (-12, .touchID, .unavailable(code: -12)),
            (-13, .touchID, .unavailable(code: -13)),
            (-1000, .faceID, .unavailable(code: -1000)),
        ]
        for row in table {
            XCTAssertEqual(availability(code: row.code, biometryType: row.type, platform: .iOS), row.expected,
                           "iOS code \(row.code), biometryType \(row.type.rawValue)")
        }
    }

    /// A successful probe is untouched by the platform.
    func testSuccessfulProbeIsTheSameOnBothPlatforms() {
        for platform: VaultLockPolicy.Platform in [.iOS, .macCatalyst] {
            let manager = DeviceAuthManager(keyManager: DemoKeyManager(),
                                            makeContext: { StubProbeContext(error: nil, biometryType: .touchID) },
                                            lockPolicy: VaultLockPolicy(notificationCenter: NotificationCenter(), platform: platform, idleTimeout: nil),
                                            platform: platform)
            XCTAssertEqual(manager.biometricAvailability, .available(.touchID), "\(platform)")
        }
    }

    // MARK: - Helpers

    /// Runs the real probe on a `DeviceAuthManager` whose context reports
    /// `canEvaluatePolicy == false` with the given LocalAuthentication error.
    private func availability(code: Int, biometryType: LABiometryType,
                              platform: VaultLockPolicy.Platform) -> BiometricAvailability {
        let error = NSError(domain: LAErrorDomain, code: code)
        let manager = DeviceAuthManager(
            keyManager: DemoKeyManager(),
            makeContext: { StubProbeContext(error: error, biometryType: biometryType) },
            lockPolicy: VaultLockPolicy(notificationCenter: NotificationCenter(), platform: platform, idleTimeout: nil),
            platform: platform
        )
        return manager.biometricAvailability
    }
}

/// An `LAContext` whose silent probe answers with a fixed result.
private final class StubProbeContext: LAContext {
    private let error: NSError?
    private let stubbedBiometryType: LABiometryType

    init(error: NSError?, biometryType: LABiometryType) {
        self.error = error
        self.stubbedBiometryType = biometryType
        super.init()
    }

    override var biometryType: LABiometryType { stubbedBiometryType }

    override func canEvaluatePolicy(_ policy: LAPolicy, error: NSErrorPointer) -> Bool {
        guard let stubbed = self.error else { return true }
        error?.pointee = stubbed
        return false
    }
}
