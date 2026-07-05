import XCTest
@testable import AudioCap

/// QwenASRBackend 的离线接口（/v1/audio/transcriptions）请求构造 + 响应解析。
final class QwenASRBackendTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "AudioCapTests.QwenASRBackend.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        MockASRURLProtocol.reset()
        super.tearDown()
    }

    private func makeBackend(baseURL: String = "http://mock.test", configure: (ASRConfig) -> Void = { _ in }) -> QwenASRBackend {
        let config = ASRConfig(defaults: defaults)
        config.offlineBaseURL = baseURL
        configure(config)
        return QwenASRBackend(config: config, session: MockASRURLProtocol.makeSession())
    }

    func testParsesSuccessfulResponse() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"你好","language":"zh"}"#.utf8))]
        let result = try await makeBackend().transcribe(wav: Data([1, 2, 3]))
        XCTAssertEqual(result.text, "你好")
        XCTAssertEqual(result.language, "zh")
        XCTAssertTrue(result.segments.isEmpty)
    }

    func testParsesSentenceTimestamps() async throws {
        let body = #"{"language":"Chinese","text":"甚至出现交易几乎停滞的情况。","words":[{"text":"甚","start":0.0,"end":0.2}],"sentences":[{"text":"甚至出现交易。","start":0.0,"end":1.3},{"text":"几乎停滞的情况。","start":1.3,"end":2.6}]}"#
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(body.utf8))]
        let result = try await makeBackend().transcribe(wav: Data([1]))
        XCTAssertEqual(result.segments.count, 2)
        XCTAssertEqual(result.segments.first?.text, "甚至出现交易。")
        XCTAssertEqual(result.segments.first?.start ?? -1, 0.0, accuracy: 0.0001)
        XCTAssertEqual(result.segments.first?.end ?? -1, 1.3, accuracy: 0.0001)
        XCTAssertEqual(result.segments.last?.start ?? -1, 1.3, accuracy: 0.0001)
        XCTAssertEqual(result.segments.last?.end ?? -1, 2.6, accuracy: 0.0001)
    }

    func testStripsLeakedPromptTemplateFromResponse() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"language Chinese<asr_text>你好，大家好。","language":"zh"}"#.utf8))]
        let result = try await makeBackend().transcribe(wav: Data([1, 2, 3]))
        XCTAssertEqual(result.text, "你好，大家好。")
    }

    func testThrowsOnHTTPError() async {
        MockASRURLProtocol.responses = [.init(statusCode: 500, body: Data("boom".utf8))]
        do {
            _ = try await makeBackend().transcribe(wav: Data([1]))
            XCTFail("expected throw")
        } catch {
            XCTAssertTrue("\(error)".contains("500"), "\(error)")
        }
    }

    func testInvalidBaseURLProducesNilTranscriptionsURL() {
        // 空格是 URL 里的非法字符，URL(string:) 会解析失败返回 nil。
        let config = ASRConfig(defaults: defaults)
        config.offlineBaseURL = "http://inva lid host"
        XCTAssertNil(config.offlineTranscriptionsURL)
    }

    func testInvalidBaseURLThrows() async {
        do {
            _ = try await makeBackend(baseURL: "http://inva lid host").transcribe(wav: Data())
            XCTFail("expected throw")
        } catch {
            // 预期抛错
        }
    }

    func testRequestIncludesLanguageWhenSet() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"ok"}"#.utf8))]
        _ = try await makeBackend { $0.language = "Chinese" }.transcribe(wav: Data([9, 9]))

        let body = try XCTUnwrap(MockASRURLProtocol.receivedBodies.last)
        let text = String(data: body, encoding: .utf8) ?? ""
        XCTAssertTrue(text.contains("name=\"language\""), text)
        XCTAssertTrue(text.contains("Chinese"), text)
    }

    func testRequestIncludesBearerAuthWhenAPIKeySet() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"ok"}"#.utf8))]
        _ = try await makeBackend { $0.apiKey = "secret-key" }.transcribe(wav: Data([1]))

        let headers = try XCTUnwrap(MockASRURLProtocol.receivedHeaders.last)
        XCTAssertEqual(headers["Authorization"], "Bearer secret-key")
    }

    func testNoAuthHeaderWhenAPIKeyEmpty() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"ok"}"#.utf8))]
        _ = try await makeBackend().transcribe(wav: Data([1]))

        let headers = try XCTUnwrap(MockASRURLProtocol.receivedHeaders.last)
        XCTAssertNil(headers["Authorization"])
    }
}
