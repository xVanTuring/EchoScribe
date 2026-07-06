import SwiftUI

/// 服务器地址与参数设置。分成「引擎与服务 / 转写 / 权限」三个标签页，
/// 不再把所有分区线性堆在一个长表单里。
@MainActor
struct SettingsView: View {
    @Bindable var config: ASRConfig
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                EngineSettingsTab(config: config)
                    .tabItem { Label("Engine & Service", systemImage: "cpu") }
                TranscriptionSettingsTab(config: config)
                    .tabItem { Label("Transcription", systemImage: "text.bubble") }
                PermissionSettingsTab()
                    .tabItem { Label("Permissions", systemImage: "lock.shield") }
            }
            .scenePadding([.horizontal, .top])

            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 560, height: 600)
    }
}

// MARK: - 引擎与服务

/// 引擎选择 + 与之相关的配置（远程地址 / 本地模型），以及通用的语言项。
/// 把引擎放最上面、下面的地址/模型随引擎切换而变——比原来「地址在前、引擎埋在中间」清楚。
private struct EngineSettingsTab: View {
    @Bindable var config: ASRConfig

    var body: some View {
        Form {
            Section {
                Picker("Engine", selection: $config.engine) {
                    ForEach(ASREngineKind.allCases) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Engine")
            } footer: {
                Text("Remote talks to a Qwen3-ASR HTTP service; Local runs Qwen3-ASR in-process (MLX/Metal), no server needed.")
                    .font(.caption)
            }

            switch config.engine {
            case .remote:
                remoteSection
            case .local:
                localSection
            }

            Section("Language") {
                LabeledContent("Language") {
                    TextField("Leave blank = auto-detect (e.g. Chinese / English)", text: $config.language)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var remoteSection: some View {
        Section {
            LabeledContent("Live") {
                TextField("http://127.0.0.1:8000", text: $config.realtimeBaseURL)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
            }
            LabeledContent("Offline") {
                TextField("http://127.0.0.1:8000", text: $config.offlineBaseURL)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
            }
            LabeledContent("API Key") {
                TextField("Leave blank = no auth", text: $config.apiKey)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
            }
        } header: {
            Text("Service Addresses")
        } footer: {
            Text("Live streams to /v1/stream/* (draft captions estimated from recording time, no timestamps); Offline posts to /v1/audio/transcriptions (sentence-level timestamps). Use the same address for both if it's one combined service.")
                .font(.caption)
        }
    }

    @ViewBuilder
    private var localSection: some View {
        Section {
            modelFolderRow(title: "ASR model folder", path: config.localASRModelPath, isAligner: false)
            LabeledContent("ASR model ID") {
                TextField(ASRConfig.defaultLocalASRModelID, text: $config.localASRModelID)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
            }
            modelFolderRow(title: "Aligner model folder", path: config.localAlignerModelPath, isAligner: true)
            LabeledContent("Aligner model ID") {
                TextField(ASRConfig.defaultLocalAlignerModelID, text: $config.localAlignerModelID)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
            }
        } header: {
            Text("Local Model")
        } footer: {
            Text("The local engine runs Qwen3-ASR in-process (MLX/Metal), no server needed. First download the models yourself (0.6B 4-bit ≈ 1.8 GB plus the aligner model), put each model's config.json, *.safetensors and tokenizer files into its own folder, then choose the folders here. The model ID drives 0.6B/1.7B and quantization-bit detection, so it must match the model you downloaded.")
                .font(.caption)
        }
    }

    /// 模型目录一行：显示已选路径（未选提示），右侧「选择…」按钮开文件夹选择器。
    private func modelFolderRow(title: LocalizedStringKey, path: String, isAligner: Bool) -> some View {
        LabeledContent(title) {
            HStack {
                Text(path.isEmpty ? String(localized: "Not selected") : path)
                    .font(.caption)
                    .foregroundStyle(path.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Choose…") { pickFolder(isAligner: isAligner) }
            }
        }
    }

    private func pickFolder(isAligner: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose the folder containing the model files (config.json, *.safetensors, tokenizer)")
        if panel.runModal() == .OK, let url = panel.url {
            config.setLocalModelDirectory(url, isAligner: isAligner)
        }
    }
}

// MARK: - 转写行为

/// 转写相关行为：离线并发数、异常退出后中断任务的处理策略。
private struct TranscriptionSettingsTab: View {
    @Bindable var config: ASRConfig

    var body: some View {
        Form {
            Section {
                Stepper(value: $config.offlineConcurrency, in: 1...6) {
                    LabeledContent("Concurrent Jobs", value: "\(config.offlineConcurrency)")
                }
            } header: {
                Text("Offline Concurrency")
            } footer: {
                Text("Number of offline transcription jobs running at once (applies when you drop multiple files). The backend GPU processes serially — this mainly controls how many files upload/decode concurrently. Default 1.")
                    .font(.caption)
            }

            Section {
                Picker("Handling", selection: $config.interruptedTaskPolicy) {
                    ForEach(InterruptedTaskPolicy.allCases) { policy in
                        Text(policy.title).tag(policy)
                    }
                }
            } header: {
                Text("Interrupted Task Recovery")
            } footer: {
                Text("Tasks stuck recording or uploading/transcribing when the app exits unexpectedly (crash or force quit) are handled this way on next launch. Defaults to prompting with a one-click resume.")
                    .font(.caption)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 权限

/// 音频采集权限的状态展示与快捷操作。用户可在这里确认 app 是否已拿到录音权限，
/// 或一键跳转系统设置管理。状态在 app 重新激活时自动复查（见 `AudioRecordingPermission`）。
private struct PermissionSettingsTab: View {
    @State private var permission = AudioRecordingPermission()

    var body: some View {
        Form {
            Section {
                LabeledContent("Audio Capture") {
                    statusLabel
                }

                switch permission.status {
                case .unknown:
                    Button("Request Access") { permission.request() }
                case .denied, .authorized:
                    Button("Open System Settings") { NSWorkspace.shared.openSystemSettings() }
                }
            } header: {
                Text("Permissions")
            } footer: {
                Text("EchoScribe needs Audio Capture permission to record audio from other apps. You can manage it anytime in System Settings › Privacy & Security.")
                    .font(.caption)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch permission.status {
        case .authorized:
            Label("Granted", systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
        case .denied:
            Label("Denied", systemImage: "xmark.seal.fill")
                .foregroundStyle(.red)
        case .unknown:
            Label("Not requested", systemImage: "questionmark.circle")
                .foregroundStyle(.secondary)
        }
    }
}
