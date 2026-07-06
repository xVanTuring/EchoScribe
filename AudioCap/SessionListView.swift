import SwiftUI
import AppKit

/// 应用主界面：以会话为中心的单窗口。侧栏是所有持久化 session（按更新时间倒序），
/// 选中查看详情；工具栏「＋」弹出录制/导入面板、齿轮进设置；右键删除。
/// 支持把音视频文件直接拖进侧栏创建离线转写任务（可多个，按设置里的并发数执行）。
@MainActor
struct SessionListView: View {
    let store: SessionStore
    let runner: TakeTranscriptionRunner
    @Binding var selection: UUID?
    let onNew: () -> Void
    let onOpenSettings: () -> Void

    @State private var isDropTargeted = false

    private var selectedSessionProgress: Double? {
        guard let selection else { return nil }
        return store.session(selection)?.overallProgressFraction
    }

    var body: some View {
        NavigationSplitView {
            List(store.sessions, selection: $selection) { session in
                SessionRow(session: session)
                    .contextMenu {
                        Button("在 Finder 中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([store.directory(for: session.id)])
                        }
                        Button("删除", role: .destructive) {
                            store.delete(sessionID: session.id)
                            if selection == session.id { selection = nil }
                        }
                    }
            }
            .overlay {
                if store.sessions.isEmpty {
                    ContentUnavailableView {
                        Label("还没有会话", systemImage: "waveform")
                    } description: {
                        Text("点右上角 ＋，或把音视频文件拖进来")
                    } actions: {
                        Button("新建", systemImage: "plus", action: onNew)
                    }
                }
            }
            // 拖入文件 → 每个文件建一个离线转写任务，选中第一个。多个文件按并发额度排队执行。
            .dropDestination(for: URL.self) { urls, _ in
                let ids = urls.filter(\.isFileURL).compactMap { runner.importFile(url: $0, store: store) }
                if let first = ids.first { selection = first }
                return !ids.isEmpty
            } isTargeted: { isDropTargeted = $0 }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(.tint, lineWidth: 2)
                        .padding(4)
                        .allowsHitTesting(false)
                }
            }
            .navigationTitle("听记")
            .toolbar {
                // 当前选中会话的上传/转写进度——放工具栏而不是详情页正文里，
                // 这样滚动详情内容时也一直看得到。
                if let fraction = selectedSessionProgress {
                    ToolbarItem(placement: .status) {
                        HStack(spacing: 6) {
                            ProgressView(value: fraction).frame(width: 100)
                            Text("\(Int(fraction * 100))%")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(action: onNew) { Label("新建", systemImage: "plus") }
                        .help("新建录制或导入文件")
                }
                ToolbarItem {
                    Button(action: onOpenSettings) { Label("设置", systemImage: "gearshape") }
                        .help("服务器设置")
                }
            }
        } detail: {
            if let selection {
                // 不套外层 ScrollView：详情页自己填满这块有界高度，字幕列表成为唯一的滚动区
                // （一个窗口一个滚动条）。MediaTranscriptPlayerView 的 LazyVStack 也因此拿到有界
                // 视口、保持懒加载——详见 MediaTranscriptPlayerView 里 segmentList 的注释。
                SessionDetailView(store: store, runner: runner, sessionID: selection)
                    .padding()
            } else {
                ContentUnavailableView {
                    Label("选择一个会话", systemImage: "sidebar.left")
                } description: {
                    Text("从左侧选择会话查看详情，或点 ＋ 新建")
                }
            }
        }
    }
}

private struct SessionRow: View {
    let session: SessionRecord

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: session.mode == .realtime ? "waveform.badge.mic" : "doc.text.magnifyingglass")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title).font(.body)
                Text(session.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            statusBadge
        }
    }

    /// 图标固定放文字右边、紧贴这一行的最右侧——Label 默认图标在文字左边，
    /// 文字长度一变（"排队中"三个字 vs "4210s" 五个字符）图标位置就跟着漂移，
    /// 看起来像没对齐；图标放最后，不管文字多长图标都贴在同一条竖线上。
    @ViewBuilder
    private var statusBadge: some View {
        Group {
            switch session.overallStatus {
            case .recording:
                badge("录制中", systemImage: "record.circle.fill", color: .red)
            case .queued:
                badge("排队中", systemImage: "clock", color: .secondary)
            case .extracting:
                badge("提取音频中", systemImage: "waveform.circle", color: .orange)
            case .uploading:
                badge("上传中", systemImage: "arrow.up.circle", color: .orange)
            case .transcribing:
                badge("转写中", systemImage: "ellipsis.circle", color: .orange)
            case .done:
                badge(String(format: "%.0fs", session.totalDuration), systemImage: "checkmark.circle.fill", color: .green)
            case .failed:
                badge("失败", systemImage: "exclamationmark.triangle.fill", color: .red)
            }
        }
        .font(.caption)
    }

    private func badge(_ text: String, systemImage: String, color: some ShapeStyle) -> some View {
        HStack(spacing: 4) {
            Text(text)
            Image(systemName: systemImage)
        }
        .foregroundStyle(color)
    }
}
