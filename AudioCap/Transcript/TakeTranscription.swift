import Foundation

/// 给一段 16k/mono/int16 PCM 生成带时间轴的 TranscriptSegment 列表：按静音点切片，
/// 逐片调用 OfflineTranscriptionAPI，拼出时间轴（后端本身不返回时间戳）。
/// 任何 take 的音频——现场录制的、还是从导入文件提取的——都走这同一个函数。
enum TakeTranscription {
    static func run(
        pcm: Data,
        config: ASRConfig,
        session: URLSession,
        onProgress: (Int, Int) -> Void
    ) async throws -> [TranscriptSegment] {
        let chunks = AudioSegmenter.segments(pcm: pcm)
        var segments: [TranscriptSegment] = []

        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            onProgress(index, chunks.count)

            let wav = WAVWriter.pcm16Mono(chunk.pcm, sampleRate: 16000)
            let result = try await OfflineTranscriptionAPI.transcribe(wav: wav, config: config, session: session)
            if !result.text.isEmpty {
                segments.append(TranscriptSegment(start: chunk.start, end: chunk.end, text: result.text))
            }
        }

        return segments
    }
}
