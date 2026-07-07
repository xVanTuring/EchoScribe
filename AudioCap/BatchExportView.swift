import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 批量导出：从标题栏按钮弹出，勾选多条已完成会话，一次性把它们的字幕/文本导出到一个文件夹
/// （每条会话一个文件，文件名 = 会话标题）。复用详情页单条导出的 `SubtitleExporter`。
@MainActor
struct BatchExportView: View {
    let store: SessionStore
    let onClose: () -> Void

    /// 导出格式，跟详情页单条导出的三种一致。
    enum Format: String, CaseIterable, Identifiable {
        case srt, vtt, txt
        var id: String { rawValue }
        var label: LocalizedStringKey {
            switch self {
            case .srt: "SRT Subtitles"
            case .vtt: "VTT Subtitles"
            case .txt: "Plain Text"
            }
        }
    }

    @State private var selected: Set<UUID> = []
    @State private var format: Format = .srt
    @State private var isExporting = false
    @State private var resultMessage: String?

    /// 只列**全部 take 都已完成**的会话——录制中/转写中/失败的没有可靠字幕可导。
    private var exportableSessions: [SessionRecord] {
        store.sessions.filter { session in
            !session.takes.isEmpty && session.takes.allSatisfy {
                if case .done = $0.status { true } else { false }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if exportableSessions.isEmpty {
                emptyState
            } else {
                sessionList
            }
            Divider()
            footer
        }
        .frame(width: 480, height: 540)
    }

    // MARK: - 头部

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Batch Export").font(.headline)
                Text("Select sessions to export their transcripts")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !exportableSessions.isEmpty {
                Button(allSelected ? "Deselect All" : "Select All") {
                    if allSelected {
                        selected.removeAll()
                    } else {
                        selected = Set(exportableSessions.map(\.id))
                    }
                }
                .buttonStyle(.link)
            }
        }
        .padding(12)
    }

    private var allSelected: Bool {
        !exportableSessions.isEmpty && selected.count == exportableSessions.count
    }

    // MARK: - 列表

    private var sessionList: some View {
        List {
            ForEach(exportableSessions) { session in
                Toggle(isOn: binding(for: session.id)) {
                    HStack(spacing: 8) {
                        Image(systemName: session.mode == .realtime ? "waveform.badge.mic" : "doc.text.magnifyingglass")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(session.title).lineLimit(1)
                            Text("\(session.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(String(format: "%.0fs", session.totalDuration))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
        }
    }

    private func binding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { selected.contains(id) },
            set: { if $0 { selected.insert(id) } else { selected.remove(id) } }
        )
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray").font(.largeTitle).foregroundStyle(.secondary)
            Text("No finished sessions to export").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 底部

    private var footer: some View {
        HStack(spacing: 12) {
            Picker("Format", selection: $format) {
                ForEach(Format.allCases) { Text($0.label).tag($0) }
            }
            .fixedSize()
            if let resultMessage {
                Text(resultMessage).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            } else {
                Text("\(selected.count) selected").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel", action: onClose)
            Button("Export…", action: export)
                .buttonStyle(.borderedProminent)
                .disabled(selected.isEmpty || isExporting)
        }
        .padding(12)
    }

    // MARK: - 导出

    private func export() {
        // 用当前列表顺序过滤出勾选项，保证导出顺序稳定。
        let ids = exportableSessions.map(\.id).filter(selected.contains)
        guard !ids.isEmpty else { return }

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Export")
        panel.message = String(localized: "Choose a folder to export the selected transcripts")
        panel.begin { response in
            guard response == .OK, let dir = panel.url else { return }
            Task { await performExport(ids: ids, to: dir) }
        }
    }

    private func performExport(ids: [UUID], to dir: URL) async {
        isExporting = true
        defer { isExporting = false }

        var usedNames = Set<String>()
        var okCount = 0
        var failCount = 0
        for id in ids {
            // 列表/启动是不含 segments 的轻量记录；导出前按需 hydrate 把 segments 读回。
            await store.hydrate(id)
            guard let session = store.session(id) else { failCount += 1; continue }
            let segments = session.globalSegments
            let text: String
            switch format {
            case .srt: text = SubtitleExporter.srt(segments)
            case .vtt: text = SubtitleExporter.vtt(segments)
            case .txt: text = SubtitleExporter.plainText(segments)
            }
            let filename = uniqueFilename(base: sanitize(session.title), ext: format.rawValue, used: &usedNames)
            do {
                try text.write(to: dir.appendingPathComponent(filename), atomically: true, encoding: .utf8)
                okCount += 1
            } catch {
                failCount += 1
            }
        }

        if failCount == 0 {
            NSWorkspace.shared.activateFileViewerSelecting([dir])
            onClose()
        } else {
            resultMessage = String(format: String(localized: "Exported %lld, failed %lld"), okCount, failCount)
        }
    }

    /// 会话标题当文件名：去掉路径分隔符等非法字符；为空回落到「Untitled」。
    private func sanitize(_ name: String) -> String {
        let cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(localized: "Untitled") : trimmed
    }

    /// 同名会话追加「 (2)」「 (3)」……避免互相覆盖（大小写不敏感，跟 APFS 默认行为一致）。
    private func uniqueFilename(base: String, ext: String, used: inout Set<String>) -> String {
        var candidate = "\(base).\(ext)"
        var n = 2
        while used.contains(candidate.lowercased()) {
            candidate = "\(base) (\(n)).\(ext)"
            n += 1
        }
        used.insert(candidate.lowercased())
        return candidate
    }
}
