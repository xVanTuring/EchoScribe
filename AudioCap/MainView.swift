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
        }
        .onChange(of: config.offlineConcurrency) { _, n in
            runner.updateConcurrency(n)   // 设置里改了并发数，提高时立刻放行排队中的任务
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

#if DEBUG
#Preview {
    MainView()
}
#endif
