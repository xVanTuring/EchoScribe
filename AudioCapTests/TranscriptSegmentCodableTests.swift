import XCTest
@testable import AudioCap

final class TranscriptSegmentCodableTests: XCTestCase {
    func testRoundTrip() throws {
        let original = TranscriptSegment(start: 1.25, end: 3.5, text: "你好，世界")
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(TranscriptSegment.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    func testArrayRoundTripWithAudioCapCoders() throws {
        let originals = [
            TranscriptSegment(start: 0, end: 1, text: "a"),
            TranscriptSegment(start: 1, end: 2, text: "b")
        ]
        let data = try JSONEncoder.audioCap.encode(originals)
        let decoded = try JSONDecoder.audioCap.decode([TranscriptSegment].self, from: data)
        XCTAssertEqual(decoded, originals)
    }
}

final class StringASRPromptLeakTests: XCTestCase {
    func testStripsLeakedPromptPrefix() {
        XCTAssertEqual("language Chinese<asr_text>你好，大家好。".strippingASRPromptLeak(), "你好，大家好。")
    }

    func testLeavesCleanTextUnchanged() {
        XCTAssertEqual("你好，大家好。".strippingASRPromptLeak(), "你好，大家好。")
    }

    func testHandlesEmptyString() {
        XCTAssertEqual("".strippingASRPromptLeak(), "")
    }
}
