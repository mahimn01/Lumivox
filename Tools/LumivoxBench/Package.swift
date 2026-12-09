// swift-tools-version: 6.0
//
// LumivoxBench: an on-device dictation benchmark for Lumivox (the local VoiceInk build).
//
// It compiles the app's real streaming and finalization code (symlinked from ../../VoiceInk into
// Sources/LumivoxCore/App) against the same pinned FluidAudio revision as the app, then replays
// 16 kHz clips through it in real time and measures key-up-to-text latency and WER.
// How to run: see the header of Sources/lumivox-bench/main.swift.
import PackageDescription

let package = Package(
    name: "LumivoxBench",
    platforms: [.macOS(.v15)],
    dependencies: [
        // Same revision as VoiceInk.xcodeproj's Package.resolved.
        .package(url: "https://github.com/FluidInference/FluidAudio", revision: "5be40c5efd544dfa8dcc6feea22c8068e5a10763")
    ],
    targets: [
        // Empty stand-in: TranscriptionSession.swift imports LLMkit but uses none of its symbols.
        .target(name: "LLMkit", path: "Sources/LLMkit"),
        .target(
            name: "LumivoxCore",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio"), "LLMkit"],
            path: "Sources/LumivoxCore",
            swiftSettings: [.swiftLanguageMode(.v5), .define("LOCAL_BUILD")]
        ),
        .executableTarget(
            name: "lumivox-bench",
            dependencies: ["LumivoxCore"],
            path: "Sources/lumivox-bench",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "LumivoxCoreTests",
            dependencies: ["LumivoxCore"],
            path: "Tests/LumivoxCoreTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
