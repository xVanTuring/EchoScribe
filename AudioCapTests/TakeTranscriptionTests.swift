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

    private func makeConfig() -> ASRConfig {
        let config = ASRConfig(defaults: defaults)
        config.offlineBaseURL = "http://mock.test"
        return config
    }

    private func toneData(seconds: Double, sampleRate: Int = 16000) -> Data {
        var samples = [Int16](repeating: 0, count: Int(seconds * Double(sampleRate)))
        for i in samples.indices {
            samples[i] = Int16(20000 * sin(Double(i) * 440 * 2 * .pi / Double(sampleRate)))
        }
        return samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    func testAggregatesMultipleChunksInOrder() async throws {
        let pcm = toneData(seconds: 45) // 超过默认 maxDuration(24s)，至少会切成 2 段
        MockASRURLProtocol.responses = [
            .init(statusCode: 200, body: Data(#"{"text":"第一段"}"#.utf8)),
            .init(statusCode: 200, body: Data(#"{"text":"第二段"}"#.utf8)),
            .init(statusCode: 200, body: Data(#"{"text":"第三段"}"#.utf8))
        ]

        var progressCalls: [(Int, Int)] = []
        let segments = try await TakeTranscription.run(pcm: pcm, config: makeConfig(), session: MockASRURLProtocol.makeSession()) { done, total in
            progressCalls.append((done, total))
        }

        XCTAssertGreaterThanOrEqual(segments.count, 2)
        XCTAssertEqual(segments.map(\.text), Array(["第一段", "第二段", "第三段"].prefix(segments.count)))
        for i in 0..<(segments.count - 1) {
            XCTAssertEqual(segments[i].end, segments[i + 1].start, accuracy: 0.0001, "时间轴应该连续")
        }
        XCTAssertFalse(progressCalls.isEmpty)
        XCTAssertEqual(progressCalls.first?.0, 0)
    }

    func testSkipsEmptyTextResults() async throws {
        let pcm = toneData(seconds: 5)
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":""}"#.utf8))]
        let segments = try await TakeTranscription.run(pcm: pcm, config: makeConfig(), session: MockASRURLProtocol.makeSession()) { _, _ in }
        XCTAssertTrue(segments.isEmpty)
    }

    func testPropagatesErrorFromAPI() async {
        let pcm = toneData(seconds: 5)
        MockASRURLProtocol.responses = [.init(statusCode: 500, body: Data())]
        do {
            _ = try await TakeTranscription.run(pcm: pcm, config: makeConfig(), session: MockASRURLProtocol.makeSession()) { _, _ in }
            XCTFail("expected throw")
        } catch {
            // 预期抛错
        }
    }
}
