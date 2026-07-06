import SwiftUI

/// 实时转录展示：绑定 Qwen 流式客户端，显示当前累计文本、语种、往返延迟。
@MainActor
struct TranscriptView: View {
    let client: QwenStreamingClient

    var body: some View {
        Section {
            if let error = client.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.caption)
            }

            if client.currentText.isEmpty {
                Text(client.isConnected ? "Listening…" : "Preparing…")
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    Text(client.currentText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 60, maxHeight: 200)
            }

            if client.isConnected {
                HStack(spacing: 12) {
                    if !client.language.isEmpty {
                        Label(client.language, systemImage: "globe")
                    }
                    if client.lastRoundTripMs > 0 {
                        latencyBadge("RTT", ms: client.lastRoundTripMs)
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Image(systemName: client.isConnected ? "waveform.circle.fill" : "waveform.circle")
                    .foregroundStyle(client.isConnected ? .green : .secondary)
                Text("Live Transcript")
                    .font(.headline)
            }
        }
    }

    private func latencyBadge(_ label: String, ms: Double) -> some View {
        let color: Color = ms < 300 ? .green : ms < 800 ? .yellow : .red
        return HStack(spacing: 2) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(label): \(String(format: "%.0f", ms))ms")
        }
    }
}
