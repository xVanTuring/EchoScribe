import SwiftUI

/// 启动后的模式选择页：实时转录 / 离线转录，并选引擎（远程服务 / 本地模型）。
@MainActor
struct ModeSelectionView: View {
    @Bindable var config: ASRConfig
    let onSelect: (TranscriptionMode) -> Void

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 6) {
                Image(systemName: "waveform")
                    .font(.system(size: 40, weight: .semibold))
                    .foregroundStyle(.tint)
                Text("Choose Transcription Mode")
                    .font(.largeTitle.bold())
                Text("Powered by Qwen3-ASR")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            // 引擎：远程 HTTP 服务，或进程内本地原生模型。与下面的模式（实时/离线）正交。
            Picker("Engine", selection: $config.engine) {
                ForEach(ASREngineKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 320)

            HStack(spacing: 16) {
                ForEach(TranscriptionMode.allCases) { mode in
                    Button { onSelect(mode) } label: {
                        modeCard(mode)
                    }
                    .buttonStyle(.plain)
                }
            }

            // 底部只读信息：远程显示服务器地址；本地显示模型配置状态。改配置走右上角齿轮。
            Group {
                switch config.engine {
                case .remote:
                    VStack(spacing: 2) {
                        Text("Live: ") + Text(config.realtimeBaseURL)
                        Text("Offline: ") + Text(config.offlineBaseURL)
                    }
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                case .local:
                    if config.localModelsConfigured {
                        Label("Local model configured", systemImage: "checkmark.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Label("No local model folder selected — configure it in Settings", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func modeCard(_ mode: TranscriptionMode) -> some View {
        VStack(spacing: 12) {
            Image(systemName: mode.systemImage)
                .font(.system(size: 44, weight: .medium))
                .foregroundStyle(.tint)
                .frame(height: 52)
            Text(LocalizedStringKey(mode.title))
                .font(.title2.bold())
                .foregroundStyle(.primary)
            Text(LocalizedStringKey(mode.subtitle))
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
