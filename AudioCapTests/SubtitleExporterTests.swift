import XCTest
@testable import AudioCap

final class SubtitleExporterTests: XCTestCase {
    func testSRTFormatting() {
        let segments = [
            TranscriptSegment(start: 0, end: 1.5, text: "Hello"),
            TranscriptSegment(start: 1.5, end: 63.25, text: "World")
        ]
        let srt = SubtitleExporter.srt(segments)
        let expected = """
        1
        00:00:00,000 --> 00:00:01,500
        Hello

        2
        00:00:01,500 --> 00:01:03,250
        World
        """
        XCTAssertEqual(srt.trimmingCharacters(in: .whitespacesAndNewlines), expected)
    }

    func testVTTFormatting() {
        let segments = [TranscriptSegment(start: 0, end: 1.5, text: "Hello")]
        let vtt = SubtitleExporter.vtt(segments)
        XCTAssertTrue(vtt.hasPrefix("WEBVTT\n\n"))
        XCTAssertTrue(vtt.contains("00:00:00.000 --> 00:00:01.500"))
        XCTAssertTrue(vtt.contains("Hello"))
        XCTAssertFalse(vtt.contains(","), "VTT 时间戳应该用点号分隔毫秒，不是 SRT 的逗号")
    }

    func testEmptySegmentsProducesEmptyBody() {
        XCTAssertEqual(SubtitleExporter.srt([]), "")
    }

    func testPlainTextIsOneLinePerSegmentWithoutTimestamps() {
        let segments = [
            TranscriptSegment(start: 0, end: 1.5, text: "你好。"),
            TranscriptSegment(start: 1.5, end: 3, text: "再见。")
        ]
        XCTAssertEqual(SubtitleExporter.plainText(segments), "你好。\n再见。")
        XCTAssertEqual(SubtitleExporter.plainText([]), "")
    }

    func testTimestampClampsNegativeTime() {
        let segments = [TranscriptSegment(start: -1, end: 1, text: "x")]
        let srt = SubtitleExporter.srt(segments)
        XCTAssertTrue(srt.contains("00:00:00,000 --> 00:00:01,000"), srt)
    }

    func testTimestampHandlesHourBoundary() {
        let segments = [TranscriptSegment(start: 3661.001, end: 3661.001, text: "x")]
        let srt = SubtitleExporter.srt(segments)
        XCTAssertTrue(srt.contains("01:01:01,001"), srt)
    }
}
