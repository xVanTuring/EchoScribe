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
    /// 流式会话因瞬时故障断开、正在退避重连中（音频照常存盘，字幕会在重连后继续）。
    private(set) var isReconnecting = false
    private(set) var currentText = ""
    private(set) var language = ""
    private(set) var errorMessage: String?
    private(set) var lastRoundTripMs: Double = 0

    /// 录制途中每处理一个 chunk 就回调一次当前草稿字幕 + 已录音频秒数（用 RealtimeTimeline 估），
    /// 让详情页的字幕列表/时长实时增长。由 SessionRecordingController 在 beginTake 前设好、doFinish
    /// 里清空——都在一次录制生命周期内、不与 netQueue 上的读取并发。始终在主线程回调。
    @ObservationIgnored
    var onDraftUpdate: ((_ segments: [TranscriptSegment], _ duration: TimeInterval) -> Void)?

    // MARK: 内部
    /// 只依赖流式后端抽象；换服务 / 适配 API 改动，注入另一个 conformer 即可。
    private let backend: StreamingASRBackend
    private let logger = Logger(subsystem: kAppSubsystem, category: "QwenStreamingClient")
    private let netQueue = OperationQueue()
    private let lock = NSLock()
    private var pending = Data()
    private var sessionID: String?
    private var finished = false

    // MARK: 草稿时间轴 + 自愈（只在 netQueue 串行访问，无需额外加锁）
    /// 已消费的 float32 字节数（含断开期间被丢弃的块），用来换算音频秒数——始终对齐真实录音时长。
    private var sentBytes = 0
    /// 每次拿到累计文本时记一条 (音频秒数, 文本)，停止时喂给 RealtimeTimeline 估时间轴。
    private var samples: [RealtimeTimeline.Sample] = []
    /// 跨重连保留的「已确认文本前缀」：断开时把当前已显示文本存进来，重连后新会话只转新音频，
    /// 用 committedText + 新会话累计文本拼成完整累计文本，字幕不回退、时间轴单调。
    private var committedText = ""
    /// netQueue 上最近一次算出的完整累计文本，断开时转存进 committedText。
    private var lastFullText = ""
    /// 连续失败次数，用于退避与「是否升级为可见错误提示」。
    private var consecutiveFailures = 0
    /// 下一次允许尝试重连的绝对时刻（退避）。断开期间早于此刻的 chunk 直接丢弃（只推进时间轴）。
    private var nextRetryAt: CFAbsoluteTime = 0

    /// 500ms @ 16kHz float32 = 16000 * 0.5 * 4 = 32000 字节
    private let chunkBytes = 32_000
    /// 连续失败到这个次数才把软提示显示给用户（偶发一两次抖动自愈，不打扰）。
    private let failuresBeforeWarning = 3

    convenience init(config: ASRConfig) {
        let cfg = URLSessionConfiguration.default
        // 单个 500ms 块正常 <1s 返回；上限压到 12s，超时不再长时间堵住串行队列（原 30s 会让
        // 后续 chunk 全排队、看起来「卡死」）。超时按瞬时故障处理 → 退避 + 重开会话自愈。
        cfg.timeoutIntervalForRequest = 12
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
            self.errorMessage = nil; self.isConnected = false; self.isReconnecting = false; self.lastRoundTripMs = 0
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
        committedText = ""; lastFullText = ""
        consecutiveFailures = 0; nextRetryAt = 0
        do {
            let sid = try backend.streamStart()
            lock.lock(); sessionID = sid; lock.unlock()
            onMain { self.isConnected = true; self.isReconnecting = false; self.errorMessage = nil }
            logger.info("streaming session started")
        } catch {
            // 首连失败也不致命：退避后由后续 chunk 懒重连。音频照常存盘。
            failAndBackoff(error)
        }
    }

    /// 每个块：先无条件推进音频位置（这段录音已发生，时间轴要对齐真实时长，哪怕这块被丢弃）；
    /// 没有活跃会话就按退避懒重连；发送失败则丢弃可疑会话、退避，把已显示文本转存为前缀，
    /// 让重连后的新会话续着往下拼——全程不 return-并-停，字幕/时间轴持续增长直到停止。
    private func doChunk(_ body: Data) {
        lock.lock(); let done = finished; lock.unlock()
        guard !done else { return }

        sentBytes += body.count
        let audioOffset = Double(sentBytes / 4) / 16000.0

        // 1) 确保有一个活跃的服务端会话；没有就（退避后）重开。
        if currentSessionID() == nil {
            guard CFAbsoluteTimeGetCurrent() >= nextRetryAt else { emitDraft(duration: audioOffset); return }
            do {
                let sid = try backend.streamStart()
                setSessionID(sid)
                consecutiveFailures = 0
                onMain { self.isConnected = true; self.isReconnecting = false; self.errorMessage = nil }
                logger.info("streaming session re-established")
            } catch {
                failAndBackoff(error); emitDraft(duration: audioOffset); return
            }
        }
        guard let sid = currentSessionID() else { emitDraft(duration: audioOffset); return }

        // 2) 推这一块。失败视为瞬时故障：丢弃这个会话、退避，下一块再重连。
        let t0 = CFAbsoluteTimeGetCurrent()
        let partial: StreamingPartial
        do {
            partial = try backend.streamChunk(sessionID: sid, audioFloat32LE: body)
        } catch {
            committedText = lastFullText   // 保住已显示文本作前缀，新会话续着拼
            setSessionID(nil)
            failAndBackoff(error)
            emitDraft(duration: audioOffset)
            return
        }
        let rtt = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        consecutiveFailures = 0

        // 累计文本 = 之前会话确认的前缀 + 当前会话累计文本，单调增长。
        let full = committedText + partial.text
        lastFullText = full
        if !full.isEmpty { samples.append(.init(offset: audioOffset, text: full)) }

        onMain {
            self.currentText = full
            if !partial.language.isEmpty { self.language = partial.language }
            self.lastRoundTripMs = rtt
            self.isConnected = true; self.isReconnecting = false; self.errorMessage = nil
        }
        emitDraft(duration: audioOffset)
    }

    private func doFinish() {
        // 不在这里清 onDraftUpdate：emitDraft 只在 doChunk/doStart 里调用、都排在 doFinish 之前，
        // finish 后不会再有草稿 emit；反倒是多 take 时下一段的 beginTake 会在主线程重设该闭包，
        // 若在此（netQueue）置 nil 会和那次重设打架、把新闭包清掉。由调用方按 take 重新指向即可。
        lock.lock(); let sid = sessionID; finished = true; lock.unlock()
        defer { onMain { self.isConnected = false; self.isReconnecting = false } }
        guard let sid else { return }

        let partial = (try? backend.streamFinish(sessionID: sid)) ?? StreamingPartial(text: "", language: "")
        // 最终文本 = 跨重连的确认前缀 + 当前会话最终文本；记一条落在当前音频末尾的样本。
        let full = committedText + partial.text
        if !full.isEmpty {
            let audioOffset = Double(sentBytes / 4) / 16000.0
            samples.append(.init(offset: audioOffset, text: full))
        }
        onMain {
            if !full.isEmpty { self.currentText = full }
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

    // MARK: - 自愈 / 草稿工具（均在 netQueue 串行调用）

    private func currentSessionID() -> String? {
        lock.lock(); defer { lock.unlock() }; return sessionID
    }

    private func setSessionID(_ v: String?) {
        lock.lock(); sessionID = v; lock.unlock()
    }

    /// 记一次失败：累加计数、设退避到期时刻、进入「重连中」态；连续失败够多次才把软提示显示出来
    /// （偶发抖动自愈不打扰）。音频始终照常存盘，停止后可用「离线高精度重转」拿满质量结果。
    private func failAndBackoff(_ error: Error) {
        consecutiveFailures += 1
        let delay = min(Double(consecutiveFailures), 8)   // 1,2,…,8s
        nextRetryAt = CFAbsoluteTimeGetCurrent() + delay
        logger.warning("streaming chunk failed (\(self.consecutiveFailures)); backing off \(delay)s: \(error.localizedDescription, privacy: .public)")
        let showWarning = consecutiveFailures >= failuresBeforeWarning
        onMain {
            self.isConnected = false
            self.isReconnecting = true
            self.errorMessage = showWarning
                ? String(localized: "Realtime connection unstable — audio is still being saved; run offline high-accuracy re-transcription after stopping.")
                : nil
        }
    }

    /// 把当前草稿字幕（含刚增长的时长）交给上层（详情页）实时刷新。断开期间样本没变，但 duration
    /// 仍在增长，末句 end 会随之延伸，时间轴不会「冻」在断点。
    private func emitDraft(duration: TimeInterval) {
        guard let onDraftUpdate else { return }
        let segments = RealtimeTimeline.segments(samples: samples, duration: duration)
        onMain { onDraftUpdate(segments, duration) }
    }

    private func onMain(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }
}
