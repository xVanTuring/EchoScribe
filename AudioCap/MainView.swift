import SwiftUI

/// 权限通过后的主界面："新建"是原来的模式选择→采集/导入流程；"历史记录"是所有
/// 持久化 session 的列表。两边共享同一个 SessionStore/TakeTranscriptionRunner，
/// 新建的 session 立刻能在历史记录里看到。
@MainActor
struct MainView: View {
    private enum Tab: Hashable { case new, history }

    @State private var config: ASRConfig
    @State private var store = SessionStore()
    @State private var runner: TakeTranscriptionRunner

    @State private var tab: Tab = .new
    @State private var mode: TranscriptionMode?
    @State private var showSettings = false

    init() {
        let config = ASRConfig()
        _config = State(initialValue: config)
        _runner = State(initialValue: TakeTranscriptionRunner(config: config))
    }

    var body: some View {
        // Tab 切换放工具栏而不是内容区顶部的一行：History 用的是 NavigationSplitView，
        // 只有它是窗口的根内容时侧边栏才会有原生 macOS 那种通到标题栏顶部的毛玻璃样式；
        // 塞在 VStack 里当第二行会挤掉它，侧边栏就只是个普通矩形，很不 macOS。
        Group {
            switch tab {
            case .new:
                if let mode {
                    ProcessSelectionView(
                        mode: mode,
                        config: config,
                        store: store,
                        runner: runner,
                        onChangeMode: { self.mode = nil },
                        onOpenSettings: { showSettings = true }
                    )
                } else {
                    ModeSelectionView(
                        config: config,
                        onSelect: { self.mode = $0 },
                        onOpenSettings: { showSettings = true }
                    )
                }
            case .history:
                SessionListView(store: store, runner: runner)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("", selection: $tab) {
                    Text("新建").tag(Tab.new)
                    Text("历史记录").tag(Tab.history)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        }
        .task {
            store.loadAll()
            // loadAll 之后立即续查上次中断、但服务端任务还在跑的离线转写（断线重连）。
            runner.resumeInterrupted(store: store)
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
