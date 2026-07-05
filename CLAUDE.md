# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A macOS SwiftUI app that captures per-process audio (via Core Audio process taps, macOS 14.4+) and sends it to a self-hosted **Qwen3-ASR** speech recognition service for transcription. It's a fork of [insidegui/AudioCap](https://github.com/insidegui/AudioCap) with the recording UI kept and ASR client code added. Two independent transcription modes exist because they hit two different, mutually-exclusive backend deployments:

| Mode | Client | Protocol | Backend deployment |
|---|---|---|---|
| Realtime | `QwenStreamingClient` | `POST /api/start` · `/api/chunk` · `/api/finish` over raw 16kHz/mono/float32 stream, buffered into ~500ms chunks | `docker-compose.streaming.yml` |
| Offline | `QwenOfflineClient` | `POST /v1/audio/transcriptions` (multipart, 16-bit WAV), OpenAI-compatible | `docker-compose.yml` |

Each mode has its own server base URL, persisted separately in `UserDefaults` via `ASRConfig` — they are configured independently because they run on different hosts/ports.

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

Requires `brew install xcodegen`. There is no test target/suite in this project.

`scripts/package.sh` needs a "Developer ID Application" cert for team `T8F5T6HKG8` in the keychain, and (when notarizing) a `notarytool` keychain profile (default name `noticky-notary`, override with `NOTARY_PROFILE`).

## Architecture

### Audio capture pipeline (`ProcessTap/`)

`ProcessTap` wraps the Core Audio process-tap APIs (`AudioHardwareCreateProcessTap`, private TCC SPI gated by `-D ENABLE_TCC_SPI` in `Config/Main.xcconfig`) to create a tap on a target process plus a private aggregate device mixing that tap with the system output device. `ProcessTapRecorder` drives it: on `start()` it builds an `AVAudioFormat` from the tap's stream description, optionally opens an `AVAudioFile` for on-disk recording, and installs an `AudioDeviceIOProcID` callback that runs on every audio buffer. That callback both writes to the file (if enabled) and pushes buffers through an `AudioResampler` into the active `AudioSink`.

`AudioProcessController` (`ProcessTap/AudioProcessController.swift`) enumerates capturable processes/apps via `AudioObjectID.readProcessList()` and Core Audio process properties, refreshing from `NSWorkspace.runningApplications` changes.

### Decoupling capture from transcription (`Transcript/AudioSink.swift`)

`AudioSink` is the seam between recording and ASR: `wantsFloat32` tells `ProcessTapRecorder` which PCM format the resampler should produce (float32 for realtime streaming, int16 for offline WAV), and `sinkStart`/`sinkAudio`/`sinkStop` deliver already-resampled 16kHz mono audio. `AudioResampler` (`AVAudioConverter`-based) does the format/rate conversion. `WAVWriter` (also in `AudioSink.swift`) wraps raw int16 PCM into a WAV file for offline upload.

The two `AudioSink` implementations are `QwenStreamingClient` (serial `OperationQueue` enforcing start→chunk…→finish ordering, buffers audio into 500ms/32000-byte chunks, blocking synchronous requests via `DispatchSemaphore`) and `QwenOfflineClient` (accumulates int16 PCM for the whole recording, WAV-encodes and multipart-uploads on stop). Only one sink is attached to a `ProcessTapRecorder` at a time, set before `start()` and immutable during recording.

### Configuration (`Transcript/ASRConfig.swift`)

`ASRConfig` holds both backend base URLs, the offline model name (must match the server's `--served-model-name`), optional API key, and forced language — all persisted to `UserDefaults` and exposed as derived request URLs (`realtimeURL(_:)`, `offlineTranscriptionsURL`).

### UI flow

`RootView` (permission gate) → `MainView` → `ModeSelectionView` (choose realtime/offline, or open `SettingsView`) → `ProcessSelectionView` (pick a process to capture, Start/Stop) → `TranscriptView` (realtime, with optional `FloatingSubtitlePanel`/`FloatingSubtitleView` overlay) or `OfflineTranscriptView` (offline, shows result after upload completes).

## Permissions & entitlements

- Sandboxed app; entitlements grant `audio-input`, `network.client`, and user-selected file read-write.
- `NSAudioCaptureUsageDescription` and `NSLocalNetworkUsageDescription` are set in `project.yml` / generated `Info.plist`.
- `NSAppTransportSecurity` allows arbitrary loads (plain HTTP) since the Qwen3-ASR backend is typically self-hosted on a LAN IP without TLS. Connecting to a new LAN IP may trigger the macOS 15+ local network permission prompt.
- Process-tap creation depends on the private TCC SPI flag (`ENABLE_TCC_SPI`); removing it disables the capture feature entirely.
