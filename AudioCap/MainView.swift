import SwiftUI

/// 权限通过后的主界面：以会话为中心的单窗口。侧栏是所有历史会话，选中即看详情；
/// 右上角「＋」弹出录制/导入面板，采集停止 / 文件导入完成后自动选中新会话，
/// 直接落在它的详情页看进度与结果——不用再在别处找刚建的会话。
@MainActor
struct MainView: View {
    @State private var config: ASRConfig
    @State private var store: SessionStore
    @State private var runner: TakeTranscriptionRunner
    /// 主窗口级的现场采集编排器：录制的整个生命周期挂在它身上、独立于「＋新建」弹窗——
    /// 所以「开始」后弹窗收起，录制照常继续，会话详情页在主窗口里边录边长。
    @State private var live: LiveCaptureController

    @State private var selectedSessionID: UUID?
    @State private var showCapture = false
    @State private var showSettings = false
    @State private var showResumeBanner = false
    @State private var interruptedCount = 0
    @State private var quickRecordError: String?

    init() {
        let config = ASRConfig()
        let store = SessionStore()
        let runner = TakeTranscriptionRunner(config: config)
        _config = State(initialValue: config)
        _store = State(initialValue: store)
        _runner = State(initialValue: runner)
        _live = State(initialValue: LiveCaptureController(config: config, store: store, runner: runner))
    }

    var body: some View {
        SessionListView(
            store: store,
            runner: runner,
            live: live,
            selection: $selectedSessionID,
            onNew: { showCapture = true },
            onQuickRecord: quickRecord,
            onOpenSettings: { showSettings = true }
        )
        // 停止后 tap 仍 attach（留着「再录一段」）；一旦切走这个已停录的会话，就释放采集资源。
        // 还在录制的会话切走不释放——录制继续，靠顶部浮条点回来。
        .onChange(of: selectedSessionID) { _, newID in
            if live.isAttached, !live.isRecording, newID != live.sessionID {
                live.detach()
            }
        }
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
            VStack(spacing: 8) {
                // 录制中但当前没在看这个会话：给一个「回到正在录制的会话」的浮条（可随时点回去停止）。
                if live.isRecording, selectedSessionID != live.sessionID {
                    RecordingPill(elapsed: live.elapsed) { selectedSessionID = live.sessionID }
                }
                if showResumeBanner {
                    InterruptedTasksBanner(
                        count: interruptedCount,
                        onResumeAll: {
                            runner.retryAllInterrupted(store: store)
                            showResumeBanner = false
                        },
                        onDismiss: { showResumeBanner = false }
                    )
                }
            }
            .padding(.top, 8)
        }
        .sheet(isPresented: $showCapture) {
            CaptureSheet(config: config, store: store, runner: runner, live: live) { newSessionID in
                if let newSessionID { selectedSessionID = newSessionID }
                showCapture = false
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(config: config)
        }
        .alert("Quick Record", isPresented: Binding(
            get: { quickRecordError != nil },
            set: { if !$0 { quickRecordError = nil } }
        )) {
            Button("OK", role: .cancel) { quickRecordError = nil }
        } message: {
            Text(quickRecordError ?? "")
        }
    }

    // MARK: - 快捷录制

    /// 快捷录制：进入「选窗口」拾取模式，选中哪个窗口就用默认配置（实时 + 转写）直接开录那个 App。
    /// 省掉「选模式 → 选进程 → 开始」三步。
    private func quickRecord() {
        WindowPicker().begin { pid in
            guard let pid else { return }   // 取消
            Task { await startQuickRecord(pid: pid) }
        }
    }

    private func startQuickRecord(pid: pid_t) async {
        // 拾取到的是窗口 owner 的 pid。先取该 App 的 bundle id，再解析成真正可采集音频的进程
        // （Chrome 等把音频放在 helper 子进程，按 bundle 匹配正在发声的那个，见 resolveCaptureProcess）。
        let ownerBundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier

        let controller = AudioProcessController()
        controller.activate()
        var tries = 0
        while controller.processes.isEmpty, tries < 20 {
            try? await Task.sleep(for: .milliseconds(50))
            tries += 1
        }
        guard let process = AudioProcessController.resolveCaptureProcess(
            ownerPID: pid, ownerBundleID: ownerBundle, in: controller.processes
        ) else {
            quickRecordError = String(localized: "This window's app can't be captured for audio.")
            return
        }
        live.attach(process: process, mode: .realtime, saveToFile: false, transcribe: true)
        do {
            try live.startTake()
            selectedSessionID = live.sessionID
        } catch {
            live.detach()
            quickRecordError = error.localizedDescription
        }
    }
}

/// 「正在录制」浮条：录制进行中但用户切去看别的会话时显示在顶部，点一下跳回正在录制的会话
/// （那里有完整的录制条与实时字幕，可停止）。
private struct RecordingPill: View {
    let elapsed: TimeInterval
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Image(systemName: "record.circle.fill")
                    .foregroundStyle(.red)
                    .symbolEffect(.pulse, options: .repeating)
                Text("Recording…").font(.callout.weight(.medium))
                Text(LiveTime.hms(elapsed))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text("View").font(.callout).foregroundStyle(.tint)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.red.opacity(0.25)))
            .shadow(radius: 5)
        }
        .buttonStyle(.plain)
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
