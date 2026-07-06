import AppKit
import SwiftUI

/// 播放悬浮字幕的数据源：按当前播放位置，把已经播出的句子累加成一段连续文本
/// （类似实时字幕那种越播越长、自动滚到底部的显示）。往回拖进度会相应变短。
@Observable
final class PlaybackSubtitleModel {
    var segments: [TranscriptSegment]
    var currentTime: TimeInterval = 0

    init(segments: [TranscriptSegment]) {
        self.segments = segments
    }

    /// 到当前播放位置为止、已经开始播出的所有句子拼在一起。
    var accumulatedText: String {
        let now = currentTime
        return segments.lazy.filter { $0.start <= now }.map(\.text).joined(separator: " ")
    }
}

/// 半透明、可置顶的悬浮字幕面板（播放回看用），绑定 PlaybackSubtitleModel。
/// 跟实时的 FloatingSubtitlePanel 是同一套面板样式，只是数据源换成了播放进度。
@MainActor
final class PlaybackSubtitlePanel {
    private var panel: NSPanel?
    private let model: PlaybackSubtitleModel

    var isVisible: Bool { panel?.isVisible ?? false }

    init(model: PlaybackSubtitleModel) {
        self.model = model
    }

    func show() {
        if let panel {
            panel.orderFront(nil)
            return
        }

        let contentView = PlaybackSubtitleView(model: model, panel: self)
        let hostingView = NSHostingView(rootView: contentView)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 120),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .utilityWindow],
            backing: .buffered,
            defer: false
        )

        panel.contentView = hostingView
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        panel.hasShadow = true
        panel.isOpaque = false
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        if let screen = NSScreen.main {
            let screenFrame = screen.visibleFrame
            let x = screenFrame.midX - 250
            let y = screenFrame.minY + 80
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }

        panel.orderFront(nil)
        self.panel = panel
    }

    func close() {
        panel?.close()
        panel = nil
    }

    func setAlwaysOnTop(_ enabled: Bool) {
        panel?.level = enabled ? .floating : .normal
    }
}

/// 悬浮字幕内容视图：绑定播放字幕数据源，随播放进度累加，自动滚到底部。
@MainActor
struct PlaybackSubtitleView: View {
    let model: PlaybackSubtitleModel
    let panel: PlaybackSubtitlePanel

    @State private var alwaysOnTop = true

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Toggle("Always on Top", isOn: $alwaysOnTop)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .onChange(of: alwaysOnTop) { _, newValue in
                        panel.setAlwaysOnTop(newValue)
                    }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            ScrollViewReader { proxy in
                ScrollView {
                    Text(attributedTranscript)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Color.clear
                        .frame(height: 1)
                        .id("bottom")
                }
                .onChange(of: model.accumulatedText) { _, _ in
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .frame(minWidth: 300, minHeight: 60)
    }

    private var attributedTranscript: AttributedString {
        let s = model.accumulatedText
        if s.isEmpty {
            var placeholder = AttributedString("等待播放…")
            placeholder.foregroundColor = .white.opacity(0.5)
            return placeholder
        }
        var text = AttributedString(s)
        text.foregroundColor = .white
        text.font = .system(size: 18, weight: .medium)
        return text
    }
}
