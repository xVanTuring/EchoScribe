import SwiftUI

/// 权限通过后的主界面：以会话为中心的单窗口。侧栏是所有历史会话，选中即看详情；
/// 右上角「＋」弹出录制/导入面板，采集停止 / 文件导入完成后自动选中新会话，
/// 直接落在它的详情页看进度与结果——不用再在别处找刚建的会话。
@MainActor
struct MainView: View {
    @State private var config: ASRConfig
    @State private var store = SessionStore()
    @State private var runner: TakeTranscriptionRunner

    @State private var selectedSessionID: UUID?
    @State private var showCapture = false
    @State private var showSettings = false
    @State private var showResumeBanner = false
    @State private var interruptedCount = 0

    init() {
        let config = ASRConfig()
        _config = State(initialValue: config)
        _runner = State(initialValue: TakeTranscriptionRunner(config: config))
    }

    var body: some View {
        SessionListView(
            store: store,
            runner: runner,
            selection: $selectedSessionID,
            onNew: { showCapture = true },
            onOpenSettings: { showSettings = true }
        )
        .task {
            store.loadAll()
            // loadAll 之后立即续查上次中断、但服务端任务还在跑的离线转写（断线重连）。
            runner.resumeInterrupted(store: store)
            // 另一类中断（录制/上传/转写被打断，没有可续查的服务端任务）已经被 loadAll 标成
            // .failed；按设置里的策略自动重跑，或者提示用户一键恢复。
            switch config.interruptedTaskPolicy {
            case .manual:
                break
            case .autoResume:
                runner.retryAllInterrupted(store: store)
            case .prompt:
                let count = store.interruptedTakeCount
                if count > 0 {
                    interruptedCount = count
                    showResumeBanner = true
                }
            }
        }
        .onChange(of: config.offlineConcurrency) { _, n in
            runner.updateConcurrency(n)   // 设置里改了并发数，提高时立刻放行排队中的任务
        }
        .overlay(alignment: .top) {
            if showResumeBanner {
                InterruptedTasksBanner(
                    count: interruptedCount,
                    onResumeAll: {
                        runner.retryAllInterrupted(store: store)
                        showResumeBanner = false
                    },
                    onDismiss: { showResumeBanner = false }
                )
                .padding(.top, 8)
            }
        }
        .sheet(isPresented: $showCapture) {
            CaptureSheet(config: config, store: store, runner: runner) { newSessionID in
                if let newSessionID { selectedSessionID = newSessionID }
                showCapture = false
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(config: config)
        }
    }
}

/// 「有任务因上次异常退出未完成」提示条：设置里选了「提示后一键恢复」策略时，
/// loadAll 发现有中断任务就在这里显示，用户确认后才重新提交（不像「自动恢复」那样静默重跑）。
private struct InterruptedTasksBanner: View {
    let count: Int
    let onResumeAll: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                .foregroundStyle(.orange)
            Text("\(count) unfinished tasks from the last unexpected exit")
                .font(.callout)
            Spacer()
            Button("Resume All", action: onResumeAll)
                .buttonStyle(.borderedProminent)
            Button("Dismiss", action: onDismiss)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .shadow(radius: 4)
        .padding(.horizontal)
    }
}

#if DEBUG
#Preview {
    MainView()
}
#endif
