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
                    LabeledContent("地址") {
                        TextField("http://127.0.0.1:8000", text: $config.realtimeBaseURL)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("实时转录服务")
                } footer: {
                    Text("流式转写，调用 /v1/stream/start·chunk·finish（无时间戳，用录制时间估草稿字幕）")
                        .font(.caption)
                }

                Section {
                    LabeledContent("地址") {
                        TextField("http://127.0.0.1:8000", text: $config.offlineBaseURL)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("离线转录服务")
                } footer: {
                    Text("整段转写，调用 /v1/audio/transcriptions，返回句子级时间戳。与实时是同一组合服务时可填同一地址")
                        .font(.caption)
                }

                Section("通用") {
                    LabeledContent("API Key") {
                        TextField("留空 = 不鉴权", text: $config.apiKey)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                    LabeledContent("语言") {
                        TextField("留空 = 自动检测（如 Chinese / English）", text: $config.language)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                }

                Section {
                    Picker("引擎", selection: $config.engine) {
                        ForEach(ASREngineKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)

                    if config.engine == .local {
                        modelFolderRow(title: "ASR 模型目录", path: config.localASRModelPath, isAligner: false)
                        LabeledContent("ASR 模型 ID") {
                            TextField(ASRConfig.defaultLocalASRModelID, text: $config.localASRModelID)
                                .textFieldStyle(.roundedBorder)
                                .autocorrectionDisabled()
                        }
                        modelFolderRow(title: "对齐模型目录", path: config.localAlignerModelPath, isAligner: true)
                        LabeledContent("对齐模型 ID") {
                            TextField(ASRConfig.defaultLocalAlignerModelID, text: $config.localAlignerModelID)
                                .textFieldStyle(.roundedBorder)
                                .autocorrectionDisabled()
                        }
                    }
                } header: {
                    Text("引擎（远程 / 本地）")
                } footer: {
                    Text("本地引擎在进程内跑 Qwen3-ASR（MLX/Metal），无需后端。先自行下载模型（0.6B 4bit 约 1.8G + 对齐模型），把每个模型的 config.json、*.safetensors、tokenizer 文件放进各自的文件夹，再在这里选择目录。模型 ID 决定 0.6B/1.7B 与量化位宽的识别，需与所下模型一致。")
                        .font(.caption)
                }

                Section {
                    Stepper(value: $config.offlineConcurrency, in: 1...6) {
                        LabeledContent("离线并发数", value: "\(config.offlineConcurrency)")
                    }
                } header: {
                    Text("离线并发")
                } footer: {
                    Text("同时进行的离线转写任务数（拖入多个文件时按此并发）。后端 GPU 是串行的，这里主要控制同时上传/解码的文件数。默认 1。")
                        .font(.caption)
                }

                Section {
                    Picker("处理方式", selection: $config.interruptedTaskPolicy) {
                        ForEach(InterruptedTaskPolicy.allCases) { policy in
                            Text(policy.title).tag(policy)
                        }
                    }
                } header: {
                    Text("中断任务恢复")
                } footer: {
                    Text("App 异常退出（崩溃/被杀）时卡在录制中或上传/转写中的任务，下次启动时按此策略处理。默认提示后一键恢复。")
                        .font(.caption)
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button("完成") { dismiss() }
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
                Text(path.isEmpty ? String(localized: "未选择") : path)
                    .font(.caption)
                    .foregroundStyle(path.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("选择…") { pickFolder(isAligner: isAligner) }
            }
        }
    }

    private func pickFolder(isAligner: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "选择")
        panel.message = String(localized: "选择包含模型文件（config.json、*.safetensors、tokenizer）的文件夹")
        if panel.runModal() == .OK, let url = panel.url {
            config.setLocalModelDirectory(url, isAligner: isAligner)
        }
    }
}
