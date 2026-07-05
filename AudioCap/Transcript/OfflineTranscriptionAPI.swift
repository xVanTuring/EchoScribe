import Foundation

/// 单次转写请求的共享实现：把 WAV 数据 multipart 上传到 OpenAI 兼容的
/// `/v1/audio/transcriptions`。被 TakeTranscription 调用（每个分片一次），
/// 是所有模式的 session 分片转写共用的唯一网络调用点。
enum OfflineTranscriptionAPI {
    struct Result {
        var text: String
        var language: String
    }

    static func transcribe(wav: Data, config: ASRConfig, session: URLSession) async throws -> Result {
        guard let url = config.offlineTranscriptionsURL else {
            throw "离线服务地址无效：\(config.offlineBaseURL)"
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }

        var body = Data()
        func field(_ name: String, _ value: String) {
            body.appendString("--\(boundary)\r\n")
            body.appendString("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            body.appendString("\(value)\r\n")
        }
        field("model", config.offlineModel)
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
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw "HTTP \(http.statusCode) \(msg)"
        }

        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let text = (obj?["text"] as? String) ?? (String(data: data, encoding: .utf8) ?? "")
        let language = obj?["language"] as? String ?? ""
        return Result(text: text.strippingASRPromptLeak().trimmingCharacters(in: .whitespacesAndNewlines), language: language)
    }
}
