import Foundation

/// Qwen3-ASR 服务端偶尔会把内部 prompt 模板（`language <Lang><asr_text>`）跟真正的转写结果
/// 一起吐出来，而不是只返回 `<asr_text>` 之后的内容；两个转录客户端（实时/离线）都要过滤掉这个。
extension String {
    func strippingASRPromptLeak() -> String {
        guard let marker = range(of: "<asr_text>") else { return self }
        return String(self[marker.upperBound...])
    }
}

/// 一段带时间轴的转写文本。由客户端对一段 PCM 切片 + 多次调用转写接口拼出，
/// 因为后端转写接口本身不返回时间戳。start/end 是相对其所属 take 的时间；
/// 跨 take 的全局时间轴由 SessionRecord.globalSegments 累加各 take 时长得到。
struct TranscriptSegment: Identifiable, Hashable, Codable {
    let id: UUID
    var start: TimeInterval
    var end: TimeInterval
    var text: String

    init(id: UUID = UUID(), start: TimeInterval, end: TimeInterval, text: String) {
        self.id = id
        self.start = start
        self.end = end
        self.text = text
    }
}

/// SRT / VTT 字幕 + 纯文本生成。
enum SubtitleExporter {
    /// 纯文本：每句一行，不带时间戳。
    static func plainText(_ segments: [TranscriptSegment]) -> String {
        segments.map(\.text).joined(separator: "\n")
    }

    static func srt(_ segments: [TranscriptSegment]) -> String {
        segments.enumerated().map { index, seg in
            "\(index + 1)\n\(timestamp(seg.start, comma: true)) --> \(timestamp(seg.end, comma: true))\n\(seg.text)\n"
        }.joined(separator: "\n")
    }

    static func vtt(_ segments: [TranscriptSegment]) -> String {
        "WEBVTT\n\n" + segments.map { seg in
            "\(timestamp(seg.start, comma: false)) --> \(timestamp(seg.end, comma: false))\n\(seg.text)\n"
        }.joined(separator: "\n")
    }

    private static func timestamp(_ t: TimeInterval, comma: Bool) -> String {
        let ms = Int((max(0, t) * 1000).rounded())
        let h = ms / 3_600_000
        let m = (ms / 60_000) % 60
        let s = (ms / 1000) % 60
        let msRem = ms % 1000
        return String(format: "%02d:%02d:%02d%@%03d", h, m, s, comma ? "," : ".", msRem)
    }
}
