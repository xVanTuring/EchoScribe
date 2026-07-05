import Foundation

/// 拦截 URLSession 请求，模拟 ASR 组合服务的异步离线转写流程：
/// `POST /v1/audio/transcriptions/async`（拿 task_id）→ 轮询 `GET /v1/tasks/{id}`。
///
/// 大多数测试只关心「服务端最终吐出的转写 JSON」，所以 `responses` 里放一条转写结果，
/// mock 会自动帮它走完两步握手：提交返回 task_id、轮询把这条结果包成 `status: done`。
/// 需要模拟中间进度 / 失败态的测试，直接往 `taskResponses` 里塞逐次轮询的原始响应。
final class MockASRURLProtocol: URLProtocol {
    struct StubbedResponse {
        var statusCode: Int
        var body: Data
    }

    /// 「最终转写结果」便捷队列：提交阶段若队首是 4xx/5xx 则当提交错误直接返回，
    /// 否则轮询阶段弹出队首并包成 done 任务（`result` = 这条 body）。
    static var responses: [StubbedResponse] = []
    /// 轮询 `/v1/tasks/{id}` 的原始响应，按顺序出队（不做包装），用于模拟 pending/running/failed。
    /// 非空时优先于 `responses` 的自动包装。
    static var taskResponses: [StubbedResponse] = []
    /// 记录每次请求的 body/headers/路径，方便断言分片数量/内容/鉴权头/端点。
    static var receivedBodies: [Data] = []
    static var receivedHeaders: [[String: String]] = []
    static var receivedURLPaths: [String] = []

    static func reset() {
        responses = []
        taskResponses = []
        receivedBodies = []
        receivedHeaders = []
        receivedURLPaths = []
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockASRURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.receivedBodies.append(readBody())
        Self.receivedHeaders.append(request.allHTTPHeaderFields ?? [:])
        Self.receivedURLPaths.append(request.url?.path ?? "")

        let stub = resolveStub()
        let response = HTTPURLResponse(url: request.url!, statusCode: stub.statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// 按请求路径决定这一步（提交 / 轮询）返回什么。
    private func resolveStub() -> StubbedResponse {
        let path = request.url?.path ?? ""

        if path.contains("/v1/tasks/") {
            if !Self.taskResponses.isEmpty { return Self.taskResponses.removeFirst() }
            guard !Self.responses.isEmpty else { return Self.wrapDone(nil) }
            let stub = Self.responses.removeFirst()
            // 结果 body 本身就是错误 → 原样返回（轮询到错误 HTTP）。
            return stub.statusCode >= 400 ? stub : Self.wrapDone(stub.body)
        }

        if path.hasSuffix("/async") {
            // 提交阶段：若最终结果队首是错误，就把错误在提交时抛出（提交失败测试）。
            if let first = Self.responses.first, first.statusCode >= 400 {
                return Self.responses.removeFirst()
            }
            return StubbedResponse(statusCode: 200, body: Data(#"{"task_id":"mock-task"}"#.utf8))
        }

        // 兜底（未预期路径）。
        return StubbedResponse(statusCode: 200, body: Data(#"{"text":"","language":""}"#.utf8))
    }

    /// 把一条转写结果 body 包成「已完成」的任务状态响应。
    private static func wrapDone(_ resultBody: Data?) -> StubbedResponse {
        let resultJSON = (resultBody.flatMap { String(data: $0, encoding: .utf8) }).flatMap { $0.isEmpty ? nil : $0 } ?? "{}"
        let json = #"{"task_id":"mock-task","status":"done","progress":1.0,"completed_chunks":1,"total_chunks":1,"result":\#(resultJSON)}"#
        return StubbedResponse(statusCode: 200, body: Data(json.utf8))
    }

    override func stopLoading() {}

    private func readBody() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }

        var data = Data()
        stream.open()
        let bufferSize = 4096
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: bufferSize)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        stream.close()
        return data
    }
}
