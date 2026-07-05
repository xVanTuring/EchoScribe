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
        let t0 = CFAbsoluteTimeGetCurrent()
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await OfflineTranscriptionAPI.transcribe(wav: wav, config: self.config, session: self.session)
                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                self.onMain {
                    self.resultText = result.text
                    self.language = result.language
                    self.elapsedMs = ms
                    self.status = .done
                }
                self.logger.info("offline transcription done in \(Int(ms))ms")
            } catch {
                self.fail(error.localizedDescription)
            }
        }
    }

    private func fail(_ msg: String) {
        logger.error("\(msg, privacy: .public)")
        onMain { self.errorMessage = msg; self.status = .failed }
    }

    private func onMain(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }
}
