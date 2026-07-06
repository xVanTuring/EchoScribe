import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 一个 session 的详情：每个 take 的状态（录制中/转写中/完成/失败重试），全部完成后
/// 显示播放器（跨 take 连续时间轴）+ 导出字幕。既用于"刚处理完就地查看"，也用于
/// 历史记录里点开回看——两种场景是同一份 UI，因为状态都来自同一个 SessionStore。
@MainActor
struct SessionDetailView: View {
    let store: SessionStore
    let runner: TakeTranscriptionRunner
    let sessionID: UUID

    @State private var exportError: String?

    var body: some View {
        if let session = store.session(sessionID) {
            VStack(alignment: .leading, spacing: 12) {
                header(session)

                ForEach(session.takes) { take in
                    takeRow(session: session, take: take)
                }

                if isPlayable(session) {
                    MediaTranscriptPlayerView(
                        urls: session.takes.map { store.audioURL(sessionID: session.id, take: $0) },
                        segments: session.globalSegments
                    )
                }

                if let exportError {
                    Text(exportError).font(.caption).foregroundStyle(.red)
                }
            }
        } else {
            Text("会话不存在").foregroundStyle(.secondary)
        }
    }

    private func header(_ session: SessionRecord) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: session.mode == .realtime ? "waveform.badge.mic" : "doc.text.magnifyingglass")
                    Text(session.title).font(.headline)
                }
                Text("\(session.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(String(format: "%.1f", session.totalDuration))s")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if session.mode == .realtime, isPlayable(session) {
                Button {
                    runner.retranscribeOffline(sessionID: session.id, store: store)
                } label: {
                    Label("离线高精度重转", systemImage: "wand.and.stars")
                }
                .help("实时字幕的时间轴是按录制时间估的草稿；离线重转会用服务端的句子级时间戳覆盖它，更准。")
            }
            if isPlayable(session) {
                Menu {
                    Button("导出 SRT 字幕…") { export(session, as: .srt) }
                    Button("导出 VTT 字幕…") { export(session, as: .vtt) }
                    Button("导出纯文本…") { export(session, as: .txt) }
                } label: {
                    Label("导出", systemImage: "square.and.arrow.up")
                }
            }
        }
    }

    @ViewBuilder
    private func takeRow(session: SessionRecord, take: TakeRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                switch take.status {
                case .recording:
                    Image(systemName: "record.circle.fill").foregroundStyle(.red)
                    Text("录制中…")
                case .queued:
                    Image(systemName: "clock").foregroundStyle(.secondary)
                    Text("排队中…").foregroundStyle(.secondary)
                case .uploading(let fraction):
                    ProgressView(value: fraction).frame(width: 120)
                    Text("上传中 ") + Text("\(Int(fraction * 100))%")
                case .transcribing(let done, let total):
                    if total > 0 {
                        ProgressView(value: Double(done), total: Double(total)).frame(width: 120)
                        Text("转写中 ") + Text("\(Int((Double(done) / Double(total)) * 100))%")
                    } else {
                        ProgressView().controlSize(.small)
                        Text("转写中…")
                    }
                case .done:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("完成") + Text("（\(String(format: "%.1f", take.duration))s）")
                case .failed(let message):
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Text(message).foregroundStyle(.red)
                    Spacer()
                    Button("重试") { runner.retry(sessionID: session.id, take: take, store: store) }
                }
            }

            // 转写进行中就把已识别的文字滚动显示出来（后端 partial），不用干等到全部结束。
            if case .transcribing = take.status, !take.segments.isEmpty {
                partialPreview(take.segments)
            }
        }
        .font(.callout)
    }

    private func partialPreview(_ segments: [TranscriptSegment]) -> some View {
        let text = segments.map(\.text).joined(separator: " ")
        return ScrollViewReader { proxy in
            ScrollView {
                Text(text)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id("partialTail")
            }
            .frame(maxHeight: 120)
            .onChange(of: segments.count) {
                withAnimation { proxy.scrollTo("partialTail", anchor: .bottom) }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    private func isPlayable(_ session: SessionRecord) -> Bool {
        !session.takes.isEmpty && session.takes.allSatisfy {
            if case .done = $0.status { true } else { false }
        }
    }

    private enum ExportFormat { case srt, vtt, txt }

    private func export(_ session: SessionRecord, as format: ExportFormat) {
        let segments = session.globalSegments
        let text: String
        let ext: String
        switch format {
        case .srt: text = SubtitleExporter.srt(segments); ext = "srt"
        case .vtt: text = SubtitleExporter.vtt(segments); ext = "vtt"
        case .txt: text = SubtitleExporter.plainText(segments); ext = "txt"
        }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = session.title + "." + ext
        panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .plainText]
        panel.begin { response in
            guard response == .OK, let saveURL = panel.url else { return }
            do {
                try text.write(to: saveURL, atomically: true, encoding: .utf8)
                exportError = nil
            } catch {
                exportError = String(localized: "导出失败：") + error.localizedDescription
            }
        }
    }
}
