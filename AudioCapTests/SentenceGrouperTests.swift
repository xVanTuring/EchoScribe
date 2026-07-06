import XCTest
@testable import AudioCap

/// `SentenceGrouper` 与 `qwen3-asr/server/sentence_grouping.py` 的逐条对拍。
/// 期望值由真实 Python（`python3 server/sentence_grouping.py` 同一套输入）离线生成，
/// 见 scripts/gen_golden 里的 case——两端必须一致，否则本地引擎和远程服务的句子切分会漂移。
final class SentenceGrouperTests: XCTestCase {

    // MARK: - countAlignableTokens（复刻 tokenize_space_lang 的 token 数）

    func testCountAlignableTokensMatchesPython() {
        let golden: [(String, Int)] = [
            ("你好世界", 4),
            ("hello world", 2),
            ("hello,world", 1),          // 逗号被清洗掉，helloworld 连成一个 latin run
            ("你好 world", 3),
            ("it's fine", 2),            // 撇号保留在 run 内
            ("3.14 apples", 2),          // "3.14"→"314" 一个 run
            ("你好。", 2),
            ("  ", 0),
            ("Hello, 世界!", 3),
            ("こんにちは", 1),           // 平假名不在 CJK range → 整段一个 run（与 Python 一致，日文近似）
            ("안녕하세요", 1),           // 谚文同理
            ("a b  c", 3),
            ("café", 1),
            ("naïve résumé", 2),
        ]
        for (input, expected) in golden {
            XCTAssertEqual(SentenceGrouper.countAlignableTokens(input), expected,
                           "countAlignableTokens(\(input.debugDescription))")
        }
    }

    // MARK: - splitSentences

    func testSplitSentencesMatchesPython() {
        let golden: [(String, [String])] = [
            ("你好。世界！", ["你好。", "世界！"]),
            ("Hello. World?", ["Hello.", " World?"]),   // 前导空格保留（与正则 findall 一致）
            ("no terminator", ["no terminator"]),
            ("", []),
            ("。hello", ["。", "hello"]),
            ("hello。。world", ["hello。。", "world"]),
            ("   ", []),                                 // 纯空白 → 空
            ("多句？真的吗！是的。", ["多句？", "真的吗！", "是的。"]),
            ("line1\nline2\n", ["line1\n", "line2\n"]),  // 换行是终止符
            ("a...b", ["a...", "b"]),
            ("混合 mixed。End.", ["混合 mixed。", "End."]),
        ]
        for (input, expected) in golden {
            XCTAssertEqual(SentenceGrouper.splitSentences(input), expected,
                           "splitSentences(\(input.debugDescription))")
        }
    }

    // MARK: - group（词级 token → 句子级 segment）

    /// 合成对齐 token：第 i 个词 start=i, end=i+1（秒），方便断言首尾时间戳。
    private func tokens(_ words: [String]) -> [AlignedToken] {
        words.enumerated().map { i, w in AlignedToken(text: w, start: Double(i), end: Double(i + 1)) }
    }

    private func assertGroup(_ text: String, _ words: [String], maxChars: Int? = nil,
                             _ expected: [(text: String, start: Double, end: Double)],
                             file: StaticString = #filePath, line: UInt = #line) {
        let segs = SentenceGrouper.group(text: text, tokens: tokens(words), maxChars: maxChars)
        XCTAssertEqual(segs.count, expected.count, "segment count for \(text.debugDescription)", file: file, line: line)
        for (seg, exp) in zip(segs, expected) {
            XCTAssertEqual(seg.text, exp.text, file: file, line: line)
            XCTAssertEqual(seg.start, exp.start, accuracy: 1e-6, file: file, line: line)
            XCTAssertEqual(seg.end, exp.end, accuracy: 1e-6, file: file, line: line)
        }
    }

    func testGroupTwoCJKSentences() {
        assertGroup("你好。世界！", ["你", "好", "世", "界"],
                    [("你好。", 0, 2), ("世界！", 2, 4)])
    }

    func testGroupSingleCJKSentence() {
        assertGroup("你好世界。", ["你", "好", "世", "界"],
                    [("你好世界。", 0, 4)])
    }

    func testGroupLatin() {
        assertGroup("hello world. bye now?", ["hello", "world", "bye", "now"],
                    [("hello world.", 0, 2), ("bye now?", 2, 4)])
    }

    func testGroupMaxCharsSecondarySplit() {
        assertGroup("甲乙，丙丁。", ["甲", "乙", "丙", "丁"], maxChars: 3,
                    [("甲乙，", 0, 2), ("丙丁。", 2, 4)])
    }

    func testGroupMixedCJKAndLatin() {
        assertGroup("你好 world。再见 bye!", ["你", "好", "world", "再", "见", "bye"],
                    [("你好 world。", 0, 3), ("再见 bye!", 3, 6)])
    }

    /// token 数少于句子期望时，最后一句吸收剩余 token、不丢内容。
    func testGroupLastSentenceAbsorbsWhenTokensFewer() {
        assertGroup("你好世界。", ["你", "好"],
                    [("你好世界。", 0, 2)])
    }
}
