import XCTest
@testable import AudioCap

final class SessionStoreTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("AudioCapTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        tempRoot = nil
        super.tearDown()
    }

    private func makeStore() -> SessionStore {
        SessionStore(root: tempRoot)
    }

    func testCreateWritesSessionJSONToDisk() {
        let store = makeStore()
        let session = store.create(mode: .offline, source: .liveCapture(processName: "TestApp"))

        XCTAssertEqual(store.sessions.count, 1)
        let jsonURL = store.directory(for: session.id).appendingPathComponent("session.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: jsonURL.path))
    }

    func testAddTakeAppendsAndPersists() {
        let store = makeStore()
        let session = store.create(mode: .offline, source: .importedFile(originalName: "a.mp4"))
        let take = store.addTake(sessionID: session.id, audioFileName: "take-1.wav")

        XCTAssertNotNil(take)
        XCTAssertEqual(store.session(session.id)?.takes.count, 1)
        XCTAssertEqual(store.session(session.id)?.takes.first?.audioFileName, "take-1.wav")
    }

    func testAddTakeForUnknownSessionReturnsNil() {
        let store = makeStore()
        XCTAssertNil(store.addTake(sessionID: UUID(), audioFileName: "x.wav"))
    }

    func testUpdateTakeMutatesAndPersists() {
        let store = makeStore()
        let session = store.create(mode: .offline, source: .importedFile(originalName: "a.mp4"))
        guard let take = store.addTake(sessionID: session.id, audioFileName: "take-1.wav") else {
            return XCTFail("expected take")
        }

        store.updateTake(sessionID: session.id, takeID: take.id) {
            $0.status = .done
            $0.duration = 12.5
        }

        let updated = store.session(session.id)?.takes.first
        XCTAssertEqual(updated?.duration, 12.5)
        switch updated?.status {
        case .done: break
        default: XCTFail("expected done, got \(String(describing: updated?.status))")
        }
    }

    func testDeleteRemovesFromMemoryAndDisk() {
        let store = makeStore()
        let session = store.create(mode: .realtime, source: .liveCapture(processName: "X"))
        let dir = store.directory(for: session.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))

        store.delete(sessionID: session.id)

        XCTAssertNil(store.session(session.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    func testLoadAllRestoresSessionsFromDisk() {
        let store1 = makeStore()
        let session = store1.create(mode: .offline, source: .importedFile(originalName: "clip.mov"))
        store1.addTake(sessionID: session.id, audioFileName: "take-1.wav")

        // 新开一个指向同一目录的 store 实例，模拟 App 重启后重新加载。
        let store2 = makeStore()
        store2.loadAll()

        XCTAssertEqual(store2.sessions.count, 1)
        XCTAssertEqual(store2.sessions.first?.id, session.id)
        XCTAssertEqual(store2.sessions.first?.takes.count, 1)
    }

    func testLoadAllMarksInterruptedTakesAsFailed() {
        let store1 = makeStore()
        let session = store1.create(mode: .offline, source: .liveCapture(processName: "X"))
        guard let take = store1.addTake(sessionID: session.id, audioFileName: "take-1.wav") else {
            return XCTFail("expected take")
        }
        // 模拟异常退出：take 停在 .transcribing，从没机会写成 .done/.failed。
        store1.updateTake(sessionID: session.id, takeID: take.id) { $0.status = .transcribing(done: 1, total: 3) }

        let store2 = makeStore()
        store2.loadAll()

        let restoredTake = store2.session(session.id)?.takes.first
        switch restoredTake?.status {
        case .failed(let message):
            XCTAssertFalse(message.isEmpty)
        default:
            XCTFail("expected interrupted take to be marked failed, got \(String(describing: restoredTake?.status))")
        }
    }

    func testLoadAllKeepsResumableTranscribingTakeWithTaskID() {
        let store1 = makeStore()
        let session = store1.create(mode: .offline, source: .liveCapture(processName: "X"))
        guard let take = store1.addTake(sessionID: session.id, audioFileName: "take-1.wav") else {
            return XCTFail("expected take")
        }
        // 停在 .transcribing 但存了 task_id：服务端任务可能还在跑，不该被判失败，留给重连续查。
        store1.updateTake(sessionID: session.id, takeID: take.id) {
            $0.status = .transcribing(done: 2, total: 5)
            $0.offlineTaskID = "still-running"
        }

        let store2 = makeStore()
        store2.loadAll()

        let restoredTake = store2.session(session.id)?.takes.first
        guard case .transcribing = restoredTake?.status else {
            return XCTFail("expected resumable take to stay .transcribing, got \(String(describing: restoredTake?.status))")
        }
        XCTAssertEqual(restoredTake?.offlineTaskID, "still-running")
    }

    func testLoadAllMarksUploadingTakeAsFailed() {
        let store1 = makeStore()
        let session = store1.create(mode: .offline, source: .liveCapture(processName: "X"))
        guard let take = store1.addTake(sessionID: session.id, audioFileName: "take-1.wav") else {
            return XCTFail("expected take")
        }
        // 上传中断：还没拿到 task_id，无从重连，应判失败等重试。
        store1.updateTake(sessionID: session.id, takeID: take.id) { $0.status = .uploading(fraction: 0.3) }

        let store2 = makeStore()
        store2.loadAll()

        guard case .failed = store2.session(session.id)?.takes.first?.status else {
            return XCTFail("expected interrupted upload to be marked failed")
        }
    }

    func testLoadAllStripsLeakedASRPromptFromPersistedSegments() {
        let store1 = makeStore()
        let session = store1.create(mode: .offline, source: .importedFile(originalName: "clip.mov"))
        guard let take = store1.addTake(sessionID: session.id, audioFileName: "take-1.wav") else {
            return XCTFail("expected take")
        }
        store1.updateTake(sessionID: session.id, takeID: take.id) {
            $0.segments = [TranscriptSegment(start: 0, end: 1, text: "language Chinese<asr_text>你好")]
            $0.status = .done
        }

        let store2 = makeStore()
        store2.loadAll()

        XCTAssertEqual(store2.session(session.id)?.takes.first?.segments.first?.text, "你好")
    }

    func testLoadAllSortsByUpdatedAtDescending() {
        let store = makeStore()
        let older = store.create(mode: .offline, source: .liveCapture(processName: "Older"))
        Thread.sleep(forTimeInterval: 0.01)
        let newer = store.create(mode: .offline, source: .liveCapture(processName: "Newer"))

        let store2 = makeStore()
        store2.loadAll()

        XCTAssertEqual(store2.sessions.first?.id, newer.id)
        XCTAssertEqual(store2.sessions.last?.id, older.id)
    }
}
