import Foundation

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

/// 离线（整段）转写后端。想换 API 格式 / 适配服务端改动 / 兼容别家服务，
/// 只需要再写一个 conformer，`TakeTranscription` 等调用方完全不动。
///
/// `onProgress(completed, total)` 报告已处理 / 总分块数（后端逐块转写长音频时推进）；
/// `total` 为 0 表示还没拿到分块信息（提交中 / 排队中），此时是不确定进度。
protocol OfflineASRBackend {
    func transcribe(wav: Data, onProgress: @escaping (_ completed: Int, _ total: Int) -> Void) async throws -> TranscriptionResult
}

extension OfflineASRBackend {
    /// 不关心进度的便捷调用（测试 / 简单调用方用）。
    func transcribe(wav: Data) async throws -> TranscriptionResult {
        try await transcribe(wav: wav) { _, _ in }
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

    // MARK: - 离线（异步任务：提交 → 轮询）

    /// 轮询间隔。服务端逐块转写，进度按块推进，1 秒足够跟上又不刷爆请求。
    private static let pollInterval: Duration = .seconds(1)

    /// 提交整段 WAV 走异步接口拿 task_id，再轮询 `/v1/tasks/{id}` 直到 done/failed。
    /// 长音频（几十分钟）不再占着一个 HTTP 连接干等，也不吃单请求超时；轮询中报告分块进度。
    func transcribe(wav: Data, onProgress: @escaping (_ completed: Int, _ total: Int) -> Void) async throws -> TranscriptionResult {
        let taskID = try await submitAsync(wav: wav)

        while true {
            try Task.checkCancellation()
            let poll = try await pollTask(taskID)
            onProgress(poll.completed, poll.total)

            switch poll.status {
            case "done":
                guard let result = poll.result else { throw "任务已完成但未返回结果" }
                return Self.parseTranscription(result)
            case "failed":
                throw "转写失败：\(poll.error ?? "未知错误")"
            default: // pending / running
                try await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    /// 提交异步转写任务，返回 task_id。
    private func submitAsync(wav: Data) async throws -> String {
        guard let url = config.offlineTranscriptionsAsyncURL else {
            throw "离线服务地址无效：\(config.offlineBaseURL)"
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
        req.httpBody = body

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw "无 HTTP 响应" }
        guard (200..<300).contains(http.statusCode) else {
            throw "HTTP \(http.statusCode) \(String(data: data, encoding: .utf8) ?? "")"
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let taskID = obj["task_id"] as? String, !taskID.isEmpty else {
            throw "/v1/audio/transcriptions/async 响应异常（缺少 task_id）"
        }
        return taskID
    }

    /// 一次任务状态轮询的解析结果。
    private struct TaskPoll {
        var status: String
        var completed: Int
        var total: Int
        var result: [String: Any]?
        var error: String?
    }

    /// 查询一次 `/v1/tasks/{id}`。
    private func pollTask(_ taskID: String) async throws -> TaskPoll {
        guard let url = config.taskStatusURL(taskID) else { throw "离线服务地址无效：\(config.offlineBaseURL)" }
        var req = URLRequest(url: url)
        addAuth(&req)

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw "无 HTTP 响应" }
        guard (200..<300).contains(http.statusCode) else {
            throw "HTTP \(http.statusCode) \(String(data: data, encoding: .utf8) ?? "")"
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw "/v1/tasks 响应异常"
        }
        return TaskPoll(
            status: obj["status"] as? String ?? "",
            completed: (obj["completed_chunks"] as? NSNumber)?.intValue ?? 0,
            total: (obj["total_chunks"] as? NSNumber)?.intValue ?? 0,
            result: obj["result"] as? [String: Any],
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
            throw "实时服务地址无效：\(config.realtimeBaseURL)"
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        addAuth(&req)

        // 强制语言（可选）；不传则服务端自动检测。
        let lang = config.language.trimmingCharacters(in: .whitespacesAndNewlines)
        req.httpBody = try? JSONSerialization.data(withJSONObject: lang.isEmpty ? [:] : ["language": lang])

        let (data, resp, err) = syncRequest(req)
        if let err { throw "连接实时服务失败：\(err.localizedDescription)" }
        guard let resp, (200..<300).contains(resp.statusCode), let data,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sid = obj["session_id"] as? String else {
            throw "/v1/stream/start 响应异常（HTTP \(resp?.statusCode ?? -1)）"
        }
        return sid
    }

    func streamChunk(sessionID: String, audioFloat32LE: Data) throws -> StreamingPartial {
        guard let url = config.realtimeURL("/v1/stream/chunk?session_id=\(sessionID)") else {
            throw "实时服务地址无效"
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        addAuth(&req)
        req.httpBody = audioFloat32LE

        let (data, resp, err) = syncRequest(req)
        if let err { throw "发送音频失败：\(err.localizedDescription)" }
        guard let data, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw "/v1/stream/chunk 响应异常（HTTP \(resp?.statusCode ?? -1)）"
        }
        let status = resp?.statusCode ?? 200
        if status >= 400 {
            throw "服务端：\((obj["detail"] as? String) ?? (obj["error"] as? String) ?? "HTTP \(status)")"
        }
        return StreamingPartial(
            text: (obj["text"] as? String ?? "").strippingASRPromptLeak(),
            language: obj["language"] as? String ?? ""
        )
    }

    func streamFinish(sessionID: String) throws -> StreamingPartial {
        guard let url = config.realtimeURL("/v1/stream/finish?session_id=\(sessionID)") else {
            throw "实时服务地址无效"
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
