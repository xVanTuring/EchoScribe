import Foundation

/// 把一段文本按句末标点切成若干句子，返回每句在字符数组里的 [start, end) 区间 + 去空白后的文本。
/// 实时时间轴靠"某个字符第一次出现在哪个时刻"来估算，所以需要句子的字符区间。
enum SentenceSplitter {
    /// 句末标点：中英日常用的终止符 + 换行。
    static let terminators: Set<Character> = ["。", "！", "？", "!", "?", "…", ".", "；", ";", "\n"]

    static func split(_ text: String) -> [(start: Int, end: Int, text: String)] {
        let chars = Array(text)
        var result: [(Int, Int, String)] = []
        var segStart = 0

        func emit(_ start: Int, _ end: Int) {
            let sub = String(chars[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !sub.isEmpty { result.append((start, end, sub)) }
        }

        var i = 0
        while i < chars.count {
            if terminators.contains(chars[i]) {
                emit(segStart, i + 1)
                segStart = i + 1
            }
            i += 1
        }
        if segStart < chars.count { emit(segStart, chars.count) }
        return result
    }
}

/// 实时流式没有服务端时间戳，这里用"已推流的音频位置"给每句估一个起止时间：
/// 每收到一次累计文本，就记一条样本 (audioOffset, text)；某个字符第一次出现的时刻，
/// 取第一条长度 ≥ 该字符位置的样本的 audioOffset。近似、会比真实音频晚一点（推理+网络延迟），
/// 但足够当草稿时间轴，用户之后可以在历史里"离线高精度重转"覆盖它。
enum RealtimeTimeline {
    struct Sample: Equatable {
        var offset: TimeInterval   // 该文本对应的音频位置（秒），单调不减
        var text: String           // 到该时刻为止的累计转写文本
    }

    static func segments(samples: [Sample], duration: TimeInterval) -> [TranscriptSegment] {
        let stripped = samples.map { Sample(offset: $0.offset, text: $0.text.strippingASRPromptLeak()) }
        guard let finalText = stripped.last?.text.nilIfBlank else { return [] }
        let total = max(duration, 0)

        // 累计到 k 个字符的时刻：按时间顺序找第一条长度 ≥ k 的样本；没有就落到音频末尾。
        func reach(_ k: Int) -> TimeInterval {
            for s in stripped where s.text.count >= k { return max(s.offset, 0) }
            return total
        }

        func clamp(_ t: TimeInterval) -> TimeInterval {
            total > 0 ? min(max(t, 0), total) : max(t, 0)
        }

        let sentences = SentenceSplitter.split(finalText)
        guard !sentences.isEmpty else {
            return [TranscriptSegment(start: 0, end: total, text: finalText)]
        }

        // 一句话从"它前面的字符都出现完的时刻"开始，到"它最后一个字符出现的时刻"结束，
        // 相邻句子首尾相接。第一句从 0 开始。
        var result: [TranscriptSegment] = []
        for s in sentences {
            let start = s.start == 0 ? 0 : clamp(reach(s.start))
            let end = max(clamp(reach(s.end)), start)
            result.append(TranscriptSegment(start: start, end: end, text: s.text))
        }
        return result
    }
}

private extension String {
    var nilIfBlank: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : self
    }
}
