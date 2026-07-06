import Foundation

/// 转录模式：实时（流式）或离线（整段上传）。
enum TranscriptionMode: String, CaseIterable, Identifiable, Codable, Hashable {
    case realtime
    case offline

    var id: String { rawValue }

    var title: String {
        switch self {
        case .realtime: return "Live Transcription"
        case .offline:  return "Offline Transcription"
        }
    }

    var subtitle: String {
        switch self {
        case .realtime: return "Captions as you go — low-latency streaming (qwen-asr-demo-streaming)"
        case .offline:  return "Upload the full recording afterward — higher accuracy (vLLM OpenAI-compatible API)"
        }
    }

    var systemImage: String {
        switch self {
        case .realtime: return "waveform.badge.mic"
        case .offline:  return "doc.text.magnifyingglass"
        }
    }
}

/// ASR 引擎：远程 HTTP 服务，或进程内本地原生模型（MLX）。与转录模式（实时/离线）正交——
/// 两种模式都可以走远程或本地。「本地/远程两套方案」。
enum ASREngineKind: String, CaseIterable, Identifiable, Codable {
    /// 远程 Qwen3-ASR HTTP 服务（`QwenASRBackend` / `QwenStreamingClient`）。
    case remote
    /// 本地原生 MLX 引擎（`LocalASRBackend` / `LocalStreamingClient`，进程内跑，无需后端）。
    case local

    var id: String { rawValue }

    var title: String {
        switch self {
        case .remote: return String(localized: "Remote")
        case .local:  return String(localized: "Local model")
        }
    }

    var subtitle: String {
        switch self {
        case .remote: return String(localized: "Transcribe via your self-hosted Qwen3-ASR service")
        case .local:  return String(localized: "Runs Qwen3-ASR in-process — no server (download the model first)")
        }
    }

    var systemImage: String {
        switch self {
        case .remote: return "network"
        case .local:  return "cpu"
        }
    }
}

/// 上次异常退出（崩溃/被杀）时卡在录制中或上传/转写中的 take，下次启动时如何处理。
/// 这些 take 已经被 SessionStore.loadAll 标成 .failed(中断文案)，音频在磁盘上完好或部分完好，
/// 可以直接靠 TakeTranscriptionRunner.retry 重新提交——区别只是要不要用户确认。
enum InterruptedTaskPolicy: String, CaseIterable, Identifiable, Codable {
    /// 保持现状：标成失败，用户在详情页逐条点「重试」。
    case manual
    /// 启动时静默把这些 take 全部重新提交。
    case autoResume
    /// 启动时弹出提示条，用户点「全部恢复」才重新提交。
    case prompt

    var id: String { rawValue }

    var title: String {
        switch self {
        case .manual: String(localized: "Manual Retry")
        case .autoResume: String(localized: "Auto-resume")
        case .prompt: String(localized: "Prompt to Resume All")
        }
    }
}

/// ASR 服务端配置。实时与离线各有独立服务器地址，持久化到 UserDefaults。
@Observable
final class ASRConfig {

    /// 实时（流式）服务基址，例如 http://192.168.31.91:8000
    var realtimeBaseURL: String { didSet { persist() } }
    /// 离线（整段转写）服务基址，例如 http://192.168.31.91:8000
    var offlineBaseURL: String { didSet { persist() } }
    /// 可选 API Key（服务端设置了鉴权时填写），空=不鉴权
    var apiKey: String { didSet { persist() } }
    /// 强制识别语言，空=自动检测。例如 Chinese / English
    var language: String { didSet { persist() } }
    /// 同时进行的离线转写任务数上限（拖入多个文件时按此并发执行）；最小 1，默认 1。
    /// 注意：不要在这个 didSet 里给自己赋值——@Observable 下属性是计算属性包装，
    /// 自赋值会再次走 setter→didSet 无限递归、爆栈崩溃。取值处（init 归一、Stepper 1...6、
    /// 消费方 max(1,)）已经保证下限，这里只负责持久化。
    var offlineConcurrency: Int { didSet { persist() } }
    /// 上次异常退出留下的中断任务，下次启动时的处理策略；默认提示后一键恢复。
    var interruptedTaskPolicy: InterruptedTaskPolicy { didSet { persist() } }

    // MARK: - 引擎（远程 / 本地）

    /// 当前引擎：远程 HTTP 服务，或本地原生 MLX 模型。默认远程（保持老用户行为不变）。
    var engine: ASREngineKind { didSet { persist() } }
    /// 本地 ASR 模型的 HuggingFace 风格 id（决定 0.6B/1.7B 与量化位宽的自动识别）。
    var localASRModelID: String { didSet { persist() } }
    /// 本地对齐模型（ForcedAligner）的 id。
    var localAlignerModelID: String { didSet { persist() } }
    /// 本地 ASR 模型目录的安全书签（沙盒下跨启动可读），用户在设置里选文件夹时写入。
    var localASRModelBookmark: Data? { didSet { persist() } }
    /// 本地对齐模型目录的安全书签。
    var localAlignerModelBookmark: Data? { didSet { persist() } }
    /// 仅供 UI 显示的目录路径（真正的读权限走书签）；跟书签一起更新。
    var localASRModelPath: String { didSet { persist() } }
    var localAlignerModelPath: String { didSet { persist() } }
    /// 本地转写句子级切分的单句最大字符数（超长句在次级标点再切一层）；0 = 不限长。
    var localMaxSentenceChars: Int { didSet { persist() } }

    private enum Keys {
        static let realtime    = "asr.realtimeBaseURL"
        static let offline     = "asr.offlineBaseURL"
        static let apiKey      = "asr.apiKey"
        static let language    = "asr.language"
        static let concurrency = "asr.offlineConcurrency"
        static let interruptedTaskPolicy = "asr.interruptedTaskPolicy"
        static let engine              = "asr.engine"
        static let localASRModelID     = "asr.local.asrModelID"
        static let localAlignerModelID = "asr.local.alignerModelID"
        static let localASRBookmark    = "asr.local.asrBookmark"
        static let localAlignerBookmark = "asr.local.alignerBookmark"
        static let localASRPath        = "asr.local.asrPath"
        static let localAlignerPath    = "asr.local.alignerPath"
        static let localMaxSentenceChars = "asr.local.maxSentenceChars"
    }

    /// 本地模型 id 默认值：已下载好对应目录后开箱可用的 0.6B 4bit。
    static let defaultLocalASRModelID = "aufklarer/Qwen3-ASR-0.6B-MLX-4bit"
    static let defaultLocalAlignerModelID = "aufklarer/Qwen3-ForcedAligner-0.6B-4bit"

    private let defaults: UserDefaults

    /// defaults 默认用 .standard；测试传一个独立的 UserDefaults(suiteName:) 进来，
    /// 不然测试会跟单元测试跑在同一个 App 进程里，直接写脏用户真实保存的服务器地址。
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        realtimeBaseURL = defaults.string(forKey: Keys.realtime) ?? "http://127.0.0.1:8000"
        offlineBaseURL  = defaults.string(forKey: Keys.offline)  ?? "http://127.0.0.1:8000"
        apiKey          = defaults.string(forKey: Keys.apiKey)   ?? ""
        language        = defaults.string(forKey: Keys.language) ?? ""
        let c = defaults.integer(forKey: Keys.concurrency)   // 缺省/非法时为 0 → 归一到 1
        offlineConcurrency = c > 0 ? c : 1
        interruptedTaskPolicy = InterruptedTaskPolicy(rawValue: defaults.string(forKey: Keys.interruptedTaskPolicy) ?? "") ?? .prompt
        engine = ASREngineKind(rawValue: defaults.string(forKey: Keys.engine) ?? "") ?? .remote
        localASRModelID = defaults.string(forKey: Keys.localASRModelID) ?? Self.defaultLocalASRModelID
        localAlignerModelID = defaults.string(forKey: Keys.localAlignerModelID) ?? Self.defaultLocalAlignerModelID
        localASRModelBookmark = defaults.data(forKey: Keys.localASRBookmark)
        localAlignerModelBookmark = defaults.data(forKey: Keys.localAlignerBookmark)
        localASRModelPath = defaults.string(forKey: Keys.localASRPath) ?? ""
        localAlignerModelPath = defaults.string(forKey: Keys.localAlignerPath) ?? ""
        localMaxSentenceChars = defaults.integer(forKey: Keys.localMaxSentenceChars)  // 缺省 0 = 不限长
    }

    private func persist() {
        defaults.set(realtimeBaseURL, forKey: Keys.realtime)
        defaults.set(offlineBaseURL,  forKey: Keys.offline)
        defaults.set(apiKey,          forKey: Keys.apiKey)
        defaults.set(language,        forKey: Keys.language)
        defaults.set(offlineConcurrency, forKey: Keys.concurrency)
        defaults.set(interruptedTaskPolicy.rawValue, forKey: Keys.interruptedTaskPolicy)
        defaults.set(engine.rawValue, forKey: Keys.engine)
        defaults.set(localASRModelID, forKey: Keys.localASRModelID)
        defaults.set(localAlignerModelID, forKey: Keys.localAlignerModelID)
        defaults.set(localASRModelBookmark, forKey: Keys.localASRBookmark)
        defaults.set(localAlignerModelBookmark, forKey: Keys.localAlignerBookmark)
        defaults.set(localASRModelPath, forKey: Keys.localASRPath)
        defaults.set(localAlignerModelPath, forKey: Keys.localAlignerPath)
        defaults.set(localMaxSentenceChars, forKey: Keys.localMaxSentenceChars)
    }

    // MARK: - 派生 URL

    private static func trimmedBase(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.hasSuffix("/") { t.removeLast() }
        return t
    }

    /// 实时接口 URL：base + path（path 需以 / 开头，可带 ?query）
    func realtimeURL(_ path: String) -> URL? {
        URL(string: Self.trimmedBase(realtimeBaseURL) + path)
    }

    /// 离线转写接口 URL（OpenAI 兼容 /v1/audio/transcriptions）
    var offlineTranscriptionsURL: URL? {
        URL(string: Self.trimmedBase(offlineBaseURL) + "/v1/audio/transcriptions")
    }

    /// 离线异步转写：提交后立刻返回 task_id，长音频不占着 HTTP 连接干等。
    var offlineTranscriptionsAsyncURL: URL? {
        URL(string: Self.trimmedBase(offlineBaseURL) + "/v1/audio/transcriptions/async")
    }

    /// 异步任务状态轮询 URL：拿 progress / result / error。
    func taskStatusURL(_ taskID: String) -> URL? {
        URL(string: Self.trimmedBase(offlineBaseURL) + "/v1/tasks/" + taskID)
    }
}
