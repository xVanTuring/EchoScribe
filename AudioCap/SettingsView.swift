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
                        TextField("http://192.168.31.91:8000", text: $config.realtimeBaseURL)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("实时转录服务")
                } footer: {
                    Text("对应 docker-compose.streaming.yml（qwen-asr-demo-streaming），协议 /api/start·chunk·finish")
                        .font(.caption)
                }

                Section {
                    LabeledContent("地址") {
                        TextField("http://192.168.31.91:8000", text: $config.offlineBaseURL)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                    LabeledContent("模型名") {
                        TextField("Qwen3-ASR-1.7B", text: $config.offlineModel)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("离线转录服务")
                } footer: {
                    Text("对应 docker-compose.yml（vLLM OpenAI 接口），调用 /v1/audio/transcriptions")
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
