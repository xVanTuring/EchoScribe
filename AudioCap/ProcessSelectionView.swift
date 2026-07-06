import SwiftUI

private enum OfflineSource: Hashable {
    case liveCapture
    case importFile
}

/// 「＋ 新建」里的**采集启动器**：选来源（运行中的 App）+ 选项，按「开始」把采集交给
/// 主窗口级的 `LiveCaptureController`（attach + 首个 take），随即回传新会话 id 让上层选中并
/// 收起这个面板——录制在主窗口里继续，字幕/时间轴在会话详情页边录边长。
///
/// 这里**不再**持有 tap/recorder/流式客户端，也不再内嵌实时预览：采集生命周期已上移到
/// LiveCaptureController，面板只负责「选好参数 → 点开始」。离线的「导入文件」分支仍然直接走
/// runner（不经过 live 采集）。
@MainActor
struct ProcessSelectionView: View {
    let mode: TranscriptionMode
    let config: ASRConfig
    let store: SessionStore
    let runner: TakeTranscriptionRunner
    let live: LiveCaptureController
    /// 采集已开始（回传新会话 id）或文件导入完成时调用：上层据此选中会话并收起启动面板。
    let onStarted: (UUID?) -> Void

    @State private var processController = AudioProcessController()
    @State private var selectedProcess: AudioProcess?
    @State private var saveToFile = false
    /// 实时模式下是否实时转写。关掉 = 「仅录音」：只存音频、不转写（可事后在会话里手动转写）。
    @State private var transcribe = true
    @State private var offlineSource: OfflineSource = .liveCapture
    @State private var startError: String?

    /// 实时转写「开始」/ 实时仅录音、离线采集「开始录制」。
    private var startTitle: LocalizedStringKey {
        (mode == .realtime && transcribe) ? "Start Live Transcription" : "Start Recording"
    }

    var body: some View {
        Form {
            if mode == .offline {
                offlineSourceSection
            }

            if mode == .offline, offlineSource == .importFile {
                importFileSection
            } else {
                sourceSection
                optionsSection

                if let startError {
                    Section {
                        Label(startError, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .font(.callout)
                    }
                }

                Section {
                    Button(action: start) {
                        Label(startTitle, systemImage: "record.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(selectedProcess == nil)
                }
            }
        }
        .formStyle(.grouped)
        .task { processController.activate() }
    }

    // MARK: - Start

    /// attach 采集源 + 开始首个 take。失败时回滚（detach）并就地提示，不关面板。
    private func start() {
        guard let process = selectedProcess else { return }
        live.attach(process: process, mode: mode, saveToFile: saveToFile, transcribe: transcribe)
        do {
            try live.startTake()
            onStarted(live.sessionID)
        } catch {
            live.detach()
            startError = error.localizedDescription
        }
    }

    // MARK: - Sections

    private var offlineSourceSection: some View {
        Section {
            Picker("Audio Source", selection: $offlineSource) {
                Text("Capture a Running App").tag(OfflineSource.liveCapture)
                Text("Import Audio/Video File").tag(OfflineSource.importFile)
            }
            .pickerStyle(.segmented)
        }
    }

    private var importFileSection: some View {
        Section {
            OfflineFileImportView(store: store, runner: runner, onComplete: { onStarted($0) })
        } header: {
            Text("Import File to Transcribe").font(.headline)
        }
    }

    private var sourceSection: some View {
        Section {
            Picker("Process", selection: $selectedProcess) {
                Text("Select…")
                    .tag(Optional<AudioProcess>.none)

                ForEach(processController.processGroups) { group in
                    Section {
                        ForEach(group.processes) { process in
                            HStack {
                                Image(nsImage: process.icon)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(width: 16, height: 16)
                                Text(process.name)
                            }
                            .tag(Optional<AudioProcess>.some(process))
                        }
                    } header: {
                        Text(LocalizedStringKey(group.title))
                    }
                }
            }
        } header: {
            Text("Source").font(.headline)
        }
    }

    private var optionsSection: some View {
        Section {
            if mode == .realtime {
                Toggle("Transcribe in Real Time", isOn: $transcribe)
            }
            Toggle("Also Save Audio File", isOn: $saveToFile)
        } header: {
            Text("Options").font(.headline)
        } footer: {
            if mode == .realtime, !transcribe {
                Text("Record audio only — no transcription. You can transcribe it later from the session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

extension URL {
    static var applicationSupport: URL {
        do {
            let appSupport = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            let subdir = appSupport.appending(path: "AudioCap", directoryHint: .isDirectory)
            if !FileManager.default.fileExists(atPath: subdir.path) {
                try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
            }
            return subdir
        } catch {
            assertionFailure("Failed to get application support directory: \(error)")
            return FileManager.default.temporaryDirectory
        }
    }
}
