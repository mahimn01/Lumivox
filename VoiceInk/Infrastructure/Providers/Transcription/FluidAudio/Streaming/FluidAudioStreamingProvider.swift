import FluidAudio
import Foundation
import os

/// Agreement-based on-device streaming transcription using FluidAudio ASR.
final class FluidAudioStreamingProvider: StreamingTranscriptionProvider {

    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "FluidAudioStreaming")
    private let fluidAudioService: FluidAudioTranscriptionService
    private var eventsContinuation: AsyncStream<StreamingTranscriptionEvent>.Continuation?

    private(set) var transcriptionEvents: AsyncStream<StreamingTranscriptionEvent>
    private let finalTextStream: AsyncStream<String>
    private let finalTextContinuation: AsyncStream<String>.Continuation

    private var audioBuffer: [Float] = []
    private let bufferLock = NSLock()
    private let sampleRate: Double = 16000.0
    // Samples trimmed from buffer front; subtract from absolute indices for buffer-relative access.
    private var trimmedSampleCount: Int = 0

    private var asrManager: AsrManager?
    private var decoderLayerCount: Int = 0
    private var languageHint: Language?
    private let agreementEngine: WordAgreementEngine
    private let config: AgreementConfig

    private var transcriptionTask: Task<Void, Never>?
    private var isTranscribing = false
    private var lastTranscribedSampleCount = 0
    private let confirmationLock = NSLock()
    private var confirmedSegmentCount = 0
    private let minimumConfirmedSegmentsForStreamingFinalization = 3
    private let minimumAudioSamples = ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate)
    private let minNewSamples = ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate)

    // Diagnostics only (StreamingFinalizationDiagnostics); never read by the transcription logic.
    private var pendingFallbackDiagnostics = false
    private var lastFinalDecodeSamples = 0
    private var aheadDecodes = 0
    private var aheadDecodeMsTotal = 0.0
    private var aheadDecodeMsMax = 0.0

    /// Finalizes from the in-memory recording when VAD is on. While it is active the audio buffer is
    /// never trimmed, so it holds the whole recording (the batch path also loads the whole file).
    private var finalizer: StreamingSpeechFinalizer?
    /// Set when streaming VAD fails mid-recording; key-up then uses the batch fallback.
    /// Guarded by `confirmationLock`: `stopDisposition` reads it while the loop may write it.
    private var _finalizerFailed = false
    private var finalizerFailed: Bool {
        get { confirmationLock.withLock { _finalizerFailed } }
        set { confirmationLock.withLock { _finalizerFailed = newValue } }
    }
    /// Hidden kill switch (no UI): set false to restore the agreement-based finish.
    static let inMemoryFinalizationKey = "FluidAudioInMemoryFinalization"
    /// How often VAD catches up while recording (half of one 4096-sample VAD chunk).
    private let vadIntervalSeconds = 0.128

    /// The full final transcript, when `finalizer` produces it.
    var finalizationEvents: AsyncStream<String>? { finalizer == nil ? nil : finalTextStream }

    var stopDisposition: StreamingStopDisposition {
        if finalizer != nil {
            guard finalizerFailed else { return .finalizeStreaming }
            pendingFallbackDiagnostics = true
            return .useBatchFallback
        }
        let disposition: StreamingStopDisposition = confirmationLock.withLock {
            confirmedSegmentCount < minimumConfirmedSegmentsForStreamingFinalization
                ? .useBatchFallback
                : .finalizeStreaming
        }
        if disposition == .useBatchFallback { pendingFallbackDiagnostics = true }
        return disposition
    }

    /// Saved Dictionary words boosted in the final text (empty when vocabulary boosting is off).
    private let boostTerms: [String]

    init(
        fluidAudioService: FluidAudioTranscriptionService, vocabularyTerms: [String] = [],
        config: AgreementConfig = AgreementConfig()
    ) {
        self.fluidAudioService = fluidAudioService
        self.boostTerms = FluidAudioVocabularyBooster.isEnabled ? vocabularyTerms : []
        self.config = config
        self.agreementEngine = WordAgreementEngine(config: config)

        var continuation: AsyncStream<StreamingTranscriptionEvent>.Continuation!
        transcriptionEvents = AsyncStream { continuation = $0 }
        eventsContinuation = continuation
        (finalTextStream, finalTextContinuation) = AsyncStream.makeStream(of: String.self)
    }

    deinit {
        transcriptionTask?.cancel()
        eventsContinuation?.finish()
        finalTextContinuation.finish()
    }

    func connect(model: any TranscriptionModel, language: String?) async throws {
        let version: AsrModelVersion = FluidAudioModelManager.asrVersion(for: model.name)
        let models = try await fluidAudioService.getOrLoadModels(for: version)

        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        self.asrManager = manager
        self.decoderLayerCount = await manager.decoderLayerCount
        self.languageHint = FluidAudioTranscriptionService.languageHint(from: language, model: model)

        agreementEngine.reset()
        audioBuffer = []
        trimmedSampleCount = 0
        lastTranscribedSampleCount = 0
        confirmationLock.withLock {
            confirmedSegmentCount = 0
        }
        finalizerFailed = false
        (aheadDecodes, aheadDecodeMsTotal, aheadDecodeMsMax) = (0, 0, 0)
        if UserDefaults.standard.object(forKey: Self.inMemoryFinalizationKey) as? Bool ?? true,
            let vad = await fluidAudioService.streamingVadManager()
        {
            finalizer = await StreamingSpeechFinalizer(vad: vad)
            // Loads (or downloads) the CTC model and terms while the user speaks, so key-up does not wait.
            if !boostTerms.isEmpty { fluidAudioService.vocabularyBooster.prepareInBackground(terms: boostTerms) }
        }

        startTranscriptionLoop()

        eventsContinuation?.yield(.sessionStarted)
        logger.notice("FluidAudio agreement streaming started for \(model.displayName, privacy: .public)")
    }

    func sendAudioChunk(_ data: Data) async throws {
        let samples = PCMAudioConverter.float32Samples(fromPCM16Data: data)
        bufferLock.withLock {
            audioBuffer.append(contentsOf: samples)
        }
    }

    func commit() async throws {
        let waitStart = Date()
        transcriptionTask?.cancel()
        await transcriptionTask?.value
        transcriptionTask = nil
        var stats = finalizationStatsSnapshot()
        stats.inFlightWaitMs = Date().timeIntervalSince(waitStart) * 1000

        if let finalizer {
            // Errors propagate so the session falls back to batch transcription of the saved file.
            if finalizerFailed {
                pendingFallbackDiagnostics = true
                throw ASRError.processingFailed("Streaming finalizer failed during recording")
            }
            let decodeStart = Date()
            lastFinalDecodeSamples = 0
            let (total, tail) = bufferLock.withLock { () -> (Int, ArraySlice<Float>) in
                let start = min(audioBuffer.count, max(0, finalizer.processedSamples - trimmedSampleCount))
                return (trimmedSampleCount + audioBuffer.count, ArraySlice(audioBuffer[start...]))
            }
            let result: StreamingSpeechFinalizer.Final
            do {
                result = try await finalizer.finalText(
                    totalSamples: total, tail: tail, recording: recordedAudio, decode: decodeSpeech)
            } catch {
                pendingFallbackDiagnostics = true
                throw error
            }
            var text = result.text
            if !boostTerms.isEmpty {
                let boostStart = Date()
                text = await fluidAudioService.vocabularyBooster.rescore(
                    text: text, tokens: result.tokens, speech: result.speech, terms: boostTerms)
                stats.vocabularyBoostMs = Date().timeIntervalSince(boostStart) * 1000
            }
            stats.finalDecodeMs = Date().timeIntervalSince(decodeStart) * 1000
            stats.finalDecodeSamples = lastFinalDecodeSamples
            stats.finish = result.finish.rawValue
            stats.aheadDecodes = aheadDecodes
            stats.aheadDecodeMsTotal = aheadDecodeMsTotal
            stats.aheadDecodeMsMax = aheadDecodeMsMax
            stats.tailSeconds = 0
            StreamingFinalizationDiagnostics.record(stats)
            finalTextContinuation.yield(text)
            return
        }

        // Run a clean final ASR pass on the unconfirmed audio portion.
        let decodeStart = Date()
        lastFinalDecodeSamples = 0
        let remainingText = await transcribeRemainingAudio() ?? ""
        stats.finalDecodeMs = Date().timeIntervalSince(decodeStart) * 1000
        stats.finalDecodeSamples = lastFinalDecodeSamples
        StreamingFinalizationDiagnostics.record(stats)
        eventsContinuation?.yield(.committed(text: remainingText))
    }

    func disconnect() async {
        let waitStart = Date()
        transcriptionTask?.cancel()
        await transcriptionTask?.value
        transcriptionTask = nil
        if pendingFallbackDiagnostics {
            pendingFallbackDiagnostics = false
            var stats = finalizationStatsSnapshot()
            stats.usedBatchFallback = true
            stats.inFlightWaitMs = Date().timeIntervalSince(waitStart) * 1000
            StreamingFinalizationDiagnostics.record(stats)
        }

        finalizer = nil
        await asrManager?.cleanup()
        asrManager = nil
        decoderLayerCount = 0
        languageHint = nil

        bufferLock.withLock {
            audioBuffer = []
            trimmedSampleCount = 0
        }
        agreementEngine.reset()

        eventsContinuation?.finish()
        logger.notice("FluidAudio agreement streaming disconnected")
    }

    // MARK: - Private

    private func finalizationStatsSnapshot() -> StreamingFinalizationStats {
        let bufferedSamples = bufferLock.withLock { trimmedSampleCount + audioBuffer.count }
        let seekTime =
            agreementEngine.hypothesisStartTime > 0
            ? agreementEngine.hypothesisStartTime
            : agreementEngine.confirmedEndTime
        var stats = StreamingFinalizationStats()
        stats.confirmedSegments = confirmationLock.withLock { confirmedSegmentCount }
        stats.bufferedSeconds = Double(bufferedSamples) / sampleRate
        stats.tailSeconds = max(0, stats.bufferedSeconds - seekTime)
        return stats
    }

    private func startTranscriptionLoop() {
        transcriptionTask = Task { [weak self] in
            var lastPass = ContinuousClock.now
            while !Task.isCancelled {
                let usesFinalizer = self?.finalizer != nil
                let interval = self?.config.transcribeIntervalSeconds ?? 1.0
                do {
                    try await Task.sleep(
                        nanoseconds: UInt64((usesFinalizer ? (self?.vadIntervalSeconds ?? 0.128) : interval) * 1_000_000_000))
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                if usesFinalizer {
                    await self?.advanceFinalizer()
                    guard ContinuousClock.now - lastPass >= .seconds(interval) else { continue }
                }
                lastPass = .now
                await self?.runTranscriptionPass()
            }
        }
    }

    /// Runs VAD on new audio and, when speech pauses or runs on, decodes the speech so far ahead of key-up.
    private func advanceFinalizer() async {
        guard let finalizer, !finalizerFailed else { return }
        let newAudio = bufferLock.withLock { () -> ArraySlice<Float> in
            let start = min(audioBuffer.count, max(0, finalizer.processedSamples - trimmedSampleCount))
            return ArraySlice(audioBuffer[start...])
        }
        do {
            try await finalizer.analyze(newAudio)
            guard !Task.isCancelled, let reason = finalizer.dueSpeculation else { return }
            let started = Date()
            defer {
                let ms = Date().timeIntervalSince(started) * 1000
                aheadDecodes += 1
                aheadDecodeMsTotal += ms
                aheadDecodeMsMax = max(aheadDecodeMsMax, ms)
            }
            switch reason {
            case .pause where !finalizer.hasSpliceBase:
                // Key-up cancels this loop. On a short recording a decode made at a pause is usually the
                // final text, so it runs in its own task that the cancel does not reach, and commit() waits
                // for it. On longer ones a key-up mid-decode is cheaper as a splice, so the cancel applies.
                let speculation = Task {
                    try await finalizer.speculate(recording: recordedAudio, decode: decodeSpeech)
                }
                try await speculation.value
            case .pause, .periodic:
                try await finalizer.speculate(recording: recordedAudio, decode: decodeSpeech)
            }
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled { return }
            logger.error("Streaming finalizer failed; key-up will use batch transcription: \(error, privacy: .public)")
            finalizerFailed = true
        }
    }

    /// Samples of the recording in an absolute range (clamped to what is buffered).
    private func recordedAudio(_ range: Range<Int>) -> [Float] {
        bufferLock.withLock {
            let lower = min(audioBuffer.count, max(0, range.lowerBound - trimmedSampleCount))
            let upper = min(audioBuffer.count, max(lower, range.upperBound - trimmedSampleCount))
            return Array(audioBuffer[lower..<upper])
        }
    }

    /// Decodes joined speech the way the batch path does (fresh decoder state, no extra padding).
    private func decodeSpeech(
        _ speech: [Float], reuse: BatchWindowReuseContext?
    ) async throws -> StreamingSpeechFinalizer.Decoded {
        guard !speech.isEmpty else { return .init(text: "", tokens: []) }
        guard let asrManager else { throw ASRError.notInitialized }
        lastFinalDecodeSamples = speech.count
        var state = TdtDecoderState.make(decoderLayers: decoderLayerCount)
        let result = try await asrManager.transcribe(speech, decoderState: &state, language: languageHint, reuse: reuse)
        return .init(text: result.text, tokens: result.tokenTimings ?? [])
    }

    private func runTranscriptionPass() async {
        guard !isTranscribing else { return }
        guard let asrManager else { return }

        let absoluteSampleCount = bufferLock.withLock {
            trimmedSampleCount + audioBuffer.count
        }

        guard absoluteSampleCount - lastTranscribedSampleCount >= minNewSamples else { return }
        guard absoluteSampleCount >= minimumAudioSamples else { return }
        // Nothing new was said since the last pass, so the preview would not change.
        if let finalizer, !finalizer.hasSpeech(after: lastTranscribedSampleCount) { return }

        isTranscribing = true
        defer { isTranscribing = false }

        // Seek to the start of the first unconfirmed word so it isn't clipped.
        let seekTime =
            agreementEngine.hypothesisStartTime > 0
            ? agreementEngine.hypothesisStartTime
            : agreementEngine.confirmedEndTime
        let seekSample = max(0, Int(seekTime * sampleRate))

        guard let audioSlice = bufferLock.withLock({ () -> [Float]? in
            let bufferRelativeSeek = max(0, seekSample - trimmedSampleCount)
            let sliceEnd = audioBuffer.count
            guard bufferRelativeSeek < sliceEnd else {
                return nil
            }
            return Array(audioBuffer[bufferRelativeSeek..<sliceEnd])
        }) else {
            return
        }

        guard audioSlice.count >= minimumAudioSamples else { return }

        do {
            let segments = try await fluidAudioService.detectedSpeechSegments(in: audioSlice)
                ?? [VadSegment(startTime: 0, endTime: Double(audioSlice.count) / sampleRate)]
            guard !segments.isEmpty else {
                lastTranscribedSampleCount = absoluteSampleCount
                return
            }

            var words: [TimedWord] = []
            var textParts: [String] = []
            var passConfidence: Float = 1.0
            var hasUntimedText = false
            for segment in segments {
                try Task.checkCancellation()
                let start = max(0, min(segment.startSample(sampleRate: VadManager.sampleRate), audioSlice.count))
                let end = max(start, min(segment.endSample(sampleRate: VadManager.sampleRate), audioSlice.count))
                guard start < end else { continue }

                var speechAudio = Array(audioSlice[start..<end])
                // Decoder padding is synthetic; recorded silence outside speech segments is excluded.
                speechAudio += [Float](repeating: 0, count: 16_000)
                var state = TdtDecoderState.make(decoderLayers: decoderLayerCount)
                let result = try await asrManager.transcribe(
                    speechAudio,
                    decoderState: &state,
                    language: languageHint
                )
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { textParts.append(text) }
                passConfidence = min(passConfidence, result.confidence)
                if let tokenTimings = result.tokenTimings, !tokenTimings.isEmpty {
                    // VAD removes gaps from ASR input, while agreement uses the recording's timeline.
                    let timeOffset = Double(seekSample + start) / sampleRate
                    words += WordAgreementEngine.mergeTokensToWords(tokenTimings, timeOffset: timeOffset)
                } else if !text.isEmpty {
                    hasUntimedText = true
                }
            }
            lastTranscribedSampleCount = absoluteSampleCount

            guard !words.isEmpty, !hasUntimedText else {
                if !textParts.isEmpty {
                    eventsContinuation?.yield(.partial(text: textParts.joined(separator: " ")))
                }
                return
            }

            let agreementResult = agreementEngine.processTranscriptionResult(
                words: words, resultConfidence: passConfidence)

            if !agreementResult.newlyConfirmedText.isEmpty {
                let confirmedText = agreementResult.newlyConfirmedText.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                if !confirmedText.isEmpty {
                    confirmationLock.withLock {
                        confirmedSegmentCount += 1
                    }
                    eventsContinuation?.yield(.committed(text: confirmedText))
                }
            }
            if !agreementResult.fullText.isEmpty {
                eventsContinuation?.yield(.partial(text: agreementResult.fullText))
            }

            // Trim audio up to the hypothesis start point, keeping unconfirmed audio intact.
            // The finalizer needs the whole recording, so nothing is trimmed while it is active.
            let newHypothesisStartTime = agreementEngine.hypothesisStartTime
            if newHypothesisStartTime > 0, finalizer == nil {
                let safeTrimPoint = max(0, Int(newHypothesisStartTime * sampleRate))
                let samplesToTrim = safeTrimPoint - trimmedSampleCount
                if samplesToTrim > 0 {
                    bufferLock.withLock {
                        let actualTrim = min(samplesToTrim, audioBuffer.count)
                        audioBuffer.removeFirst(actualTrim)
                        trimmedSampleCount += actualTrim
                    }
                }
            }

        } catch {
            logger.error("Transcription pass failed: \(error, privacy: .public)")
            eventsContinuation?.yield(.error(error))
        }
    }

    // Final transcription of audio after the last confirmed word.
    private func transcribeRemainingAudio() async -> String? {
        guard let asrManager else { return nil }

        let seekTime =
            agreementEngine.hypothesisStartTime > 0
            ? agreementEngine.hypothesisStartTime
            : agreementEngine.confirmedEndTime
        let seekSample = max(0, Int(seekTime * sampleRate))

        guard let samples = bufferLock.withLock({ () -> [Float]? in
            let bufferRelativeSeek = max(0, seekSample - trimmedSampleCount)
            guard bufferRelativeSeek < audioBuffer.count else {
                return nil
            }
            return Array(audioBuffer[bufferRelativeSeek...])
        }) else {
            return nil
        }

        do {
            var speechAudio = try await fluidAudioService.preparedSpeechAudio(in: samples)
            guard !speechAudio.isEmpty else { return nil }
            // Keep short spoken tails and final punctuation with decoder padding.
            speechAudio += [Float](repeating: 0, count: 16_000)
            lastFinalDecodeSamples = speechAudio.count
            var state = TdtDecoderState.make(decoderLayers: decoderLayerCount)
            let result = try await asrManager.transcribe(
                speechAudio,
                decoderState: &state,
                language: languageHint
            )
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return text
        } catch {
            logger.error("Final transcription failed: \(error, privacy: .public)")
            return nil
        }
    }

}
