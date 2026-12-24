//
//  VideoRepairOutcome.swift
//  EncameraVideoRepair
//

import Foundation

/// How a repair ended. Only `repaired` changed anything.
public enum VideoRepairOutcome: Equatable, Sendable {
    case repaired
    /// The video opens as it is.
    case alreadyHealthy
    /// These chunks open under no file ID, so the video is damaged for good.
    case damaged(unreadableChunks: [Int])
    /// No key held on this device belongs to the video.
    case noKeyFits
}

public enum VideoRepairError: Error, Equatable {
    /// The header's encrypted metadata opens under none of the video's file IDs.
    /// Repairing would lose it.
    case metadataUnreadable
    /// There is no room for the second copy a repair needs until it is done.
    case notEnoughSpace(requiredBytes: Int64)
    /// The file is not as long as its header says.
    case fileSizeMismatch
    case encryptionFailed
    /// The repaired copy did not open, so it was thrown away.
    case repairedCopyUnreadable
    /// The CloudKit record is not a video stored in chunks.
    case notAChunkedVideo
    /// Another device kept changing the record while it was being repaired.
    case changedByAnotherDevice
}
