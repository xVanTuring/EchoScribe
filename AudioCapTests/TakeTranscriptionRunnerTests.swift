import XCTest
@testable import AudioCap

final class TakeTranscriptionRunnerTests: XCTestCase {
    private var tempRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("AudioCapTests-\(UUID().uuidString)", isDirectory: true)
        suiteName = "AudioCapTests.Runner.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        defaults.removePersistentDomain(forName: suiteName)
        MockASRURLProtocol.reset()
        super.tearDown()
    }

    private func makeStore() -> SessionStore { SessionStore(root: tempRoot) }

    private func makeConfig() -> ASRConfig {
        let config = ASRConfig(defaults: defaults)
        config.offlineBaseURL = "http://mock.test"
        return config
    }

    private func makeRunner() -> TakeTranscriptionRunner {
        TakeTranscriptionRunner(config: makeConfig(), session: MockASRURLProtocol.makeSession())
    }

    private func toneData(seconds: Double, sampleRate: Int = 16000) -> Data {
        var samples = [Int16](repeating: 0, count: Int(seconds * Double(sampleRate)))
        for i in samples.indices {
            samples[i] = Int16(20000 * sin(Double(i) * 440 * 2 * .pi / Double(sampleRate)))
        }
        return samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// 等到某个 take 的状态不再是 .recording/.transcribing（异步任务跑完），超时就返回当前状态。
    private func waitUntilSettled(sessionID: UUID, takeID: UUID, store: SessionStore, timeout: TimeInterval = 5) async -> TakeStatus? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let status = store.session(sessionID)?.takes.first(where: { $0.id == takeID })?.status {
                switch status {
                case .transcribing, .recording, .uploading, .queued, .extracting: break
                default: return status
                }
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return store.session(sessionID)?.takes.first(where: { $0.id == takeID })?.status
    }

    func testRunUpdatesTakeToDoneOnSuccess() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"识别结果"}"#.utf8))]

        let store = makeStore()
        let runner = makeRunner()
        let session = store.create(mode: .offline, source: .liveCapture(processName: "Test"))
        guard let take = store.addTake(sessionID: session.id, audioFileName: "take-1.wav") else {
            return XCTFail("expected take")
        }

        runner.run(sessionID: session.id, takeID: take.id, pcm: toneData(seconds: 5), duration: 5, store: store)

        let status = await waitUntilSettled(sessionID: session.id, takeID: take.id, store: store)
        guard case .done = status else {
            return XCTFail("expected done, got \(String(describing: status))")
        }

        let finalTake = store.session(session.id)?.takes.first
        XCTAssertEqual(finalTake?.segments.first?.text, "识别结果")
        XCTAssertEqual(finalTake?.duration ?? -1, 5, accuracy: 0.01)
    }

    func testRunMarksTakeFailedOnHTTPError() async throws {
        MockASRURLProtocol.responses = [.init(statusCode: 500, body: Data())]

        let store = makeStore()
        let runner = makeRunner()
        let session = store.create(mode: .offline, source: .liveCapture(processName: "Test"))
        guard let take = store.addTake(sessionID: session.id, audioFileName: "take-1.wav") else {
            return XCTFail("expected take")
        }

        runner.run(sessionID: session.id, takeID: take.id, pcm: toneData(seconds: 3), duration: 3, store: store)

        let status = await waitUntilSettled(sessionID: session.id, takeID: take.id, store: store)
        guard case .failed = status else {
            return XCTFail("expected failed, got \(String(describing: status))")
        }
    }

    func testRetryReadsWAVFromDiskAndSucceeds() async throws {
        let store = makeStore()
        let runner = makeRunner()
        let session = store.create(mode: .offline, source: .liveCapture(processName: "Test"))
        guard let take = store.addTake(sessionID: session.id, audioFileName: "take-1.wav") else {
            return XCTFail("expected take")
        }

        // 模拟 SessionRecordingController.finishCurrentTake 已经把音频落盘过，
        // 且第一次转写失败了（比如断网），现在要重试。
        let wav = WAVWriter.pcm16Mono(toneData(seconds: 4), sampleRate: 16000)
        try wav.write(to: store.audioURL(sessionID: session.id, take: take))
        store.updateTake(sessionID: session.id, takeID: take.id) {
            $0.status = .failed(message: "网络错误")
            $0.duration = 4
        }

        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"重试成功"}"#.utf8))]
        runner.retry(sessionID: session.id, take: take, store: store)

        let status = await waitUntilSettled(sessionID: session.id, takeID: take.id, store: store)
        guard case .done = status else {
            return XCTFail("expected done after retry, got \(String(describing: status))")
        }
        XCTAssertEqual(store.session(session.id)?.takes.first?.segments.first?.text, "重试成功")
    }

    func testRetryFailsGracefullyWhenAudioFileMissing() async {
        let store = makeStore()
        let runner = makeRunner()
        let session = store.create(mode: .offline, source: .liveCapture(processName: "Test"))
        guard let take = store.addTake(sessionID: session.id, audioFileName: "does-not-exist.m4a") else {
            return XCTFail("expected take")
        }

        runner.retry(sessionID: session.id, take: take, store: store)

        // retry 现在是异步的（从文件解码提取 16kHz），等它落到失败态。
        let status = await waitUntilSettled(sessionID: session.id, takeID: take.id, store: store)
        guard case .failed = status else {
            return XCTFail("expected failed status for missing audio file, got \(String(describing: status))")
        }
    }

    func testRetryAllInterruptedResubmitsOnlyAppExitInterruptionsNotGenuineFailures() async throws {
        let store = makeStore()
        let runner = makeRunner()
        let session = store.create(mode: .offline, source: .liveCapture(processName: "Test"))
        guard let interruptedTake = store.addTake(sessionID: session.id, audioFileName: "take-1.wav"),
              let genuineFailureTake = store.addTake(sessionID: session.id, audioFileName: "take-2.wav") else {
            return XCTFail("expected takes")
        }
        // 中断态的音频需要已经落盘（重试要从磁盘读回来）；另一个是普通失败，不该被自动重跑。
        let wav = WAVWriter.pcm16Mono(toneData(seconds: 2), sampleRate: 16000)
        try wav.write(to: store.audioURL(sessionID: session.id, take: interruptedTake))
        store.updateTake(sessionID: session.id, takeID: interruptedTake.id) {
            $0.status = .failed(message: TakeStatus.transcriptionInterruptedMessage)
            $0.duration = 2
        }
        store.updateTake(sessionID: session.id, takeID: genuineFailureTake.id) {
            $0.status = .failed(message: "服务端拒绝请求")
        }

        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"恢复成功"}"#.utf8))]
        let count = runner.retryAllInterrupted(store: store)
        XCTAssertEqual(count, 1)

        let status = await waitUntilSettled(sessionID: session.id, takeID: interruptedTake.id, store: store)
        guard case .done = status else {
            return XCTFail("expected done after auto-resume, got \(String(describing: status))")
        }
        XCTAssertEqual(store.session(session.id)?.takes.first { $0.id == interruptedTake.id }?.segments.first?.text, "恢复成功")

        // 普通失败的那个不该被动过。
        guard case .failed(let message) = store.session(session.id)?.takes.first(where: { $0.id == genuineFailureTake.id })?.status else {
            return XCTFail("expected genuine failure to remain untouched")
        }
        XCTAssertEqual(message, "服务端拒绝请求")
    }

    func testResumeInterruptedResumesPersistedTask() async throws {
        let store = makeStore()
        let runner = makeRunner()
        let session = store.create(mode: .offline, source: .liveCapture(processName: "Test"))
        guard let take = store.addTake(sessionID: session.id, audioFileName: "take-1.wav") else {
            return XCTFail("expected take")
        }
        // 模拟异常退出：take 停在 .transcribing，但 task_id 已经持久化过。
        store.updateTake(sessionID: session.id, takeID: take.id) {
            $0.status = .transcribing(done: 1, total: 4)
            $0.offlineTaskID = "server-task-1"
            $0.duration = 6
        }

        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"重连续查成功"}"#.utf8))]
        runner.resumeInterrupted(store: store)

        let status = await waitUntilSettled(sessionID: session.id, takeID: take.id, store: store)
        guard case .done = status else {
            return XCTFail("expected done after resume, got \(String(describing: status))")
        }
        let finalTake = store.session(session.id)?.takes.first
        XCTAssertEqual(finalTake?.segments.first?.text, "重连续查成功")
        XCTAssertNil(finalTake?.offlineTaskID, "落定后应清掉 task_id")
        // 续查只轮询任务，不重新上传。
        XCTAssertTrue(MockASRURLProtocol.receivedURLPaths.contains { $0.contains("/v1/tasks/server-task-1") })
        XCTAssertFalse(MockASRURLProtocol.receivedURLPaths.contains { $0.hasSuffix("/async") })
    }

    func testResumeFallsBackToReuploadWhenServerTaskGone() async throws {
        let store = makeStore()
        let runner = makeRunner()
        let session = store.create(mode: .offline, source: .liveCapture(processName: "Test"))
        guard let take = store.addTake(sessionID: session.id, audioFileName: "take-1.wav") else {
            return XCTFail("expected take")
        }
        // 音频已落盘（重传要从磁盘读回来）。
        try WAVWriter.pcm16Mono(toneData(seconds: 3), sampleRate: 16000).write(to: store.audioURL(sessionID: session.id, take: take))
        store.updateTake(sessionID: session.id, takeID: take.id) {
            $0.status = .transcribing(done: 0, total: 0)
            $0.offlineTaskID = "expired-task"
            $0.duration = 3
        }

        // 续查那次轮询返回 404（任务过期）→ 自动回退到重新上传，重传后成功。
        MockASRURLProtocol.taskResponses = [.init(statusCode: 404, body: Data(#"{"detail":"task not found"}"#.utf8))]
        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"重传成功"}"#.utf8))]
        runner.resumeInterrupted(store: store)

        let status = await waitUntilSettled(sessionID: session.id, takeID: take.id, store: store, timeout: 8)
        guard case .done = status else {
            return XCTFail("expected done after re-upload fallback, got \(String(describing: status))")
        }
        XCTAssertEqual(store.session(session.id)?.takes.first?.segments.first?.text, "重传成功")
        // 回退后确实重新走了 /async 上传。
        XCTAssertTrue(MockASRURLProtocol.receivedURLPaths.contains { $0.hasSuffix("/async") },
                      "\(MockASRURLProtocol.receivedURLPaths)")
    }

    /// 每次转写都占住一段固定时间，记录同一时刻的在跑峰值，用来断言并发额度被遵守。
    private final class GatedBackend: OfflineASRBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var current = 0
        private(set) var peak = 0
        private let holdNanos: UInt64
        init(holdMs: UInt64 = 150) { holdNanos = holdMs * 1_000_000 }

        private func hold() async {
            lock.lock(); current += 1; peak = max(peak, current); lock.unlock()
            try? await Task.sleep(nanoseconds: holdNanos)
            lock.lock(); current -= 1; lock.unlock()
        }

        func transcribe(wav: Data, onUpload: @escaping (Double) -> Void, onTaskID: @escaping (String) -> Void,
                        onProgress: @escaping (Int, Int) -> Void, onPartial: @escaping (TranscriptionResult) -> Void) async throws -> TranscriptionResult {
            onTaskID("gated"); await hold()
            return TranscriptionResult(text: "ok", language: "", segments: [])
        }
        func resumeTask(taskID: String, onProgress: @escaping (Int, Int) -> Void,
                        onPartial: @escaping (TranscriptionResult) -> Void) async throws -> TranscriptionResult {
            await hold()
            return TranscriptionResult(text: "ok", language: "", segments: [])
        }
    }

    private func submitThree(concurrency: Int, backend: GatedBackend) async -> (SessionStore, [UUID]) {
        let store = makeStore()
        let runner = TakeTranscriptionRunner(backend: backend, concurrency: concurrency)
        let session = store.create(mode: .offline, source: .liveCapture(processName: "T"))
        var ids: [UUID] = []
        for _ in 0..<3 { ids.append(store.addTake(sessionID: session.id, audioFileName: "x.wav")!.id) }
        for id in ids { runner.run(sessionID: session.id, takeID: id, pcm: toneData(seconds: 1), duration: 1, store: store) }
        for id in ids { _ = await waitUntilSettled(sessionID: session.id, takeID: id, store: store, timeout: 8) }
        return (store, ids)
    }

    func testConcurrencyLimitOneRunsOneAtATime() async throws {
        let backend = GatedBackend(holdMs: 150)
        let (store, ids) = await submitThree(concurrency: 1, backend: backend)
        XCTAssertEqual(backend.peak, 1, "并发=1 时同一时刻最多只应有一个转写在跑")
        for id in ids {
            guard case .done = store.session(store.sessions.first!.id)?.takes.first(where: { $0.id == id })?.status else {
                return XCTFail("all three should finish")
            }
        }
    }

    func testConcurrencyLimitTwoRunsTwoInParallel() async throws {
        let backend = GatedBackend(holdMs: 200)
        _ = await submitThree(concurrency: 2, backend: backend)
        XCTAssertEqual(backend.peak, 2, "并发=2、三个任务时应出现两个同时在跑")
    }

    func testImportFileCopiesFileAndTranscribes() async throws {
        let fixtureDir = FileManager.default.temporaryDirectory.appendingPathComponent("AudioCapTests-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixtureDir) }

        let sourceURL = fixtureDir.appendingPathComponent("fixture-source.wav")
        try WAVWriter.pcm16Mono(toneData(seconds: 2), sampleRate: 16000).write(to: sourceURL)

        MockASRURLProtocol.responses = [.init(statusCode: 200, body: Data(#"{"text":"叮"}"#.utf8))]

        let store = makeStore()
        let runner = makeRunner()

        guard let sessionID = runner.importFile(url: sourceURL, store: store) else {
            return XCTFail("importFile 应该同步返回新 session id")
        }

        XCTAssertEqual(store.session(sessionID)?.takes.count, 1)
        let takeID = try XCTUnwrap(store.session(sessionID)?.takes.first?.id)

        let status = await waitUntilSettled(sessionID: sessionID, takeID: takeID, store: store)
        guard case .done = status else {
            return XCTFail("expected done, got \(String(describing: status))")
        }

        let take = try XCTUnwrap(store.session(sessionID)?.takes.first)
        XCTAssertEqual(take.segments.first?.text, "叮")

        // 原始文件应该被拷贝进 session 目录，而不是复用外部原路径。
        let copiedURL = store.audioURL(sessionID: sessionID, take: take)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copiedURL.path))
        XCTAssertNotEqual(copiedURL, sourceURL)
    }

    func testImportFileFailsGracefullyWhenSourceMissing() {
        let store = makeStore()
        let runner = makeRunner()
        let missingURL = tempRoot.appendingPathComponent("does-not-exist.mov")

        let sessionID = runner.importFile(url: missingURL, store: store)

        XCTAssertNil(sessionID)
        XCTAssertTrue(store.sessions.isEmpty, "拷贝失败时不应该留下一个空 session")
    }
}
