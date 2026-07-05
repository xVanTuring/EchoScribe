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
        onUpload: @escaping (Double) -> Void = { _ in },
        onTaskID: @escaping (String) -> Void = { _ in },
        onPartial: @escaping ([TranscriptSegment]) -> Void = { _ in },
        onProgress: @escaping (Int, Int) -> Void
    ) async throws -> [TranscriptSegment] {
        try Task.checkCancellation()

        let wav = WAVWriter.pcm16Mono(pcm, sampleRate: 16000)
        // 上传进度、task_id、逐块转写进度、已完成部分预览都由后端异步任务回调上来。
        let result = try await backend.transcribe(
            wav: wav, onUpload: onUpload, onTaskID: onTaskID, onProgress: onProgress,
            onPartial: { onPartial(partialSegments(from: $0)) }
        )
        // 时长按 16k/mono/int16 的字节数算，供无句子时间戳时退化用。
        return segments(from: result, duration: Double(pcm.count / 2) / 16000.0)
    }

    /// 断线重连：续查一个已提交的 task_id，不重新上传。`duration` 用 take 已持久化的时长
    /// （音频没重新落盘，时长不变），仅在服务端没给句子时间戳、需要退化成整段一条时用到。
    static func resume(
        taskID: String,
        duration: TimeInterval,
        backend: OfflineASRBackend,
        onPartial: @escaping ([TranscriptSegment]) -> Void = { _ in },
        onProgress: @escaping (Int, Int) -> Void
    ) async throws -> [TranscriptSegment] {
        try Task.checkCancellation()
        let result = try await backend.resumeTask(
            taskID: taskID, onProgress: onProgress,
            onPartial: { onPartial(partialSegments(from: $0)) }
        )
        return segments(from: result, duration: duration)
    }

    /// 部分结果 → 字幕段：只取带时间戳的句子。没有句子就返回空（不拿整段时长糊一条误导性字幕）。
    private static func partialSegments(from result: TranscriptionResult) -> [TranscriptSegment] {
        result.segments
    }

    /// 后端结果 → 字幕段：优先用句子级时间戳，没有就退化成覆盖整段的一条。
    private static func segments(from result: TranscriptionResult, duration: TimeInterval) -> [TranscriptSegment] {
        if !result.segments.isEmpty { return result.segments }
        guard !result.text.isEmpty else { return [] }
        return [TranscriptSegment(start: 0, end: duration, text: result.text)]
    }
}
