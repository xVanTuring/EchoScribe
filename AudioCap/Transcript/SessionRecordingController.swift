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

    /// 首个 take 真正开始录制时才建 session：选了进程却没按开始，就不该在历史里留一条空会话。
    private(set) var sessionID: UUID?

    private let mode: TranscriptionMode
    private let processName: String
    private let store: SessionStore
    private let runner: TakeTranscriptionRunner
    /// 实时模式下的流式客户端；停止时用它的"自身音频时间"草稿时间轴直接落盘，
    /// 不跑离线分片转写（离线高精度留给历史里手动重转）。离线模式为 nil。
    private let realtimeClient: QwenStreamingClient?
    private let logger = Logger(subsystem: kAppSubsystem, category: "SessionRecordingController")

    private let lock = NSLock()
    @ObservationIgnored
    private var buffer = Data()
    @ObservationIgnored
    private var currentTakeID: UUID?
    @ObservationIgnored
    private var currentTakeFileName: String?

    init(mode: TranscriptionMode, processName: String, store: SessionStore, runner: TakeTranscriptionRunner,
         realtimeClient: QwenStreamingClient? = nil, existingSessionID: UUID? = nil) {
        self.mode = mode
        self.processName = processName
        self.store = store
        self.runner = runner
        self.realtimeClient = realtimeClient
        // 传入已存在的会话 id = 挂到那个会话上继续追加 take（时间轴连续），而不是新建会话。
        // 用于历史里「再录一段」：源进程重新挂载后，新 take 落进原会话。
        self.sessionID = existingSessionID
    }

    /// Start 按钮按下时、在 recorder.start() 之前调用：清空累积 buffer，新建一个 take。
    /// 第一次调用时才真正创建 session（懒建，避免选了进程没录留下空会话）。
    func beginTake() {
        lock.lock(); buffer.removeAll(keepingCapacity: true); lock.unlock()

        let sid = sessionID ?? store.create(mode: mode, source: .liveCapture(processName: processName)).id
        sessionID = sid
        let fileName = "take-\(UUID().uuidString).m4a"
        currentTakeFileName = fileName
        let takeID = store.addTake(sessionID: sid, audioFileName: fileName)?.id
        currentTakeID = takeID

        // 实时模式：把流式客户端每块算出的草稿字幕/时长实时写进这一 take（仅内存，驱动详情页
        // 边录边长）。多 take 时每段都重新指向当前 take。闭包在主线程回调（见 emitDraft→onMain）。
        if let realtimeClient, let takeID {
            realtimeClient.onDraftUpdate = { [store] segments, duration in
                store.setLiveDraft(sessionID: sid, takeID: takeID, segments: segments, duration: duration)
            }
        }
    }

    /// 当前 take 的持久化音频文件 URL（原始质量 AAC）。beginTake 之后有效，
    /// 由调用方在 recorder.start() 前设给 recorder.sessionAudioURL，录制器直接写到这里。
    var currentTakeAudioURL: URL? {
        guard let sessionID, let currentTakeFileName else { return nil }
        return store.directory(for: sessionID).appendingPathComponent(currentTakeFileName)
    }

    /// 挂给 ProcessTapRecorder.onSessionAudio，录制期间在后台 IOProc 线程上持续调用。
    func appendAudio(_ data: Data) {
        lock.lock(); buffer.append(data); lock.unlock()
    }

    /// recorder.start() 抛错、这一次 Start 没能真正开始录音时调用，撤销 beginTake() 建的空 take。
    func discardCurrentTake() {
        guard let sessionID, let takeID = currentTakeID else { return }
        currentTakeID = nil
        currentTakeFileName = nil
        store.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .failed(message: String(localized: "Failed to start recording")) }
    }

    /// Stop 按钮按下、recorder.stop() 之后调用（此时 IOProc 已经彻底停止，buffer 不会再变）：
    /// 把累积的 PCM 封成 WAV 落盘，交给 TakeTranscriptionRunner 跑分片转写。
    func finishCurrentTake() {
        guard let sessionID, let takeID = currentTakeID, let fileName = currentTakeFileName else { return }
        currentTakeID = nil
        currentTakeFileName = nil

        lock.lock()
        let pcm = buffer
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()

        guard !pcm.isEmpty else {
            store.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .failed(message: String(localized: "No audio was recorded")) }
            return
        }

        let duration = Double(pcm.count / 2) / 16000.0
        // take 的音频已由录制器以原始质量(AAC)增量写好（recorder.stop() 里收尾）。
        // 万一 AAC 因采集格式不支持没写成，退回 16kHz WAV 保证这条录音仍可用（音质降级但不丢）。
        let aacURL = store.directory(for: sessionID).appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: aacURL.path) {
            let wavName = aacURL.deletingPathExtension().appendingPathExtension("wav").lastPathComponent
            do {
                try WAVWriter.pcm16Mono(pcm, sampleRate: 16000).write(to: store.directory(for: sessionID).appendingPathComponent(wavName))
                store.updateTake(sessionID: sessionID, takeID: takeID) { $0.audioFileName = wavName }
                logger.warning("AAC session file missing; fell back to 16kHz WAV")
            } catch {
                logger.error("Failed to write fallback take audio: \(error, privacy: .public)")
                store.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .failed(message: String(localized: "Failed to save audio to disk")) }
                return
            }
        }

        if let realtimeClient {
            // 实时模式：用流式过程攒下的"自身音频时间"草稿时间轴直接落盘。
            // 音频也已存盘，用户之后可在历史里"离线高精度重转"覆盖它。
            store.updateTake(sessionID: sessionID, takeID: takeID) { $0.duration = duration; $0.status = .transcribing(done: 0, total: 1) }
            realtimeClient.finalize(duration: duration) { [store, sessionID] segments in
                store.updateTake(sessionID: sessionID, takeID: takeID) {
                    $0.segments = segments
                    $0.status = .done
                }
            }
        } else if mode == .realtime {
            // 实时「仅录音」：没有流式客户端、也不做离线转写，直接落定为完成（无字幕）。
            // 音频已存盘，用户想要字幕可事后在会话里用"重新转写 / 离线高精度重转"补上。
            store.updateTake(sessionID: sessionID, takeID: takeID) { $0.duration = duration; $0.status = .done }
        } else {
            // 离线模式：整段上传，采用服务端返回的句子级时间戳。
            runner.run(sessionID: sessionID, takeID: takeID, pcm: pcm, duration: duration, store: store)
        }
    }
}
