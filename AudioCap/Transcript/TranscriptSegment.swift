import Foundation

/// 一段带时间轴的转写文本。导入文件转写时由客户端切片 + 多次调用转写接口拼出，
/// 因为后端转写接口本身不返回时间戳。
struct TranscriptSegment: Identifiable, Hashable {
    let id = UUID()
    var start: TimeInterval
    var end: TimeInterval
    var text: String
}

struct Transcript: Equatable {
    var segments: [TranscriptSegment]
    var language: String = ""
}

/// SRT / VTT 字幕文本生成。
enum SubtitleExporter {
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
