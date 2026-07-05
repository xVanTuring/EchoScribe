import Foundation

/// 给一段 16k/mono/int16 PCM 做离线高精度转写：整段封成 WAV 上传一次，
/// 直接采用后端返回的句子级时间戳。任何 take 的音频——现场录制的、
/// 还是从导入文件提取的——都走这同一个函数。后端若没给句子时间戳，退化成整段一条字幕。
///
/// 只依赖 `OfflineASRBackend` 抽象，不认具体 API 格式。
enum TakeTranscription {
    static func run(
        pcm: Data,
        backend: OfflineASRBackend,
        onProgress: @escaping (Int, Int) -> Void
    ) async throws -> [TranscriptSegment] {
        onProgress(0, 0)
        try Task.checkCancellation()

        let wav = WAVWriter.pcm16Mono(pcm, sampleRate: 16000)
        // 进度直接来自后端异步任务的分块推进（已处理块 / 总块）。
        let result = try await backend.transcribe(wav: wav, onProgress: onProgress)

        if !result.segments.isEmpty { return result.segments }

        // 没有句子级时间戳时退化成整段一条（时长按 16k/mono/int16 的字节数算）。
        guard !result.text.isEmpty else { return [] }
        let duration = Double(pcm.count / 2) / 16000.0
        return [TranscriptSegment(start: 0, end: duration, text: result.text)]
    }
}
