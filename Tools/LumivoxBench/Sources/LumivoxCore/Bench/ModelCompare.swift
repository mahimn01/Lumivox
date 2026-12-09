// Model comparison: runs the app's batch transcription steps (VAD speech segments joined, padded to the
// ASR minimum, one fresh-state decode, then the output filter) with a chosen Parakeet model folder, and
// optionally CTC vocabulary boosting, on every clip. Writes the bench JSON format so score.py can score it,
// plus each token's confidence for the direction-3 study. Read-only apart from the output file.
import FluidAudio
import Foundation

public struct ModelCompareOptions: Sendable {
    public var manifestURL: URL
    public var outputURL: URL
    public var label: String
    /// Folder named like the version's cache folder (".../parakeet-ultra"); nil = the installed model.
    public var modelDirectory: URL?
    public var modelName = "parakeet-ultra"
    /// Text file with one Dictionary term per line; enables CTC boosting when set.
    public var vocabularyURL: URL?
    public var ctcDirectory: URL?
    /// "dictation" = cbw 0, similarity 0.7 (FluidAudio's advice for dictation); "default" = library defaults.
    public var thresholds = "dictation"
    public var repeats = 3

    public init(manifestURL: URL, outputURL: URL, label: String) {
        self.manifestURL = manifestURL
        self.outputURL = outputURL
        self.label = label
    }
}

private struct CompareToken: Codable {
    let token: String
    let confidence: Float
    let start: Double
    let end: Double
}

private struct CompareRun: Codable {
    let id: String
    let set: String
    let duration: Double
    let repeatIndex: Int
    let cold: Bool
    /// Median decode time over the repeats (VAD + ASR + boosting + filter); the same work a batch key-up does.
    let latencyMs: Double
    let path: String
    let hypothesis: String
    let rawHypothesis: String
    let boostMs: Double?
    let boostReplacements: [String]?
    let tokens: [CompareToken]
}

private struct CompareResult: Codable {
    let label: String
    let model: String
    let modelDirectory: String
    let vocabularyTerms: Int
    let thresholds: String
    let repeats: Int
    let loadMs: Double
    let runs: [CompareRun]
}

public enum ModelCompare {
    public static func run(_ options: ModelCompareOptions) async throws {
        let manifest = try JSONDecoder().decode(BenchManifest.self, from: Data(contentsOf: options.manifestURL))
        let base = options.manifestURL.deletingLastPathComponent()
        let version = FluidAudioModelManager.asrVersion(for: options.modelName)
        let directory = options.modelDirectory ?? AsrModels.defaultCacheDirectory(for: version)

        // Step 1: load the model (timed: first load compiles for the ANE and is slow).
        let loadStart = ContinuousClock.now
        let models = try await AsrModels.load(
            from: directory, configuration: nil, version: version, encoderPrecision: .int8)
        let asr = AsrManager(config: .default)
        try await asr.loadModels(models)
        let layers = await asr.decoderLayerCount
        let vad = try await VadManager(config: VadConfig(defaultThreshold: 0.7))
        let loadMs = RecordingFallbackService.ms(ContinuousClock.now - loadStart)

        // Step 2: optional CTC boosting session over the Dictionary terms.
        var boosting: VocabularyBoostingSession?
        var termCount = 0
        if let vocabularyURL = options.vocabularyURL {
            let terms = try String(contentsOf: vocabularyURL, encoding: .utf8)
                .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.map { CustomVocabularyTerm(text: $0) }
            termCount = terms.count
            let ctcModels = try await CtcModels.loadDirect(
                from: options.ctcDirectory ?? CtcModels.defaultCacheDirectory(for: .ctc110m), variant: .ctc110m)
            let thresholds: VocabularyBoostingSession.Thresholds =
                options.thresholds == "dictation" ? .init(cbw: 0, minSimilarity: 0.7) : .default
            boosting = try await VocabularyBoostingSession(
                vocabulary: CustomVocabularyContext(terms: terms), ctcModels: ctcModels, thresholds: thresholds)
        }

        func transcribe(_ speech: [Float]) async throws -> (ASRResult, String, Double?, [String]?) {
            var state = TdtDecoderState.make(decoderLayers: layers)
            let result = try await asr.transcribe(speech, decoderState: &state, language: nil)
            guard let boosting, let timings = result.tokenTimings else { return (result, result.text, nil, nil) }
            let start = ContinuousClock.now
            let output = await boosting.rescore(text: result.text, tokenTimings: timings, audioSamples: speech)
            let ms = RecordingFallbackService.ms(ContinuousClock.now - start)
            let replaced = output?.replacements.filter(\.shouldReplace).map {
                "\($0.originalWord) -> \($0.replacementWord ?? "")"
            }
            return (result, output?.text ?? result.text, ms, replaced ?? [])
        }

        // Warm the ANE before timing anything.
        _ = try await transcribe([Float](repeating: 0, count: 32_000))

        var runs: [CompareRun] = []
        for clip in manifest.clips {
            let url = clip.wav.hasPrefix("/") ? URL(fileURLWithPath: clip.wav) : base.appendingPathComponent(clip.wav)
            let samples = PCMAudioConverter.float32Samples(
                fromPCM16Data: try WavReader.readPCM16Mono16k(url).withUnsafeBufferPointer { Data(buffer: $0) })
            var times: [Double] = []
            var last: (ASRResult?, String, String, Double?, [String]?) = (nil, "", "", nil, nil)
            for _ in 0..<max(1, options.repeats) {
                let start = ContinuousClock.now
                // Same speech audio as FluidAudioTranscriptionService.preparedSpeechAudio.
                var speech = try await vad.segmentSpeechAudio(samples).flatMap { $0 }
                if speech.isEmpty {
                    last = (nil, "", "", nil, nil)
                } else {
                    let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate)
                    if speech.count < minimum { speech += [Float](repeating: 0, count: minimum - speech.count) }
                    let (result, text, boostMs, replaced) = try await transcribe(speech)
                    last = (result, text, TranscriptionOutputFilter.filter(text), boostMs, replaced)
                }
                times.append(RecordingFallbackService.ms(ContinuousClock.now - start))
            }
            let latency = times.sorted()[times.count / 2]
            let tokens = (last.0?.tokenTimings ?? []).map {
                CompareToken(token: $0.token, confidence: $0.confidence, start: $0.startTime, end: $0.endTime)
            }
            runs.append(
                CompareRun(
                    id: clip.id, set: clip.set, duration: clip.duration, repeatIndex: 0, cold: false,
                    latencyMs: latency, path: "batch", hypothesis: last.2, rawHypothesis: last.1, boostMs: last.3,
                    boostReplacements: last.4, tokens: tokens))
            print(String(format: "[compare] %@ %.1fs -> %.1f ms", clip.id, clip.duration, latency))
        }

        let result = CompareResult(
            label: options.label, model: options.modelName, modelDirectory: directory.path,
            vocabularyTerms: termCount, thresholds: options.thresholds, repeats: options.repeats, loadMs: loadMs,
            runs: runs)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(result).write(to: options.outputURL)
        print("[compare] wrote \(options.outputURL.path) (load \(Int(loadMs)) ms)")
    }
}
