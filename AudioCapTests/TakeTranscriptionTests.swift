import XCTest
@testable import AudioCap

final class TakeTranscriptionTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "AudioCapTests.TakeTranscription.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        MockASRURLProtocol.reset()
        super.tearDown()
    }

    private func makeBackend() -> QwenASRBackend {
        let config = ASRConfig(defaults: defaults)
        config.offlineBaseURL = "http://mock.test"
        return QwenASRBackend(config: config, session: MockASRURLProtocol.makeSession())
    }

    private func toneData(seconds: Double, sampleRate: Int = 16000) -> Data {
        var samples = [Int16](repeating: 0, count: Int(seconds * Double(sampleRate)))
        for i in samples.indices {
            samples[i] = Int16(20000 * sin(Double(i) * 440 * 2 * .pi / Double(sampleRate)))
        }
        return samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    func testMapsServerSentenceTimestampsToSegments() async throws {
        let pcm = toneData(seconds: 5)
        let body = #"{"text":"你好。再见。","sentences":[{"text":"你好。","start":0.0,"end":1.0},{"text":"再见。","start":1.0,"end":2.0}]}"#
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(body.utf8))]

        var progressCalls: [(Int, Int)] = []
        let segments = try await TakeTranscription.run(pcm: pcm, backend: makeBackend()) { done, total in
            progressCalls.append((done, total))
        }

        XCTAssertEqual(segments.map(\.text), ["你好。", "再见。"])
        XCTAssertEqual(segments.first?.start ?? -1, 0.0, accuracy: 0.0001)
        XCTAssertEqual(segments.last?.end ?? -1, 2.0, accuracy: 0.0001)
        // 进度直接来自服务端分块推进（上传进度是另一路 onUpload 回调，不走这里）。
        XCTAssertFalse(progressCalls.isEmpty)
        XCTAssertEqual(progressCalls.last?.0, 1)
        XCTAssertEqual(progressCalls.last?.1, 1)
    }

    func testFallsBackToSingleSegmentWhenNoTimestamps() async throws {
        let pcm = toneData(seconds: 3)
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"整段文字"}"#.utf8))]
        let segments = try await TakeTranscription.run(pcm: pcm, backend: makeBackend()) { _, _ in }
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.text, "整段文字")
        XCTAssertEqual(segments.first?.start ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(segments.first?.end ?? -1, 3, accuracy: 0.05)   // 时长按字节数还原
    }

    func testSkipsEmptyTextResults() async throws {
        let pcm = toneData(seconds: 5)
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":""}"#.utf8))]
        let segments = try await TakeTranscription.run(pcm: pcm, backend: makeBackend()) { _, _ in }
        XCTAssertTrue(segments.isEmpty)
    }

    func testPropagatesErrorFromAPI() async {
        let pcm = toneData(seconds: 5)
        MockASRURLProtocol.responses = [.init(statusCode: 500, body: Data())]
        do {
            _ = try await TakeTranscription.run(pcm: pcm, backend: makeBackend()) { _, _ in }
            XCTFail("expected throw")
        } catch {
            // 预期抛错
        }
    }
}
