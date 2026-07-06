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
        .frame(width: 520, height: 440)
    }
}
