import SwiftUI

/// 主窗口里「正在录制」的控制条：红点 + 计时 + 语种/RTT/重连状态 + 悬浮字幕 + 停止。
/// 实时和离线采集共用；离线没有流式客户端，只显示计时。
@MainActor
struct LiveRecordingBar: View {
    let live: LiveCaptureController

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "record.circle.fill")
                .foregroundStyle(.red)
                .font(.title2)
                .symbolEffect(.pulse, options: .repeating)

            VStack(alignment: .leading, spacing: 2) {
                Text("Recording…").font(.headline)
                statusLine
            }

            Spacer()

            if live.isTranscribing {
                Button {
                    live.showFloatingSubtitles()
                } label: {
                    Label("Floating Subtitles", systemImage: "text.bubble")
                }
                .controlSize(.small)
            }

            Button {
                live.stopTake()
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .keyboardShortcut(".", modifiers: .command)
        }
        .padding(12)
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.red.opacity(0.25)))
    }

    @ViewBuilder
    private var statusLine: some View {
        HStack(spacing: 10) {
            Label(LiveTime.hms(live.elapsed), systemImage: "clock")
                .monospacedDigit()

            if let client = live.streamingClient {
                if client.isReconnecting {
                    Label("Reconnecting…", systemImage: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.orange)
                } else if client.isConnected {
                    if !client.language.isEmpty {
                        Label(client.language, systemImage: "globe")
                    }
                    if client.lastRoundTripMs > 0 {
                        latencyBadge(client.lastRoundTripMs)
                    }
                } else {
                    Label("Connecting…", systemImage: "waveform")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func latencyBadge(_ ms: Double) -> some View {
        let color: Color = ms < 300 ? .green : ms < 800 ? .yellow : .red
        return HStack(spacing: 3) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(Int(ms))ms").monospacedDigit()
        }
    }
}

/// 录制中的实时字幕列表：随草稿 segments 增长自动滚到底。只读（音频还没落盘完，不能 seek 播放）。
@MainActor
struct LiveTranscriptList: View {
    let segments: [TranscriptSegment]

    /// 既跟随「新句子出现」（count 变），也跟随「最后一句在增长」（末句文本长度变）自动滚到底。
    private var followKey: String {
        "\(segments.count)-\(segments.last?.text.count ?? 0)"
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(segments) { seg in
                        LiveSegmentRow(segment: seg, isLast: seg.id == segments.last?.id)
                            .id(seg.id)
                    }
                }
                .padding(.vertical, 4)
            }
            .overlay {
                if segments.isEmpty {
                    ContentUnavailableView {
                        Label("Listening…", systemImage: "ear")
                    } description: {
                        Text("Captions will appear here as you speak.")
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
            .onChange(of: followKey) {
                guard let id = segments.last?.id else { return }
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
    }
}

private struct LiveSegmentRow: View {
    let segment: TranscriptSegment
    let isLast: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(LiveTime.hms(segment.start))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .leading)
            Text(segment.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .foregroundStyle(isLast ? .primary : .secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

/// 无实时字幕时的录制占位：离线采集（停止后整段转写）或实时「仅录音」（不转写）。
/// `willTranscribeAfterStop` 区分这两种，给出不同说明。
@MainActor
struct LiveRecordingPlaceholder: View {
    let willTranscribeAfterStop: Bool

    var body: some View {
        ContentUnavailableView {
            Label("Recording…", systemImage: "waveform.badge.mic")
        } description: {
            if willTranscribeAfterStop {
                Text("Audio is being captured. It will be transcribed after you stop.")
            } else {
                Text("Recording audio only — no transcription. You can transcribe it later from the session.")
            }
        }
    }
}

enum LiveTime {
    /// 秒 → mm:ss，超过一小时用 h:mm:ss。
    static func hms(_ t: TimeInterval) -> String {
        let total = Int(max(0, t))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
