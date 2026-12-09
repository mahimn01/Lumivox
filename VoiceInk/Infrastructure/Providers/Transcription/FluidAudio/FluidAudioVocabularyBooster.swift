import FluidAudio
import Foundation
import os.log

/// Re-checks a Parakeet transcript against the user's saved Dictionary words with FluidAudio's small CTC
/// model (parakeet-ctc-110m, about 100 MB, downloaded from Hugging Face the first time it is needed).
/// A word is replaced only where the CTC model hears a Dictionary spelling ("tail scale" -> "Tailscale").
///
/// It never delays or breaks a transcription: until the model and the terms are loaded, the text comes
/// back unchanged and they load in the background (recording start prepares them, so key-up finds them
/// ready); a failed rescore also returns the text unchanged.
actor FluidAudioVocabularyBooster {
    /// Settings toggle (Advanced model settings).
    static let enabledKey = "FluidAudioVocabularyBoost"

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    private let modelDirectory: URL?
    private var models: CtcModels?
    private var modelTask: Task<CtcModels, Error>?
    private var session: (terms: [String], session: VocabularyBoostingSession)?
    private var sessionTask: (terms: [String], task: Task<VocabularyBoostingSession, Error>)?
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "FluidAudioVocabularyBooster")

    /// `modelDirectory` nil = FluidAudio's default model folder, next to the app's other FluidAudio models.
    init(modelDirectory: URL? = nil) {
        self.modelDirectory = modelDirectory
    }

    /// After a failed load (e.g. offline), background loads wait this long before trying again.
    private static let retryAfterFailure: TimeInterval = 300
    private var lastFailure: Date?

    /// Loads the CTC model (downloading it once if missing) and the session for `terms`; waits for both.
    func prepare(terms: [String]) async throws {
        _ = try await readySession(for: terms)
    }

    /// True when `rescore` would run for `terms` now.
    func isReady(for terms: [String]) -> Bool {
        session?.terms == terms
    }

    /// Starts `prepare` without waiting.
    nonisolated func prepareInBackground(terms: [String]) {
        guard !terms.isEmpty else { return }
        Task { await self.prepareUnlessRecentlyFailed(terms: terms) }
    }

    private func prepareUnlessRecentlyFailed(terms: [String]) async {
        if let lastFailure, Date().timeIntervalSince(lastFailure) < Self.retryAfterFailure { return }
        do {
            try await prepare(terms: terms)
        } catch {
            lastFailure = Date()
            logger.error("Vocabulary boosting unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// `text` with Dictionary words boosted, or unchanged when nothing matched or the session is not ready.
    /// `tokens` must be the decode of `speech` (same time base).
    func rescore(text: String, tokens: [TokenTiming], speech: [Float], terms: [String]) async -> String {
        guard !terms.isEmpty, !tokens.isEmpty, !speech.isEmpty else { return text }
        guard let current = session, current.terms == terms else {
            prepareInBackground(terms: terms)
            return text
        }
        let output = await current.session.rescore(text: text, tokenTimings: tokens, audioSamples: speech)
        return output?.text ?? text
    }

    private func readySession(for terms: [String]) async throws -> VocabularyBoostingSession {
        if let session, session.terms == terms { return session.session }
        if let sessionTask, sessionTask.terms == terms { return try await sessionTask.task.value }

        // Library-default thresholds: on the jargon set they fixed 38 of 39 Dictionary terms (stricter
        // dictation thresholds: 34) with no change on LibriSpeech.
        let task = Task { () -> VocabularyBoostingSession in
            let models = try await self.loadedModels()
            return try await VocabularyBoostingSession(
                vocabulary: CustomVocabularyContext(terms: terms.map { CustomVocabularyTerm(text: $0) }),
                ctcModels: models, thresholds: .default)
        }
        sessionTask = (terms, task)
        do {
            let built = try await task.value
            if sessionTask?.terms == terms {
                session = (terms, built)
                sessionTask = nil
            }
            return built
        } catch {
            if sessionTask?.terms == terms { sessionTask = nil }
            throw error
        }
    }

    private func loadedModels() async throws -> CtcModels {
        if let models { return models }
        if let modelTask { return try await modelTask.value }
        let directory = modelDirectory ?? CtcModels.defaultCacheDirectory(for: .ctc110m)
        let task = Task { try await CtcModels.downloadAndLoad(to: directory, variant: .ctc110m) }
        modelTask = task
        do {
            let loaded = try await task.value
            models = loaded
            modelTask = nil
            return loaded
        } catch {
            modelTask = nil
            throw error
        }
    }
}
