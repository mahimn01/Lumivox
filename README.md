<div align="center">
  <img src="VoiceInk/Assets.xcassets/AppIcon.appiconset/256-mac.png" width="180" height="180" />
  <h1>Lumivox</h1>
</div>

Lumivox is a fork of [VoiceInk](https://github.com/Beingpax/VoiceInk) by Beingpax, a dictation app for macOS. It does the same thing as VoiceInk: hold a key, speak, and get text.

The work in this fork is speed optimization. There is also a rename and a new icon, so it can sit next to the official app on the same Mac.

Lumivox is not affiliated with or endorsed by VoiceInk or its author. If you want the real app, with updates and support, go to [tryvoiceink.com](https://tryvoiceink.com). This fork is a local build, so it has no licence checks, no auto-update and no iCloud sync.

## Branches

- `main`: the speed work, built on top of the rename.
- `mahimn/local-build`: the rename and local build only, without any speed changes.

## What changed and why

### Faster finish at key-up

Before, almost every dictation threw away the streaming work. At key-up the app re-read the recording from disk, ran voice activity detection over all of it, and decoded all the speech again. This happened on 62 of 63 test clips.

Now the app runs speech detection while you talk and decodes ahead of time, at pauses and every 2 s. At key-up it does one of three things:

- If only silence followed the last decode, it reuses that decode.
- If the speech is longer than 15 s, it decodes only the last 8 s and joins it to the earlier decode where both agree on three words.
- Otherwise it decodes the speech once from memory. This gives the same text as before.

The old batch path stays as the fallback. The setting key `FluidAudioInMemoryFinalization` turns the new path off when set to `false`.

Splicing is limited to speech over 15 s on purpose. A first version spliced from 6 s and changed words on 7 of 31 spliced clips. Two of them ended with an invented "and". Using an 8 s tail fixed that. Under 15 s the model runs one fixed 15 s window anyway, so splicing would gain nothing.

### Dictionary boost (off by default)

After Parakeet transcribes, a small second model (`parakeet-ctc-110m`, about 100 MB, downloaded once on first use) listens again and swaps in your Dictionary spellings. You turn it on with "Boost Dictionary Words" in the Advanced model settings.

It only works with local Parakeet TDT models. Until the model is loaded, or if anything fails, you get the normal text. It is off by default because it adds about 27 ms (median) after key-up.

### Logging

FluidAudio streaming now logs what happens between key-up and the final text. This changes no behavior.

### LumivoxBench

A benchmark tool that measures the time from key-up to final text, and the word error rate. See the LumivoxBench section below.

### Local build

`scripts/build-local.sh` builds the app under its own name (Lumivox), with its own data folder and Keychain items. It keeps the bundle id `com.mahimn.VoiceInkLocal` so settings carry over from the earlier "VoiceInk Local" build. There is a new indigo to violet sound wave icon.

## Benchmark results

### How it was measured

- Machine: Apple M5 Pro, 64 GB memory.
- Model: Parakeet Ultra (FluidAudio).
- Clips: 63 in total. 40 are LibriSpeech test-clean, 16 were made with macOS `say` and are full of jargon words, 5 are short phrases, and 2 are silence.
- Each clip is fed in real time, like a microphone. Key-up is placed 0.5 s before the clip ends. Time is measured from key-up to the final filtered text.
- The before and after builds ran interleaved in 8 blocks, with alternating order, on a quiet machine. There was 1 repeat per build per block.
- "Before" is the app code at commit `d0ad8559` (the old key-up path, with the benchmark added). "After" is commit `e672d28c`.

### Key-up to text (p50 / p95, in ms)

| Clip length | Before | After |
| --- | --- | --- |
| under 5 s | 53 / 62 | 51 / 57 |
| 5 to 15 s | 70 / 90 | 65 / 77 |
| 15 to 40 s | 136 / 140 | 62 / 107 |
| all clips | 68 / 138 (max 141) | 57 / 78 (max 168) |

Warm runs by path: before, 62 used batch and 1 used stream. After, all 63 used stream.

Paired per clip (new minus old, same load): the median is -3.8 ms under 5 s, -6.3 ms for 5 to 15 s, and -66 ms for 15 s and over. The new build was faster on 50 of 63 clips.

### Accuracy

- Word error rate, all clips: 3.82% (54 of 1415 words) before, 3.67% (52 of 1415) after.
- Jargon clips: 6.72% before, 6.30% after.
- Short phrases: 0% for both.
- Silence clips: no text on either one.
- 61 of 63 transcripts were identical to before. The other two were "10 a.m." becoming "10am", and one punctuation-only change.

### Dictionary boost

Setup: 25 Dictionary terms, library-default thresholds, the same 63 clips, the real streaming path, interleaved A/B against `e672d28c`.

| | Without boost | With boost |
| --- | --- | --- |
| WER, all clips | 3.67% | 2.54% |
| WER, jargon clips | 6.30% (30 errors) | 2.94% (14 errors) |
| WER, LibriSpeech | 2.39% | 2.39% |
| WER, short phrases | 0% | 0% |
| Silence clips with text | 0 | 0 |

Cost after key-up (with boost minus without): median +25 ms under 5 s, +27 ms for 5 to 15 s, +44 ms for 15 to 40 s, and +27 ms over all clips (p95 +60 ms). On 1 to 2 minute dictations it was +70 to +123 ms.

### Model comparison

Whole-clip decode on the same clips. WER for all clips / jargon clips:

| Model | WER all / jargon |
| --- | --- |
| Parakeet Ultra | 3.89% / 6.51% |
| Fluid Speech Pro | 4.17% / 7.77% |
| Ultra + boost | 2.76% / 3.15% |
| Fluid Speech Pro + boost | 3.04% / 4.41% |

Ultra stays the choice.

### Limits

- There was one repeat per build per block, so p95 on 16 to 25 clips is roughly the second slowest clip.
- Short clips gain only about 4 ms, because the model decodes a fixed 15 s window.
- When a splice on speech over 15 s is refused, the fallback full decode is about 30 ms slower than the old path. This happened on 2 of 18 long clips: 17 s took 168 ms vs 138 ms, and 65 s took 159 ms vs 129 ms.
- The ahead-of-time decodes re-transcribe all the speech about every 2 s. This costs Neural Engine time and battery on very long dictations.
- Cold start, long idle gaps and the app's unit test target were not measured or run.
- All numbers come from one machine.
- The clip set and the scoring scripts live outside this repo. The tool here runs on a clip manifest you make yourself.

## LumivoxBench

`Tools/LumivoxBench` is a SwiftPM tool. It compiles the app's real streaming session, FluidAudio provider and output filter against the pinned FluidAudio version.

```
cd Tools/LumivoxBench
swift build -c release
.build/release/lumivox-bench --manifest <clips/manifest.json> --out <results/run.json> --label baseline
```

Options (see the header of `Tools/LumivoxBench/Sources/lumivox-bench/main.swift`):

- `--repeats N`: runs per clip (default 3).
- `--ids a,b`: only run these clip ids.
- `--chunk N`: samples per chunk sent to the session (default 170).
- `--model NAME`: model to use (default `parakeet-ultra`).
- `--cold`: skip the launch-time prewarm.
- `--idle-gap SECONDS`: idle time before every key-down.
- `--latency-only`: do not store transcript text.
- `--cut-tail SECONDS`: cut this much from the end of every clip. `0.5` puts key-up right as speech ends.
- `--finalizer on|off`: `off` turns the in-memory finish off.
- `--speed X`: playback speed, for development only. Use `1.0` for real results.
- `--git-rev SHA`: label the run with a git revision.
- `--boost-vocab terms.txt`: turn on Dictionary boost with one term per line. Optionally add `--ctc-dir <parakeet-ctc-110m-coreml folder>`.

Other modes:

- `--asr-compare`: whole-clip model comparison. It takes `--manifest`, `--out`, `--label`, and optionally `--model-dir`, `--vocab`, `--ctc-dir`, `--thresholds dictation|default` and `--repeats`.
- `--profile --manifest <path> --ids a,b`: stage timing, for development.
- `--trailing-silence --manifest <path>`: how long clips run on after the last speech chunk.

Clips are 16 kHz mono 16-bit WAV files. The manifest is a JSON file with a `clips` list. Each clip has `id`, `wav` (a path relative to the manifest, or an absolute path), `set` (a group name), `duration` (seconds) and an optional `ref` (the reference text, used for scoring).

The tool reads the FluidAudio models the app already downloaded. It never touches the app's settings, recordings or Keychain. It writes one results JSON file.

## Build it locally

```
./scripts/build-local.sh
```

Run it from the repo root. It needs:

- macOS 15 or later (the project's deployment target) and full Xcode, with its licence accepted and first-launch setup done. The command line tools alone are not enough.
- The Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`).
- `git`, and `cmake` 3.28 or later, but only if whisper.cpp has to be built.
- whisper.cpp in `~/VoiceInk-Dependencies/whisper.cpp`. If that folder does not exist, the script clones it (tag `v1.9.6` by default) and builds it. If the folder exists without a built framework, the script stops and tells you what to run.

It produces `./build-local/Lumivox.app`. It installs to `/Applications/Lumivox.app` only if nothing is already there. It never touches `/Applications/VoiceInk.app`, and it does not need sudo.

Signing: if you have exactly one "Apple Development" identity, it uses that. Otherwise it signs ad-hoc, and macOS asks for the Microphone and Accessibility permissions again after each rebuild. You can pick an identity with `VOICEINK_LOCAL_SIGN_IDENTITY`.

See [BUILDING.md](BUILDING.md) for the upstream build notes. Do not use `make local` for this fork. The comment at the top of `VoiceInkLocal.xcconfig` explains why.

## License and credit

Lumivox is licensed under the GNU GPL v3.0. See [LICENSE](LICENSE). Copyright stays with the VoiceInk author(s), as in the original project. Lumivox's changes are released under the same license.

Lumivox is built on [VoiceInk](https://github.com/Beingpax/VoiceInk) by Beingpax. Thank you for making it open source.

It also uses [FluidAudio](https://github.com/FluidInference/FluidAudio) and the Parakeet models. They are used under their own licenses. See each project for its license.

Lumivox is not affiliated with or endorsed by VoiceInk or its author.
