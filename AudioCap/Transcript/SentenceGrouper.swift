import Foundation

/// 词/字级对齐结果的最小输入表示。刻意与 speech-swift 的 `AlignedWord` 解耦，
/// 让 `SentenceGrouper` 成为不依赖任何 SDK 的纯逻辑，便于单元测试逐条对拍。
struct AlignedToken: Hashable {
    var text: String
    var start: TimeInterval
    var end: TimeInterval
}

/// 把 forced-aligner 输出的词/字级时间戳按句子分组，得到句子级 `TranscriptSegment`。
///
/// 这是 `qwen3-asr/server/sentence_grouping.py` 的逐条 Swift 移植——两端对同一段文本 +
/// 对齐结果必须产出一致的句子切分。移植要点：
/// - 逐 **code point**（`Unicode.Scalar`）处理，对齐 Python 的 `str` 迭代语义；
/// - `str.split()`（按空白 run 切、丢空片段）→ `split(whereSeparator: isWhitespace)`；
/// - `unicodedata.category(ch).startswith(("L","N"))` → `Unicode.Scalar` 的 general category；
/// - `len(str)`（Python 是 code point 数）→ `unicodeScalars.count`。
///
/// 已知局限与 Python 版一致：CJK 按字符计数、其他语言按空白分词，日/韩为近似值
/// （官方 aligner 的 nagisa/soynlp 分词这里不复现）。中文/英文精确。
enum SentenceGrouper {

    /// 句末终止符：中/英/日/韩常见终止标点 + 换行。第一层只按这些切句、不含逗号。
    private static let sentenceTerminators: Set<Character> = ["。", "！", "？", ".", "!", "?", "…", "\n"]

    /// 次级（分句内）标点：逗号/顿号/分号/冒号，中英文都覆盖。终止标点切不动的超长句
    /// （说话人用逗号一路连下去、中间不落句号）靠这些在 `maxChars` 时再切一层。
    private static let secondaryTerminators: Set<Character> = ["，", ",", "、", "；", ";", "：", ":"]

    /// 与 Python `_CJK_RANGES` 逐条一致（刻意不含平假名/片假名/谚文——所以日韩按整段近似）。
    private static let cjkRanges: [ClosedRange<UInt32>] = [
        0x4E00...0x9FFF,
        0x3400...0x4DBF,
        0x20000...0x2A6DF,
        0x2A700...0x2B73F,
        0x2B740...0x2B81F,
        0x2B820...0x2CEAF,
        0xF900...0xFAFF,
    ]

    // MARK: - Character predicates（逐 code point）

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        for range in cjkRanges where range.contains(scalar.value) { return true }
        return false
    }

    /// 对齐 Python 的 `_is_kept_char`：撇号，或 general category 以 L/N 开头（字母/数字）。
    private static func isKeptChar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "'" { return true }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }

    // MARK: - Helpers

    /// Python `len(str)` 是 code point 数，不是 grapheme 数——用 unicodeScalars 对齐。
    private static func cpCount(_ s: some StringProtocol) -> Int { s.unicodeScalars.count }

    /// Python `str.strip()`：只剥空白（不含标点）。
    private static func isBlank(_ s: some StringProtocol) -> Bool {
        s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 复刻 `[^T]*[T]+ | [^T]+$` 的 `findall`：把文本切成「非终止符* + 终止符+」的片段，
    /// 末尾无终止符的残段单独成片。终止符保留在片段里。
    private static func splitKeepingTerminators(_ text: String, _ terminators: Set<Character>) -> [String] {
        var out: [String] = []
        var buffer = ""
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            if terminators.contains(chars[i]) {
                while i < chars.count, terminators.contains(chars[i]) {
                    buffer.append(chars[i]); i += 1
                }
                out.append(buffer); buffer = ""
            } else {
                buffer.append(chars[i]); i += 1
            }
        }
        if !buffer.isEmpty { out.append(buffer) }
        return out
    }

    // MARK: - Public pure functions

    /// 复刻 `Qwen3ForceAlignProcessor.tokenize_space_lang` 对一段文本会切出的 token 数。
    static func countAlignableTokens(_ text: String) -> Int {
        var count = 0
        for seg in text.split(whereSeparator: { $0.isWhitespace }) {
            let cleaned = seg.unicodeScalars.filter(isKeptChar)
            if cleaned.isEmpty { continue }
            var runLen = 0
            for scalar in cleaned {
                if isCJK(scalar) {
                    if runLen > 0 { count += 1; runLen = 0 }
                    count += 1  // 该 CJK 字符自身是一个 token
                } else {
                    runLen += 1
                }
            }
            if runLen > 0 { count += 1 }
        }
        return count
    }

    /// 按终止标点把文本切成句子列表（保留标点，丢弃纯空白片段）。
    static func splitSentences(_ text: String) -> [String] {
        let raw = splitKeepingTerminators(text, sentenceTerminators).filter { !isBlank($0) }
        if !raw.isEmpty { return raw }
        return isBlank(text) ? [] : [text]
    }

    // MARK: - Grouping

    /// 把一段文本按次级标点切成小句，再贪心合并成每片尽量 <= maxChars 的片段（只在标点处断）。
    /// 单个小句本身就超 maxChars（整段没有任何次级标点）时不硬切，原样留一片。
    private static func packClauses(_ text: String, maxChars: Int) -> [String] {
        let clauses = splitKeepingTerminators(text, secondaryTerminators).filter { !isBlank($0) }
        if clauses.isEmpty { return [text] }
        var pieces: [String] = []
        var cur = ""
        for c in clauses {
            if !cur.isEmpty, cpCount(cur) + cpCount(c) > maxChars {
                pieces.append(cur); cur = ""
            }
            cur += c
        }
        if !cur.isEmpty { pieces.append(cur) }
        return pieces
    }

    /// 把一个句子（及其对应的 token 跨度 span）落成 `TranscriptSegment`。若开启 maxChars 且句子超长，
    /// 先按次级标点切成短片，再按每片的 token 数把 span 切开，各短片取自己那段的首尾时间戳。
    private static func emit(sentence rawSent: String, span: [AlignedToken], maxChars: Int?, into result: inout [TranscriptSegment]) {
        let sent = rawSent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let maxChars, maxChars > 0, cpCount(sent) > maxChars, span.count > 1 else {
            result.append(TranscriptSegment(start: span[0].start, end: span[span.count - 1].end, text: sent))
            return
        }
        let pieces = packClauses(sent, maxChars: maxChars)
        if pieces.count <= 1 {  // 没有可切的次级标点，整句保留
            result.append(TranscriptSegment(start: span[0].start, end: span[span.count - 1].end, text: sent))
            return
        }
        var j = 0
        let m = span.count
        for (pIdx, piece) in pieces.enumerated() {
            let isLast = pIdx == pieces.count - 1
            // 和顶层同一套逻辑：非最后片取自己的 token 数，最后片吸收剩余 token。
            let take = isLast ? (m - j) : min(countAlignableTokens(piece), m - j)
            if take <= 0 { continue }
            let sub = Array(span[j ..< j + take])
            j += take
            result.append(TranscriptSegment(start: sub[0].start, end: sub[sub.count - 1].end,
                                             text: piece.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
    }

    /// 把 aligner 输出的词/字级 token 按句子分组成 `[TranscriptSegment]`（时间戳单位：秒）。
    ///
    /// - Parameters:
    ///   - text: ASR 识别出的完整文本（带标点）。
    ///   - tokens: 对齐结果，顺序与 `text` 按同一套分词规则对应。
    ///   - maxChars: 单句最大字符（code point）数。>0 时超长句在次级标点处再切一层；nil/0 不限长。
    static func group(text: String, tokens: [AlignedToken], maxChars: Int? = nil) -> [TranscriptSegment] {
        let n = tokens.count
        let sentences = splitSentences(text)
        var result: [TranscriptSegment] = []
        var idx = 0
        for (sIdx, sent) in sentences.enumerated() {
            let isLast = sIdx == sentences.count - 1
            let expected = countAlignableTokens(sent)
            // 最后一句吸收所有剩余 token：即便计数因语言/边界情况有偏差，也保证时间戳全量覆盖、不丢尾部。
            let take = isLast ? (n - idx) : min(expected, n - idx)
            if take <= 0 { continue }
            let span = Array(tokens[idx ..< idx + take])
            idx += take
            emit(sentence: sent, span: span, maxChars: maxChars, into: &result)
        }
        return result
    }
}
