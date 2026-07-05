import SwiftUI

/// 所有持久化 session 的历史列表：按更新时间倒序，点击进入详情，右键删除。
@MainActor
struct SessionListView: View {
    let store: SessionStore
    let runner: TakeTranscriptionRunner

    @State private var selection: UUID?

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
                    Text("还没有历史记录").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("历史记录")
        } detail: {
            if let selection {
                ScrollView {
                    SessionDetailView(store: store, runner: runner, sessionID: selection)
                        .padding()
                }
            } else {
                Text("选择一个会话查看详情").foregroundStyle(.secondary)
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
