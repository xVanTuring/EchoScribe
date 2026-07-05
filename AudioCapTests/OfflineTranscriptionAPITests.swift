import XCTest
@testable import AudioCap

final class OfflineTranscriptionAPITests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "AudioCapTests.OfflineTranscriptionAPI.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        MockASRURLProtocol.reset()
        super.tearDown()
    }

    private func makeConfig(baseURL: String = "http://mock.test") -> ASRConfig {
        let config = ASRConfig(defaults: defaults)
        config.offlineBaseURL = baseURL
        return config
    }

    func testParsesSuccessfulResponse() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"你好","language":"zh"}"#.utf8))]
        let result = try await OfflineTranscriptionAPI.transcribe(wav: Data([1, 2, 3]), config: makeConfig(), session: MockASRURLProtocol.makeSession())
        XCTAssertEqual(result.text, "你好")
        XCTAssertEqual(result.language, "zh")
    }

    func testStripsLeakedPromptTemplateFromResponse() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"language Chinese<asr_text>你好，大家好。","language":"zh"}"#.utf8))]
        let result = try await OfflineTranscriptionAPI.transcribe(wav: Data([1, 2, 3]), config: makeConfig(), session: MockASRURLProtocol.makeSession())
        XCTAssertEqual(result.text, "你好，大家好。")
    }

    func testThrowsOnHTTPError() async {
        MockASRURLProtocol.responses = [.init(statusCode: 500, body: Data("boom".utf8))]
        do {
            _ = try await OfflineTranscriptionAPI.transcribe(wav: Data([1]), config: makeConfig(), session: MockASRURLProtocol.makeSession())
            XCTFail("expected throw")
        } catch {
            XCTAssertTrue("\(error)".contains("500"), "\(error)")
        }
    }

    func testInvalidBaseURLProducesNilTranscriptionsURL() {
        // 空格是 URL 里的非法字符，URL(string:) 会解析失败返回 nil。
        let config = makeConfig(baseURL: "http://inva lid host")
        XCTAssertNil(config.offlineTranscriptionsURL)
    }

    func testInvalidBaseURLThrows() async {
        do {
            _ = try await OfflineTranscriptionAPI.transcribe(wav: Data(), config: makeConfig(baseURL: "http://inva lid host"), session: MockASRURLProtocol.makeSession())
            XCTFail("expected throw")
        } catch {
            // 预期抛错
        }
    }

    func testRequestBodyIncludesModelName() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"ok"}"#.utf8))]
        let config = makeConfig()
        config.offlineModel = "MyModel"
        _ = try await OfflineTranscriptionAPI.transcribe(wav: Data([9, 9]), config: config, session: MockASRURLProtocol.makeSession())

        let body = try XCTUnwrap(MockASRURLProtocol.receivedBodies.last)
        let text = String(data: body, encoding: .utf8) ?? ""
        XCTAssertTrue(text.contains("MyModel"), text)
    }

    func testRequestIncludesBearerAuthWhenAPIKeySet() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"ok"}"#.utf8))]
        let config = makeConfig()
        config.apiKey = "secret-key"
        _ = try await OfflineTranscriptionAPI.transcribe(wav: Data([1]), config: config, session: MockASRURLProtocol.makeSession())

        let headers = try XCTUnwrap(MockASRURLProtocol.receivedHeaders.last)
        XCTAssertEqual(headers["Authorization"], "Bearer secret-key")
    }

    func testNoAuthHeaderWhenAPIKeyEmpty() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"ok"}"#.utf8))]
        _ = try await OfflineTranscriptionAPI.transcribe(wav: Data([1]), config: makeConfig(), session: MockASRURLProtocol.makeSession())

        let headers = try XCTUnwrap(MockASRURLProtocol.receivedHeaders.last)
        XCTAssertNil(headers["Authorization"])
    }
}
