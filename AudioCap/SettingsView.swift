import SwiftUI

/// 服务器地址与参数设置。实时/离线各自独立地址。
@MainActor
struct SettingsView: View {
    @Bindable var config: ASRConfig
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("Address") {
                        TextField("http://127.0.0.1:8000", text: $config.realtimeBaseURL)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("Live Transcription Service")
                } footer: {
                    Text("Streaming transcription via /v1/stream/start·chunk·finish (no timestamps; draft captions estimated from recording time)")
                        .font(.caption)
                }

                Section {
                    LabeledContent("Address") {
                        TextField("http://127.0.0.1:8000", text: $config.offlineBaseURL)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("Offline Transcription Service")
                } footer: {
                    Text("Transcribes the whole recording via /v1/audio/transcriptions, returning sentence-level timestamps. Use the same address as realtime if it's the same combined service.")
                        .font(.caption)
                }

                Section("General") {
                    LabeledContent("API Key") {
                        TextField("Leave blank = no auth", text: $config.apiKey)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                    LabeledContent("Language") {
                        TextField("Leave blank = auto-detect (e.g. Chinese / English)", text: $config.language)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                }

                Section {
                    Picker("Engine", selection: $config.engine) {
                        ForEach(ASREngineKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)

                    if config.engine == .local {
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
                    }
                } header: {
                    Text("Engine (Remote / Local)")
                } footer: {
                    Text("The local engine runs Qwen3-ASR in-process (MLX/Metal), no server needed. First download the models yourself (0.6B 4-bit ≈ 1.8 GB plus the aligner model), put each model's config.json, *.safetensors and tokenizer files into its own folder, then choose the folders here. The model ID drives 0.6B/1.7B and quantization-bit detection, so it must match the model you downloaded.")
                        .font(.caption)
                }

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

            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 520, height: 560)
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
