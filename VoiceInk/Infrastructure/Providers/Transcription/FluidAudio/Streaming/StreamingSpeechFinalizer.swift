import FluidAudio
import Foundation

/// Builds the final transcript of a FluidAudio streaming recording from audio already in memory.
///
/// The input it decodes is the batch path's input: VAD runs over the recording from sample 0 in the
/// same 4096-sample chunks with chained state, and the detected speech segments are joined.
/// While recording, the speech so far is decoded ahead of time when speech pauses and every few seconds
/// of continuous speech. At key-up:
/// - only silence since the last such decode: its text is the final text (no ASR at key-up);
/// - otherwise, when the speech is longer than one 15 s encoder window: words up to about 1 s before the
///   end of that decode are kept and only the last 8 s or more is decoded; the two are joined where the
///   join word and the two before it read the same in both decodes;
/// - otherwise (up to 15 s of speech, or the join cannot be confirmed): all of the speech is decoded
///   once, which gives exactly the batch path's text.
///
/// Not thread-safe: the provider calls it from its transcription loop, and from `commit()` only after
/// that loop has finished.
final class StreamingSpeechFinalizer {
    struct Decoded {
        let text: String
        let tokens: [TokenTiming]
    }

    typealias Decode = (_ speech: [Float], _ reuse: BatchWindowReuseContext?) async throws -> Decoded

    enum Finish: String {
        case empty, reused, spliced, decoded
    }

    /// The final text, its tokens and the joined speech those token times refer to (for vocabulary boosting).
    struct Final {
        let text: String
        let finish: Finish
        let tokens: [TokenTiming]
        let speech: [Float]
    }

    private struct Speculation {
        let segments: [VadSegment]
        let lastSpeechChunk: Int
        /// VAD chunks analysed when this decode was made.
        let analyzedChunks: Int
        let decoded: Decoded
    }

    private let vad: VadManager
    private let segmentation = VadSegmentationConfig.default
    private let threshold: Float
    private let negativeThreshold: Float
    private let reuse = BatchWindowReuseContext()
    private var streamState = VadStreamState.initial()
    private var results: [VadResult] = []
    private var lastSpeechChunk = -1
    private var speculation: Speculation?
    private var speculatedThroughChunk = -1

    private static let chunkSize = VadManager.chunkSize
    private static let rate = VadManager.sampleRate
    /// Speech chunks (256 ms each) after which continuous speech is decoded again ahead of key-up.
    private static let respeculateChunks = 8
    /// Speech up to one encoder window (15 s) is always decoded whole: the window's fixed cost makes a
    /// tail decode cost about the same, and a whole decode gives exactly the batch text.
    private static let minimumSpliceSeconds = ASRConstants.maxDurationSeconds
    /// The key-up decode covers at least this much of the end of the speech. Shorter tails (about 4 s)
    /// sometimes ended in an extra word ("…cause and") that the batch decode did not produce.
    private static let tailSeconds = 8.0
    /// Words this close to the end of the ahead-of-time decode had little right context, so they are redone.
    private static let rightGuardSeconds = 1.0
    private static let leftContextSeconds = 1.5
    /// Words that must read the same in both decodes at the join (the join word and the ones before it).
    private static let joinWords = 3
    /// How far apart the two decodes may place the join word.
    private static let joinSearchSeconds = 0.6

    init(vad: VadManager) async {
        self.vad = vad
        let base = await vad.currentConfig.defaultThreshold
        threshold = base
        negativeThreshold = segmentation.effectiveNegativeThreshold(baseThreshold: base)
    }

    /// Samples covered by completed VAD chunks.
    var processedSamples: Int { results.count * Self.chunkSize }

    /// True when VAD has heard speech since `sample` (absolute recording position).
    func hasSpeech(after sample: Int) -> Bool {
        lastSpeechChunk >= 0 && (lastSpeechChunk + 1) * Self.chunkSize > sample
    }

    /// Runs VAD on newly completed 4096-sample chunks. `newAudio` starts at `processedSamples`.
    func analyze(_ newAudio: ArraySlice<Float>) async throws {
        var start = newAudio.startIndex
        while newAudio.endIndex - start >= Self.chunkSize {
            let chunk = Array(newAudio[start..<start + Self.chunkSize])
            try await append(chunk)
            start += Self.chunkSize
        }
    }

    enum SpeculationReason {
        /// Speech just paused: this decode is likely the final text.
        case pause
        /// Speech has run on for a few seconds: this decode is a base for a short decode at key-up.
        case periodic
    }

    /// Whether the speech so far should be decoded ahead of key-up now, and why.
    var dueSpeculation: SpeculationReason? {
        guard let last = results.last, lastSpeechChunk > speculatedThroughChunk else { return nil }
        if last.probability < negativeThreshold { return .pause }
        return lastSpeechChunk - max(0, speculatedThroughChunk) >= Self.respeculateChunks ? .periodic : nil
    }

    /// True when key-up can splice onto the last ahead-of-time decode instead of decoding all speech.
    var hasSpliceBase: Bool {
        guard let speculation else { return false }
        return Double(Self.speechLength(speculation.segments)) / Double(Self.rate) >= Self.minimumSpliceSeconds
    }

    /// Decodes the speech so far (see `dueSpeculation`).
    func speculate(recording: (Range<Int>) -> [Float], decode: Decode) async throws {
        let segments = await vad.segmentSpeech(from: results, totalSamples: processedSamples, config: segmentation)
        let decoded = try await decode(Self.speechAudio(segments, recording: recording), reuse)
        speculation = Speculation(
            segments: segments, lastSpeechChunk: lastSpeechChunk, analyzedChunks: results.count, decoded: decoded)
        speculatedThroughChunk = lastSpeechChunk
    }

    /// The final transcript for a recording of `totalSamples` samples.
    /// `tail` holds the samples after `processedSamples` (less than one VAD chunk once the loop has caught up).
    func finalText(
        totalSamples: Int, tail: ArraySlice<Float>, recording: (Range<Int>) -> [Float], decode: Decode
    ) async throws -> Final {
        try await analyze(tail)
        var finalResults = results
        let remaining = totalSamples - processedSamples
        if remaining > 0 {
            // Same handling as the batch path for the last partial chunk (VadManager pads it internally).
            let partial = Array(tail.suffix(remaining))
            let result = try await vad.processStreamingChunk(partial, state: streamState, config: segmentation)
            finalResults.append(
                VadResult(
                    probability: result.probability, isVoiceActive: result.probability >= threshold,
                    processingTime: 0, outputState: result.state.modelState))
        }
        let finalSpeechChunk = finalResults.lastIndex { $0.probability >= threshold } ?? -1
        let segments = await vad.segmentSpeech(from: finalResults, totalSamples: totalSamples, config: segmentation)
        guard !segments.isEmpty else { return Final(text: "", finish: .empty, tokens: [], speech: []) }

        // A reused decode's segments match these up to the last one's end, so its token times start at the
        // same point of this speech (words past a shorter final end are simply not boosted).
        let speech = Self.speechAudio(segments, recording: recording)
        if let speculation, finalSpeechChunk <= speculation.lastSpeechChunk,
            Self.differOnlyInLastEnd(speculation.segments, segments),
            let specEnd = speculation.segments.last?.endSample(sampleRate: Self.rate),
            let finalEnd = segments.last?.endSample(sampleRate: Self.rate),
            // A later end is fine only for a decode made at a pause when everything after it is silence to
            // the VAD (below the threshold that ends speech), so the decode saw all the speech.
            finalEnd <= specEnd
                || (finalResults[speculation.analyzedChunks - 1].probability < negativeThreshold
                    && finalResults.dropFirst(speculation.analyzedChunks).allSatisfy {
                        $0.probability < negativeThreshold
                    })
        {
            return Final(
                text: speculation.decoded.text, finish: .reused, tokens: speculation.decoded.tokens, speech: speech)
        }
        if let speculation, let spliced = try await splice(speculation, finalSegments: segments, speech: speech, decode) {
            return Final(text: spliced.text, finish: .spliced, tokens: spliced.tokens, speech: speech)
        }
        let decoded = try await decode(speech, reuse)
        return Final(text: decoded.text, finish: .decoded, tokens: decoded.tokens, speech: speech)
    }

    /// Keeps the ahead-of-time decode's words that had enough right context and decodes only the rest.
    /// Nil when the speech is short or the two decodes do not agree on the words at the join.
    private func splice(
        _ speculation: Speculation, finalSegments: [VadSegment], speech: [Float], _ decode: Decode
    ) async throws -> Decoded? {
        let speechSamples = min(Self.speechLength(finalSegments), speech.count)
        guard Double(speechSamples) / Double(Self.rate) >= Self.minimumSpliceSeconds else { return nil }

        // Where the join may go: the joined speech of both is identical up to `shared` samples.
        let shared = Self.sharedPrefixSamples(speculation.segments, finalSegments)
        let limit = Double(shared) / Double(Self.rate) - Self.rightGuardSeconds
        let kept = speculation.decoded.tokens
        let keptWords = Self.words(kept)
        guard let join = keptWords.lastIndex(where: { kept[$0.start].startTime <= limit }),
            join >= Self.joinWords - 1
        else { return nil }
        let joinTime = kept[keptWords[join].start].startTime
        let speechSeconds = Double(speechSamples) / Double(Self.rate)
        let tailStart = Int(
            (min(joinTime - Self.leftContextSeconds, speechSeconds - Self.tailSeconds)) * Double(Self.rate))
        guard tailStart > 0, tailStart < speechSamples else { return nil }

        // Decode the last 8 s of speech, or from 1.5 s before the join if that starts earlier.
        var tailAudio = Array(speech[tailStart..<speechSamples])
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate)
        if tailAudio.count < minimum { tailAudio += [Float](repeating: 0, count: minimum - tailAudio.count) }
        let fresh = try await decode(tailAudio, nil).tokens
        let offset = Double(tailStart) / Double(Self.rate)
        let freshWords = Self.words(fresh)

        // The join word and the two before it must read the same in both decodes. Timestamps of the two
        // decodes drift by a few hundred ms on long recordings, so time only narrows the search.
        let keptRun = keptWords[(join - Self.joinWords + 1)...join].map(\.text)
        let keptEdge = keptWords[(join - 1)...join].map(\.raw)
        guard !keptRun.contains(""),
            let match = freshWords.indices.filter({ index in
                index >= Self.joinWords - 1
                    && abs(fresh[freshWords[index].start].startTime + offset - joinTime) <= Self.joinSearchSeconds
                    && freshWords[(index - Self.joinWords + 1)...index].map(\.text) == keptRun
                    && freshWords[(index - 1)...index].map(\.raw) == keptEdge
            }).min(by: {
                abs(fresh[freshWords[$0].start].startTime + offset - joinTime)
                    < abs(fresh[freshWords[$1].start].startTime + offset - joinTime)
            })
        else { return nil }

        // Fresh token times are moved from the tail's time base to the joined speech's.
        let shifted = fresh[freshWords[match].start...].map {
            TokenTiming(
                token: $0.token, tokenId: $0.tokenId, startTime: $0.startTime + offset,
                endTime: $0.endTime + offset, confidence: $0.confidence)
        }
        let tokens = Array(kept[..<keptWords[join].start]) + shifted
        return Decoded(text: tokens.map(\.token).joined().trimmingCharacters(in: .whitespaces), tokens: tokens)
    }

    /// Words as (first token index, lowercased letters and digits, text as written); a leading space
    /// starts a word.
    private static func words(_ tokens: [TokenTiming]) -> [(start: Int, text: String, raw: String)] {
        let starts = tokens.indices.filter { $0 == 0 || tokens[$0].token.hasPrefix(" ") }
        return starts.enumerated().map { position, start in
            let end = position + 1 < starts.count ? starts[position + 1] : tokens.count
            let raw = tokens[start..<end].map(\.token).joined().trimmingCharacters(in: .whitespaces)
            return (start, String(raw.lowercased().filter { $0.isLetter || $0.isNumber }), raw)
        }
    }

    private func append(_ chunk: [Float]) async throws {
        let result = try await vad.processStreamingChunk(chunk, state: streamState, config: segmentation)
        streamState = result.state
        results.append(
            VadResult(
                probability: result.probability, isVoiceActive: result.probability >= threshold, processingTime: 0,
                outputState: result.state.modelState))
        if result.probability >= threshold { lastSpeechChunk = results.count - 1 }
    }

    private static func speechLength(_ segments: [VadSegment]) -> Int {
        segments.reduce(0) { $0 + max(0, $1.endSample(sampleRate: rate) - $1.startSample(sampleRate: rate)) }
    }

    /// Length of the joined speech that two segment lists share from the start.
    private static func sharedPrefixSamples(_ a: [VadSegment], _ b: [VadSegment]) -> Int {
        var shared = 0
        for (x, y) in zip(a, b) {
            let (xs, xe) = (x.startSample(sampleRate: rate), x.endSample(sampleRate: rate))
            let (ys, ye) = (y.startSample(sampleRate: rate), y.endSample(sampleRate: rate))
            guard xs == ys else { break }
            shared += max(0, min(xe, ye) - xs)
            guard xe == ye else { break }
        }
        return shared
    }

    /// Same segments, except the last one may end elsewhere (`finalText` checks what that end covers).
    private static func differOnlyInLastEnd(_ a: [VadSegment], _ b: [VadSegment]) -> Bool {
        guard a.count == b.count, let lastA = a.last, let lastB = b.last else { return false }
        for (x, y) in zip(a.dropLast(), b.dropLast())
        where x.startSample(sampleRate: rate) != y.startSample(sampleRate: rate)
            || x.endSample(sampleRate: rate) != y.endSample(sampleRate: rate)
        {
            return false
        }
        return lastA.startSample(sampleRate: rate) == lastB.startSample(sampleRate: rate)
    }

    /// Joined speech, padded to the ASR minimum: the same audio `preparedSpeechAudio(in:)` builds.
    private static func speechAudio(_ segments: [VadSegment], recording: (Range<Int>) -> [Float]) -> [Float] {
        var speech: [Float] = []
        for segment in segments {
            let start = segment.startSample(sampleRate: rate)
            let end = segment.endSample(sampleRate: rate)
            if end > start { speech += recording(start..<end) }
        }
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate)
        if !speech.isEmpty, speech.count < minimum {
            speech += [Float](repeating: 0, count: minimum - speech.count)
        }
        return speech
    }
}
