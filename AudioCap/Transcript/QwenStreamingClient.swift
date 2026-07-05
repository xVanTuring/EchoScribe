import Foundation
import OSLog

/// 实时（流式）转录客户端，对接 Qwen3-ASR 组合服务的流式 HTTP 协议：
///   POST /v1/stream/start                      -> {"session_id": ...}
///   POST /v1/stream/chunk?session_id=<id>      body: 16k/mono/float32 小端裸流 -> {"language","text"}
///   POST /v1/stream/finish?session_id=<id>     -> {"language","text"}(最终)
///
/// 音频回调线程持续推 float32，本类攒够 ~500ms 作为一个 chunk 上传；
/// 用串行 OperationQueue 保证 start → chunk… → finish 的顺序。
///
/// 流式接口本身不返回时间戳（库的固有限制）。本类在推流过程中按"已推流的音频秒数"
/// 记下每次累计文本的样本，停止时用 RealtimeTimeline 估出一份草稿时间轴（finalize），
/// 交给 SessionRecordingController 持久化；用户之后可在历史里离线高精度重转覆盖它。
@Observable
final class QwenStreamingClient: AudioSink, @unchecked Sendable {

    var wantsFloat32: Bool { true }

    // MARK: UI 可观察状态（仅在主线程更新）
    private(set) var isConnected = false
    private(set) var currentText = ""
    private(set) var language = ""
    private(set) var errorMessage: String?
    private(set) var lastRoundTripMs: Double = 0

    // MARK: 内部
    /// 只依赖流式后端抽象；换服务 / 适配 API 改动，注入另一个 conformer 即可。
    private let backend: StreamingASRBackend
    private let logger = Logger(subsystem: kAppSubsystem, category: "QwenStreamingClient")
    private let netQueue = OperationQueue()
    private let lock = NSLock()
    private var pending = Data()
    private var sessionID: String?
    private var finished = false

    // MARK: 草稿时间轴（只在 netQueue 串行访问，无需额外加锁）
    /// 已成功推流的 float32 字节数，用来换算每条样本对应的音频秒数。
    private var sentBytes = 0
    /// 每次拿到累计文本时记一条 (音频秒数, 文本)，停止时喂给 RealtimeTimeline 估时间轴。
    private var samples: [RealtimeTimeline.Sample] = []

    /// 500ms @ 16kHz float32 = 16000 * 0.5 * 4 = 32000 字节
    private let chunkBytes = 32_000

    convenience init(config: ASRConfig) {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.waitsForConnectivity = false
        self.init(backend: QwenASRBackend(config: config, session: URLSession(configuration: cfg)))
    }

    init(backend: StreamingASRBackend) {
        self.backend = backend
        netQueue.maxConcurrentOperationCount = 1
        netQueue.name = "QwenStreamingClient.net"
    }

    // MARK: - AudioSink

    func sinkStart(sampleRate: Int) {
        lock.lock(); pending.removeAll(keepingCapacity: true); sessionID = nil; finished = false; lock.unlock()
        onMain {
            self.currentText = ""; self.language = ""
            self.errorMessage = nil; self.isConnected = false; self.lastRoundTripMs = 0
        }
        netQueue.addOperation { [weak self] in self?.doStart() }
    }

    func sinkAudio(_ data: Data) {
        var chunks: [Data] = []
        lock.lock()
        pending.append(data)
        while pending.count >= chunkBytes {
            chunks.append(Data(pending.prefix(chunkBytes)))
            pending.removeFirst(chunkBytes)
        }
        lock.unlock()
        for c in chunks {
            netQueue.addOperation { [weak self] in self?.doChunk(c) }
        }
    }

    func sinkStop() {
        lock.lock()
        let rest = pending
        pending.removeAll(keepingCapacity: false)
        lock.unlock()
        if !rest.isEmpty {
            netQueue.addOperation { [weak self] in self?.doChunk(rest) }
        }
        netQueue.addOperation { [weak self] in self?.doFinish() }
    }

    // MARK: - 网络（均在 netQueue 串行执行，阻塞式；HTTP 格式细节都在 backend 里）

    private func doStart() {
        sentBytes = 0
        samples.removeAll(keepingCapacity: true)
        do {
            let sid = try backend.streamStart()
            lock.lock(); sessionID = sid; lock.unlock()
            onMain { self.isConnected = true; self.errorMessage = nil }
            logger.info("streaming session started")
        } catch {
            setError(error.localizedDescription)
        }
    }

    private func doChunk(_ body: Data) {
        lock.lock(); let sid = sessionID; let done = finished; lock.unlock()
        guard let sid, !done else { return }

        let t0 = CFAbsoluteTimeGetCurrent()
        let partial: StreamingPartial
        do {
            partial = try backend.streamChunk(sessionID: sid, audioFloat32LE: body)
        } catch {
            setError(error.localizedDescription); return
        }
        let rtt = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        // 这段音频已发出，累计音频位置前移；记一条样本供停止时估时间轴。
        sentBytes += body.count
        let audioOffset = Double(sentBytes / 4) / 16000.0
        if !partial.text.isEmpty { samples.append(.init(offset: audioOffset, text: partial.text)) }

        onMain {
            self.currentText = partial.text
            self.language = partial.language
            self.lastRoundTripMs = rtt
        }
    }

    private func doFinish() {
        lock.lock(); let sid = sessionID; finished = true; lock.unlock()
        defer { onMain { self.isConnected = false } }
        guard let sid else { return }

        let partial = (try? backend.streamFinish(sessionID: sid)) ?? StreamingPartial(text: "", language: "")
        // 最终文本覆盖累计文本，记一条落在当前音频末尾的样本。
        if !partial.text.isEmpty {
            let audioOffset = Double(sentBytes / 4) / 16000.0
            samples.append(.init(offset: audioOffset, text: partial.text))
        }
        onMain {
            if !partial.text.isEmpty { self.currentText = partial.text }
            if !partial.language.isEmpty { self.language = partial.language }
        }
        lock.lock(); sessionID = nil; lock.unlock()
        logger.info("streaming session finished")
    }

    // MARK: - 草稿时间轴

    /// 停止录制后调用：等前面 start/chunk/finish 全部串行跑完（本操作排在它们之后），
    /// 用累计到的样本估出这一 take 的时间轴。completion 在主线程回调。
    /// duration 由调用方按落盘 PCM 的真实字节数算出，用来钳制时间轴末尾。
    ///
    /// 这里**强引用** self：停止后调用方（采集面板）会立刻收起并释放这个 client（新版录完直接
    /// 跳到会话详情）。若用 weak self，等这个操作真正跑到时 client 可能已经释放，self 为 nil →
    /// 草稿字幕算成空、take 落成「完成但无字幕」。本操作是串行队列最后一个，跑完即释放，不会长期留引用。
    func finalize(duration: TimeInterval, completion: @escaping ([TranscriptSegment]) -> Void) {
        netQueue.addOperation { [self] in
            let segments = RealtimeTimeline.segments(samples: samples, duration: duration)
            DispatchQueue.main.async { completion(segments) }
        }
    }

    // MARK: - 工具

    private func setError(_ msg: String) {
        logger.error("\(msg, privacy: .public)")
        onMain { self.errorMessage = msg }
    }

    private func onMain(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }
}
