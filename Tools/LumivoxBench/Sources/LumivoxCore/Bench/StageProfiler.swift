// Dev-only: times each stage of the key-up work (file read + resample, VAD, encoder + decoder) on
// clips, so the incremental-finish design targets the stages that actually cost time. Read-only.
import FluidAudio
import Foundation

public enum StageProfiler {
    public static func run(manifestURL: URL, ids: [String], modelName: String) async throws {
        let manifest = try JSONDecoder().decode(BenchManifest.self, from: Data(contentsOf: manifestURL))
        let base = manifestURL.deletingLastPathComponent()
        let version = FluidAudioModelManager.asrVersion(for: modelName)
        let models = try await AsrModels.load(
            from: AsrModels.defaultCacheDirectory(for: version), configuration: nil, version: version,
            encoderPrecision: .int8)
        let asr = AsrManager(config: .default)
        try await asr.loadModels(models)
        let layers = await asr.decoderLayerCount
        let vad = try await VadManager(config: VadConfig(defaultThreshold: 0.7))
        let converter = AudioConverter()

        func time<T>(_ body: () async throws -> T) async rethrows -> (T, Double) {
            let start = ContinuousClock.now
            let value = try await body()
            return (value, RecordingFallbackService.ms(ContinuousClock.now - start))
        }
        func decode(_ samples: [Float]) async throws -> (ASRResult, Double) {
            var state = TdtDecoderState.make(decoderLayers: layers)
            let start = ContinuousClock.now
            let result = try await asr.transcribe(samples, decoderState: &state, language: nil)
            return (result, RecordingFallbackService.ms(ContinuousClock.now - start))
        }
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }

        // Warm everything once.
        _ = try await decode([Float](repeating: 0, count: 32_000))
        print("id dur | resample vadFull vadChunkAvg | asrSpeech(tokens) asr1sZeros asrTail3s+pad asr14s")
        for clip in manifest.clips where ids.contains(clip.id) {
            let url = base.appendingPathComponent(clip.wav)
            var resampleMs: [Double] = [], vadMs: [Double] = [], asrMs: [Double] = []
            var zerosMs: [Double] = [], tailMs: [Double] = [], fullWindowMs: [Double] = []
            var tokens = 0
            var chunkAvg = 0.0
            for _ in 0..<5 {
                let (samples, t1) = try await time { try converter.resampleAudioFile(url) }
                resampleMs.append(t1)
                let (speechParts, t2) = try await time { try await vad.segmentSpeechAudio(samples) }
                vadMs.append(t2)
                let speech = speechParts.flatMap { $0 }
                let (result, t3) = try await decode(speech.isEmpty ? [Float](repeating: 0, count: 16_000) : speech)
                asrMs.append(t3)
                tokens = result.tokenTimings?.count ?? 0
                zerosMs.append(try await decode([Float](repeating: 0, count: 16_000)).1)
                let tail = Array(speech.suffix(48_000)) + [Float](repeating: 0, count: 16_000)
                tailMs.append(try await decode(tail).1)
                let window = Array(samples.prefix(224_000))
                fullWindowMs.append(try await decode(window).1)
                // Streaming VAD per 4096-sample chunk (what an incremental VAD pays per 256 ms of audio).
                var state = VadStreamState.initial()
                let chunks = stride(from: 0, to: samples.count, by: 4096).map {
                    Array(samples[$0..<min($0 + 4096, samples.count)])
                }
                let (_, t4) = try await time {
                    for chunk in chunks { state = try await vad.processStreamingChunk(chunk, state: state).state }
                }
                chunkAvg = t4 / Double(max(1, chunks.count))
            }
            print(
                String(
                    format: "%@ %.1fs | %.1f %.1f %.2f | %.1f(%d) %.1f %.1f %.1f", clip.id, clip.duration,
                    median(resampleMs), median(vadMs), chunkAvg, median(asrMs), tokens, median(zerosMs),
                    median(tailMs), median(fullWindowMs)))
        }
    }
}

extension StageProfiler {
    /// Seconds between the last VAD speech chunk and the end of each clip (how long the key is held after
    /// speech ends). Prints numbers only, so it is safe on Mahimn's own recordings.
    public static func trailingSilence(manifestURL: URL) async throws {
        let manifest = try JSONDecoder().decode(BenchManifest.self, from: Data(contentsOf: manifestURL))
        let base = manifestURL.deletingLastPathComponent()
        let vad = try await VadManager(config: VadConfig(defaultThreshold: 0.7))
        var tails: [Double] = []
        for clip in manifest.clips {
            let url = clip.wav.hasPrefix("/") ? URL(fileURLWithPath: clip.wav) : base.appendingPathComponent(clip.wav)
            let samples = PCMAudioConverter.float32Samples(
                fromPCM16Data: try WavReader.readPCM16Mono16k(url).withUnsafeBufferPointer { Data(buffer: $0) })
            let results = try await vad.process(samples)
            guard let last = results.lastIndex(where: { $0.probability >= 0.7 }) else {
                print(String(format: "%@ %.1fs no speech", clip.id, clip.duration))
                continue
            }
            let tail = Double(samples.count - (last + 1) * VadManager.chunkSize) / 16_000
            tails.append(max(0, tail))
            print(String(format: "%@ %.1fs trailing %.2fs", clip.id, clip.duration, max(0, tail)))
        }
        let sorted = tails.sorted()
        if !sorted.isEmpty {
            print(
                String(
                    format: "trailing non-speech: n=%d min %.2f p25 %.2f p50 %.2f p75 %.2f max %.2f s", sorted.count,
                    sorted[0], sorted[sorted.count / 4], sorted[sorted.count / 2], sorted[sorted.count * 3 / 4],
                    sorted[sorted.count - 1]))
        }
    }
}
