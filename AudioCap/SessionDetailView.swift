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
    let live: LiveCaptureController
    let sessionID: UUID

    @State private var exportError: String?
    @State private var recordError: String?

    /// 这个会话是不是正被 live 采集编排器录着（当前 take 正在录音）。
    private var isLiveRecording: Bool { live.isRecording && live.sessionID == sessionID }
    /// 录完一段但 tap 还挂着（可「再录一段」，切走会话时才 detach 释放）。
    private var isAttachedIdle: Bool { live.isAttached && !live.isRecording && live.sessionID == sessionID }

    var body: some View {
        if let session = store.session(sessionID) {
            VStack(alignment: .leading, spacing: 12) {
                if isLiveRecording {
                    liveHeader(session)
                } else {
                    header(session)
                }

                // 录完一段、tap 还挂着：给「再录一段 / 结束」。（结束 = 释放采集资源）
                if isAttachedIdle {
                    attachedControls()
                }
                if let recordError {
                    Label(recordError, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                }

                if isLiveRecording {
                    if live.isTranscribing {
                        // 边录边长：实时字幕列表随草稿时间轴增长。
                        LiveTranscriptList(segments: session.globalSegments)
                            .frame(maxHeight: .infinity)
                    } else {
                        // 无实时字幕：离线采集（停止后转写）或实时「仅录音」（不转写）。
                        LiveRecordingPlaceholder(willTranscribeAfterStop: live.mode == .offline)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    // 单 take（导入文件/普通录制的常见情况）时状态已经并进 header 第二行了，
                    // 这里不用再重复一遍；多 take 的会话才逐条列出来。
                    if session.takes.count > 1 {
                        ForEach(session.takes) { take in
                            takeRow(session: session, take: take)
                        }
                    }

                    if hasPreview(session) {
                        // 不加 .id(session.id)：MediaTranscriptPlayerView 自己用 .task(id: urls)
                        // 在 urls 变化时换播放内容（同一个 player 换 currentItem），全部重建反而
                        // 会让视频区每次切换会话都黑一下再出现。
                        MediaTranscriptPlayerView(
                            title: session.title,
                            urls: session.takes.map { store.audioURL(sessionID: session.id, take: $0) },
                            segments: session.globalSegments
                        )
                        // 填满 header 下方的剩余高度：字幕列表因此拿到有界视口、保持懒加载，
                        // 且成为详情页里唯一的滚动区（外层已不套 ScrollView）。
                        .frame(maxHeight: .infinity)
                    }

                    if let exportError {
                        Text(exportError).font(.caption).foregroundStyle(.red)
                    }
                }
            }
            // 填满 detail 这块有界高度，让上面的 player 有剩余空间可扩展；内容不够也顶端对齐。
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            // 详情页打开时才从 SQLite 按需读回该会话的 segments（列表/启动是不含 segments 的
            // 轻量记录）。切换会话时随 sessionID 变化重跑。
            .task(id: sessionID) { await store.hydrate(sessionID) }
        } else {
            Text("Session not found").foregroundStyle(.secondary)
        }
    }

    /// 录制中的头部：会话名 + 录制控制条（计时 / 连接状态 / 悬浮字幕 / 停止）。
    /// 不显示导出/重转等录完才有意义的操作。
    private func liveHeader(_ session: SessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.badge.mic")
                Text(session.title).font(.headline)
            }
            LiveRecordingBar(live: live)
        }
    }

    /// 录完一段、tap 仍挂着时的控制：在同一会话上再录一段（时间轴连续），或结束释放采集资源。
    private func attachedControls() -> some View {
        HStack(spacing: 10) {
            Button {
                do {
                    recordError = nil
                    try live.recordAnotherTake()
                } catch {
                    recordError = error.localizedDescription
                }
            } label: {
                Label("Record Another Take", systemImage: "record.circle")
            }
            Button("Finish") { live.detach() }
            Spacer()
        }
        .font(.callout)
    }

    private func header(_ session: SessionRecord) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: session.mode == .realtime ? "waveform.badge.mic" : "doc.text.magnifyingglass")
                    Text(session.title).font(.headline)
                }
                // 单 take 时把它的状态直接拼到日期/时长这一行后面，省一整行；
                // 多 take 没有单一状态可拼，各自的状态在下面 takeRow 里逐条列。
                HStack(spacing: 4) {
                    Text("\(session.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(String(format: "%.1f", session.totalDuration))s")
                    if session.takes.count == 1, let take = session.takes.first {
                        Text("·")
                        statusIndicator(take)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if session.takes.count == 1, let take = session.takes.first {
                actionButton(session: session, take: take)
            }
            if session.mode == .realtime, isPlayable(session) {
                Button {
                    runner.retranscribeOffline(sessionID: session.id, store: store)
                } label: {
                    Label("High-Accuracy Offline Re-transcribe", systemImage: "wand.and.stars")
                }
                .help("The live captions' timeline is a draft estimated from recording time. Offline re-transcription replaces it with the server's sentence-level timestamps for higher accuracy.")
            }
            if isPlayable(session) {
                Menu {
                    Button("Export SRT Subtitles…") { export(session, as: .srt) }
                    Button("Export VTT Subtitles…") { export(session, as: .vtt) }
                    Button("Export Plain Text…") { export(session, as: .txt) }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
            }
        }
    }

    /// 只是图标+状态文字（不带时长/按钮），单 take 拼进 header 第二行、
    /// 多 take 的 takeRow 都用这份，两处的状态展示保持一致。
    @ViewBuilder
    private func statusIndicator(_ take: TakeRecord) -> some View {
        switch take.status {
        case .recording:
            Image(systemName: "record.circle.fill").foregroundStyle(.red)
            Text("Recording…")
        case .queued:
            Image(systemName: "clock").foregroundStyle(.secondary)
            Text("Queued…").foregroundStyle(.secondary)
        case .extracting:
            ProgressView().controlSize(.small)
            Text("Extracting Audio…")
        case .uploading(let fraction):
            ProgressView().controlSize(.small)
            Text("Uploading ") + Text("\(Int(fraction * 100))%")
        case .transcribing(let done, let total):
            ProgressView().controlSize(.small)
            if total > 0 {
                Text("Transcribing ") + Text("\(Int((Double(done) / Double(total)) * 100))%")
            } else {
                Text("Transcribing…")
            }
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text("Done")
        case .failed(let message):
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            Text(message).foregroundStyle(.red)
        }
    }

    /// 「重试」/「重新转写」——只有 .failed / .done 才有，其余状态没有可点的操作。
    @ViewBuilder
    private func actionButton(session: SessionRecord, take: TakeRecord) -> some View {
        switch take.status {
        case .done:
            Button("Re-transcribe") { runner.retry(sessionID: session.id, take: take, store: store) }
        case .failed:
            Button("Retry") { runner.retry(sessionID: session.id, take: take, store: store) }
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func takeRow(session: SessionRecord, take: TakeRecord) -> some View {
        HStack(spacing: 8) {
            statusIndicator(take)
            if case .done = take.status {
                Text("（\(String(format: "%.1f", take.duration))s）").foregroundStyle(.secondary)
            }
            Spacer()
            actionButton(session: session, take: take)
        }
        .font(.callout)
    }

    private func isPlayable(_ session: SessionRecord) -> Bool {
        !session.takes.isEmpty && session.takes.allSatisfy {
            if case .done = $0.status { true } else { false }
        }
    }

    /// 要不要展示「播放器 + 分段列表」。判定只依赖**轻量记录里就有的信息**（take 状态、内存里的
    /// partial segments），刻意**不依赖 hydrate 之后才回来的 segments**——否则切到一个还没 hydrate
    /// 的已完成会话时，会有一帧 segments 还是空、hasPreview 变 false，整个 MediaTranscriptPlayerView
    /// （连同它 @State 里的 AVPlayer）被移出视图树，hydrate 完又重新建一遍 → 视频区闪一下。
    /// 用 status 判定后 player 容器在切换前后保持挂载，只换 currentItem，不再闪。
    private func hasPreview(_ session: SessionRecord) -> Bool {
        // 录制中的 take 音频还没落盘完，不能播。
        if session.takes.contains(where: { if case .recording = $0.status { true } else { false } }) {
            return false
        }
        // 已完成的 take 一定有音频可播、也迟早有字幕：用轻量 status 就能判定，不必等 segments。
        if session.takes.contains(where: { if case .done = $0.status { true } else { false } }) {
            return true
        }
        // 转写中的 partial 结果已在内存 segments 里（不需要 hydrate），有就显示。
        return session.takes.contains { !$0.segments.isEmpty }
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
                exportError = String(localized: "Export failed: ") + error.localizedDescription
            }
        }
    }
}
