import Foundation
import OSLog

/// 离线转录客户端：录音期间累积 16k/mono/int16 PCM，停止时封成 WAV，
/// 通过 OpenAI 兼容接口 `POST /v1/audio/transcriptions`(multipart) 上传转写。
@Observable
final class QwenOfflineClient: AudioSink, @unchecked Sendable {

    enum Status: Equatable {
        case idle          // 尚未录音
        case recording     // 录音中（累积音频）
        case transcribing  // 上传/转写中
        case done          // 出结果
        case failed        // 失败
    }

    var wantsFloat32: Bool { false }   // 用 int16 → 16-bit WAV

    // MARK: UI 可观察状态（仅在主线程更新）
    private(set) var status: Status = .idle
    private(set) var resultText = ""
    private(set) var language = ""
    private(set) var errorMessage: String?
    private(set) var recordedSeconds: Double = 0
    private(set) var elapsedMs: Double = 0

    private let config: ASRConfig
    private let logger = Logger(subsystem: kAppSubsystem, category: "QwenOfflineClient")
    private let session: URLSession
    private let lock = NSLock()
    private var pcm = Data()   // int16 mono 16k

    init(config: ASRConfig) {
        self.config = config
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 300   // 长音频转写可能较久
        cfg.timeoutIntervalForResource = 600
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - AudioSink

    func sinkStart(sampleRate: Int) {
        lock.lock(); pcm.removeAll(keepingCapacity: true); lock.unlock()
        onMain {
            self.status = .recording
            self.resultText = ""; self.language = ""
            self.errorMessage = nil; self.recordedSeconds = 0; self.elapsedMs = 0
        }
    }

    func sinkAudio(_ data: Data) {
        lock.lock(); pcm.append(data); let bytes = pcm.count; lock.unlock()
        let secs = Double(bytes / 2) / 16000.0   // int16 → 每样本 2 字节
        onMain { self.recordedSeconds = secs }
    }

    func sinkStop() {
        lock.lock(); let data = pcm; lock.unlock()
        guard !data.isEmpty else { onMain { self.status = .idle }; return }
        onMain { self.status = .transcribing }
        let wav = WAVWriter.pcm16Mono(data, sampleRate: 16000)
        upload(wav)
    }

    // MARK: - 上传

    private func upload(_ wav: Data) {
        guard let url = config.offlineTranscriptionsURL else {
            fail("离线服务地址无效：\(config.offlineBaseURL)"); return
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

        let t0 = CFAbsoluteTimeGetCurrent()
        let task = session.uploadTask(with: req, from: body) { [weak self] data, resp, err in
            guard let self else { return }
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            if let err {
                self.fail("请求失败：\(err.localizedDescription)"); return
            }
            guard let http = resp as? HTTPURLResponse else { self.fail("无 HTTP 响应"); return }
            guard (200..<300).contains(http.statusCode), let data else {
                let msg = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                self.fail("HTTP \(http.statusCode) \(msg)"); return
            }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let text = obj?["text"] as? String ?? (String(data: data, encoding: .utf8) ?? "")
            let lang = obj?["language"] as? String ?? ""
            self.onMain {
                self.resultText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                self.language = lang
                self.elapsedMs = ms
                self.status = .done
            }
            self.logger.info("offline transcription done in \(Int(ms))ms")
        }
        task.resume()
    }

    private func fail(_ msg: String) {
        logger.error("\(msg, privacy: .public)")
        onMain { self.errorMessage = msg; self.status = .failed }
    }

    private func onMain(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }
}
