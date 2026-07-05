import Foundation
import OSLog

/// 现场采集（实时/离线两种模式共用）的 session 编排。跟 ProcessSelectionView 里的
/// tap/recorder 同生命周期：选中新进程/离开页面时创建这个新实例（= 开新 session）；
/// 只要实例还活着，同一进程反复 Start/Stop 都在给同一个 session 追加新的 take，
/// 时间轴依次延伸。
///
/// beginTake()/finishCurrentTake() 由调用方保证分别在 recorder.start() 之前 /
/// recorder.stop() 之后同步调用，避免跟音频回调（appendAudio，在后台 IOProc 线程上）
/// 产生时序竞争丢首尾音频。buffer 本身仍然可能被两个线程同时访问，用 NSLock 保护。
@Observable
final class SessionRecordingController {

    let sessionID: UUID

    private let store: SessionStore
    private let runner: TakeTranscriptionRunner
    private let logger = Logger(subsystem: kAppSubsystem, category: "SessionRecordingController")

    private let lock = NSLock()
    @ObservationIgnored
    private var buffer = Data()
    @ObservationIgnored
    private var currentTakeID: UUID?
    @ObservationIgnored
    private var currentTakeFileName: String?

    init(mode: TranscriptionMode, processName: String, store: SessionStore, runner: TakeTranscriptionRunner) {
        self.store = store
        self.runner = runner
        self.sessionID = store.create(mode: mode, source: .liveCapture(processName: processName)).id
    }

    /// Start 按钮按下时、在 recorder.start() 之前调用：清空累积 buffer，新建一个 take。
    func beginTake() {
        lock.lock(); buffer.removeAll(keepingCapacity: true); lock.unlock()

        let fileName = "take-\(UUID().uuidString).wav"
        currentTakeFileName = fileName
        currentTakeID = store.addTake(sessionID: sessionID, audioFileName: fileName)?.id
    }

    /// 挂给 ProcessTapRecorder.onSessionAudio，录制期间在后台 IOProc 线程上持续调用。
    func appendAudio(_ data: Data) {
        lock.lock(); buffer.append(data); lock.unlock()
    }

    /// recorder.start() 抛错、这一次 Start 没能真正开始录音时调用，撤销 beginTake() 建的空 take。
    func discardCurrentTake() {
        guard let takeID = currentTakeID else { return }
        currentTakeID = nil
        currentTakeFileName = nil
        store.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .failed(message: "未能开始录音") }
    }

    /// Stop 按钮按下、recorder.stop() 之后调用（此时 IOProc 已经彻底停止，buffer 不会再变）：
    /// 把累积的 PCM 封成 WAV 落盘，交给 TakeTranscriptionRunner 跑分片转写。
    func finishCurrentTake() {
        guard let takeID = currentTakeID, let fileName = currentTakeFileName else { return }
        currentTakeID = nil
        currentTakeFileName = nil

        lock.lock()
        let pcm = buffer
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()

        guard !pcm.isEmpty else {
            store.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .failed(message: "没有录到音频") }
            return
        }

        let duration = Double(pcm.count / 2) / 16000.0
        let wav = WAVWriter.pcm16Mono(pcm, sampleRate: 16000)
        let url = store.directory(for: sessionID).appendingPathComponent(fileName)

        do {
            try wav.write(to: url)
        } catch {
            logger.error("Failed to write take audio: \(error, privacy: .public)")
            store.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .failed(message: "音频落盘失败") }
            return
        }

        runner.run(sessionID: sessionID, takeID: takeID, pcm: pcm, duration: duration, store: store)
    }
}
