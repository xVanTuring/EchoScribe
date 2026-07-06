import Foundation
import OSLog

/// 转写结果的统一模型，跟具体后端 API 格式无关。上层（时间轴、持久化、UI）只认这个模型，
/// 换服务 / 适配 API 改动时不用改上层。
struct TranscriptionResult {
    var text: String
    var language: String
    /// 句子级时间轴（秒）；后端不提供时为空数组，由上层退化处理。
    var segments: [TranscriptSegment]
}

/// 一次流式增量结果（累计文本 + 语种）。流式协议本身不带时间戳。
struct StreamingPartial {
    var text: String
    var language: String
}

/// 服务端已经不认识这个 task_id（`GET /v1/tasks/{id}` 返回 404）：结果超过 TTL 被清理、
/// 或服务重启后任务丢失。调用方据此从「续查已提交任务」回退到「重新上传整段音频」。
struct OfflineTaskGone: Error {}

/// 离线（整段）转写后端。想换 API 格式 / 适配服务端改动 / 兼容别家服务，
/// 只需要再写一个 conformer，`TakeTranscription` 等调用方完全不动。
///
/// 回调（都在后台线程回来，调用方负责切主线程）：
/// - `onUpload(fraction)`  上传字节进度 0.0~1.0，仅提交阶段推进。
/// - `onTaskID(id)`        拿到服务端 task_id 时回调一次；调用方应立刻持久化，断线后据此重连。
/// - `onProgress(done,total)` 服务端逐块转写进度（已处理块 / 总块）；`total` 为 0 表示还没拿到
///   分块信息（提交中 / 排队中），此时是不确定进度。
/// - `onPartial(result)`   转写进行中「已完成块」的实时合并预览（结构同最终结果，每完成一块刷新
///   一次）；用它边转边显示已识别的文字，长音频不用干等到全部结束。
protocol OfflineASRBackend {
    func transcribe(
        wav: Data,
        onUpload: @escaping (_ fraction: Double) -> Void,
        onTaskID: @escaping (_ taskID: String) -> Void,
        onProgress: @escaping (_ completed: Int, _ total: Int) -> Void,
        onPartial: @escaping (_ partial: TranscriptionResult) -> Void
    ) async throws -> TranscriptionResult

    /// 断线重连：直接续查一个已提交的 task_id，不重新上传。
    /// 服务端已丢失该任务时抛 `OfflineTaskGone`，调用方据此回退到重新上传。
    func resumeTask(
        taskID: String,
        onProgress: @escaping (_ completed: Int, _ total: Int) -> Void,
        onPartial: @escaping (_ partial: TranscriptionResult) -> Void
    ) async throws -> TranscriptionResult
}

extension OfflineASRBackend {
    /// 不关心进度的便捷调用（测试 / 简单调用方用）。
    func transcribe(wav: Data) async throws -> TranscriptionResult {
        try await transcribe(wav: wav, onUpload: { _ in }, onTaskID: { _ in }, onProgress: { _, _ in }, onPartial: { _ in })
    }
    /// 只关心转写进度的便捷调用。
    func transcribe(wav: Data, onProgress: @escaping (_ completed: Int, _ total: Int) -> Void) async throws -> TranscriptionResult {
        try await transcribe(wav: wav, onUpload: { _ in }, onTaskID: { _ in }, onProgress: onProgress, onPartial: { _ in })
    }
    /// 不需要部分结果的完整提交调用。
    func transcribe(
        wav: Data,
        onUpload: @escaping (_ fraction: Double) -> Void,
        onTaskID: @escaping (_ taskID: String) -> Void,
        onProgress: @escaping (_ completed: Int, _ total: Int) -> Void
    ) async throws -> TranscriptionResult {
        try await transcribe(wav: wav, onUpload: onUpload, onTaskID: onTaskID, onProgress: onProgress, onPartial: { _ in })
    }
    /// 不需要部分结果的续查调用。
    func resumeTask(taskID: String, onProgress: @escaping (_ completed: Int, _ total: Int) -> Void) async throws -> TranscriptionResult {
        try await resumeTask(taskID: taskID, onProgress: onProgress, onPartial: { _ in })
    }
}

/// 流式转写后端：只封装三个端点的"请求构造 + 响应解析"，攒批 / 排序 / 估时间轴 / UI 状态
/// 都留在 `QwenStreamingClient`。方法是同步阻塞式的，调用方在自己的串行队列里用。
protocol StreamingASRBackend {
    /// 开一个流式会话，返回 session_id。
    func streamStart() throws -> String
    /// 推一段 16k/mono/float32 小端裸 PCM，返回当前累计结果。
    func streamChunk(sessionID: String, audioFloat32LE: Data) throws -> StreamingPartial
    /// 结束会话，返回最终结果。
    func streamFinish(sessionID: String) throws -> StreamingPartial
}

/// Qwen3-ASR 组合服务的适配实现（`qwen3-asr/API.md`）：
///   离线  `POST /v1/audio/transcriptions`（multipart，返回 text + words + sentences）
///   流式  `POST /v1/stream/start | chunk | finish`（累计文本，无时间戳）
///
/// 所有"这个服务长什么样"的知识都收敛在这里；上层只依赖上面两个协议。
struct QwenASRBackend: OfflineASRBackend, StreamingASRBackend {
    let config: ASRConfig
    let session: URLSession
    private let logger = Logger(subsystem: kAppSubsystem, category: "QwenASRBackend")

    // MARK: - 离线（异步任务：提交 → 轮询）

    /// 轮询间隔。服务端逐块转写，进度按块推进，1 秒足够跟上又不刷爆请求。
    private static let pollInterval: Duration = .seconds(1)
    /// 轮询期间连续「临时故障」（断网 / 服务端 5xx）容忍上限；超过才判整个任务失败。
    /// 配合退避，够扛住一次几分钟的网络抖动或服务端重启，而不误杀一个还在跑的服务端任务。
    private static let maxConsecutivePollFailures = 20

    /// 提交整段 WAV 走异步接口拿 task_id，再轮询 `/v1/tasks/{id}` 直到 done/failed。
    /// 长音频（几十分钟）不再占着一个 HTTP 连接干等，也不吃单请求超时；轮询中报告分块进度。
    func transcribe(
        wav: Data,
        onUpload: @escaping (_ fraction: Double) -> Void,
        onTaskID: @escaping (_ taskID: String) -> Void,
        onProgress: @escaping (_ completed: Int, _ total: Int) -> Void,
        onPartial: @escaping (_ partial: TranscriptionResult) -> Void
    ) async throws -> TranscriptionResult {
        let taskID = try await submitAsync(wav: wav, onUpload: onUpload)
        onTaskID(taskID)
        return try await awaitCompletion(taskID: taskID, onProgress: onProgress, onPartial: onPartial)
    }

    func resumeTask(
        taskID: String,
        onProgress: @escaping (_ completed: Int, _ total: Int) -> Void,
        onPartial: @escaping (_ partial: TranscriptionResult) -> Void
    ) async throws -> TranscriptionResult {
        logger.info("Re-checking offline task task_id=\(taskID, privacy: .public)")
        return try await awaitCompletion(taskID: taskID, onProgress: onProgress, onPartial: onPartial)
    }

    /// 提交异步转写任务，返回 task_id。用 upload(from:) 走独立 body 才能拿到上传进度回调。
    private func submitAsync(wav: Data, onUpload: @escaping (Double) -> Void) async throws -> String {
        guard let url = config.offlineTranscriptionsAsyncURL else {
            throw String(localized: "Invalid offline service address: ") + config.offlineBaseURL
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        addAuth(&req)

        var body = Data()
        func field(_ name: String, _ value: String) {
            body.appendString("--\(boundary)\r\n")
            body.appendString("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            body.appendString("\(value)\r\n")
        }
        let lang = config.language.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lang.isEmpty { field("language", lang) }

        body.appendString("--\(boundary)\r\n")
        body.appendString("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n")
        body.appendString("Content-Type: audio/wav\r\n\r\n")
        body.append(wav)
        body.appendString("\r\n")
        body.appendString("--\(boundary)--\r\n")

        logger.info("Submitting offline task: \(body.count) bytes (WAV \(wav.count) bytes) -> \(url.absoluteString, privacy: .public)")
        onUpload(0)
        let delegate = UploadProgressDelegate(onProgress: onUpload)
        let (data, resp) = try await session.upload(for: req, from: body, delegate: delegate)
        guard let http = resp as? HTTPURLResponse else { throw String(localized: "No HTTP response") }
        guard (200..<300).contains(http.statusCode) else {
            logger.error("Failed to submit offline task: HTTP \(http.statusCode)")
            throw "HTTP \(http.statusCode) \(String(data: data, encoding: .utf8) ?? "")"
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let taskID = obj["task_id"] as? String, !taskID.isEmpty else {
            throw String(localized: "Unexpected response from /v1/audio/transcriptions/async (missing task_id)")
        }
        onUpload(1)
        logger.info("Offline task submitted: task_id=\(taskID, privacy: .public)")
        return taskID
    }

    /// 轮询一个已知 task_id 直到 done/failed，其间报告分块进度。
    /// 断网 / 服务端 5xx 视为临时故障，退避后重试（断线重连），累计到上限才判失败；
    /// 404（任务丢失）抛 `OfflineTaskGone`，交由上层回退到重新上传；`Task` 取消则立即停。
    private func awaitCompletion(
        taskID: String,
        onProgress: @escaping (Int, Int) -> Void,
        onPartial: @escaping (TranscriptionResult) -> Void
    ) async throws -> TranscriptionResult {
        var consecutiveFailures = 0
        var loggedTotal = false

        while true {
            try Task.checkCancellation()

            let poll: TaskPoll
            do {
                poll = try await pollTask(taskID)
            } catch let gone as OfflineTaskGone {
                logger.error("Task \(taskID, privacy: .public) no longer exists on the server (404)")
                throw gone
            } catch {
                guard Self.isTransient(error) else { throw error }
                consecutiveFailures += 1
                logger.warning("Polling task \(taskID, privacy: .public) failed temporarily (attempt \(consecutiveFailures)/\(Self.maxConsecutivePollFailures)): \(error.localizedDescription, privacy: .public)")
                if consecutiveFailures >= Self.maxConsecutivePollFailures {
                    logger.error("Task \(taskID, privacy: .public) failed polling \(consecutiveFailures) times in a row, giving up")
                    throw error
                }
                // 退避重试：2s、4s… 上限 15s。
                try await Task.sleep(for: .seconds(min(consecutiveFailures * 2, 15)))
                continue
            }
            consecutiveFailures = 0
            onProgress(poll.completed, poll.total)
            // 已完成块的实时预览：边转边把已识别的文字交给上层显示。
            if let partial = poll.partial { onPartial(Self.parseTranscription(partial)) }
            if poll.total > 0, !loggedTotal {
                logger.info("Task \(taskID, privacy: .public) started transcribing, \(poll.total) chunks total")
                loggedTotal = true
            }

            switch poll.status {
            case "done":
                guard let result = poll.result else { throw String(localized: "Task completed but returned no result") }
                logger.info("Task \(taskID, privacy: .public) done")
                return Self.parseTranscription(result)
            case "failed":
                logger.error("Task \(taskID, privacy: .public) transcription failed: \(poll.error ?? "Unknown error", privacy: .public)")
                throw String(localized: "Transcription failed: ") + (poll.error ?? String(localized: "Unknown error"))
            default: // pending / running
                try await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    /// 轮询期间可容忍并重试的临时故障：网络类错误、以及服务端 5xx（含 503 模型加载中 / 唤醒中）。
    private static func isTransient(_ error: Error) -> Bool {
        if error is URLError { return true }
        if let http = error as? OfflineHTTPError { return http.status >= 500 }
        return false
    }

    /// 非 2xx（且非 404）的服务端响应。5xx 归为临时故障可重试。
    private struct OfflineHTTPError: LocalizedError {
        let status: Int
        let body: String
        var errorDescription: String? { "HTTP \(status) \(body)" }
    }

    /// 一次任务状态轮询的解析结果。
    private struct TaskPoll {
        var status: String
        var completed: Int
        var total: Int
        var result: [String: Any]?
        /// running 期间已完成块的实时预览（结构同 result）；pending 时无。
        var partial: [String: Any]?
        var error: String?
    }

    /// 查询一次 `/v1/tasks/{id}`。404 → `OfflineTaskGone`；其它非 2xx → `OfflineHTTPError`。
    private func pollTask(_ taskID: String) async throws -> TaskPoll {
        guard let url = config.taskStatusURL(taskID) else { throw "Invalid offline service address: \(config.offlineBaseURL)" }
        var req = URLRequest(url: url)
        addAuth(&req)

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw String(localized: "No HTTP response") }
        if http.statusCode == 404 { throw OfflineTaskGone() }
        guard (200..<300).contains(http.statusCode) else {
            throw OfflineHTTPError(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw String(localized: "Unexpected response from /v1/tasks")
        }
        return TaskPoll(
            status: obj["status"] as? String ?? "",
            completed: (obj["completed_chunks"] as? NSNumber)?.intValue ?? 0,
            total: (obj["total_chunks"] as? NSNumber)?.intValue ?? 0,
            result: obj["result"] as? [String: Any],
            partial: obj["partial"] as? [String: Any],
            error: obj["error"] as? String
        )
    }

    /// 解析转写结果对象（同步/异步接口的 `result` 结构一致）：text / language / 句子级时间戳。
    static func parseTranscription(_ obj: [String: Any]) -> TranscriptionResult {
        let text = (obj["text"] as? String) ?? ""
        let language = obj["language"] as? String ?? ""

        // 句子级时间戳：[{"text","start","end"}, ...]，start/end 单位秒。
        let sentences = (obj["sentences"] as? [[String: Any]]) ?? []
        let segments: [TranscriptSegment] = sentences.compactMap { s in
            guard let raw = s["text"] as? String else { return nil }
            let cleaned = raw.strippingASRPromptLeak().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            let start = (s["start"] as? NSNumber)?.doubleValue ?? 0
            let end = (s["end"] as? NSNumber)?.doubleValue ?? start
            return TranscriptSegment(start: start, end: max(end, start), text: cleaned)
        }

        return TranscriptionResult(
            text: text.strippingASRPromptLeak().trimmingCharacters(in: .whitespacesAndNewlines),
            language: language,
            segments: segments
        )
    }

    // MARK: - 流式

    func streamStart() throws -> String {
        guard let url = config.realtimeURL("/v1/stream/start") else {
            throw String(localized: "Invalid realtime service address: ") + config.realtimeBaseURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        addAuth(&req)

        // 强制语言（可选）；不传则服务端自动检测。
        let lang = config.language.trimmingCharacters(in: .whitespacesAndNewlines)
        req.httpBody = try? JSONSerialization.data(withJSONObject: lang.isEmpty ? [:] : ["language": lang])

        let (data, resp, err) = syncRequest(req)
        if let err { throw String(localized: "Failed to connect to the realtime service: ") + err.localizedDescription }
        guard let resp, (200..<300).contains(resp.statusCode), let data,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sid = obj["session_id"] as? String else {
            throw "Unexpected response from /v1/stream/start (HTTP \(resp?.statusCode ?? -1))"
        }
        return sid
    }

    func streamChunk(sessionID: String, audioFloat32LE: Data) throws -> StreamingPartial {
        guard let url = config.realtimeURL("/v1/stream/chunk?session_id=\(sessionID)") else {
            throw String(localized: "Invalid realtime service address")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        addAuth(&req)
        req.httpBody = audioFloat32LE

        let (data, resp, err) = syncRequest(req)
        if let err { throw String(localized: "Failed to send audio: ") + err.localizedDescription }
        guard let data, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw "Unexpected response from /v1/stream/chunk (HTTP \(resp?.statusCode ?? -1))"
        }
        let status = resp?.statusCode ?? 200
        if status >= 400 {
            throw String(localized: "Server: ") + ((obj["detail"] as? String) ?? (obj["error"] as? String) ?? "HTTP \(status)")
        }
        return StreamingPartial(
            text: (obj["text"] as? String ?? "").strippingASRPromptLeak(),
            language: obj["language"] as? String ?? ""
        )
    }

    func streamFinish(sessionID: String) throws -> StreamingPartial {
        guard let url = config.realtimeURL("/v1/stream/finish?session_id=\(sessionID)") else {
            throw String(localized: "Invalid realtime service address")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        addAuth(&req)

        let (data, _, _) = syncRequest(req)
        guard let data, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return StreamingPartial(text: "", language: "")
        }
        return StreamingPartial(
            text: (obj["text"] as? String ?? "").strippingASRPromptLeak(),
            language: obj["language"] as? String ?? ""
        )
    }

    // MARK: - 工具

    private func addAuth(_ req: inout URLRequest) {
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
    }

    /// 同步执行请求（在调用方的后台串行队列上阻塞等待），供流式三端点复用。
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
}

/// 逐请求的上传进度代理：把 `didSendBodyData` 换算成 0.0~1.0 的比例回调。
/// 按 2% 步进去抖，避免大文件上传把回调（及其触发的持久化）刷爆。
/// （URLProtocol 拦截的请求可能不回调本方法，测试里就当没有上传进度，不影响结果。）
private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate {
    private let onProgress: (Double) -> Void
    private var lastReported: Double = 0

    init(onProgress: @escaping (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let fraction = min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend))
        guard fraction - lastReported >= 0.02 || fraction >= 1 else { return }
        lastReported = fraction
        onProgress(fraction)
    }
}
