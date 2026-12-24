# AGENTS.md — EncameraCore

EncameraCore is a Swift package that builds for iOS 17 and macOS 14. Its tests run natively on the Mac through SwiftPM, with no simulator and no app host. That is the default way to test a change that only touches this package.

## Testing EncameraCore

```bash
cd EncameraCore

# Whole suite (~1 min)
CFFIXED_USER_HOME="$(mktemp -d)" swift test

# One class or one test
CFFIXED_USER_HOME="$(mktemp -d)" swift test --filter EncameraCoreTests.KeyFingerprintTests
CFFIXED_USER_HOME="$(mktemp -d)" swift test --filter 'EncameraCoreTests.KeyFingerprintTests/testFingerprintIsDeterministic'

# Build only
swift build
```

- **Always set `CFFIXED_USER_HOME`.** The tests write albums, indexes and caches to the standard user directories. On iOS those are the app's sandbox; on a Mac they are your real home folder.
- **Read the summary, not the exit code.** A skipped test still exits 0. Check for `Executed N tests, with 0 failures`.
- **About 15 tests skip under `swift test`.** They need the app's iCloud entitlements or iOS's own AVFoundation behaviour, and call `skipUnlessAppHosted(_:)` (`Tests/EncameraCoreTests/Support/AppHostedOnly.swift`). If your change touches one of those paths, also run the app-hosted bundle below.

## The EncameraVideoRepair target

`Sources/EncameraVideoRepair` is a one-off that repairs videos an old migration bug damaged. It depends on `EncameraCore`, and `EncameraCore` must never depend on it, so that it can be deleted when no such video is left. Its tests are not in the Xcode project and run only here: `CFFIXED_USER_HOME="$(mktemp -d)" swift test --filter EncameraVideoRepairTests`.

## When to use the app-hosted bundle instead

The same test sources also compile into the `EncameraCoreTests` target of the Xcode project, hosted in the app and run on the iOS simulator. Use it when:

- the change touches code behind `#if os(iOS)` or `#if canImport(UIKit)` (camera, zoom, audio session, share sheet), which `swift test` on macOS does not compile;
- the test you care about calls `skipUnlessAppHosted`;
- you are checking what Xcode Cloud will run. The `Encamera` scheme's test action still runs every Core test there.

```bash
xcodebuild test -project Encamera.xcodeproj -scheme Encamera \
  -destination 'platform=iOS Simulator,name=iPhone 16' -only-testing:EncameraCoreTests
```

Run that from the repo root, and run `xcodegen generate` first if you added or removed files.

## Keeping the package Mac-buildable

- Don't `import UIKit` in `Sources/`. Use `PlatformImage` for images, and the `BackgroundExecution` and `AppLifecycleNotification` wrappers for background tasks and lifecycle events.
- Code that only makes sense on iOS goes behind `#if os(iOS)`. Presentation helpers (view controllers, settings deep links, alternate icons) belong in the app target, not here.
- A test that genuinely needs the app host calls `skipUnlessAppHosted("<why>")` at the top, so the Mac run reports a skip rather than a failure.
- After touching platform code, run `swift build` here and build the app for iOS. One passing doesn't prove the other.

## Locking on a Mac

- On a Mac, "locked" means the vault is locked (`VaultLockPolicy` asked `DeviceAuthManager` to deauthorize) or the keybag is locked. The Mac's screen lock is a different thing: no public API reports it, and `protectedDataWillBecomeUnavailable` is not guaranteed to arrive with it.
- A `WhenUnlocked` keychain read can fail with `errSecInteractionNotAllowed` in the middle of a session after the screen locks ([DTS, forum 729835](https://developer.apple.com/forums/thread/729835)). Treat that as "unknown, try again later", never as "the item is missing".
- Keychain results from native `swift test` are not evidence for Mac Catalyst. The test process has no app entitlements and no sandbox, and the Catalyst app reads the data-protection keychain. Check keychain behaviour on a signed Catalyst build.
- The idle timeout is the user's "Lock After Inactivity" setting (`MacAutoLockTimeout`, a device-local key that never syncs). `MacAutoLockTimeout.bind(to:)` feeds it to the policy through `setIdleTimeout(_:)`, which restarts the idle timer.
- `VaultLockPolicy` is the only place that decides when to lock. Add a trigger there, with a test in `VaultLockPolicyTests`, instead of observing lifecycle notifications in another type.
- During a biometric evaluation `DeviceAuthManager` holds back only `.enteredBackground`, so the lock screen's own unlock is not torn down. An evaluation that started while the vault was already unlocked (Settings, onboarding) applies a background that arrived during it when it ends, whatever its result, so the app never comes back unlocked. Every other request locks at once, cancels the sheet, and turns the evaluation's result into `false`, so a success never overrides a lock.

Area guides with more rules: `Sources/EncameraCore/CloudKit/AGENTS.md` (sync and migration) and `../Documentation/multi-device-keys/AGENTS.md` (the key plane).
