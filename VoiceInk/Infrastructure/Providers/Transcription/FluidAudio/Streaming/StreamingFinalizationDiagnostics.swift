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
    /// In-memory finish: "reused" (decode made before key-up, no ASR at key-up), "spliced" (only the
    /// end decoded again), "decoded" (all speech decoded again) or "empty"; nil on the older paths.
    var finish: String?
    /// Decodes made while recording (ahead of key-up), their total and longest time.
    var aheadDecodes = 0
    var aheadDecodeMsTotal = 0.0
    var aheadDecodeMsMax = 0.0
    /// Dictionary-word rescoring at key-up (part of finalDecodeMs); 0 when vocabulary boosting is off.
    var vocabularyBoostMs = 0.0
}

enum StreamingFinalizationDiagnostics {
    private static let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "StreamingFinalization")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastStats: StreamingFinalizationStats?

    static func record(_ stats: StreamingFinalizationStats) {
        lock.withLock { lastStats = stats }
        logger.notice(
            "Finalization batchFallback=\(stats.usedBatchFallback, privacy: .public) confirmedSegments=\(stats.confirmedSegments, privacy: .public) buffered=\(stats.bufferedSeconds, format: .fixed(precision: 2), privacy: .public)s tail=\(stats.tailSeconds, format: .fixed(precision: 2), privacy: .public)s inFlightWait=\(stats.inFlightWaitMs, format: .fixed(precision: 1), privacy: .public)ms finalDecode=\(stats.finalDecodeMs, format: .fixed(precision: 1), privacy: .public)ms finalSamples=\(stats.finalDecodeSamples, privacy: .public) finish=\(stats.finish ?? "-", privacy: .public) aheadDecodes=\(stats.aheadDecodes, privacy: .public) aheadMax=\(stats.aheadDecodeMsMax, format: .fixed(precision: 1), privacy: .public)ms boost=\(stats.vocabularyBoostMs, format: .fixed(precision: 1), privacy: .public)ms"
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
