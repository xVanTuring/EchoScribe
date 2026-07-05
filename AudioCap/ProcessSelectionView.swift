import SwiftUI

private enum OfflineSource: Hashable {
    case liveCapture
    case importFile
}

@MainActor
struct ProcessSelectionView: View {
    let mode: TranscriptionMode
    let config: ASRConfig
    let onChangeMode: () -> Void
    let onOpenSettings: () -> Void

    @State private var processController = AudioProcessController()
    @State private var tap: ProcessTap?
    @State private var recorder: ProcessTapRecorder?

    // 每个模式各自的客户端（tap 建立时创建一次，跨 recorder 重建复用，保证结果不被清空）
    @State private var realtime: QwenStreamingClient?
    @State private var offline: QwenOfflineClient?

    @State private var selectedProcess: AudioProcess?
    @State private var saveToFile = false
    @State private var subtitlePanel: FloatingSubtitlePanel?

    // 离线模式下二选一：采集运行中的 App，或直接导入现成的音视频文件
    @State private var offlineSource: OfflineSource = .liveCapture

    var body: some View {
        Form {
            headerSection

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
                        RecordingView(recorder: recorder)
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
    }

    // MARK: - Sections

    private var offlineSourceSection: some View {
        Section {
            Picker("音频来源", selection: $offlineSource) {
                Text("采集运行中的 App").tag(OfflineSource.liveCapture)
                Text("导入音频/视频文件").tag(OfflineSource.importFile)
            }
            .pickerStyle(.segmented)
            .disabled(recorder?.isRecording == true)
        }
    }

    private var importFileSection: some View {
        Section {
            OfflineFileImportView(config: config)
        } header: {
            Text("导入文件转写").font(.headline)
        }
    }

    private var headerSection: some View {
        Section {
            HStack {
                Label(mode.title, systemImage: mode.systemImage)
                    .font(.headline)
                Spacer()
                Button {
                    // 切换模式前先停当前录制
                    recorder?.stop()
                    teardownTap()
                    onChangeMode()
                } label: {
                    Label("切换模式", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(recorder?.isRecording == true)

                Button {
                    onOpenSettings()
                } label: {
                    Image(systemName: "gearshape")
                }
            }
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
                        Text(group.title)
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
            Toggle("同时保存音频文件", isOn: $saveToFile)
                .disabled(recorder?.isRecording == true)
        } header: {
            Text("Options").font(.headline)
        }
    }

    @ViewBuilder
    private var transcriptSection: some View {
        switch mode {
        case .realtime:
            if let realtime {
                TranscriptView(client: realtime)

                if recorder?.isRecording == true {
                    Button {
                        if subtitlePanel == nil {
                            subtitlePanel = FloatingSubtitlePanel(client: realtime)
                        }
                        subtitlePanel?.show()
                    } label: {
                        Label("悬浮字幕", systemImage: "text.bubble")
                    }
                }
            }
        case .offline:
            if let offline {
                OfflineTranscriptView(client: offline)
            }
        }
    }

    // MARK: - Lifecycle

    private func setupRecording(for process: AudioProcess) {
        let newTap = ProcessTap(process: process)
        self.tap = newTap
        newTap.activate()

        // 按模式创建对应客户端（一次），供整个会话复用
        switch mode {
        case .realtime:
            realtime = QwenStreamingClient(config: config)
            offline = nil
        case .offline:
            offline = QwenOfflineClient(config: config)
            realtime = nil
        }

        createRecorder()
    }

    private func createRecorder() {
        guard let tap else { return }

        let audioFileURL: URL? = saveToFile ? {
            let filename = "\(tap.process.name)-\(Int(Date.now.timeIntervalSinceReferenceDate))"
            return URL.applicationSupport.appendingPathComponent(filename, conformingTo: .wav)
        }() : nil

        let newRecorder = ProcessTapRecorder(fileURL: audioFileURL, saveToFile: saveToFile, tap: tap)
        switch mode {
        case .realtime: newRecorder.sink = realtime
        case .offline:  newRecorder.sink = offline
        }
        self.recorder = newRecorder
    }

    private func teardownTap() {
        subtitlePanel?.close()
        subtitlePanel = nil
        tap = nil
        recorder = nil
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
