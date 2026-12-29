//
//  RecordingElapsedTime.swift
//  EncameraCore
//

import Foundation
import CoreMedia

/// Time since a recording started, read from a monotonic clock.
///
/// `AVCaptureMovieFileOutput.recordedDuration` runs well over a second behind
/// the real recording time, so it can't drive a timer the user watches.
struct RecordingElapsedTime {

    private let now: () -> TimeInterval
    private var startTime: TimeInterval?

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    /// Zero until `start()` is called.
    var elapsed: CMTime {
        guard let startTime else { return .zero }
        return CMTime(seconds: now() - startTime, preferredTimescale: 600)
    }

    mutating func start() {
        startTime = now()
    }
}
