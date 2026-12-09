// Stand-ins for app types that the symlinked app files reference but the benchmark does not exercise
// (cloud providers, transcribe.cpp, the mode system). The FluidAudio pieces mirror the real
// FluidAudioModelManager statics exactly; keep them in sync if that file changes.
import FluidAudio
import Foundation

// MARK: - FluidAudioModelManager (statics copied from Features/ModelLibrary/State/FluidAudioModelManager.swift)

enum FluidAudioModelManager {
    nonisolated private static let modelVersionMap: [String: AsrModelVersion] = [
        "parakeet-tdt-0.6b-v2": .v2,
        "parakeet-tdt-0.6b-v3": .v3,
        "parakeet-ultra": .ultra,
    ]

    nonisolated static func asrVersion(for modelName: String) -> AsrModelVersion {
        modelVersionMap[modelName] ?? .v3
    }

    nonisolated static func isParakeetUnifiedModel(named modelName: String) -> Bool {
        modelName == "parakeet-unified-0.6b"
    }

    nonisolated static let parakeetUnifiedPrecision: UnifiedEncoderPrecision = .int8
    nonisolated static let parakeetUnifiedStreamingConfig = UnifiedConfig(leftFrames: 70, chunkFrames: 7, rightFrames: 7)

    nonisolated static func isNemotronModel(named modelName: String) -> Bool {
        modelName == "nemotron-latin-0.6b" || modelName == "nemotron-multilingual-0.6b"
    }

    nonisolated static func nemotronLanguageHint(from languageCode: String?) -> String {
        let trimmed = languageCode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return "auto" }
        let dashed = trimmed.replacingOccurrences(of: "_", with: "-")
        return dashed.lowercased() == "auto" ? "auto" : dashed
    }

    nonisolated static func nemotronCacheDirectory(for modelName: String) -> URL {
        fatalError("Nemotron is not part of the benchmark")
    }

    nonisolated static func parakeetUnifiedCacheDirectory() -> URL {
        fatalError("Parakeet Unified is not part of the benchmark")
    }

    nonisolated static func languageHint(from languageCode: String?, for modelName: String) -> Language? {
        guard !isParakeetUnifiedModel(named: modelName),
            !isNemotronModel(named: modelName),
            asrVersion(for: modelName).isV3Family,
            let languageCode,
            languageCode != "auto"
        else { return nil }
        return Language(rawValue: languageCode)
    }
}

// MARK: - Mode, vocabulary and language plumbing

struct RecordingVocabulary: Sendable {
    var terms: [String] = []
    var savedTerms: [String] { terms }
}

enum WhisperPrompt {
    static func resolvedPrompt(for language: String) -> String? { nil }
}

enum TranscriptionLanguageSupport {
    static func validLanguageOrFallback(
        _ language: String?, for model: any TranscriptionModel, realtimeEnabled: Bool? = nil
    ) -> String {
        language ?? "auto"
    }
}

/// The app's version also carries the mode; the session only reads `model` and `requestContext`.
struct TranscriptionRuntimeConfiguration {
    let model: any TranscriptionModel
    let language: String
    let isRealtimeEnabled: Bool

    var requestContext: TranscriptionRequestContext {
        TranscriptionRequestContext(language: language, prompt: nil)
    }
}

enum VoiceInkEngineError: Error {
    case transcriptionFailed
}

struct ElevenLabsStreamingError: Error {
    var allowsBatchFallback: Bool { true }
}

// MARK: - Providers the benchmark never selects

struct BenchCloudProvider {
    let isStreamingOnly: Bool
    func makeStreamingProvider(vocabulary: RecordingVocabulary) -> StreamingTranscriptionProvider? { nil }
}

enum CloudProviderRegistry {
    static func provider(for provider: ModelProvider) -> BenchCloudProvider? { nil }
}

final class TranscribeCppTranscriptionService {}

final class TranscribeCppStreamingProvider: StreamingTranscriptionProvider {
    init(transcribeCppService: TranscribeCppTranscriptionService, transcribeIntervalSeconds: Double) {
        fatalError("transcribe.cpp streaming is not part of the benchmark")
    }
    func connect(model: any TranscriptionModel, language: String?) async throws {}
    func sendAudioChunk(_ data: Data) async throws {}
    func commit() async throws {}
    func disconnect() async {}
    var transcriptionEvents: AsyncStream<StreamingTranscriptionEvent> { AsyncStream { $0.finish() } }
}

struct TranscribeCppArtifactShim {
    let streamingIntervalSeconds: Double
}

enum TranscribeCppModelCatalog {
    static func artifact(for modelName: String) -> TranscribeCppArtifactShim? { nil }
}

// MARK: - Referenced by TranscriptionModel.swift for cloud and Whisper models only

/// Inert: the benchmark never reads or writes API keys or the Keychain.
final class APIKeyManager {
    static let shared = APIKeyManager()
    func getCustomModelAPIKey(forModelId id: UUID) -> String? { nil }
    func saveCustomModelAPIKey(_ key: String, forModelId id: UUID) {}
}

enum LanguageDictionary {
    static func forProvider(isMultilingual: Bool, provider: ModelProvider? = nil) -> [String: String] { [:] }
}
