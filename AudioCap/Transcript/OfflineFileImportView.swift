import SwiftUI
import UniformTypeIdentifiers

/// 离线转录 · 导入文件：选一个视频/音频文件，创建一个新 session（原始文件被拷进
/// session 目录当作它唯一 take 的音频），提取音轨后走分片转写。导入成功即通过
/// onComplete 把会话交回主窗口选中——处理进度/结果都在那边的 SessionDetailView 里看。
@MainActor
struct OfflineFileImportView: View {
    let store: SessionStore
    let runner: TakeTranscriptionRunner
    let onComplete: (UUID) -> Void

    @State private var showFileImporter = false
    @State private var importError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                showFileImporter = true
            } label: {
                Label("选择音频/视频文件…", systemImage: "folder")
            }

            if let importError {
                Label(importError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.callout)
            } else {
                Text("选择一个视频或音频文件，自动提取音轨并按时间轴切片转写。")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.audiovisualContent], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            importFile(url)
        }
    }

    private func importFile(_ url: URL) {
        if let sessionID = runner.importFile(url: url, store: store) {
            importError = nil
            onComplete(sessionID)
        } else {
            importError = String(localized: "导入失败，请重试")
        }
    }
}
