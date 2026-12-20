//
//  UserDefaultKeys.swift
//  Encamera
//
//  Created by Alexander Freas on 19.09.22.
//

import Foundation

public enum UserDefaultKey {


    case currentKey
    case onboardingState
    case savedSettings
    case capturedPhotos
    case featureToggle(feature: Feature)
    case viewGalleryCount
    case keyTutorialClosed
    case currentAlbumID
    case launchCountKey
    case lastVersionKey
    case photoAddedCount
    case videoAddedCount
    case widgetOpenCount
    case livePhotosActivated
    case defaultStorageLocation
    case showPushNotificationPrompt
    case passcodeType
    /// The gallery grid's column count on iPhone and iPad, synced between devices.
    /// A Mac reads it once to convert into `gridTargetCellWidth` and never writes it.
    case gridZoomLevel
    /// The gallery cell width, in points, the user has zoomed to on this Mac.
    /// Unset means the idiom's default. iPhone and iPad never write it. See
    /// `GalleryGridLayout`.
    case gridTargetCellWidth
    case gridSortOption
    case loopVideos
    /// Whether imports read capture metadata (date, location, camera, etc.)
    /// and embed it in the encrypted file. Unset means on.
    case importMediaMetadata
    case hasBeenShownHideAlbumTutorial
    case keyBackupPromptLastShown
    case recoveryKeyPromptState
    /// Album visits since the first item was added. See `KeyBackupUIUtil`.
    case recoveryKeyPromptVisitCount
    /// The user onboarded as new, so each way of adding media explains itself
    /// once. See `CaptureOrImportExplainerUtil`.
    case captureOrImportExplainersEligible
    /// The ways of adding media the user has used, as `CaptureOrImportMethod` raw
    /// values. See `CaptureOrImportExplainerUtil`.
    case captureOrImportExplainerPerformed
    /// The ways of adding media whose explainer has been shown, as
    /// `CaptureOrImportMethod` raw values. See `CaptureOrImportExplainerUtil`.
    case captureOrImportExplainersShown
    case promotionalBannerInteractions
    case dismissedBanners
    /// Superseded by `selectedPhotoResolutionPreset`; read once to convert, then removed.
    case selectedPhotoResolution
    case selectedPhotoResolutionPreset
    /// Superseded by `selectedVideoPreset`; deleted unread when the camera loads its saved choice.
    case selectedVideoQuality
    case selectedVideoPreset
    case keyMigration
    case passphraseMigration
    case passwordHashMigration
    case completedMigration
    case biometricsConfirmedOnThisDevice
    /// The one-launch upgrade-seeding window for `biometricsConfirmedOnThisDevice`
    /// has been evaluated, whether or not it seeded. Without this marker the
    /// fresh-device decline is not sticky: the caller records the launch right
    /// after, so the re-derived "has launched before" bit reads true on launch 2
    /// and the seed would adopt another device's synced intent after all.
    case biometricsSeedWindowClosed
    /// How many evicted iCloud Drive files the migration materializes before
    /// uploading them. Tunable rather than a constant because the right value is an
    /// empirical trade-off between free disk on the device and how often the
    /// migration has to stop and wait on downloads — and the only way to find it is
    /// to run real albums on real hardware. `0`/unset means the engine default.
    case iCloudDriveMigrationBatchSize
    /// An "Erase All Data" completed locally but the CloudKit zone deletion failed
    /// (offline / transient error). Written AFTER the defaults wipe so it survives
    /// it; the app retries the cloud wipe on launch until it succeeds.
    case pendingCloudDataWipe
    case pendingDefaultsWipe
    /// When the user chose "Maybe later" on the launch-time CloudKit upgrade
    /// offer of an earlier version. Nothing writes it; the visitor profile
    /// reports whether it is set.
    case cloudKitUpgradeDeferredAt
    /// Fingerprints (`PrivateKey.keyFingerprint`) of the keys generated on this
    /// device, so `MultiDeviceStateRecorder` can publish where each was minted
    /// once the account exists.
    case keysMintedOnThisDevice
    /// Ids of the notifications the last successful remote fetch returned.
    case lastFetchedNotificationIDs
    /// Ids of fetched notifications the user has opened the notification list on.
    case seenNotificationIDs
    /// Whether the iCloud Drive blob migration may use cellular data. Unset
    /// means off. See `ICloudDriveBlobMigrationCellularPreference`.
    case useCellularForICloudDriveBlobMigration
    /// Sticky, device-local record that this device has seen at least one
    /// iCloud Drive album. Once the Drive albums are gone it is what tells a
    /// finished migration apart from an install that started on CloudKit in
    /// the storage distribution telemetry.
    case hasHadICloudDriveAlbums
    /// Key backup actions taken on this device (`KeyBackupRecord.Method` raw
    /// values), reported on the visitor profile as `key_backup_state`.
    case keyBackupMethodsRecorded
    /// The marketing version the review prompt state below belongs to. See
    /// `ReviewPromptEligibility`.
    case reviewPromptVersion
    /// Capture sessions and imports finished in `reviewPromptVersion`.
    case reviewPromptQualifyingActionCount
    /// The review prompt has been requested in `reviewPromptVersion`.
    case reviewPromptRequestedInVersion
    /// When the review prompt was last requested, in any version.
    case reviewPromptLastRequestedAt
    /// How long the Mac app may sit idle before the vault locks, as a
    /// `MacAutoLockTimeout` raw value. Unset means `MacAutoLockTimeout.default`.
    case macAutoLockTimeout
    /// The Mac has made its one first-launch check for a StoreKit purchase
    /// RevenueCat doesn't know about yet. See `FirstMacLaunchEntitlementSync`.
    case macFirstLaunchEntitlementSyncDone

    var rawValue: String {
        switch self {
        case .featureToggle(feature: let feature):
            return "featureToggle_\(feature)"
        case .dismissedBanners:
            return "com.encamera.dismissedBanners"
        case .keyMigration:
            return "keyMigration"
        case .passphraseMigration:
            return "passphraseMigration"
        case .passwordHashMigration:
            return "passwordHashMigration"
        case .completedMigration:
            return "completedMigration"
        case .cloudKitUpgradeDeferredAt:
            return "cloudKitUpgradeDeferredAt"
        default:
            return String(describing: self)

        }
    }

    /// Determines whether this key should sync to iCloud via NSUbiquitousKeyValueStore
    /// Critical authentication and settings keys sync, while device-specific metrics stay local
    var shouldSyncToiCloud: Bool {
        switch self {
        // MUST SYNC: Critical authentication and onboarding state
        case .onboardingState,
             .savedSettings,
             .currentAlbumID,
             .keyTutorialClosed,
             .defaultStorageLocation,
             .livePhotosActivated,
             .gridZoomLevel,
             .gridSortOption,
             .currentKey,
             .hasBeenShownHideAlbumTutorial:
            return true

        // LOCAL ONLY: Device-specific metrics, counts, and temporary state
        case .capturedPhotos,
             .featureToggle,
             .viewGalleryCount,
             .launchCountKey,
             .lastVersionKey,
             .photoAddedCount,
             .videoAddedCount,
             .widgetOpenCount,
             .showPushNotificationPrompt,
             .passcodeType,
             .keyBackupPromptLastShown,
             .recoveryKeyPromptState,
             .recoveryKeyPromptVisitCount,
             .captureOrImportExplainersEligible,
             .captureOrImportExplainerPerformed,
             .captureOrImportExplainersShown,
             .promotionalBannerInteractions,
             .dismissedBanners,
             .selectedPhotoResolution,
             .selectedPhotoResolutionPreset,
             .selectedVideoQuality,
             .selectedVideoPreset,
             .loopVideos,
             .importMediaMetadata,
             .keyMigration,
             .passphraseMigration,
             .passwordHashMigration,
             .completedMigration,
             // Biometric consent is per-device: the enrolled face/finger is
             // this device's hardware. The account-wide intent lives in the
             // synced AuthenticationConfiguration; this flag is the
             // confirmation that the user opted in ON THIS DEVICE.
             .biometricsConfirmedOnThisDevice,
             .biometricsSeedWindowClosed,
             .iCloudDriveMigrationBatchSize,
             .pendingCloudDataWipe,
             // The defaults-wipe tombstone describes this device's own erase. Synced,
             // it would make every other device on the account wipe its settings at
             // its next launch.
             .pendingDefaultsWipe,
             .cloudKitUpgradeDeferredAt,
             // "Minted here" is only true of this device.
             .keysMintedOnThisDevice,
             .lastFetchedNotificationIDs,
             .seenNotificationIDs,
             // Cellular use is a choice about this device's data plan.
             .useCellularForICloudDriveBlobMigration,
             // Telemetry about what this device has observed; another device
             // reports its own history.
             .hasHadICloudDriveAlbums,
             .keyBackupMethodsRecorded,
             // The review prompt is requested per device; StoreKit's own limits are per device too.
             .reviewPromptVersion,
             .reviewPromptQualifyingActionCount,
             .reviewPromptRequestedInVersion,
             .reviewPromptLastRequestedAt,
             // Only a Mac has an idle lock; an iPhone locks when it leaves the
             // foreground, so the value means nothing on another device.
             .macAutoLockTimeout,
             // Each install has its own anonymous RevenueCat user, so each Mac
             // makes its own one-time check.
             .macFirstLaunchEntitlementSyncDone,
             // The right cell width depends on this device's screen.
             .gridTargetCellWidth:
            return false
        }
    }

}

extension UserDefaultKey: Equatable {
    public static func ==(lhs: UserDefaultKey, rhs: UserDefaultKey) -> Bool {
        return lhs.rawValue == rhs.rawValue
    }
}
