import SwiftUI
import AppKit

/// 应用主界面：以会话为中心的单窗口。侧栏是所有持久化 session（按更新时间倒序），
/// 选中查看详情；工具栏「＋」弹出录制/导入面板、齿轮进设置；右键重命名/删除。
/// 支持把音视频文件直接拖进侧栏创建离线转写任务（可多个，按设置里的并发数执行）。
@MainActor
struct SessionListView: View {
    let store: SessionStore
    let runner: TakeTranscriptionRunner
    let live: LiveCaptureController
    @Binding var selection: UUID?
    let onNew: () -> Void
    let onOpenSettings: () -> Void

    @State private var isDropTargeted = false
    @State private var showBatchExport = false

    // 重命名会话：右键菜单触发一个带输入框的 alert。
    @State private var renamingSessionID: UUID?
    @State private var renameDraft = ""

    // 分组：新建分组 alert（可携带一个待移入的会话）、重命名分组 alert。
    @State private var isCreatingGroup = false
    @State private var groupNameDraft = ""
    @State private var moveToNewGroupSession: UUID?
    @State private var renamingGroupID: UUID?
    @State private var groupRenameDraft = ""

    private var selectedSessionProgress: Double? {
        guard let selection else { return nil }
        return store.session(selection)?.overallProgressFraction
    }

    /// 重命名 alert 的显隐由「有没有待重命名的会话」驱动；关闭时清空。
    private var isRenamingBinding: Binding<Bool> {
        Binding(
            get: { renamingSessionID != nil },
            set: { if !$0 { renamingSessionID = nil } }
        )
    }

    private var isRenamingGroupBinding: Binding<Bool> {
        Binding(
            get: { renamingGroupID != nil },
            set: { if !$0 { renamingGroupID = nil } }
        )
    }

    // MARK: - 分组分桶

    private var groupedIDs: Set<UUID> { Set(store.groups.map(\.id)) }

    /// 未分组会话（含 groupID 指向已删除分组的防御性回落）：平铺在侧栏顶部。
    private var ungroupedSessions: [SessionRecord] {
        store.sessions.filter { $0.groupID == nil || !groupedIDs.contains($0.groupID!) }
    }

    /// 某分组内的会话，沿用 store.sessions 的 updatedAt 倒序。
    private func sessions(in group: SessionGroup) -> [SessionRecord] {
        store.sessions.filter { $0.groupID == group.id }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                // 未分组会话平铺在顶部；每个分组是一个可折叠的 Section。
                ForEach(ungroupedSessions) { session in
                    sessionRow(session)
                }
                ForEach(store.groups) { group in
                    Section {
                        let members = sessions(in: group)
                        if members.isEmpty {
                            Text("Empty group — move sessions here")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(members) { session in
                                sessionRow(session)
                            }
                        }
                    } header: {
                        groupHeader(group)
                    }
                }
            }
            // 提交时用 renamingSessionID 定位要改的会话。
            .alert("Rename Session", isPresented: isRenamingBinding) {
                TextField("Name", text: $renameDraft)
                Button("Cancel", role: .cancel) { renamingSessionID = nil }
                Button("Save") {
                    if let id = renamingSessionID {
                        store.rename(sessionID: id, to: renameDraft)
                    }
                    renamingSessionID = nil
                }
            } message: {
                Text("Enter a new name for this session")
            }
            // 新建分组：若 moveToNewGroupSession 有值，建好后顺带把那个会话移进去。
            .alert("New Group", isPresented: $isCreatingGroup) {
                TextField("Group Name", text: $groupNameDraft)
                Button("Cancel", role: .cancel) { moveToNewGroupSession = nil }
                Button("Create") {
                    if let group = store.createGroup(name: groupNameDraft),
                       let sid = moveToNewGroupSession {
                        store.setGroup(sessionID: sid, to: group.id)
                    }
                    moveToNewGroupSession = nil
                }
            }
            .alert("Rename Group", isPresented: isRenamingGroupBinding) {
                TextField("Group Name", text: $groupRenameDraft)
                Button("Cancel", role: .cancel) { renamingGroupID = nil }
                Button("Save") {
                    if let id = renamingGroupID { store.renameGroup(id, to: groupRenameDraft) }
                    renamingGroupID = nil
                }
            }
            .overlay {
                if store.sessions.isEmpty {
                    ContentUnavailableView {
                        Label("No Sessions Yet", systemImage: "waveform")
                    } description: {
                        Text("Tap the + in the top right, or drop an audio/video file here")
                    } actions: {
                        Button("New", systemImage: "plus", action: onNew)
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
            .navigationTitle("EchoScribe")
            // 给侧栏一个最小列宽：工具栏按钮（＋ / 批量导出 / 设置）挤在侧栏这段有限宽度里，
            // 列一窄它们就折叠进「>>」溢出菜单。定住最小宽度，保证这几个操作按钮一直平铺可见。
            .navigationSplitViewColumnWidth(min: 280, ideal: 300)
            // 侧栏底部固定一个「新建分组」入口（macOS 惯例，如「备忘录」的新建文件夹）：
            // moveToNewGroupSession = nil → 只建空分组，不携带会话；建好后右键分组头改名/删除、
            // 或右键会话「移动到分组」把它放进来。
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button {
                        moveToNewGroupSession = nil
                        groupNameDraft = ""
                        isCreatingGroup = true
                    } label: {
                        Label("New Group", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
            }
            .sheet(isPresented: $showBatchExport) {
                BatchExportView(store: store) { showBatchExport = false }
            }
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
                    Button(action: onNew) { Label("New", systemImage: "plus") }
                        .help("New recording or file import")
                }
                ToolbarItem {
                    Button { showBatchExport = true } label: {
                        Label("Batch Export", systemImage: "square.and.arrow.up.on.square")
                    }
                    .help("Export subtitles/text for multiple sessions at once")
                }
                ToolbarItem {
                    Button(action: onOpenSettings) { Label("Settings", systemImage: "gearshape") }
                        .help("Server Settings")
                }
            }
        } detail: {
            if let selection {
                // 不套外层 ScrollView：详情页自己填满这块有界高度，字幕列表成为唯一的滚动区
                // （一个窗口一个滚动条）。MediaTranscriptPlayerView 的 LazyVStack 也因此拿到有界
                // 视口、保持懒加载——详见 MediaTranscriptPlayerView 里 segmentList 的注释。
                SessionDetailView(store: store, runner: runner, live: live, sessionID: selection)
                    .padding()
            } else {
                ContentUnavailableView {
                    Label("Select a Session", systemImage: "sidebar.left")
                } description: {
                    Text("Select a session on the left to view its details, or tap + to start a new one")
                }
            }
        }
    }

    // MARK: - 行 / 分组头

    /// 一行会话（含右键菜单：重命名 / 移动到分组 / 在访达显示 / 删除）。
    private func sessionRow(_ session: SessionRecord) -> some View {
        SessionRow(session: session)
            .contextMenu {
                Button("Rename") {
                    renameDraft = session.title
                    renamingSessionID = session.id
                }
                moveToGroupMenu(session)
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([store.directory(for: session.id)])
                }
                Button("Delete", role: .destructive) {
                    store.delete(sessionID: session.id)
                    if selection == session.id { selection = nil }
                }
            }
    }

    /// 「移动到分组」子菜单：新建分组、切到已有分组（打勾表示当前所属）、移出分组。
    @ViewBuilder
    private func moveToGroupMenu(_ session: SessionRecord) -> some View {
        Menu("Move to Group") {
            Button("New Group…") {
                moveToNewGroupSession = session.id
                groupNameDraft = ""
                isCreatingGroup = true
            }
            if !store.groups.isEmpty {
                Divider()
                ForEach(store.groups) { group in
                    Button {
                        store.setGroup(sessionID: session.id, to: group.id)
                    } label: {
                        if session.groupID == group.id {
                            Label(group.name, systemImage: "checkmark")
                        } else {
                            Text(group.name)
                        }
                    }
                }
            }
            if session.groupID != nil {
                Divider()
                Button("Remove from Group") {
                    store.setGroup(sessionID: session.id, to: nil)
                }
            }
        }
    }

    /// 分组 Section 的头：名字 + 成员数，右键可重命名 / 删除分组（删组不删会话）。
    private func groupHeader(_ group: SessionGroup) -> some View {
        HStack {
            Text(group.name)
            Spacer()
            Text("\(sessions(in: group).count)")
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
        .contextMenu {
            Button("Rename Group") {
                groupRenameDraft = group.name
                renamingGroupID = group.id
            }
            Button("Delete Group", role: .destructive) {
                store.deleteGroup(group.id)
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
                badge("Recording", systemImage: "record.circle.fill", color: .red)
            case .queued:
                badge("Queued", systemImage: "clock", color: .secondary)
            case .extracting:
                badge("Extracting Audio", systemImage: "waveform.circle", color: .orange)
            case .uploading:
                badge("Uploading", systemImage: "arrow.up.circle", color: .orange)
            case .transcribing:
                badge("Transcribing", systemImage: "ellipsis.circle", color: .orange)
            case .done:
                badge(String(format: "%.0fs", session.totalDuration), systemImage: "checkmark.circle.fill", color: .green)
            case .failed:
                badge("Failed", systemImage: "exclamationmark.triangle.fill", color: .red)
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
