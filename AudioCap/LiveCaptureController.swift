import SwiftUI
import OSLog

/// 现场采集（实时/离线两种 live-capture）的**主窗口级**编排器：由 `MainView` 以 `@State` 持有，
/// 生命周期独立于任何弹窗——所以「开始」后弹窗可以关闭、录制继续，会话详情页在主窗口里边录边长。
///
/// 把原先散在 `ProcessSelectionView`（setupRecording/createRecorder/teardownTap）里的 tap/recorder
/// 采集生命周期与 start/stop 时序上移到这里。弹窗退化为「选源/选项 → 开始」的启动器。
///
/// 一个 attach 对应一个 session：`startTake()`/`recordAnotherTake()` 反复给同一 session 追加 take，
/// 跨 take 时间轴连续；`detach()` 收尾并释放，之后可再 attach 开新 session。
///
/// 时序沿用旧约束：`beginTake()` 必须在 `recorder.start()` **之前**、`finishCurrentTake()` 在
/// `recorder.stop()` **之后**同步调用，避免和后台 IOProc 的音频回调抢首尾音频。
@Observable
@MainActor
final class LiveCaptureController {

    // MARK: 供 UI 观察
    /// 当前 attach 的会话（首个 take 真正开始录制时由 SessionRecordingController 懒建）。
    private(set) var sessionID: UUID?
    /// 是否已 attach 一个采集源（已建 tap/recorder，正在/可以录制）。
    private(set) var isAttached = false
    /// 是否正在录音（区分「录制中」与「已停止但仍停在这个 live 会话上、可再录一段」）。
    private(set) var isRecording = false
    /// 当前 take 已录时长（秒），计时器每 200ms 刷新，供录制条显示、驱动「时间轴不断增长」的观感。
    private(set) var elapsed: TimeInterval = 0
    /// 当前采集用的模式（实时/离线），详情页据此决定显示实时字幕还是「停止后转写」占位。
    private(set) var mode: TranscriptionMode = .realtime

    /// 实时模式的流式客户端（离线、或实时「仅录音」时为 nil）。详情页读它的 isConnected/isReconnecting/language/RTT/error。
    var streamingClient: QwenStreamingClient? { realtime }
    /// 是否在实时转写（有流式客户端）。实时「仅录音」和离线采集都为 false。
    var isTranscribing: Bool { realtime != nil }

    // MARK: 依赖
    private let config: ASRConfig
    private let store: SessionStore
    private let runner: TakeTranscriptionRunner
    private let logger = Logger(subsystem: kAppSubsystem, category: "LiveCaptureController")

    // MARK: 采集生命周期对象（跟 attach 同生死）
    private var tap: ProcessTap?
    private var recorder: ProcessTapRecorder?
    private var realtime: QwenStreamingClient?
    private var sessionController: SessionRecordingController?
    private var subtitlePanel: FloatingSubtitlePanel?

    private var saveToFile = false
    private var startedAt: Date?
    private var timerTask: Task<Void, Never>?

    init(config: ASRConfig, store: SessionStore, runner: TakeTranscriptionRunner) {
        self.config = config
        self.store = store
        self.runner = runner
    }

    // MARK: - Attach / 采集准备

    /// 选好来源/选项后调用：建并激活 tap、（实时且要转写时）建流式客户端、建 session 编排器、建首个 recorder。
    /// 会先 `detach()` 掉上一个采集（若有）——保证同一时刻只有一个 live 采集。
    ///
    /// `transcribe` 仅对实时模式有意义：`false` = 「仅录音」，不建流式客户端、不实时转写，停止后也不自动转写
    /// （录音照常存盘，用户可事后在会话里手动转写）。离线模式忽略此参数（本来就是停止后再整段转写）。
    /// `existingSessionID` 非 nil 时，采集挂到那个已存在的会话上继续追加 take（时间轴连续），
    /// 而不是新建会话——用于历史里「再录一段」（源进程重新挂载后新 take 落进原会话）。
    func attach(process: AudioProcess, mode: TranscriptionMode, saveToFile: Bool, transcribe: Bool = true,
                existingSessionID: UUID? = nil) {
        detach()

        self.mode = mode
        self.saveToFile = saveToFile

        let newTap = ProcessTap(process: process)
        self.tap = newTap
        newTap.activate()

        // 实时且要转写才需要低延迟流式客户端：本地引擎跑进程内 LocalStreamingBackend，远程走默认 HTTP
        // 流式后端；两者共用同一个 QwenStreamingClient（实时 UI / 草稿时间轴 / 悬浮字幕全复用）。
        // 离线、或实时「仅录音」都不需要 sink。
        if mode == .realtime, transcribe {
            realtime = config.engine == .local
                ? QwenStreamingClient(backend: LocalStreamingBackend(config: config))
                : QwenStreamingClient(config: config)
        } else {
            realtime = nil
        }

        sessionController = SessionRecordingController(
            mode: mode, processName: process.name, store: store, runner: runner,
            realtimeClient: realtime, existingSessionID: existingSessionID
        )

        createRecorder()
        isAttached = true
    }

    // MARK: - 录制控制

    /// 开始一段录制（首段会懒建 session）。失败时撤销这一空 take 并 rethrow，供调用方提示。
    func startTake() throws {
        guard let recorder, let sessionController else {
            throw "Live capture is not ready"
        }
        // 时序：先 beginTake（清 buffer、建 take、指向草稿回调），再把落盘目标交给 recorder，最后 start。
        sessionController.beginTake()
        recorder.sessionAudioURL = sessionController.currentTakeAudioURL
        do {
            try recorder.start()
        } catch {
            sessionController.discardCurrentTake()
            throw error
        }
        sessionID = sessionController.sessionID
        isRecording = true
        startTimer()
    }

    /// 停止当前段：stop → finish（此后 IOProc 已停、buffer 不再变）→ 为下一段重建 recorder（复用 tap）。
    func stopTake() {
        guard isRecording, let recorder, let sessionController else { return }
        recorder.stop()
        sessionController.finishCurrentTake()
        isRecording = false
        stopTimer()
        // 每个 recorder 只录一个文件；停止后重建，下次 startTake 时 recorder.start() 会重新激活被
        // invalidate 的 tap（多 take 依赖这条重激活路径）。
        createRecorder()
    }

    /// 在同一 session 上再录一段（复用 tap/sessionController，追加 take、时间轴连续）。
    func recordAnotherTake() throws {
        try startTake()
    }

    /// 收尾并释放整个采集：录制中先落定当前段，关悬浮字幕，销毁 tap/recorder/client/编排器。
    func detach() {
        if isRecording { stopTake() }
        stopTimer()
        subtitlePanel?.close()
        subtitlePanel = nil
        recorder = nil
        tap?.invalidate()
        tap = nil
        realtime = nil
        sessionController = nil
        sessionID = nil
        isAttached = false
        elapsed = 0
    }

    // MARK: - 悬浮字幕（实时）

    var isFloatingSubtitlesVisible: Bool { subtitlePanel?.isVisible ?? false }

    func showFloatingSubtitles() {
        guard let realtime else { return }
        if subtitlePanel == nil { subtitlePanel = FloatingSubtitlePanel(client: realtime) }
        subtitlePanel?.show()
    }

    func hideFloatingSubtitles() {
        subtitlePanel?.close()
        subtitlePanel = nil
    }

    // MARK: - 内部

    private func createRecorder() {
        guard let tap else { return }

        let audioFileURL: URL? = saveToFile ? {
            let filename = "\(tap.process.name)-\(Int(Date.now.timeIntervalSinceReferenceDate))"
            return URL.applicationSupport.appendingPathComponent(filename, conformingTo: .wav)
        }() : nil

        let newRecorder = ProcessTapRecorder(fileURL: audioFileURL, saveToFile: saveToFile, tap: tap)
        newRecorder.sink = realtime
        newRecorder.onSessionAudio = { [weak sessionController] data in
            sessionController?.appendAudio(data)
        }
        self.recorder = newRecorder
    }

    private func startTimer() {
        startedAt = Date()
        elapsed = 0
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while let self, self.isRecording {
                self.elapsed = Date().timeIntervalSince(self.startedAt ?? Date())
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func stopTimer() {
        timerTask?.cancel()
        timerTask = nil
    }
}
