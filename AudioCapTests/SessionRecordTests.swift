import XCTest
@testable import AudioCap

final class SessionRecordTests: XCTestCase {
    private func makeTake(duration: TimeInterval, segments: [TranscriptSegment], status: TakeStatus = .done) -> TakeRecord {
        TakeRecord(audioFileName: "x.wav", duration: duration, segments: segments, status: status)
    }

    private func makeSession(mode: TranscriptionMode = .offline) -> SessionRecord {
        SessionRecord(mode: mode, source: .liveCapture(processName: "Test"), createdAt: .distantPast, updatedAt: .distantPast)
    }

    func testGlobalSegmentsOffsetsByPriorTakeDurations() {
        let take1 = makeTake(duration: 10, segments: [TranscriptSegment(start: 1, end: 2, text: "one")])
        let take2 = makeTake(duration: 5, segments: [TranscriptSegment(start: 0.5, end: 1, text: "two")])
        var session = makeSession()
        session.takes = [take1, take2]

        let global = session.globalSegments
        XCTAssertEqual(global.count, 2)
        XCTAssertEqual(global[0].start, 1, accuracy: 0.0001)
        XCTAssertEqual(global[0].end, 2, accuracy: 0.0001)
        XCTAssertEqual(global[0].text, "one")
        XCTAssertEqual(global[1].start, 10.5, accuracy: 0.0001)
        XCTAssertEqual(global[1].end, 11, accuracy: 0.0001)
        XCTAssertEqual(global[1].text, "two")
    }

    func testGlobalSegmentsEmptyWhenNoTakes() {
        XCTAssertTrue(makeSession().globalSegments.isEmpty)
    }

    func testTotalDurationSumsAllTakes() {
        var session = makeSession(mode: .realtime)
        session.takes = [makeTake(duration: 3, segments: []), makeTake(duration: 4.5, segments: [])]
        XCTAssertEqual(session.totalDuration, 7.5, accuracy: 0.0001)
    }

    func testOverallStatusPrefersFailedOverInProgress() {
        var session = makeSession()
        session.takes = [
            makeTake(duration: 1, segments: [], status: .transcribing(done: 1, total: 3)),
            makeTake(duration: 1, segments: [], status: .failed(message: "boom"))
        ]
        switch session.overallStatus {
        case .failed(let message): XCTAssertEqual(message, "boom")
        default: XCTFail("expected failed status to take priority, got \(describe(session.overallStatus))")
        }
    }

    func testOverallStatusInProgressWhenNoFailures() {
        var session = makeSession()
        session.takes = [
            makeTake(duration: 1, segments: [], status: .done),
            makeTake(duration: 1, segments: [], status: .transcribing(done: 0, total: 2))
        ]
        switch session.overallStatus {
        case .transcribing: break
        default: XCTFail("expected transcribing status, got \(describe(session.overallStatus))")
        }
    }

    func testOverallStatusDoneWhenAllTakesDone() {
        var session = SessionRecord(mode: .offline, source: .importedFile(originalName: "a.mp4"), createdAt: .distantPast, updatedAt: .distantPast)
        session.takes = [makeTake(duration: 1, segments: [], status: .done)]
        switch session.overallStatus {
        case .done: break
        default: XCTFail("expected done status, got \(describe(session.overallStatus))")
        }
    }

    func testSourceKindTitle() {
        XCTAssertEqual(SourceKind.liveCapture(processName: "Music").title, "Music")
        XCTAssertEqual(SourceKind.importedFile(originalName: "clip.mp4").title, "clip.mp4")
    }
}

private func describe(_ status: TakeStatus) -> String {
    switch status {
    case .recording: return "recording"
    case .queued: return "queued"
    case .extracting: return "extracting"
    case .uploading(let fraction): return "uploading(\(fraction))"
    case .transcribing(let done, let total): return "transcribing(\(done)/\(total))"
    case .done: return "done"
    case .failed(let message): return "failed(\(message))"
    }
}
