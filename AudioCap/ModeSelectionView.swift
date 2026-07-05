import SwiftUI

/// 启动后的模式选择页：实时转录 / 离线转录。
@MainActor
struct ModeSelectionView: View {
    let config: ASRConfig
    let onSelect: (TranscriptionMode) -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 6) {
                Image(systemName: "waveform")
                    .font(.system(size: 40, weight: .semibold))
                    .foregroundStyle(.tint)
                Text("选择转录模式")
                    .font(.largeTitle.bold())
                Text("接入 Qwen3-ASR 服务")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 16) {
                ForEach(TranscriptionMode.allCases) { mode in
                    Button { onSelect(mode) } label: {
                        modeCard(mode)
                    }
                    .buttonStyle(.plain)
                }
            }

            Button {
                onOpenSettings()
            } label: {
                Label("服务器设置", systemImage: "gearshape")
            }
            .controlSize(.large)

            VStack(spacing: 2) {
                Text("实时：\(config.realtimeBaseURL)")
                Text("离线：\(config.offlineBaseURL)")
            }
            .font(.caption.monospaced())
            .foregroundStyle(.tertiary)
        }
        .padding(40)
        .frame(minWidth: 620, minHeight: 460)
    }

    private func modeCard(_ mode: TranscriptionMode) -> some View {
        VStack(spacing: 12) {
            Image(systemName: mode.systemImage)
                .font(.system(size: 44, weight: .medium))
                .foregroundStyle(.tint)
                .frame(height: 52)
            Text(mode.title)
                .font(.title2.bold())
                .foregroundStyle(.primary)
            Text(mode.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 230, height: 200)
        .padding(16)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(.secondary.opacity(0.25), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 16))
    }
}
