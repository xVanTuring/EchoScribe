import Foundation

/// 拦截 URLSession 请求，模拟 ASR 服务 /v1/audio/transcriptions 的响应。
/// 集成测试用它替掉真实网络调用，覆盖成功/HTTP错误/多次分片请求等场景。
final class MockASRURLProtocol: URLProtocol {
    struct StubbedResponse {
        var statusCode: Int
        var body: Data
    }

    /// 按调用顺序出队；每收到一次请求就弹出队首。为空时默认给个空转写结果。
    static var responses: [StubbedResponse] = []
    /// 记录每次请求的 body/headers，方便断言分片数量/内容/鉴权头。
    static var receivedBodies: [Data] = []
    static var receivedHeaders: [[String: String]] = []

    static func reset() {
        responses = []
        receivedBodies = []
        receivedHeaders = []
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

        let stub = Self.responses.isEmpty
            ? StubbedResponse(statusCode: 200, body: Data(#"{"text":"","language":""}"#.utf8))
            : Self.responses.removeFirst()

        let response = HTTPURLResponse(url: request.url!, statusCode: stub.statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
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
