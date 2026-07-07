import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 侧栏内部拖拽会话到分组用的自定义类型。用**专属 UTType**（而不是 String/URL）承载，
/// 才不会跟「拖音视频文件到侧栏导入」（`dropDestination(for: URL.self)`）互相误接。
/// 在 Info.plist 的 UTExportedTypeDeclarations 里声明，避免运行时「未声明类型」警告。
extension UTType {
    static let echoScribeSession = UTType(exportedAs: "tech.xvanturing.EchoScribe.session")
}

struct SessionTransfer: Codable, Transferable {
    let sessionID: UUID
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .echoScribeSession)
    }
}

/// 当前正被拖到的落点（用于高亮）：某个分组，或未分组区。
private enum SessionDropTarget: Equatable {
    case group(UUID)
    case ungrouped
}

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
    let onQuickRecord: () -> Void
    let onOpenSettings: () -> Void

    @State private var isDropTargeted = false
    @State private var showBatchExport = false
    /// 拖拽会话时当前高亮的落点（分组头 / 未分组头 / 组内行）。
    @State private var dropTarget: SessionDropTarget?
    /// 去抖清除高亮的任务：相邻落点切换时「离开旧的」会先于「进入新的」，中间有一帧没有落点，
    /// 立刻清就会闪；延后清、期间进入新落点就取消，高亮在整组区域内保持连续。
    @State private var dropClearTask: Task<Void, Never>?
    /// 已折叠的分组 id（内存态，类似 Finder 侧栏；折叠时不渲染成员行）。
    @State private var collapsedGroups: Set<UUID> = []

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
                if store.groups.isEmpty {
                    // 还没有任何分组：会话纯平铺，保持原样（没有可拖入的落点）。
                    ForEach(ungroupedSessions) { session in
                        sessionRow(session)
                    }
                } else {
                    // 有分组后，未分组也单列一段并给个「未分组」头——它同时是「拖出分组」的落点。
                    Section {
                        ForEach(ungroupedSessions) { session in
                            sessionRow(session)
                        }
                    } header: {
                        ungroupedHeader
                    }
                    ForEach(store.groups) { group in
                        Section {
                            if !collapsedGroups.contains(group.id) {
                                let members = sessions(in: group)
                                if members.isEmpty {
                                    emptyGroupRow(group)
                                } else {
                                    ForEach(members) { session in
                                        sessionRow(session)
                                    }
                                }
                            }
                        } header: {
                            groupHeader(group)
                        }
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
            // 给侧栏一个最小列宽：工具栏按钮（快捷录制 / ＋ / 批量导出 / 设置）挤在侧栏这段有限
            // 宽度里，列一窄就折叠进「>>」溢出菜单。定住最小宽度，保证这几个操作按钮一直平铺可见。
            .navigationSplitViewColumnWidth(min: 320, ideal: 340)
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
                    Button(action: onQuickRecord) {
                        Label("Quick Record", systemImage: "record.circle")
                    }
                    .help("Quick record — pick a window to start capturing it right away")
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

    /// 一行会话：可拖拽（拖到分组头 / 未分组头 / 组内其它行来归组），右键菜单同样能移动分组。
    /// 行本身也是落点——拖到某行 = 归入该行所属分组，等于把整个分组区域都变成可放置的大目标。
    private func sessionRow(_ session: SessionRecord) -> some View {
        SessionRow(session: session)
            // 行间距挪进落点内部：把 listRowInsets 清零、间距用内部 padding 撑，让 contentShape
            // 覆盖整格（含原本是死区的行边距）。相邻行的落点因此首尾相接，gap 也是激活/可放置的。
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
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
            .draggable(SessionTransfer(sessionID: session.id)) {
                // 自定义拖拽预览：默认快照是 SessionRow 的透明底，拖起来只飘着文字/图标。
                // 这里给一个不透明的圆角底 + 描边，拖动时是一张清楚的小卡片。
                HStack(spacing: 8) {
                    Image(systemName: session.mode == .realtime ? "waveform.badge.mic" : "doc.text.magnifyingglass")
                        .foregroundStyle(.secondary)
                    Text(session.title).lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
                )
            }
            .dropDestination(for: SessionTransfer.self) { items, _ in
                for it in items where it.sessionID != session.id {
                    store.setGroup(sessionID: it.sessionID, to: session.groupID)
                }
                clearDropTarget()
                return true
            } isTargeted: { targeted in
                setDropTarget(session.groupID.map(SessionDropTarget.group) ?? .ungrouped, active: targeted)
            }
            // 关键：显式按会话 id 打 tag。给行加了 draggable/dropDestination 后，List 无法再从
            // ForEach 元素自动推断选择身份，点选会错位到别的行；用 .tag 把选择值钉死在会话 id 上。
            .tag(session.id)
            .listRowInsets(EdgeInsets())
    }

    /// 设置/清除高亮落点。进入时立刻点亮并取消待清除；离开时**不立刻清**——相邻落点之间有一帧
    /// 空档，立刻清会闪；延后清、期间进入新落点就取消，让整组区域的高亮保持连续、不闪烁。
    private func setDropTarget(_ target: SessionDropTarget, active: Bool) {
        if active {
            dropClearTask?.cancel()
            dropClearTask = nil
            if dropTarget != target { dropTarget = target }
        } else if dropTarget == target {
            dropClearTask?.cancel()
            dropClearTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(90))
                if !Task.isCancelled { dropTarget = nil }
            }
        }
    }

    /// 落定（成功放置）后立刻清高亮，并取消任何待清除任务。
    private func clearDropTarget() {
        dropClearTask?.cancel()
        dropClearTask = nil
        dropTarget = nil
    }

    private func toggleCollapse(_ id: UUID) {
        withAnimation(.easeInOut(duration: 0.15)) {
            if collapsedGroups.contains(id) { collapsedGroups.remove(id) } else { collapsedGroups.insert(id) }
        }
    }

    /// 拖拽落点高亮背景。
    @ViewBuilder
    private func dropHighlight(_ active: Bool) -> some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(Color.accentColor.opacity(active ? 0.18 : 0))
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

    /// 分组 Section 的头：名字 + 右侧折叠按钮（类似 Finder）；右键可重命名 / 删除分组（删组不删会话）；
    /// 也是拖拽落点——把会话拖到这里就归入该分组（若已折叠则自动展开）。
    private func groupHeader(_ group: SessionGroup) -> some View {
        let collapsed = collapsedGroups.contains(group.id)
        return HStack(spacing: 6) {
            Text(group.name)
            Spacer(minLength: 0)
            Button {
                toggleCollapse(group.id)
            } label: {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(collapsed ? "Expand" : "Collapse")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(dropHighlight(dropTarget == .group(group.id)))
        .contextMenu {
            Button("Rename Group") {
                groupRenameDraft = group.name
                renamingGroupID = group.id
            }
            Button("Delete Group", role: .destructive) {
                store.deleteGroup(group.id)
            }
        }
        .dropDestination(for: SessionTransfer.self) { items, _ in
            for it in items { store.setGroup(sessionID: it.sessionID, to: group.id) }
            collapsedGroups.remove(group.id)   // 拖入时自动展开，能看到刚放进来的会话
            clearDropTarget()
            return !items.isEmpty
        } isTargeted: { targeted in
            setDropTarget(.group(group.id), active: targeted)
        }
        .listRowInsets(EdgeInsets())
    }

    /// 「未分组」Section 的头（仅在存在分组时显示）：既是分区标题，也是「拖出分组」的落点。
    private var ungroupedHeader: some View {
        HStack {
            Text("Ungrouped")
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(dropHighlight(dropTarget == .ungrouped))
        .dropDestination(for: SessionTransfer.self) { items, _ in
            for it in items { store.setGroup(sessionID: it.sessionID, to: nil) }
            clearDropTarget()
            return !items.isEmpty
        } isTargeted: { targeted in
            setDropTarget(.ungrouped, active: targeted)
        }
        .listRowInsets(EdgeInsets())
    }

    /// 空分组的占位行：也是该分组的拖拽落点，方便把第一条会话拖进一个还空着的分组。
    private func emptyGroupRow(_ group: SessionGroup) -> some View {
        Text("Empty group — move sessions here")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(dropHighlight(dropTarget == .group(group.id)))
            .dropDestination(for: SessionTransfer.self) { items, _ in
                for it in items { store.setGroup(sessionID: it.sessionID, to: group.id) }
                clearDropTarget()
                return !items.isEmpty
            } isTargeted: { targeted in
                setDropTarget(.group(group.id), active: targeted)
            }
            .listRowInsets(EdgeInsets())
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
