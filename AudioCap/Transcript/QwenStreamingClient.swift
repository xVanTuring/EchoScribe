import Foundation
import OSLog

/// 实时（流式）转录客户端，对接 `qwen-asr-demo-streaming` 的 HTTP 协议：
///   POST /api/start                      -> {"session_id": ...}
///   POST /api/chunk?session_id=<id>      body: 16k/mono/float32 小端裸流 -> {"language","text"}
///   POST /api/finish?session_id=<id>     -> {"language","text"}(最终)
///
/// 音频回调线程持续推 float32，本类攒够 ~500ms 作为一个 chunk 上传；
/// 用串行 OperationQueue 保证 start → chunk… → finish 的顺序。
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
    private let config: ASRConfig
    private let logger = Logger(subsystem: kAppSubsystem, category: "QwenStreamingClient")
    private let session: URLSession
    private let netQueue = OperationQueue()
    private let lock = NSLock()
    private var pending = Data()
    private var sessionID: String?
    private var finished = false

    /// 500ms @ 16kHz float32 = 16000 * 0.5 * 4 = 32000 字节
    private let chunkBytes = 32_000

    init(config: ASRConfig) {
        self.config = config
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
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

    // MARK: - 网络（均在 netQueue 串行执行，阻塞式）

    private func doStart() {
        guard let url = config.realtimeURL("/api/start") else {
            setError("实时服务地址无效：\(config.realtimeBaseURL)"); return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        addAuth(&req)

        let (data, resp, err) = syncRequest(req)
        if let err {
            setError("连接实时服务失败：\(err.localizedDescription)"); return
        }
        guard let resp, (200..<300).contains(resp.statusCode),
              let data,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sid = obj["session_id"] as? String else {
            setError("/api/start 响应异常（HTTP \(resp?.statusCode ?? -1)）"); return
        }
        lock.lock(); sessionID = sid; lock.unlock()
        onMain { self.isConnected = true; self.errorMessage = nil }
        logger.info("streaming session started")
    }

    private func doChunk(_ body: Data) {
        lock.lock(); let sid = sessionID; let done = finished; lock.unlock()
        guard let sid, !done else { return }
        guard let url = config.realtimeURL("/api/chunk?session_id=\(sid)") else { return }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        addAuth(&req)
        req.httpBody = body

        let t0 = CFAbsoluteTimeGetCurrent()
        let (data, resp, err) = syncRequest(req)
        let rtt = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        if let err {
            setError("发送音频失败：\(err.localizedDescription)"); return
        }
        guard let data,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }

        if let httpErr = obj["error"] as? String, (resp?.statusCode ?? 200) >= 400 {
            setError("服务端：\(httpErr)"); return
        }
        let text = (obj["text"] as? String ?? "").strippingASRPromptLeak()
        let lang = obj["language"] as? String ?? ""
        onMain {
            self.currentText = text
            self.language = lang
            self.lastRoundTripMs = rtt
        }
    }

    private func doFinish() {
        lock.lock(); let sid = sessionID; finished = true; lock.unlock()
        defer { onMain { self.isConnected = false } }
        guard let sid, let url = config.realtimeURL("/api/finish?session_id=\(sid)") else { return }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        addAuth(&req)

        let (data, _, _) = syncRequest(req)
        if let data,
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let text = (obj["text"] as? String)?.strippingASRPromptLeak()
            let lang = obj["language"] as? String
            onMain {
                if let text { self.currentText = text }
                if let lang { self.language = lang }
            }
        }
        lock.lock(); sessionID = nil; lock.unlock()
        logger.info("streaming session finished")
    }

    // MARK: - 工具

    /// 同步执行请求（在后台 netQueue 线程上阻塞等待）
    private func syncRequest(_ req: URLRequest) -> (Data?, HTTPURLResponse?, Error?) {
        let sem = DispatchSemaphore(value: 0)
        var rData: Data?; var rResp: HTTPURLResponse?; var rErr: Error?
        let task = session.dataTask(with: req) { d, r, e in
            rData = d; rResp = r as? HTTPURLResponse; rErr = e; sem.signal()
        }
        task.resume()
        sem.wait()
        return (rData, rResp, rErr)
    }

    private func addAuth(_ req: inout URLRequest) {
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
    }

    private func setError(_ msg: String) {
        logger.error("\(msg, privacy: .public)")
        onMain { self.errorMessage = msg }
    }

    private func onMain(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }
}
