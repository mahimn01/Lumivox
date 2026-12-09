// Replays 16 kHz clips through the app's real streaming session, in real time, and times
// key-up -> final filtered text. Read-only apart from the results JSON it writes.
import Foundation

public struct BenchClip: Codable, Sendable {
    public let id: String
    public let wav: String
    public let set: String
    public let duration: Double
    public let ref: String?
}

struct BenchManifest: Codable {
    let clips: [BenchClip]
}

public struct BenchOptions: Sendable {
    public var manifestURL: URL
    public var outputURL: URL
    public var label: String
    public var modelName = "parakeet-ultra"
    public var repeats = 3
    /// Samples per chunk sent to the session (the app's CoreAudioRecorder sends one device buffer per chunk).
    public var chunkSamples = 170
    /// 1.0 = real time. Anything else is for development only; headline numbers use 1.0.
    public var speed = 1.0
    public var clipIDs: Set<String>? = nil
    /// When true no transcript text is stored (used for Mahimn's own recordings).
    public var latencyOnly = false
    /// Skip the launch-time prewarm so the first clip measures a process-cold start.
    public var cold = false
    /// Seconds of idle time before every key-down (0 = none).
    public var idleGapSeconds = 0.0
    public var prewarmWavURL: URL?
    /// Seconds cut from the end of every clip (0.5 = key-up right as speech ends; the clips carry 0.5 s of tail).
    public var cutTailSeconds = 0.0
    /// false = the app's hidden kill switch is set (agreement-based finish, as in 6494bf4a).
    public var inMemoryFinalization = true
    /// Dictionary words for CTC vocabulary boosting (empty = boosting off, as with no saved words).
    public var vocabularyTerms: [String] = []
    /// CTC model folder for boosting (nil = FluidAudio's default folder).
    public var ctcDirectory: URL?
    public var gitRevision = ""

    public init(manifestURL: URL, outputURL: URL, label: String) {
        self.manifestURL = manifestURL
        self.outputURL = outputURL
        self.label = label
    }
}

struct BenchFinalization: Codable {
    let usedBatchFallback: Bool
    let confirmedSegments: Int
    let bufferedSeconds: Double
    let tailSeconds: Double
    let inFlightWaitMs: Double
    let finalDecodeMs: Double
    let finalDecodeSamples: Int
    let finish: String?
    let aheadDecodes: Int
    let aheadDecodeMsTotal: Double
    let aheadDecodeMsMax: Double
    let vocabularyBoostMs: Double
}

struct BenchRun: Codable {
    let id: String
    let set: String
    let duration: Double
    let repeatIndex: Int
    let cold: Bool
    let idleGapSeconds: Double
    /// Key-up (last chunk handed over) to filtered final text.
    let latencyMs: Double
    /// "stream" or "batch" (the session called the batch fallback service).
    let path: String
    let fallbackMs: Double?
    /// Partial transcripts received while "speaking" (shows the streaming loop ran).
    let partialCount: Int
    let firstPartialSeconds: Double?
    let finalization: BenchFinalization?
    let hypothesis: String?
    let error: String?
}

struct BenchResult: Codable {
    let cutTailSeconds: Double
    let inMemoryFinalization: Bool
    let label: String
    let gitRevision: String
    let model: String
    let chunkSamples: Int
    let speed: Double
    let repeats: Int
    let cold: Bool
    let startedAt: String
    let loadAverageStart: [Double]
    let loadAverageEnd: [Double]
    let prewarmMs: Double?
    let runs: [BenchRun]
}

/// Wraps the real batch service so the benchmark can tell when the session fell back to it.
final class RecordingFallbackService: TranscriptionService {
    let inner: TranscriptionService
    private(set) var lastCallMs: Double?

    init(inner: TranscriptionService) { self.inner = inner }

    func reset() { lastCallMs = nil }

    func transcribe(audioURL: URL, model: any TranscriptionModel, context: TranscriptionRequestContext) async throws
        -> String
    {
        let start = ContinuousClock.now
        defer { lastCallMs = Self.ms(ContinuousClock.now - start) }
        return try await inner.transcribe(audioURL: audioURL, model: model, context: context)
    }

    static func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }
}

@MainActor
public final class BenchRunner {
    private let options: BenchOptions
    private let fluidService: FluidAudioTranscriptionService
    private let model: FluidAudioModel

    public init(options: BenchOptions) {
        self.options = options
        self.fluidService = FluidAudioTranscriptionService(vocabularyModelDirectory: options.ctcDirectory)
        // Same definition as the app's TranscriptionModelRegistry entry; only `name` affects transcription.
        self.model = FluidAudioModel(
            name: options.modelName, displayName: options.modelName, description: "", size: "", speed: 0,
            accuracy: 0, ramUsage: 0, supportsStreaming: true, supportedLanguages: [:])
        // In-memory registration only (never `set`): mirrors the app's AppDefaults for keys the pipeline reads.
        UserDefaults.standard.register(defaults: [
            "IsVADEnabled": true,
            FluidAudioStreamingProvider.inMemoryFinalizationKey: options.inMemoryFinalization,
            FluidAudioVocabularyBooster.enabledKey: !options.vocabularyTerms.isEmpty,
        ])
    }

    public func run() async throws {
        let manifest = try JSONDecoder().decode(BenchManifest.self, from: Data(contentsOf: options.manifestURL))
        let baseURL = options.manifestURL.deletingLastPathComponent()
        var clips = manifest.clips
        if let ids = options.clipIDs { clips = clips.filter { ids.contains($0.id) } }
        let loadStart = Self.loadAverage()
        let startedAt = ISO8601DateFormatter().string(from: Date())

        // The app prewarms at launch by batch-transcribing a bundled sound (ModelPrewarmService).
        var prewarmMs: Double?
        if !options.cold, let prewarm = options.prewarmWavURL {
            let start = ContinuousClock.now
            _ = try await fluidService.transcribe(audioURL: prewarm, model: model, context: requestContext())
            prewarmMs = RecordingFallbackService.ms(ContinuousClock.now - start)
            log("prewarm \(String(format: "%.0f", prewarmMs ?? 0)) ms")
        }
        // The app loads the boosting model and terms at recording start; load them up front here so the
        // first measured clip is not the one that waits for the load.
        if !options.vocabularyTerms.isEmpty {
            let start = ContinuousClock.now
            try await fluidService.vocabularyBooster.prepare(terms: options.vocabularyTerms)
            log("vocabulary boost ready (\(options.vocabularyTerms.count) terms) \(String(format: "%.0f", RecordingFallbackService.ms(ContinuousClock.now - start))) ms")
        }

        var runs: [BenchRun] = []
        let repeats = options.cold ? 1 : options.repeats
        for repeatIndex in 0..<repeats {
            for clip in clips {
                let wavURL = clip.wav.hasPrefix("/") ? URL(fileURLWithPath: clip.wav) : baseURL.appendingPathComponent(clip.wav)
                let isCold = options.cold && runs.isEmpty
                let result = await runClip(clip, wavURL: wavURL, repeatIndex: repeatIndex, cold: isCold)
                runs.append(result)
                log(
                    "\(clip.id) r\(repeatIndex) \(String(format: "%.1f", clip.duration))s -> \(String(format: "%.1f", result.latencyMs)) ms [\(result.path)]\(result.error.map { " ERROR \($0)" } ?? "")"
                )
                if options.cold { break }
            }
            if options.cold { break }
        }

        let result = BenchResult(
            cutTailSeconds: options.cutTailSeconds, inMemoryFinalization: options.inMemoryFinalization,
            label: options.label, gitRevision: options.gitRevision, model: options.modelName,
            chunkSamples: options.chunkSamples, speed: options.speed, repeats: repeats, cold: options.cold,
            startedAt: startedAt, loadAverageStart: loadStart, loadAverageEnd: Self.loadAverage(),
            prewarmMs: prewarmMs, runs: runs)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(
            at: options.outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(result).write(to: options.outputURL)
        log("wrote \(options.outputURL.path)")
    }

    private func requestContext() -> TranscriptionRequestContext {
        // His modes all use language "auto"; the session passes it through unchanged.
        TranscriptionRequestContext(language: "auto", prompt: nil)
    }

    private func runClip(_ clip: BenchClip, wavURL: URL, repeatIndex: Int, cold: Bool) async -> BenchRun {
        var samples: [Int16]
        var wavURL = wavURL
        do {
            samples = try WavReader.readPCM16Mono16k(wavURL)
            if options.cutTailSeconds > 0 {
                // The batch fallback must read exactly the samples that were "recorded".
                samples = Array(samples.dropLast(Int(options.cutTailSeconds * 16_000)))
                let tmp = options.outputURL.deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent("tmp", isDirectory: true)
                try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
                wavURL = tmp.appendingPathComponent("cut-\(clip.id).wav")
                try WavReader.writePCM16Mono16k(samples, to: wavURL)
            }
        } catch {
            return BenchRun(
                id: clip.id, set: clip.set, duration: clip.duration, repeatIndex: repeatIndex, cold: cold,
                idleGapSeconds: options.idleGapSeconds, latencyMs: -1, path: "error", fallbackMs: nil,
                partialCount: 0, firstPartialSeconds: nil, finalization: nil, hypothesis: nil, error: "wav: \(error)")
        }

        if options.idleGapSeconds > 0 {
            try? await Task.sleep(for: .seconds(options.idleGapSeconds))
        }

        let fallback = RecordingFallbackService(inner: fluidService)
        let partials = PartialCounter()
        let streamingService = StreamingTranscriptionService(
            fluidAudioService: fluidService, transcribeCppService: nil,
            onPartialTranscript: { _ in partials.record() })
        let session = StreamingTranscriptionSession(streamingService: streamingService, fallbackService: fallback)
        let configuration = TranscriptionRuntimeConfiguration(model: model, language: "auto", isRealtimeEnabled: true)
        _ = StreamingFinalizationDiagnostics.takeLast()

        do {
            // Key-down: the app prepares the session and the recorder starts delivering chunks at once.
            partials.start()
            guard let callback = try await session.prepare(configuration: configuration, vocabulary: RecordingVocabulary(terms: options.vocabularyTerms))
            else { throw VoiceInkEngineError.transcriptionFailed }

            await Self.feedRealTime(samples, chunkSamples: options.chunkSamples, speed: options.speed, to: callback)

            // Key-up: the last chunk has been handed over.
            let keyUp = ContinuousClock.now
            let raw = try await session.transcribe(audioURL: wavURL, vocabulary: RecordingVocabulary(terms: options.vocabularyTerms))
            let text = TranscriptionOutputFilter.filter(raw)
            let latency = RecordingFallbackService.ms(ContinuousClock.now - keyUp)

            let stats = StreamingFinalizationDiagnostics.takeLast().map {
                BenchFinalization(
                    usedBatchFallback: $0.usedBatchFallback, confirmedSegments: $0.confirmedSegments,
                    bufferedSeconds: $0.bufferedSeconds, tailSeconds: $0.tailSeconds,
                    inFlightWaitMs: $0.inFlightWaitMs, finalDecodeMs: $0.finalDecodeMs,
                    finalDecodeSamples: $0.finalDecodeSamples, finish: $0.finish,
                    aheadDecodes: $0.aheadDecodes, aheadDecodeMsTotal: $0.aheadDecodeMsTotal,
                    aheadDecodeMsMax: $0.aheadDecodeMsMax, vocabularyBoostMs: $0.vocabularyBoostMs)
            }
            return BenchRun(
                id: clip.id, set: clip.set, duration: clip.duration, repeatIndex: repeatIndex, cold: cold,
                idleGapSeconds: options.idleGapSeconds, latencyMs: latency,
                path: fallback.lastCallMs == nil ? "stream" : "batch", fallbackMs: fallback.lastCallMs,
                partialCount: partials.count, firstPartialSeconds: partials.firstSeconds, finalization: stats, hypothesis: options.latencyOnly ? nil : text, error: nil)
        } catch {
            session.cancel()
            return BenchRun(
                id: clip.id, set: clip.set, duration: clip.duration, repeatIndex: repeatIndex, cold: cold,
                idleGapSeconds: options.idleGapSeconds, latencyMs: -1, path: "error", fallbackMs: nil,
                partialCount: 0, firstPartialSeconds: nil, finalization: nil, hypothesis: nil, error: "\(error)")
        }
    }

    /// Sends PCM16 chunks on a real-time schedule from a background task, like the recorder's audio thread.
    nonisolated private static func feedRealTime(
        _ samples: [Int16], chunkSamples: Int, speed: Double, to callback: @escaping (Data) -> Void
    ) async {
        await Task.detached(priority: .userInitiated) {
            let clock = ContinuousClock()
            let start = clock.now
            let chunkSeconds = Double(chunkSamples) / 16_000 / speed
            var index = 0
            var chunkNumber = 0
            while index < samples.count {
                let end = min(index + chunkSamples, samples.count)
                // A chunk becomes available once its last sample has been "recorded".
                let due = start + .seconds(chunkSeconds * Double(chunkNumber + 1))
                try? await Task.sleep(until: due, clock: clock)
                let data = samples[index..<end].withUnsafeBufferPointer { Data(buffer: $0) }
                callback(data)
                index = end
                chunkNumber += 1
            }
        }.value
    }

    private static func loadAverage() -> [Double] {
        var loads = [Double](repeating: 0, count: 3)
        _ = getloadavg(&loads, 3)
        return loads
    }

    private func log(_ message: String) {
        FileHandle.standardError.write(Data("[bench] \(message)\n".utf8))
    }
}

/// Counts partial transcripts and when the first one arrived after key-down.
final class PartialCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var startedAt = ContinuousClock.now
    private(set) var count = 0
    private(set) var firstSeconds: Double?

    func start() { lock.withLock { startedAt = .now; count = 0; firstSeconds = nil } }

    func record() {
        lock.withLock {
            count += 1
            if firstSeconds == nil { firstSeconds = RecordingFallbackService.ms(ContinuousClock.now - startedAt) / 1000 }
        }
    }
}

enum WavReader {
    enum WavError: Error { case notRIFF, unsupportedFormat(String), noData }

    static func writePCM16Mono16k(_ samples: [Int16], to url: URL) throws {
        var data = Data()
        func le32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); le32(36 + bytes); data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); le32(16); le16(1); le16(1); le32(16_000); le32(32_000); le16(2); le16(16)
        data.append(contentsOf: Array("data".utf8)); le32(bytes)
        samples.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
        try data.write(to: url)
    }

    /// Reads a 16 kHz mono 16-bit PCM WAV (the only format the clip generator writes).
    static func readPCM16Mono16k(_ url: URL) throws -> [Int16] {
        let data = try Data(contentsOf: url)
        guard data.count > 12, String(data: data[0..<4], encoding: .ascii) == "RIFF",
            String(data: data[8..<12], encoding: .ascii) == "WAVE"
        else { throw WavError.notRIFF }
        var offset = 12
        var formatOK = false
        while offset + 8 <= data.count {
            let id = String(data: data[offset..<offset + 4], encoding: .ascii) ?? ""
            let size = Int(data.loadLE32(at: offset + 4))
            let body = offset + 8
            if id == "fmt " {
                let format = data.loadLE16(at: body)
                let channels = data.loadLE16(at: body + 2)
                let rate = data.loadLE32(at: body + 4)
                let bits = data.loadLE16(at: body + 14)
                guard format == 1, channels == 1, rate == 16_000, bits == 16 else {
                    throw WavError.unsupportedFormat("fmt=\(format) ch=\(channels) rate=\(rate) bits=\(bits)")
                }
                formatOK = true
            } else if id == "data" {
                guard formatOK else { throw WavError.unsupportedFormat("data before fmt") }
                let count = (min(body + size, data.count) - body) / 2
                var samples = [Int16](repeating: 0, count: count)
                _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0, from: body..<body + count * 2) }
                return samples
            }
            offset = body + size + (size & 1)
        }
        throw WavError.noData
    }
}

extension Data {
    fileprivate func loadLE16(at offset: Int) -> UInt16 {
        UInt16(self[startIndex + offset]) | UInt16(self[startIndex + offset + 1]) << 8
    }

    fileprivate func loadLE32(at offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(self[startIndex + offset + $1]) << (8 * UInt32($1)) }
    }
}
