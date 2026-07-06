import SwiftUI

private enum OfflineSource: Hashable {
    case liveCapture
    case importFile
}

@MainActor
struct ProcessSelectionView: View {
    let mode: TranscriptionMode
    let config: ASRConfig
    let store: SessionStore
    let runner: TakeTranscriptionRunner
    /// 这次采集/导入产生会话、且本次采集结束时回调：把会话 id 交回上层选中并关闭面板。
    let onComplete: (UUID) -> Void

    @State private var processController = AudioProcessController()
    @State private var tap: ProcessTap?
    @State private var recorder: ProcessTapRecorder?

    // 实时模式的低延迟预览客户端（tap 建立时创建一次，跨 recorder 重建复用，保证结果不被清空）
    @State private var realtime: QwenStreamingClient?

    // 跟 tap/recorder 同生命周期：选中新进程/离开页面时重开一个（=新 session）；
    // 同一进程反复 Start/Stop 都在给它追加新的 take。
    @State private var sessionController: SessionRecordingController?

    @State private var selectedProcess: AudioProcess?
    @State private var saveToFile = false
    @State private var subtitlePanel: FloatingSubtitlePanel?

    // 离线模式下二选一：采集运行中的 App，或直接导入现成的音视频文件
    @State private var offlineSource: OfflineSource = .liveCapture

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

                if let tap {
                    if let errorMessage = tap.errorMessage {
                        Text(errorMessage)
                            .font(.headline)
                            .foregroundStyle(.red)
                    } else if let recorder {
                        RecordingView(
                            recorder: recorder,
                            onStart: {
                                sessionController?.beginTake()
                                // 让录制器把这一 take 的原始质量音频直接写到 session 目录（回放用）
                                recorder.sessionAudioURL = sessionController?.currentTakeAudioURL
                            },
                            onStartFailed: { sessionController?.discardCurrentTake() },
                            onStop: {
                                sessionController?.finishCurrentTake()
                                // 录完立刻带用户去看这个会话（离线转写进度 / 实时草稿），面板收起。
                                if let sid = sessionController?.sessionID { onComplete(sid) }
                            }
                        )
                        .onChange(of: recorder.isRecording) { wasRecording, isRecording in
                            // 每个 recorder 只录一个文件，停止后重建以便下次重新开始
                            if wasRecording, !isRecording {
                                createRecorder()
                            }
                        }

                        transcriptSection
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task { processController.activate() }
        .onDisappear {
            // 面板关闭 / 切换模式：收尾。若还在录制（用户没按停止就关了），先把这条 take 落定。
            if recorder?.isRecording == true {
                recorder?.stop()
                sessionController?.finishCurrentTake()
            }
            teardownTap()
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
            .disabled(recorder?.isRecording == true)
        }
    }

    private var importFileSection: some View {
        Section {
            OfflineFileImportView(store: store, runner: runner, onComplete: onComplete)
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
            .disabled(recorder?.isRecording == true)
            .onChange(of: selectedProcess) { oldValue, newValue in
                guard newValue != oldValue else { return }
                if let newValue {
                    setupRecording(for: newValue)
                } else if oldValue == tap?.process {
                    teardownTap()
                }
            }
        } header: {
            Text("Source").font(.headline)
        }
    }

    private var optionsSection: some View {
        Section {
            Toggle("Also Save Audio File", isOn: $saveToFile)
                .disabled(recorder?.isRecording == true)
        } header: {
            Text("Options").font(.headline)
        }
    }

    @ViewBuilder
    private var transcriptSection: some View {
        // 实时模式：录制时显示低延迟预览与悬浮字幕。停止后会跳到会话详情看完整结果，
        // 所以这里不再内嵌 SessionDetailView（详情统一在主窗口右侧）。
        if mode == .realtime, let realtime {
            TranscriptView(client: realtime)

            if recorder?.isRecording == true {
                Button {
                    if subtitlePanel == nil {
                        subtitlePanel = FloatingSubtitlePanel(client: realtime)
                    }
                    subtitlePanel?.show()
                } label: {
                    Label("Floating Subtitles", systemImage: "text.bubble")
                }
            }
        }
    }

    // MARK: - Lifecycle

    private func setupRecording(for process: AudioProcess) {
        let newTap = ProcessTap(process: process)
        self.tap = newTap
        newTap.activate()

        // 实时模式才需要低延迟预览客户端；离线模式不再需要任何 AudioSink，
        // 音频全靠 onSessionAudio 走 session 落盘 + 事后分片转写。
        // 本地引擎注入 LocalStreamingBackend（进程内跑），远程用默认的 HTTP 流式后端；两者共用同一个
        // QwenStreamingClient，实时 UI / 草稿时间轴 / 悬浮字幕全复用。
        if mode == .realtime {
            realtime = config.engine == .local
                ? QwenStreamingClient(backend: LocalStreamingBackend(config: config))
                : QwenStreamingClient(config: config)
        } else {
            realtime = nil
        }

        sessionController = SessionRecordingController(mode: mode, processName: process.name, store: store, runner: runner, realtimeClient: realtime)

        createRecorder()
    }

    private func createRecorder() {
        guard let tap else { return }

        let audioFileURL: URL? = saveToFile ? {
            let filename = "\(tap.process.name)-\(Int(Date.now.timeIntervalSinceReferenceDate))"
            return URL.applicationSupport.appendingPathComponent(filename, conformingTo: .wav)
        }() : nil

        let newRecorder = ProcessTapRecorder(fileURL: audioFileURL, saveToFile: saveToFile, tap: tap)
        newRecorder.sink = realtime
        newRecorder.onSessionAudio = { [weak sessionController] data in
            sessionController?.appendAudio(data)
        }
        self.recorder = newRecorder
    }

    private func teardownTap() {
        subtitlePanel?.close()
        subtitlePanel = nil
        tap = nil
        recorder = nil
        sessionController = nil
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
