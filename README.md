# EchoScribe · 听记

**[English](README.md) · [简体中文](README.zh-Hans.md)**

A macOS app that captures **per-process audio** (via Core Audio process taps, macOS 14.4+) and transcribes it with a self-hosted **[Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR)** service — or fully on-device with an in-process **MLX/Metal** engine. It offers both **real-time** and **offline** transcription.

> EchoScribe is a fork of [insidegui/AudioCap](https://github.com/insidegui/AudioCap) (macOS per-process audio capture). It keeps AudioCap's recording core and adds the Qwen3-ASR client, the transcription/session UI, and the local native engine. The Xcode target name, Bundle ID and data directory still read `AudioCap` (only the display name is "EchoScribe / 听记") so existing signing and saved sessions keep working.

## Features

- **Per-process capture** — tap the audio of any single running app, or the whole system output.
- **Real-time mode** — streaming captions as you go, with an optional floating-subtitle overlay.
- **Offline mode** — transcribe a full recording (or a dropped audio/video file) for higher accuracy with sentence-level timestamps; resilient to disconnects (resumable uploads, reconnect polling).
- **Local native engine (Apple Silicon)** — run Qwen3-ASR fully in-process with [speech-swift](https://github.com/soniqo/speech-swift) + MLX/Metal, no backend required.
- **History & export** — browse saved sessions; export SRT / VTT / plain text; re-run a realtime take through the offline path for accurate timestamps.
- Full **English / 简体中文** localization.

## Requirements

- **macOS 15.0+** (the local native engine's SwiftPM floor; capture itself needs 14.4+).
- **Xcode 16+** and [`xcodegen`](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
- For the local native engine: **Apple Silicon** + Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`), and **≥ 24 GB RAM** recommended.
- For remote modes: a reachable Qwen3-ASR service (self-hosted).

## Build & run

The project is generated from `project.yml` with XcodeGen — the `.xcodeproj` is not hand-edited.

```bash
xcodegen generate          # regenerate the project after adding/removing .swift files
open AudioCap.xcodeproj     # then Run in Xcode

# Command-line build check (MLX ships a SwiftPM plugin + is arm64-only):
xcodebuild -project AudioCap.xcodeproj -scheme AudioCap -configuration Debug \
  -destination 'platform=macOS' -skipPackagePluginValidation EXCLUDED_ARCHS=x86_64 build
```

> First build after pulling: install the Metal Toolchain once (`xcodebuild -downloadComponent MetalToolchain`, ~688 MB) — MLX compiles Metal shaders from source. In the Xcode GUI, click **Trust & Enable** on the `CudaBuild` plugin the first time.

For a signed / notarized release package, see `scripts/package.sh`.

## Two modes ↔ Qwen3-ASR

`ASRConfig` keeps a **separate base URL per mode** (persisted in `UserDefaults`); they may point at the same combined service or at different hosts. All backend HTTP/format knowledge lives behind the `OfflineASRBackend` / `StreamingASRBackend` protocols (`Transcript/ASRBackend.swift`), whose implementation is `QwenASRBackend` — adapting to an API change means writing another conformer, not touching the callers.

| Mode | Endpoints | Timestamps |
|---|---|---|
| **Real-time** | `POST /v1/stream/start` · `/chunk` · `/finish` over raw 16 kHz / mono / float32, buffered into ~500 ms chunks | none from the server → the app estimates a **draft timeline** from streamed-audio position |
| **Offline** | `POST /v1/audio/transcriptions/async` (multipart 16-bit WAV) → `task_id`, then poll `GET /v1/tasks/{id}` (~1 s) for chunk progress + result | real **word + sentence** timestamps |

A realtime session persists its draft timeline immediately, but still saves the WAV — so history offers **"High-Accuracy Offline Re-transcribe"** to re-run the offline endpoint and replace the draft with accurate timestamps.

## Local native engine (no backend · Apple Silicon)

Instead of a remote service, Qwen3-ASR can run **in-process** (MLX/Metal), fully offline. Both realtime and offline modes support it — switch **Engine** in Settings.

> **Memory: 24 GB+ recommended.** The ASR model (4-bit) and the aligner model (fp16) stay resident together, plus the inference working set — in practice **18 GB is tight / may OOM; 48 GB is smooth**. Remote mode isn't subject to this.

Download the models yourself into two folders (from ModelScope, useful when HF is blocked):

```bash
pip install modelscope
modelscope download --model aufklarer/Qwen3-ASR-0.6B-MLX-4bit \
  --local_dir ~/models/Qwen3-ASR-0.6B-MLX-4bit
modelscope download --model aufklarer/Qwen3-ForcedAligner-0.6B-4bit \
  --local_dir ~/models/Qwen3-ForcedAligner-0.6B-4bit
```

Each folder should hold **flat** `config.json` + `*.safetensors` + tokenizer files (~1.7 GB total). Then in **Settings → Engine → Local model**, pick the two folders (model IDs stay default — they only identify the 0.6B/quantization variant, no network access). First transcription loads ~1.7 GB of weights into memory (a one-time cost).

> Always build the local engine in **Release** — Debug MLX is an order of magnitude slower and uses more memory.

## Architecture (short tour)

- **`ProcessTap/`** — wraps Core Audio process-tap SPI to tap a target process into a private aggregate device; `ProcessTapRecorder` writes the take to disk (AAC, original quality) and, in parallel, resamples to **16 kHz mono** for ASR.
- **`Transcript/ASRBackend.swift`** — the `QwenASRBackend` conformer: async offline task submit + poll, resilient to disconnects (resumable upload progress, persisted `task_id` for resume-on-relaunch, backoff on transient poll failures).
- **`Transcript/SessionDatabase.swift`** — two-layer store (GRDB/SQLite primary + per-session `session.json` backup mirror); the list loads light metadata instantly and hydrates a session's segments lazily.
- **UI** — `RootView` (permission gate) → `MainView` → `ModeSelectionView` → `ProcessSelectionView` → `TranscriptView` (live) + `SessionDetailView` (per-take status, cross-take player, export).

## Permissions & entitlements

- Sandboxed; entitlements grant `audio-input`, `network.client`, user-selected file read-write.
- `NSAppTransportSecurity` allows plain HTTP, since the Qwen3-ASR backend is typically self-hosted on a LAN IP without TLS. Connecting to a new LAN IP may trigger the macOS 15+ local-network prompt.
- Process-tap creation depends on the private TCC SPI flag (`-D ENABLE_TCC_SPI` in `Config/Main.xcconfig`); removing it disables capture entirely.

## Credits

- Upstream: **[insidegui/AudioCap](https://github.com/insidegui/AudioCap)** — the per-process audio capture core.
- Speech: **[Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR)** and, for the local engine, **[speech-swift](https://github.com/soniqo/speech-swift)** + [MLX Swift](https://github.com/ml-explore/mlx-swift).

## License

**BSD 2-Clause** — see [`LICENSE`](LICENSE). Inherited from upstream AudioCap; the original copyright (© 2024 Guilherme Rambo) is retained alongside the fork's.
