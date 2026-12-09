// lumivox-bench: measures how long Lumivox takes from key-up to final text, and what text it produces.
//
// What it does: loads clips listed in a manifest (16 kHz mono 16-bit WAVs), plays each one into the
// app's real StreamingTranscriptionSession at real-time speed in small chunks (like the microphone),
// then "releases the key" and times the final transcript through TranscriptionOutputFilter.
// Why: to measure every speed change on the same clips, with the same code the app ships.
// Changes: writes one results JSON (--out). Reads the FluidAudio models the app already downloaded;
// never touches the app's settings, recordings or Keychain.
//
// Run (from Tools/LumivoxBench):
//   swift build -c release
//   .build/release/lumivox-bench --manifest <clips/manifest.json> --out <results/x.json> --label baseline \
//       [--repeats 3] [--ids a,b] [--chunk 170] [--model parakeet-ultra] [--cold] [--idle-gap 45] \
//       [--latency-only] [--speed 1.0 (dev only)] [--git-rev <sha>]
// Score with phase2/scripts/score.py.
import Foundation
import LumivoxCore

func argumentValue(_ name: String) -> String? {
    let args = CommandLine.arguments
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    return args[index + 1]
}

func hasFlag(_ name: String) -> Bool { CommandLine.arguments.contains(name) }

guard let manifest = argumentValue("--manifest"), let out = argumentValue("--out") else {
    FileHandle.standardError.write(Data("usage: lumivox-bench --manifest <path> --out <path> [options]\n".utf8))
    exit(2)
}

var options = BenchOptions(
    manifestURL: URL(fileURLWithPath: manifest), outputURL: URL(fileURLWithPath: out),
    label: argumentValue("--label") ?? "run")
if let value = argumentValue("--repeats").flatMap(Int.init) { options.repeats = value }
if let value = argumentValue("--chunk").flatMap(Int.init) { options.chunkSamples = value }
if let value = argumentValue("--speed").flatMap(Double.init) { options.speed = value }
if let value = argumentValue("--idle-gap").flatMap(Double.init) { options.idleGapSeconds = value }
if let value = argumentValue("--model") { options.modelName = value }
if let value = argumentValue("--git-rev") { options.gitRevision = value }
if let value = argumentValue("--ids") { options.clipIDs = Set(value.split(separator: ",").map(String.init)) }
options.cold = hasFlag("--cold")
options.latencyOnly = hasFlag("--latency-only")

// The app prewarms with its bundled sound7.wav; find it relative to this source file (the repo root is above Tools/).
let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
let prewarm = repoRoot.appendingPathComponent("VoiceInk/Resources/Sounds/sound7.wav")
options.prewarmWavURL = FileManager.default.fileExists(atPath: prewarm.path) ? prewarm : nil
if options.prewarmWavURL == nil && !options.cold {
    FileHandle.standardError.write(Data("[bench] warning: prewarm sound not found at \(prewarm.path)\n".utf8))
}

let runner = BenchRunner(options: options)
do {
    try await runner.run()
} catch {
    FileHandle.standardError.write(Data("[bench] failed: \(error)\n".utf8))
    exit(1)
}
