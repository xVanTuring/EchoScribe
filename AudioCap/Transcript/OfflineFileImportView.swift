import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 离线转录 · 导入文件：选一个视频/音频文件，切片转写出带时间轴的 Transcript，
/// 完成后可导出 SRT/VTT 字幕，也能直接在内置播放器里边播边看字幕、点字幕跳转。
@MainActor
struct OfflineFileImportView: View {
    let config: ASRConfig

    @State private var transcriber: MediaFileTranscriber?
    @State private var showFileImporter = false
    @State private var exportError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    showFileImporter = true
                } label: {
                    Label("选择音频/视频文件…", systemImage: "folder")
                }
                .disabled(isBusy)

                if let transcriber, let url = transcriber.sourceURL {
                    FileProxyView(url: url)
                }

                Spacer()

                if let transcriber, transcriber.status == .done {
                    Menu {
                        Button("导出 SRT 字幕…") { export(transcriber, as: .srt) }
                        Button("导出 VTT 字幕…") { export(transcriber, as: .vtt) }
                    } label: {
                        Label("导出字幕", systemImage: "square.and.arrow.up")
                    }
                }
            }

            statusView

            if let transcriber, let url = transcriber.sourceURL, let transcript = transcriber.transcript {
                MediaTranscriptPlayerView(url: url, transcript: transcript)
            }
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.audiovisualContent], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            startTranscribing(url)
        }
    }

    private var isBusy: Bool {
        guard let transcriber else { return false }
        switch transcriber.status {
        case .extracting, .transcribing: return true
        default: return false
        }
    }

    @ViewBuilder
    private var statusView: some View {
        if let transcriber {
            switch transcriber.status {
            case .idle:
                Text("选择一个视频或音频文件，自动提取音轨并按时间轴切片转写。")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            case .extracting:
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("解析音轨…") }
            case .transcribing(let done, let total):
                HStack(spacing: 8) {
                    ProgressView(value: Double(done), total: Double(max(total, 1))).frame(width: 160)
                    Text("转写中 \(done)/\(total) 段")
                }
            case .done:
                if let transcript = transcriber.transcript, transcript.segments.isEmpty {
                    Text("未识别到有效文本").foregroundStyle(.secondary)
                }
            case .failed:
                Label(transcriber.errorMessage ?? "转写失败", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        } else {
            Text("选择一个视频或音频文件，自动提取音轨并按时间轴切片转写。")
                .foregroundStyle(.secondary)
                .font(.callout)
        }

        if let exportError {
            Text(exportError).font(.caption).foregroundStyle(.red)
        }
    }

    private func startTranscribing(_ url: URL) {
        exportError = nil
        let t = MediaFileTranscriber(config: config)
        transcriber = t
        t.start(url: url)
    }

    private enum ExportFormat { case srt, vtt }

    private func export(_ transcriber: MediaFileTranscriber, as format: ExportFormat) {
        guard let transcript = transcriber.transcript, let sourceURL = transcriber.sourceURL else { return }
        let text: String
        let ext: String
        switch format {
        case .srt: text = SubtitleExporter.srt(transcript.segments); ext = "srt"
        case .vtt: text = SubtitleExporter.vtt(transcript.segments); ext = "vtt"
        }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = sourceURL.deletingPathExtension().lastPathComponent + "." + ext
        panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .plainText]
        panel.begin { response in
            guard response == .OK, let saveURL = panel.url else { return }
            do {
                try text.write(to: saveURL, atomically: true, encoding: .utf8)
                exportError = nil
            } catch {
                exportError = "导出失败：\(error.localizedDescription)"
            }
        }
    }
}
