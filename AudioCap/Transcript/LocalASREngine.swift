import Foundation
import OSLog
import Qwen3ASR
import AudioCommon
import MLX

/// 本地原生 ASR 引擎：进程内跑 Qwen3-ASR（MLX / Metal），不需要任何 HTTP 后端。
///
/// - 懒加载 ASR 模型 + ForcedAligner（各一次，之后复用）；模型权重由用户手动下载后指定目录，
///   `offlineMode: true` 直接从该目录读 `.safetensors` + config/tokenizer，不联网（缺文件会抛错）。
/// - 所有推理都串行在这个 actor 上，天然避免并发访问 MLX 模型。
/// - 长音频：`Qwen3ASRModel.transcribe` 有 `maxTokens` 上限（且模型音频上下文有限），
///   所以按 ~28s 切块逐块转写 + 对齐，块内时间戳加上块偏移拼成整段，最后交给 `SentenceGrouper`
///   按句子切分。切块边界可能切断一个词（v1 固定窗口，无重叠）——属已知局限，后续可用静音点切分优化。
/// - 转写路径 transcribe→align→分组 与远程服务端语义对齐：aligner 的分词
///   （CJK 逐字 + 其它按空白、剥标点，见 speech-swift `TextPreprocessing`）与
///   `SentenceGrouper`/`sentence_grouping.py` 完全一致，所以本地和远程的句子切分不漂移。
actor LocalASREngine {
    /// 共享单例：模型占内存（GB 级），全 app 只加载一份，离线/实时复用。
    static let shared = LocalASREngine()

    /// 一个模型的加载规格：HuggingFace 风格 id（决定 0.6B/1.7B 与量化位宽的自动识别）+ 本地目录。
    struct ModelSpec: Equatable {
        var modelID: String
        var directory: URL
    }

    enum LocalASRError: LocalizedError {
        case emptyModelDirectory
        case loadFailed(String)

        var errorDescription: String? {
            switch self {
            case .emptyModelDirectory:
                return String(localized: "No local model folder set. Choose your downloaded model folder in Settings.")
            case .loadFailed(let msg):
                return String(localized: "Failed to load local model: ") + msg
            }
        }
    }

    /// 每块的时长（秒）。低于模型音频上下文 / `maxTokens` 上限，长音频靠切块覆盖。
    /// 20s 而非更长：ASR + 对齐模型同时常驻本就吃内存，单块小一点降峰值。
    private static let chunkSeconds = 20

    private let logger = Logger(subsystem: kAppSubsystem, category: "LocalASREngine")

    private var asrModel: Qwen3ASRModel?
    private var aligner: Qwen3ForcedAligner?
    private var loadedASRSpec: ModelSpec?
    private var loadedAlignerSpec: ModelSpec?
    private var mlxConfigured = false

    /// 加载模型前配置一次 MLX 显存策略。核心：MLX 默认把释放的 GPU buffer 缓存起来不还系统，
    /// 一块块推理会把缓存累积到峰值、在小内存机器上 OOM。这里把缓存上限压小，配合每块转完 `clearCache()`
    /// 把显存及时还回去；再设一个显存软上限（留系统余量，超了先驱逐缓存、不硬失败）当保险。
    private func configureMLXMemoryIfNeeded() {
        guard !mlxConfigured else { return }
        mlxConfigured = true
        let gb = 1024 * 1024 * 1024
        MLX.GPU.set(cacheLimit: 128 * 1024 * 1024)   // 缓存最多留 128MB，其余及时还系统
        let physical = Int(ProcessInfo.processInfo.physicalMemory)
        let limit = physical > 8 * gb ? physical - 5 * gb : physical / 2   // 留 ~5GB 给系统/其它 app
        MLX.GPU.set(memoryLimit: limit)
        logger.info("MLX memory policy: cacheLimit=128MB, memoryLimit=\(limit / gb)GB")
    }

    // MARK: - 加载

    /// 确保 ASR 主模型已加载（spec 变了会重新加载）。实时流式只需要它，不必加载对齐模型。
    func ensureASRLoaded(_ spec: ModelSpec, onProgress: ((Double, String) -> Void)? = nil) async throws {
        configureMLXMemoryIfNeeded()
        guard asrModel == nil || loadedASRSpec != spec else { return }
        logger.info("Loading local ASR model \(spec.modelID, privacy: .public) @ \(spec.directory.path, privacy: .public)")
        do {
            asrModel = try await Qwen3ASRModel.fromPretrained(
                modelId: spec.modelID, cacheDir: spec.directory, offlineMode: true, progressHandler: onProgress
            )
        } catch {
            throw LocalASRError.loadFailed(error.localizedDescription)
        }
        loadedASRSpec = spec
    }

    /// 确保对齐模型已加载（离线转写要词级时间戳时用）。
    func ensureAlignerLoaded(_ spec: ModelSpec, onProgress: ((Double, String) -> Void)? = nil) async throws {
        guard aligner == nil || loadedAlignerSpec != spec else { return }
        logger.info("Loading local aligner model \(spec.modelID, privacy: .public) @ \(spec.directory.path, privacy: .public)")
        do {
            aligner = try await Qwen3ForcedAligner.fromPretrained(
                modelId: spec.modelID, cacheDir: spec.directory, offlineMode: true, progressHandler: onProgress
            )
        } catch {
            throw LocalASRError.loadFailed(error.localizedDescription)
        }
        loadedAlignerSpec = spec
    }

    /// 仅转写文本（实时流式用）：ensure ASR 已加载，对一段（≤ 一个块）音频出纯文本，无时间戳。
    /// 超过一个块长度会内部切块再拼接（实时窗口一般在块长以内，单次调用即可）。
    func transcribeText(
        samples: [Float],
        sampleRate: Int = 16000,
        language: String?,
        asr: ModelSpec
    ) async throws -> String {
        try await ensureASRLoaded(asr)
        guard let model = asrModel else { throw LocalASRError.loadFailed("Model not ready") }
        guard !samples.isEmpty else { return "" }

        let chunkSize = sampleRate * Self.chunkSeconds
        var parts: [String] = []
        var i = 0
        while i < samples.count {
            try Task.checkCancellation()
            let end = min(i + chunkSize, samples.count)
            let text = model.transcribe(audio: Array(samples[i ..< end]), sampleRate: sampleRate, language: language)
                .strippingASRPromptLeak().trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { parts.append(text) }
            MLX.GPU.clearCache()
            i = end
        }
        return parts.joined(separator: " ")
    }

    /// 释放模型（换模型目录或想回收内存时）。
    func unload() {
        asrModel = nil
        aligner = nil
        loadedASRSpec = nil
        loadedAlignerSpec = nil
        MLX.GPU.clearCache()
    }

    // MARK: - 整段转写（切块 → 转写 + 对齐 → 句子分组）

    /// - Parameters:
    ///   - samples: 16k / mono / Float32（[-1,1]）PCM。
    ///   - transcribeLanguage: 强制语言，nil = 让模型自动检测。
    ///   - alignLanguage: 对齐时的分词语言。zh/en/混合都走默认逐字+空白分词（与 SentenceGrouper 一致）；
    ///     日/韩传对应语言会走 NL 分词，与 grouper 的逐字计数不一致（近似，同远程服务）。
    ///   - onChunk: 每块转写完回调 (已完成块, 总块, 到目前为止的句子级预览)，用于进度条 + 边转边显示。
    func transcribe(
        samples: [Float],
        sampleRate: Int = 16000,
        transcribeLanguage: String?,
        alignLanguage: String,
        maxSentenceChars: Int?,
        asr: ModelSpec,
        aligner alignerSpec: ModelSpec,
        onLoadProgress: ((Double, String) -> Void)? = nil,
        onChunk: ((_ done: Int, _ total: Int, _ partial: [TranscriptSegment]) -> Void)? = nil
    ) async throws -> TranscriptionResult {
        try await ensureASRLoaded(asr, onProgress: onLoadProgress)
        try await ensureAlignerLoaded(alignerSpec, onProgress: onLoadProgress)
        guard let model = asrModel, let aligner else { throw LocalASRError.loadFailed("Model not ready") }
        guard !samples.isEmpty else {
            return TranscriptionResult(text: "", language: transcribeLanguage ?? "", segments: [])
        }

        let chunkSize = sampleRate * Self.chunkSeconds
        let total = max(1, Int((Double(samples.count) / Double(chunkSize)).rounded(.up)))

        var fullTextParts: [String] = []
        var tokens: [AlignedToken] = []
        var i = 0
        var done = 0

        while i < samples.count {
            try Task.checkCancellation()
            let end = min(i + chunkSize, samples.count)
            let slice = Array(samples[i ..< end])
            let offset = TimeInterval(i) / TimeInterval(sampleRate)

            let text = model.transcribe(audio: slice, sampleRate: sampleRate, language: transcribeLanguage)
                .strippingASRPromptLeak()
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if !text.isEmpty {
                let words = aligner.align(audio: slice, text: text, sampleRate: sampleRate, language: alignLanguage)
                for w in words {
                    tokens.append(AlignedToken(text: w.text,
                                               start: TimeInterval(w.startTime) + offset,
                                               end: max(TimeInterval(w.endTime), TimeInterval(w.startTime)) + offset))
                }
                fullTextParts.append(text)
            }

            // 每块转完把 MLX 缓存还给系统，避免峰值累积（小内存机器的关键）。
            MLX.GPU.clearCache()
            let snap = MLX.GPU.snapshot()
            logger.info("Chunk \(done + 1)/\(total) done; MLX active=\(snap.activeMemory / 1_048_576)MB cache=\(snap.cacheMemory / 1_048_576)MB peak=\(snap.peakMemory / 1_048_576)MB")

            done += 1
            i = end
            if let onChunk {
                let preview = SentenceGrouper.group(text: fullTextParts.joined(separator: " "),
                                                    tokens: tokens, maxChars: maxSentenceChars)
                onChunk(done, total, preview)
            }
        }

        let fullText = fullTextParts.joined(separator: " ")
        var segments = SentenceGrouper.group(text: fullText, tokens: tokens, maxChars: maxSentenceChars)
        // 兜底：有文本但对齐没给出 token（对齐失败）→ 整段一条，时间戳取整段时长，不丢内容。
        if segments.isEmpty, !fullText.isEmpty {
            segments = [TranscriptSegment(start: 0,
                                          end: TimeInterval(samples.count) / TimeInterval(sampleRate),
                                          text: fullText)]
        }
        return TranscriptionResult(text: fullText, language: transcribeLanguage ?? "", segments: segments)
    }
}
