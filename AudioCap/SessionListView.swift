import SwiftUI

/// 应用主界面：以会话为中心的单窗口。侧栏是所有持久化 session（按更新时间倒序），
/// 选中查看详情；工具栏「＋」弹出录制/导入面板、齿轮进设置；右键删除。
@MainActor
struct SessionListView: View {
    let store: SessionStore
    let runner: TakeTranscriptionRunner
    @Binding var selection: UUID?
    let onNew: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        NavigationSplitView {
            List(store.sessions, selection: $selection) { session in
                SessionRow(session: session)
                    .contextMenu {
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
                        Text("点右上角 ＋ 开始录制或导入文件")
                    } actions: {
                        Button("新建", systemImage: "plus", action: onNew)
                    }
                }
            }
            .navigationTitle("AudioCap")
            .toolbar {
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
                ScrollView {
                    SessionDetailView(store: store, runner: runner, sessionID: selection)
                        .padding()
                }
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

    @ViewBuilder
    private var statusBadge: some View {
        Group {
            switch session.overallStatus {
            case .recording:
                Label("录制中", systemImage: "record.circle.fill").foregroundStyle(.red)
            case .uploading:
                Label("上传中", systemImage: "arrow.up.circle").foregroundStyle(.orange)
            case .transcribing:
                Label("转写中", systemImage: "ellipsis.circle").foregroundStyle(.orange)
            case .done:
                Label(String(format: "%.0fs", session.totalDuration), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed:
                Label("失败", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
        }
        .font(.caption)
    }
}
