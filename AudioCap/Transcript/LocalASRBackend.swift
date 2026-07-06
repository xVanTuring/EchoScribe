import Foundation
import OSLog

/// 本地原生引擎的离线后端：把 `LocalASREngine` 包成 `OfflineASRBackend`，直接塞进现有离线队列
/// （`TakeTranscription` / `TakeTranscriptionRunner` / 持久化 / 导出 / 进度条全都不用改）。
///
/// 与远程后端的差异：
/// - 没有上传、没有服务端 task：`onUpload` / `onTaskID` 不触发；进度直接按块推进。
/// - `resumeTask` 抛 `OfflineTaskGone`——本地没有可续查的服务端任务，上层据此回退到「重跑」，
///   而本地重跑只是重新算一遍（不用重新上传），很便宜。
struct LocalASRBackend: OfflineASRBackend {
    let config: ASRConfig
    private let engine: LocalASREngine
    private let logger = Logger(subsystem: kAppSubsystem, category: "LocalASRBackend")

    init(config: ASRConfig, engine: LocalASREngine = .shared) {
        self.config = config
        self.engine = engine
    }

    func transcribe(
        wav: Data,
        onUpload: @escaping (Double) -> Void,
        onTaskID: @escaping (String) -> Void,
        onProgress: @escaping (Int, Int) -> Void,
        onPartial: @escaping (TranscriptionResult) -> Void
    ) async throws -> TranscriptionResult {
        // 上层给的是 int16 WAV；本地引擎要 Float32 [-1,1]。剥掉 WAV 头 → int16 → float。
        guard let pcm16 = WAVWriter.stripHeader(wav) else {
            throw String(localized: "Couldn't parse the audio data")
        }
        let samples = Self.int16LEToFloat(pcm16)

        // 解析用户选的模型目录（安全书签），整个转写期间持有读权限（加载模型时要读磁盘）。
        let urls = try config.localModelURLs()
        let didAccessASR = urls.asr.startAccessingSecurityScopedResource()
        let didAccessAligner = urls.aligner.startAccessingSecurityScopedResource()
        defer {
            if didAccessASR { urls.asr.stopAccessingSecurityScopedResource() }
            if didAccessAligner { urls.aligner.stopAccessingSecurityScopedResource() }
        }

        let asrSpec = LocalASREngine.ModelSpec(modelID: config.localASRModelID, directory: urls.asr)
        let alignerSpec = LocalASREngine.ModelSpec(modelID: config.localAlignerModelID, directory: urls.aligner)

        // 加载模型也耗时；加载阶段用不确定进度 (0,0) 占位，转写开始后按块推进。
        onProgress(0, 0)
        logger.info("Local transcription start: \(samples.count) samples (\(String(format: "%.1f", Double(samples.count) / 16000.0))s)")

        return try await engine.transcribe(
            samples: samples,
            transcribeLanguage: config.forcedTranscribeLanguage,
            alignLanguage: config.alignLanguage,
            maxSentenceChars: config.maxSentenceChars,
            asr: asrSpec,
            aligner: alignerSpec,
            onLoadProgress: { [logger] frac, phase in
                logger.info("Loading model \(Int(frac * 100))% \(phase, privacy: .public)")
            },
            onChunk: { done, total, partial in
                onProgress(done, total)
                onPartial(TranscriptionResult(text: partial.map(\.text).joined(separator: "\n"),
                                              language: "", segments: partial))
            }
        )
    }

    func resumeTask(
        taskID: String,
        onProgress: @escaping (Int, Int) -> Void,
        onPartial: @escaping (TranscriptionResult) -> Void
    ) async throws -> TranscriptionResult {
        // 本地无可续查的服务端任务：交给上层回退到重跑（本地重跑只是重新算，不用重传）。
        throw OfflineTaskGone()
    }

    /// int16 小端 PCM → Float32 [-1,1]。
    static func int16LEToFloat(_ data: Data) -> [Float] {
        let n = data.count / 2
        guard n > 0 else { return [] }
        return data.withUnsafeBytes { raw -> [Float] in
            let ptr = raw.bindMemory(to: Int16.self)
            return (0 ..< n).map { Float(Int16(littleEndian: ptr[$0])) / 32768.0 }
        }
    }
}
