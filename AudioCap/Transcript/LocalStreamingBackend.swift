import Foundation
import OSLog

/// 本地原生引擎的流式后端：实现 `StreamingASRBackend` 三端点，注入现成的 `QwenStreamingClient`，
/// 复用它整套「攒块 → 串行推流 → 草稿时间轴 → 悬浮字幕」机制——实时 UI 零改动。
///
/// Qwen3-ASR 不是原生流式模型，这里用「尾窗重转 + 前缀提交」近似实时：累积音频，每积够一点新音频就
/// 重转尾部窗口（≤ 一个块长）出实时预览；窗口超上限时把更早的部分转成文本「提交」冻结、只留尾窗继续滚。
/// 所以计算量随会话长度有界（不是整段反复重转）。时间戳仍由 `QwenStreamingClient` 按推流音频位置自估
/// （和远程流式一样不依赖服务端时间戳）。长会话下实时文本可能略滞后——要精确结果用「离线高精度重转」。
///
/// 三端点都在 `QwenStreamingClient` 的串行 `netQueue` 上被调用，所以下面的会话状态天然单线程访问。
final class LocalStreamingBackend: StreamingASRBackend, @unchecked Sendable {
    private let config: ASRConfig
    private let engine: LocalASREngine
    private let logger = Logger(subsystem: kAppSubsystem, category: "LocalStreamingBackend")

    private let sampleRate = 16000
    /// 尾窗上限（秒）：窗口超过就提交前缀、只留最后 keep 秒继续滚。控制在模型舒适上下文内。
    private let maxWindowSeconds = 24
    private let commitKeepSeconds = 12
    /// 距上次重转至少积够这么多秒新音频才重转一次，限住重转频率、不让串行队列堆积。
    private let minRerunSeconds = 1.5

    // 会话状态（只在串行 netQueue 上访问）
    private var all: [Float] = []
    private var committedText = ""
    private var committedUpTo = 0          // 采样点索引：之前的音频已提交为 committedText
    private var lastTail = ""
    private var lastRunCount = 0
    private var accessURL: URL?

    init(config: ASRConfig, engine: LocalASREngine = .shared) {
        self.config = config
        self.engine = engine
    }

    func streamStart() throws -> String {
        all.removeAll(keepingCapacity: true)
        committedText = ""; committedUpTo = 0; lastTail = ""; lastRunCount = 0

        // 解析 ASR 模型目录并持有读权限到 finish（加载模型要读盘）。
        let urls = try config.localModelURLs()
        if urls.asr.startAccessingSecurityScopedResource() { accessURL = urls.asr }
        let spec = LocalASREngine.ModelSpec(modelID: config.localASRModelID, directory: urls.asr)
        try runBlocking { try await self.engine.ensureASRLoaded(spec) }   // 预加载，失败即抛
        logger.info("Local streaming session started")
        return UUID().uuidString
    }

    func streamChunk(sessionID: String, audioFloat32LE: Data) throws -> StreamingPartial {
        all.append(contentsOf: Self.float32LE(audioFloat32LE))

        // 限频：新音频不够就直接返回上次累计结果，不重转。
        if Double(all.count - lastRunCount) / Double(sampleRate) < minRerunSeconds {
            return StreamingPartial(text: cumulative(), language: "")
        }

        let spec = try asrSpec()

        // 尾窗超上限 → 提交前缀（转成文本冻结），只保留最后 commitKeep 秒继续滚。
        if all.count - committedUpTo > maxWindowSeconds * sampleRate {
            let commitEnd = all.count - commitKeepSeconds * sampleRate
            if commitEnd > committedUpTo {
                let prefix = Array(all[committedUpTo ..< commitEnd])
                let text = try runBlocking {
                    try await self.engine.transcribeText(samples: prefix, language: self.config.forcedTranscribeLanguage, asr: spec)
                }
                if !text.isEmpty { committedText += (committedText.isEmpty ? "" : " ") + text }
                committedUpTo = commitEnd
            }
        }

        let tail = Array(all[committedUpTo ..< all.count])
        lastTail = try runBlocking {
            try await self.engine.transcribeText(samples: tail, language: self.config.forcedTranscribeLanguage, asr: spec)
        }
        lastRunCount = all.count
        return StreamingPartial(text: cumulative(), language: "")
    }

    func streamFinish(sessionID: String) throws -> StreamingPartial {
        defer {
            if let accessURL { accessURL.stopAccessingSecurityScopedResource(); self.accessURL = nil }
            logger.info("Local streaming session ended")
        }
        // 最后把尾窗再转一次拿最终文本（失败就保留上次的）。
        if committedUpTo < all.count, let spec = try? asrSpec() {
            let tail = Array(all[committedUpTo ..< all.count])
            if let text = try? runBlocking({
                try await self.engine.transcribeText(samples: tail, language: self.config.forcedTranscribeLanguage, asr: spec)
            }) {
                lastTail = text
            }
        }
        return StreamingPartial(text: cumulative(), language: "")
    }

    // MARK: - helpers

    private func asrSpec() throws -> LocalASREngine.ModelSpec {
        let urls = try config.localModelURLs()
        return LocalASREngine.ModelSpec(modelID: config.localASRModelID, directory: urls.asr)
    }

    private func cumulative() -> String {
        if committedText.isEmpty { return lastTail }
        if lastTail.isEmpty { return committedText }
        return committedText + " " + lastTail
    }

    private static func float32LE(_ data: Data) -> [Float] {
        let n = data.count / 4
        guard n > 0 else { return [] }
        return data.withUnsafeBytes { raw -> [Float] in
            guard let base = raw.bindMemory(to: Float.self).baseAddress else { return [] }
            return Array(UnsafeBufferPointer(start: base, count: n))
        }
    }

    /// 在当前后台串行线程上同步等一个 async 任务完成，桥接 actor 引擎（同 QwenASRBackend 的阻塞式请求）。
    /// netQueue 是独立 OperationQueue 线程（非协作线程池），阻塞它安全、不会饿死 Swift 并发。
    private func runBlocking<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        Task {
            do { box.value = .success(try await body()) }
            catch { box.value = .failure(error) }
            sem.signal()
        }
        sem.wait()
        switch box.value {
        case .success(let v): return v
        case .failure(let e): throw e
        case .none: throw LocalASREngine.LocalASRError.loadFailed("Internal error")
        }
    }
}

private final class ResultBox<T>: @unchecked Sendable {
    var value: Result<T, Error>?
}
