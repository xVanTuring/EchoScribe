# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A macOS SwiftUI app that captures per-process audio (via Core Audio process taps, macOS 14.4+) and sends it to a self-hosted **Qwen3-ASR** speech recognition service for transcription. It's a fork of [insidegui/AudioCap](https://github.com/insidegui/AudioCap) with the recording UI kept and ASR client code added. The backend is a single **combined service** (see `../qwen3-asr/API.md`) exposing both endpoints; the app talks to it two ways:

| Mode | Endpoints | Timestamps |
|---|---|---|
| Realtime | `POST /v1/stream/start` · `/chunk` · `/finish` over raw 16kHz/mono/float32, buffered into ~500ms chunks | none from server → the app estimates a **draft timeline from streamed-audio position** (`RealtimeTimeline`) |
| Offline | `POST /v1/audio/transcriptions/async` (multipart, 16-bit WAV) → returns a `task_id`, then poll `GET /v1/tasks/{id}` (~1s) for chunk **progress** and the result | server returns real **word + sentence** timestamps |

A realtime session persists its draft timeline immediately (no offline pass), but still saves the WAV — so history offers a "离线高精度重转" button (`TakeTranscriptionRunner.retranscribeOffline`) that re-runs the offline endpoint to replace the draft with accurate timestamps.

`ASRConfig` keeps a separate base URL for each mode (persisted in `UserDefaults`); they may point at the same combined service or at different hosts. All backend HTTP/format knowledge lives behind the `OfflineASRBackend` / `StreamingASRBackend` protocols in `Transcript/ASRBackend.swift`, whose only implementation is `QwenASRBackend` — adapting to an API change or a different service means writing another conformer, not touching the callers.

The project is generated with **XcodeGen** from `project.yml`; the `.xcodeproj` is not hand-edited.

## Commands

```bash
# Regenerate the Xcode project after adding/removing .swift files (glob-based sources, no manual pbxproj edits needed)
xcodegen generate

# Open in Xcode
open AudioCap.xcodeproj

# Command-line build check
xcodebuild -project AudioCap.xcodeproj -scheme AudioCap -configuration Debug \
  -destination 'platform=macOS' build

# Full release package: archive, Developer ID sign, notarize, staple, zip to dist/
./scripts/package.sh
# Sign + zip only, skip notarization (first run needs right-click > Open):
NOTARIZE=0 ./scripts/package.sh
```

```bash
# Run the unit test suite (target: AudioCapTests)
xcodebuild -project AudioCap.xcodeproj -scheme AudioCap -configuration Debug \
  -destination 'platform=macOS' test
```

Requires `brew install xcodegen`.

`scripts/package.sh` needs a "Developer ID Application" cert for team `T8F5T6HKG8` in the keychain, and (when notarizing) a `notarytool` keychain profile (default name `noticky-notary`, override with `NOTARY_PROFILE`).

## Architecture

### Audio capture pipeline (`ProcessTap/`)

`ProcessTap` wraps the Core Audio process-tap APIs (`AudioHardwareCreateProcessTap`, private TCC SPI gated by `-D ENABLE_TCC_SPI` in `Config/Main.xcconfig`) to create a tap on a target process plus a private aggregate device mixing that tap with the system output device. `ProcessTapRecorder` drives it: on `start()` it builds an `AVAudioFormat` from the tap's stream description, optionally opens an `AVAudioFile` for on-disk recording, and installs an `AudioDeviceIOProcID` callback that runs on every audio buffer. That callback both writes to the file (if enabled) and pushes buffers through an `AudioResampler` into the active `AudioSink`.

`AudioProcessController` (`ProcessTap/AudioProcessController.swift`) enumerates capturable processes/apps via `AudioObjectID.readProcessList()` and Core Audio process properties, refreshing from `NSWorkspace.runningApplications` changes.

### Capture → persistence → transcription

The persisted take audio and the ASR audio are deliberately **different quality**: `ProcessTapRecorder` writes each take to disk at the tap's **original** sample rate/channels, AAC-compressed (`sessionAudioURL` → `.m4a`), for good-quality playback; separately it produces a resampled **16kHz mono** stream (`AudioResampler`, `AVAudioConverter`) for ASR. The 16kHz stream goes two ways: to an optional live **`AudioSink`** (`Transcript/AudioSink.swift`; only realtime uses one, for low-latency preview — `wantsFloat32` picks float32 vs int16), and to `onSessionAudio`, which `SessionRecordingController` accumulates in memory for the offline take transcription and duration. Re-transcribing a saved take (`retry`) decodes 16kHz mono back out of the persisted `.m4a` via `MediaFileTranscriber.extractPCM16Mono16k` — the same path imported files use — so playback quality and ASR quality stay independent. (`WAVWriter` in `AudioSink.swift` frames 16kHz int16 as WAV for upload, and as a fallback take file if AAC encoding is unavailable for the capture format.)

The only live `AudioSink` implementation is **`QwenStreamingClient`** (serial `OperationQueue` enforcing start→chunk…→finish ordering, 500ms/32000-byte chunks, blocking requests via `DispatchSemaphore`). It also records `(streamed-audio-seconds, cumulative-text)` samples during recording and, on stop, calls `finalize(duration:)` → `RealtimeTimeline` to build the draft timeline that `SessionRecordingController` persists into the take.

`SessionStore` is the single source of truth for persisted sessions/takes (`~/Library/Application Support/AudioCap/Sessions/<id>/`). `TakeTranscriptionRunner` drives offline transcription for a take (recording finished in offline mode, imported file, retry, or history re-transcribe): it hands the take's PCM to `TakeTranscription.run`, which calls `OfflineASRBackend.transcribe` and maps the returned `sentences` to `TranscriptSegment`s (falling back to one whole-take segment if the server returns no timestamps). `QwenASRBackend.transcribe` implements this as an **async task**: submit the whole WAV to `/v1/audio/transcriptions/async` for a `task_id`, then poll `/v1/tasks/{id}` every ~1s until `done`/`failed` — so a long take never holds one HTTP connection open (no request-timeout risk) and each poll's `completed_chunks`/`total_chunks` flows up through `onProgress` into `TakeStatus.transcribing(done:total:)` for a real progress bar. Polling stops on `Task` cancellation.

Offline jobs run through a **concurrency-limited queue** inside `TakeTranscriptionRunner`: `run`/`retry`/`importFile` all funnel into a private `submit(…, extract:)` that marks the take `.queued`, appends a job, and `pump()`s — at most `ASRConfig.offlineConcurrency` (default 1, set in Settings, live-updated via `updateConcurrency`) jobs run at once, the rest wait. The gated work includes the PCM extraction (so dropping many big files doesn't decode them all at once). Dragging audio/video files onto the sidebar (`SessionListView.dropDestination`) creates one offline session per file, all queued. Reconnect polling (`resumeInterrupted`) is deliberately **not** gated — it only polls already-submitted server tasks, no upload. The take status timeline is `.queued` → `.uploading(fraction)` → `.transcribing(done,total)` → `.done`.

The offline flow is **resilient to disconnects** end to end. The status timeline is `.uploading(fraction)` → `.transcribing(done,total)` → `.done`, with three reconnect mechanisms: (1) the WAV is submitted via `URLSession.upload(from:delegate:)` so a big upload shows real byte progress (`onUpload`) as `.uploading`; (2) `transcribe` fires `onTaskID` the instant the server returns a `task_id`, and the runner **persists it on the take** (`TakeRecord.offlineTaskID`) — so on next launch `TakeTranscriptionRunner.resumeInterrupted` (called from `MainView` after `loadAll`) re-attaches to the still-running server task via `resumeTask` (which shares the same `awaitCompletion` poll loop as `transcribe`) **without re-uploading**; (3) the polling loop tolerates transient failures (any `URLError`, or server `5xx` incl. `503 model-loading`) with backoff up to `maxConsecutivePollFailures`, so a network blip or a backend restart mid-poll doesn't kill the take. A `404` from `/v1/tasks/{id}` (result expired past TTL, or task lost to a restart) surfaces as `OfflineTaskGone`, and resume falls back to re-uploading from the on-disk audio. `SessionStore.loadAll` only marks an interrupted take failed when it *can't* reconnect (`.recording`, `.uploading`, or `.transcribing` with no persisted `offlineTaskID`); a `.transcribing` take with a task id is left intact for resume. The whole path logs through the `QwenASRBackend` / `TakeTranscriptionRunner` OSLog categories.

### Configuration (`Transcript/ASRConfig.swift`)

`ASRConfig` holds the two backend base URLs, an optional API key, and a forced language — all persisted to `UserDefaults` and exposed as derived request URLs (`realtimeURL(_:)`, `offlineTranscriptionsAsyncURL`, `taskStatusURL(_:)`).

### UI flow

`RootView` (permission gate) → `MainView` → `ModeSelectionView` (choose realtime/offline, or open `SettingsView`) → `ProcessSelectionView` (pick a process / import a file, Start/Stop) → `TranscriptView` (realtime live preview, with optional `FloatingSubtitlePanel`/`FloatingSubtitleView` overlay) plus `SessionDetailView` (per-take status, cross-take player via `MediaTranscriptPlayerView`, subtitle export, and the realtime→offline re-transcribe button). Persisted sessions are browsable in `SessionListView`.

## Localization

The app ships full zh-Hans/en localization via `AudioCap/Localizable.xcstrings` (source language `zh-Hans`). Any new user-facing string (button labels, menu items, status text, alerts) must get an `"en"` translation added to that catalog — don't leave a newly added string catalog-less, and don't concatenate two languages in one string (e.g. `"EN 中文"`); add a real per-language entry instead. Existing entries only carry an `"en"` localization (zh-Hans falls back to the key itself, since it's the source language) — follow that pattern for new keys.

## Permissions & entitlements

- Sandboxed app; entitlements grant `audio-input`, `network.client`, and user-selected file read-write.
- `NSAudioCaptureUsageDescription` and `NSLocalNetworkUsageDescription` are set in `project.yml` / generated `Info.plist`.
- `NSAppTransportSecurity` allows arbitrary loads (plain HTTP) since the Qwen3-ASR backend is typically self-hosted on a LAN IP without TLS. Connecting to a new LAN IP may trigger the macOS 15+ local network permission prompt.
- Process-tap creation depends on the private TCC SPI flag (`ENABLE_TCC_SPI`); removing it disables the capture feature entirely.
