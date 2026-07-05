import XCTest
@testable import AudioCap

/// 实时"自身音频时间"草稿时间轴的纯逻辑（不打网络）。
final class RealtimeTimelineTests: XCTestCase {

    func testEmptySamplesProducesNothing() {
        XCTAssertTrue(RealtimeTimeline.segments(samples: [], duration: 10).isEmpty)
    }

    func testBlankFinalTextProducesNothing() {
        let samples = [RealtimeTimeline.Sample(offset: 1, text: "   ")]
        XCTAssertTrue(RealtimeTimeline.segments(samples: samples, duration: 5).isEmpty)
    }

    func testSingleSentenceStartsAtZero() {
        let samples = [RealtimeTimeline.Sample(offset: 1.5, text: "你好世界")]
        let segs = RealtimeTimeline.segments(samples: samples, duration: 5)
        XCTAssertEqual(segs.count, 1)
        XCTAssertEqual(segs.first?.text, "你好世界")
        XCTAssertEqual(segs.first?.start ?? -1, 0, accuracy: 0.0001)
    }

    func testSplitsSentencesAndAssignsContiguousTimes() {
        let samples = [
            RealtimeTimeline.Sample(offset: 1.0, text: "你好。"),          // 3 个字符
            RealtimeTimeline.Sample(offset: 2.0, text: "你好。再见。"),    // 6 个字符
        ]
        let segs = RealtimeTimeline.segments(samples: samples, duration: 3)
        XCTAssertEqual(segs.map(\.text), ["你好。", "再见。"])
        // 第一句从 0 到"第 3 个字符出现"的时刻(1.0)
        XCTAssertEqual(segs[0].start, 0, accuracy: 0.001)
        XCTAssertEqual(segs[0].end, 1.0, accuracy: 0.001)
        // 第二句首尾相接：从 1.0 到"第 6 个字符出现"的时刻(2.0)
        XCTAssertEqual(segs[1].start, 1.0, accuracy: 0.001)
        XCTAssertEqual(segs[1].end, 2.0, accuracy: 0.001)
    }

    func testClampsToDuration() {
        let samples = [RealtimeTimeline.Sample(offset: 100, text: "太晚了。")]
        let segs = RealtimeTimeline.segments(samples: samples, duration: 5)
        XCTAssertEqual(segs.count, 1)
        XCTAssertLessThanOrEqual(segs.first?.end ?? .infinity, 5.0001)
    }

    func testStripsLeakedPromptTemplate() {
        let samples = [RealtimeTimeline.Sample(offset: 1.0, text: "language Chinese<asr_text>你好。")]
        let segs = RealtimeTimeline.segments(samples: samples, duration: 3)
        XCTAssertEqual(segs.first?.text, "你好。")
    }

    func testSentenceSplitterHandlesMixedPunctuation() {
        let out = SentenceSplitter.split("你好。再见！ok?")
        XCTAssertEqual(out.map(\.text), ["你好。", "再见！", "ok?"])
    }
}
