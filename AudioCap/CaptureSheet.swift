import SwiftUI

/// 「＋ 新建」弹出的录制/导入面板。两步：先选模式（实时/离线），再选来源采集或导入文件。
/// 采集停止 / 文件导入完成后，通过 onFinish 把新会话 id 交回主窗口选中并收起面板；
/// 用户直接关闭（没产生会话）则回传 nil。
@MainActor
struct CaptureSheet: View {
    let config: ASRConfig
    let store: SessionStore
    let runner: TakeTranscriptionRunner
    /// 主窗口级采集编排器：启动器点「开始」后由它接管采集，弹窗随即收起、录制继续。
    let live: LiveCaptureController
    /// 结束回调：传新会话 id（主窗口据此选中）或 nil（仅关闭）。
    let onFinish: (UUID?) -> Void

    @State private var mode: TranscriptionMode?
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if let mode {
                ProcessSelectionView(
                    mode: mode,
                    config: config,
                    store: store,
                    runner: runner,
                    live: live,
                    onStarted: { onFinish($0) }
                )
            } else {
                ModeSelectionView(
                    config: config,
                    onSelect: { mode = $0 }
                )
            }
        }
        .frame(minWidth: 640, minHeight: 560)
        .sheet(isPresented: $showSettings) {
            SettingsView(config: config)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if let mode {
                Button {
                    self.mode = nil     // 返回模式选择；ProcessSelectionView 消失时会自动收尾录制
                } label: {
                    Label("Switch Mode", systemImage: "chevron.left")
                }
                Label(LocalizedStringKey(mode.title), systemImage: mode.systemImage)
                    .font(.headline)
            } else {
                Text("New").font(.headline)
            }

            Spacer()

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
            }
            .help("Server Settings")

            Button("Close") { onFinish(nil) }
                .keyboardShortcut(.cancelAction)
        }
        // sheet 没有标题栏，内容直接顶到窗口上沿——顶部多留白，标题/按钮才不会贴顶被裁切。
        .padding(.horizontal, 16)
        .padding(.top, 22)
        .padding(.bottom, 12)
    }
}
