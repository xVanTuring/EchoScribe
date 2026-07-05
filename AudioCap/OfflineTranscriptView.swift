import SwiftUI

/// 离线转录结果展示：录音中显示时长，停止后显示转写进度与最终文本。
@MainActor
struct OfflineTranscriptView: View {
    let client: QwenOfflineClient

    var body: some View {
        Section {
            switch client.status {
            case .idle:
                Text("按 Start 开始录音，Stop 后自动上传并转写整段音频。")
                    .foregroundStyle(.secondary)
                    .font(.callout)

            case .recording:
                HStack(spacing: 8) {
                    Image(systemName: "record.circle.fill").foregroundStyle(.red)
                    Text("录音中… 已录 \(String(format: "%.1f", client.recordedSeconds))s")
                        .monospacedDigit()
                }

            case .transcribing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("转写中…（\(String(format: "%.1f", client.recordedSeconds))s 音频）")
                }

            case .done:
                VStack(alignment: .leading, spacing: 8) {
                    ScrollView {
                        Text(client.resultText.isEmpty ? "（空结果）" : client.resultText)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 60, maxHeight: 220)

                    HStack(spacing: 12) {
                        if !client.language.isEmpty {
                            Label(client.language, systemImage: "globe")
                        }
                        Label("\(String(format: "%.1f", client.recordedSeconds))s 音频",
                              systemImage: "waveform")
                        Label("\(Int(client.elapsedMs))ms",
                              systemImage: "clock")
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }

            case .failed:
                Label(client.errorMessage ?? "转写失败", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.callout)
            }
        } header: {
            HStack {
                Image(systemName: "doc.text.magnifyingglass")
                    .foregroundStyle(client.status == .done ? .green : .secondary)
                Text("离线转写")
                    .font(.headline)
            }
        }
    }
}
