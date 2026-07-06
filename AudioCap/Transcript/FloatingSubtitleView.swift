import SwiftUI

/// 悬浮字幕内容视图，绑定实时流式客户端的当前文本。
@MainActor
struct FloatingSubtitleView: View {
    let client: QwenStreamingClient
    let panel: FloatingSubtitlePanel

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
                .onChange(of: client.currentText) { _, _ in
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
        if client.currentText.isEmpty {
            var listening = AttributedString(String(localized: "Listening..."))
            listening.foregroundColor = .white.opacity(0.5)
            return listening
        }
        var text = AttributedString(client.currentText)
        text.foregroundColor = .white
        text.font = .system(size: 18, weight: .medium)
        return text
    }
}
