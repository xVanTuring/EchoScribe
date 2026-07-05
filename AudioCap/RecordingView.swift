import SwiftUI

@MainActor
struct RecordingView: View {
    let recorder: ProcessTapRecorder
    /// 在 recorder.start() 之前 / recorder.stop() 之后同步调用，保证 session take 的
    /// 起止跟音频回调之间没有时序竞争（不能靠 onChange(of: isRecording) 反应式触发）。
    var onStart: () -> Void = {}
    var onStartFailed: () -> Void = {}
    var onStop: () -> Void = {}

    @State private var lastRecordingURL: URL?

    var body: some View {
        Section {
            HStack {
                if recorder.isRecording {
                    Button("Stop") {
                        recorder.stop()
                        onStop()
                    }
                    .id("button")
                } else {
                    Button("Start") {
                        onStart()
                        handlingErrors(rollback: onStartFailed) { try recorder.start() }
                    }
                    .id("button")

                    if recorder.saveToFile, let lastRecordingURL {
                        FileProxyView(url: lastRecordingURL)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
            }
            .animation(.smooth, value: recorder.isRecording)
            .animation(.smooth, value: lastRecordingURL)
            .onChange(of: recorder.isRecording) { _, newValue in
                if !newValue, recorder.saveToFile { lastRecordingURL = recorder.fileURL }
            }
        } header: {
            HStack {
                RecordingIndicator(appIcon: recorder.process.icon, isRecording: recorder.isRecording)

                Text(recorder.isRecording ? "Recording from \(recorder.process.name)" : "Ready to Record from \(recorder.process.name)")
                    .font(.headline)
                    .contentTransition(.identity)
            }
        }
    }

    private func handlingErrors(rollback: () -> Void, perform block: () throws -> Void) {
        do {
            try block()
        } catch {
            rollback()
            /// "handling" in the function name might not be entirely true 😅
            NSAlert(error: error).runModal()
        }
    }
}

