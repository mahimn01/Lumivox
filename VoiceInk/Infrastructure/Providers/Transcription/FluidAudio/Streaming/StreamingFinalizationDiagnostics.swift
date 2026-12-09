import Foundation
import os

/// What happened between key-up and final text in one FluidAudio streaming recording.
/// Logged for diagnosis and read by the Tools/LumivoxBench benchmark; it never changes behavior.
struct StreamingFinalizationStats: Sendable {
    var usedBatchFallback = false
    var confirmedSegments = 0
    /// Recorded audio at key-up, in seconds.
    var bufferedSeconds: Double = 0
    /// Audio after the last confirmed word at key-up, in seconds.
    var tailSeconds: Double = 0
    /// Time spent waiting for a transcription pass that was still running at key-up.
    var inFlightWaitMs: Double = 0
    /// Time of the final decode (VAD and ASR on the tail).
    var finalDecodeMs: Double = 0
    /// Samples handed to the final ASR call, padding included.
    var finalDecodeSamples = 0
}

enum StreamingFinalizationDiagnostics {
    private static let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "StreamingFinalization")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastStats: StreamingFinalizationStats?

    static func record(_ stats: StreamingFinalizationStats) {
        lock.withLock { lastStats = stats }
        logger.notice(
            "Finalization batchFallback=\(stats.usedBatchFallback, privacy: .public) confirmedSegments=\(stats.confirmedSegments, privacy: .public) buffered=\(stats.bufferedSeconds, format: .fixed(precision: 2), privacy: .public)s tail=\(stats.tailSeconds, format: .fixed(precision: 2), privacy: .public)s inFlightWait=\(stats.inFlightWaitMs, format: .fixed(precision: 1), privacy: .public)ms finalDecode=\(stats.finalDecodeMs, format: .fixed(precision: 1), privacy: .public)ms finalSamples=\(stats.finalDecodeSamples, privacy: .public)"
        )
    }

    /// Returns and clears the stats of the most recent finalization.
    static func takeLast() -> StreamingFinalizationStats? {
        lock.withLock {
            defer { lastStats = nil }
            return lastStats
        }
    }
}
