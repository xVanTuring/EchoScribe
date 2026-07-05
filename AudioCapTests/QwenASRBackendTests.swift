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

        // 异步流程：第一条请求是提交的 multipart（含 language），后面是空 body 的轮询。
        let body = try XCTUnwrap(MockASRURLProtocol.receivedBodies.first)
        let text = String(data: body, encoding: .utf8) ?? ""
        XCTAssertTrue(text.contains("name=\"language\""), text)
        XCTAssertTrue(text.contains("Chinese"), text)
    }

    func testSubmitsToAsyncEndpointThenPolls() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"ok"}"#.utf8))]
        _ = try await makeBackend().transcribe(wav: Data([1]))

        // 至少两步：提交 /async，再轮询 /v1/tasks/{id}。
        XCTAssertTrue(MockASRURLProtocol.receivedURLPaths.contains { $0.hasSuffix("/v1/audio/transcriptions/async") },
                      "\(MockASRURLProtocol.receivedURLPaths)")
        XCTAssertTrue(MockASRURLProtocol.receivedURLPaths.contains { $0.contains("/v1/tasks/") },
                      "\(MockASRURLProtocol.receivedURLPaths)")
    }

    func testReportsChunkProgressAcrossPolls() async throws {
        // 提交后三次轮询：running 1/4 → running 3/4 → done 4/4。
        MockASRURLProtocol.taskResponses = [
            .init(statusCode: 200, body: Data(#"{"status":"running","progress":0.25,"completed_chunks":1,"total_chunks":4}"#.utf8)),
            .init(statusCode: 200, body: Data(#"{"status":"running","progress":0.75,"completed_chunks":3,"total_chunks":4}"#.utf8)),
            .init(statusCode: 200, body: Data(#"{"status":"done","progress":1.0,"completed_chunks":4,"total_chunks":4,"result":{"text":"最终"}}"#.utf8)),
        ]

        var progress: [(Int, Int)] = []
        let result = try await makeBackend().transcribe(wav: Data([1])) { done, total in
            progress.append((done, total))
        }

        XCTAssertEqual(result.text, "最终")
        XCTAssertEqual(progress.map(\.0), [1, 3, 4])
        XCTAssertEqual(progress.last?.1, 4)
    }

    func testReportsPartialPreviewDuringRunning() async throws {
        // running 中带 partial（已完成块的实时预览）→ done 带最终 result。
        MockASRURLProtocol.taskResponses = [
            .init(statusCode: 200, body: Data(#"{"status":"running","progress":0.5,"completed_chunks":1,"total_chunks":2,"partial":{"text":"前半段。","sentences":[{"text":"前半段。","start":0.0,"end":1.0}]}}"#.utf8)),
            .init(statusCode: 200, body: Data(#"{"status":"done","progress":1.0,"completed_chunks":2,"total_chunks":2,"result":{"text":"前半段。后半段。","sentences":[{"text":"前半段。","start":0.0,"end":1.0},{"text":"后半段。","start":1.0,"end":2.0}]}}"#.utf8)),
        ]

        var partials: [String] = []
        let result = try await makeBackend().transcribe(
            wav: Data([1]),
            onUpload: { _ in },
            onTaskID: { _ in },
            onProgress: { _, _ in },
            onPartial: { partials.append($0.segments.map(\.text).joined()) }
        )

        XCTAssertEqual(partials, ["前半段。"])           // running 那次的 partial
        XCTAssertEqual(result.segments.map(\.text), ["前半段。", "后半段。"])   // done 的最终结果
    }

    func testThrowsWhenTaskFails() async {
        MockASRURLProtocol.taskResponses = [
            .init(statusCode: 200, body: Data(#"{"status":"failed","error":"Unsupported language: Klingon"}"#.utf8)),
        ]
        do {
            _ = try await makeBackend().transcribe(wav: Data([1]))
            XCTFail("expected throw")
        } catch {
            XCTAssertTrue("\(error)".contains("Klingon"), "\(error)")
        }
    }

    func testOfflineConcurrencySetterDoesNotRecurseAndPersists() {
        // 回归：offlineConcurrency 的 didSet 曾经给自己赋值，@Observable 下会无限递归爆栈。
        let config = ASRConfig(defaults: defaults)
        config.offlineConcurrency = 4
        XCTAssertEqual(config.offlineConcurrency, 4)
        XCTAssertEqual(ASRConfig(defaults: defaults).offlineConcurrency, 4)   // 已落盘
    }

    func testReportsTaskIDToCallback() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"ok"}"#.utf8))]
        var reportedTaskID: String?
        _ = try await makeBackend().transcribe(
            wav: Data([1]),
            onUpload: { _ in },
            onTaskID: { reportedTaskID = $0 },
            onProgress: { _, _ in }
        )
        XCTAssertEqual(reportedTaskID, "mock-task")   // MockASRURLProtocol 提交阶段返回的 id
    }

    func testResumeTaskPollsExistingTaskWithoutReuploading() async throws {
        MockASRURLProtocol.taskResponses = [
            .init(statusCode: 200, body: Data(#"{"status":"done","progress":1.0,"completed_chunks":1,"total_chunks":1,"result":{"text":"续查结果"}}"#.utf8)),
        ]
        let result = try await makeBackend().resumeTask(taskID: "abc123") { _, _ in }

        XCTAssertEqual(result.text, "续查结果")
        // 只轮询 /v1/tasks/abc123，绝不重新上传（不打 /async）。
        XCTAssertTrue(MockASRURLProtocol.receivedURLPaths.contains { $0.contains("/v1/tasks/abc123") },
                      "\(MockASRURLProtocol.receivedURLPaths)")
        XCTAssertFalse(MockASRURLProtocol.receivedURLPaths.contains { $0.hasSuffix("/async") },
                       "\(MockASRURLProtocol.receivedURLPaths)")
    }

    func testResumeTaskThrowsTaskGoneOn404() async {
        MockASRURLProtocol.taskResponses = [.init(statusCode: 404, body: Data(#"{"detail":"task not found"}"#.utf8))]
        do {
            _ = try await makeBackend().resumeTask(taskID: "expired") { _, _ in }
            XCTFail("expected OfflineTaskGone")
        } catch is OfflineTaskGone {
            // 预期：服务端已丢失该任务
        } catch {
            XCTFail("expected OfflineTaskGone, got \(error)")
        }
    }

    func testTransientServerErrorIsRetriedNotFatal() async throws {
        // 首次轮询 503（模型加载中，临时故障）→ 退避重试 → 第二次 done。
        MockASRURLProtocol.taskResponses = [
            .init(statusCode: 503, body: Data(#"{"detail":"model is still loading"}"#.utf8)),
            .init(statusCode: 200, body: Data(#"{"status":"done","progress":1.0,"completed_chunks":1,"total_chunks":1,"result":{"text":"熬过抖动"}}"#.utf8)),
        ]
        let result = try await makeBackend().resumeTask(taskID: "flaky") { _, _ in }
        XCTAssertEqual(result.text, "熬过抖动")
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
