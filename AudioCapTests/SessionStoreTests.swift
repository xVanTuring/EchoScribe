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

    func testInterruptedTakeCountCountsOnlyAppExitInterruptionsNotOtherFailures() {
        let store1 = makeStore()
        let session = store1.create(mode: .offline, source: .liveCapture(processName: "X"))
        guard let interruptedTake = store1.addTake(sessionID: session.id, audioFileName: "take-1.wav"),
              let genuineFailureTake = store1.addTake(sessionID: session.id, audioFileName: "take-2.wav") else {
            return XCTFail("expected takes")
        }
        // 一个卡在录制中（真正的中断），另一个已经是转写失败（比如网络错误）——不该被算作可自动恢复。
        store1.updateTake(sessionID: session.id, takeID: interruptedTake.id) { $0.status = .recording }
        store1.updateTake(sessionID: session.id, takeID: genuineFailureTake.id) { $0.status = .failed(message: "服务端拒绝请求") }

        let store2 = makeStore()
        store2.loadAll()

        XCTAssertEqual(store2.interruptedTakeCount, 1)
        let restoredGenuineFailure = store2.session(session.id)?.takes.first { $0.id == genuineFailureTake.id }
        XCTAssertFalse(restoredGenuineFailure?.wasInterruptedByAppExit ?? true)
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

    func testLoadAllStripsLeakedASRPromptFromPersistedSegments() async {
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
        // loadAll 是不含 segments 的轻量加载；segments 在打开详情时才 hydrate 回来，
        // 泄漏的 prompt 也在这一步（读库）被清理。
        await store2.hydrate(session.id)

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

    // MARK: - SQLite 主存储 / JSON 备份镜像

    /// loadAll 是不含 segments 的轻量加载（状态/时长在，segments 为空）；
    /// segments 由 hydrate 在打开详情时才从 SQLite 读回。
    func testLoadAllIsLightAndHydrateLoadsSegments() async {
        let store1 = makeStore()
        let session = store1.create(mode: .offline, source: .importedFile(originalName: "clip.mov"))
        guard let take = store1.addTake(sessionID: session.id, audioFileName: "take-1.wav") else {
            return XCTFail("expected take")
        }
        store1.updateTake(sessionID: session.id, takeID: take.id) {
            $0.segments = [TranscriptSegment(start: 0, end: 1, text: "你好"),
                           TranscriptSegment(start: 1, end: 2, text: "世界")]
            $0.duration = 2
            $0.status = .done
        }

        let store2 = makeStore()
        store2.loadAll()

        // 轻量记录：元数据在，segments 不在。
        XCTAssertEqual(store2.session(session.id)?.takes.first?.duration, 2)
        XCTAssertEqual(store2.session(session.id)?.takes.first?.segments.isEmpty, true)
        guard case .done = store2.session(session.id)?.takes.first?.status else {
            return XCTFail("expected done status in light record")
        }

        // hydrate 后才有 segments，顺序保持。
        await store2.hydrate(session.id)
        XCTAssertEqual(store2.session(session.id)?.takes.first?.segments.map(\.text), ["你好", "世界"])
    }

    /// 终态（.done）落定时，JSON 备份镜像应包含完整的 segments（可导出/可重建 DB）。
    func testJSONMirrorContainsSegmentsAtTerminalState() throws {
        let store = makeStore()
        let session = store.create(mode: .offline, source: .importedFile(originalName: "a.mp4"))
        let take = try XCTUnwrap(store.addTake(sessionID: session.id, audioFileName: "t.wav"))
        store.updateTake(sessionID: session.id, takeID: take.id) {
            $0.segments = [TranscriptSegment(start: 0, end: 1, text: "备份")]
            $0.status = .done
        }

        let jsonURL = store.directory(for: session.id).appendingPathComponent("session.json")
        let decoded = try JSONDecoder.audioCap.decode(SessionRecord.self, from: Data(contentsOf: jsonURL))
        XCTAssertEqual(decoded.takes.first?.segments.first?.text, "备份")
        guard case .done = decoded.takes.first?.status else {
            return XCTFail("mirror should reflect terminal status")
        }
    }

    /// 老版本（纯 per-session JSON、没有 SQLite）升级上来的数据，首个 store 打开时应被
    /// 一次性 migration 导入本库，loadAll 能读到、hydrate 能取回 segments。
    func testLegacyJSONIsImportedOnFirstOpen() async throws {
        // 手写一份"老格式"的 session.json，不经过任何 store（模拟旧版本落盘的历史数据）。
        let legacyID = UUID()
        let takeID = UUID()
        let legacy = SessionRecord(
            id: legacyID, mode: .offline, source: .importedFile(originalName: "legacy.mp4"),
            createdAt: Date(timeIntervalSince1970: 1000), updatedAt: Date(timeIntervalSince1970: 1000),
            takes: [TakeRecord(id: takeID, audioFileName: "legacy.wav", duration: 3,
                               segments: [TranscriptSegment(start: 0, end: 1, text: "旧数据")],
                               status: .done)])
        let dir = tempRoot.appendingPathComponent(legacyID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder.audioCap.encode(legacy).write(to: dir.appendingPathComponent("session.json"))

        // 首次打开 store（触发导入 migration），再 loadAll。
        let store = makeStore()
        store.loadAll()

        XCTAssertEqual(store.session(legacyID)?.takes.first?.duration, 3)
        await store.hydrate(legacyID)
        XCTAssertEqual(store.session(legacyID)?.takes.first?.segments.first?.text, "旧数据")
    }

    /// DB 已存在、且已有正常会话时，后来才出现的孤儿 `session.json`（备份还原/手动放回）
    /// 也应在下次 loadAll 被自动补录进库——不是只在首次迁移那一下。
    func testReconcileImportsOrphanJSONAppearingAfterDBExists() async throws {
        // 库里先有一条正常会话（DB + JSON 都在）。
        let store1 = makeStore()
        let normal = store1.create(mode: .offline, source: .liveCapture(processName: "Normal"))

        // 再手写一条"孤儿" session.json：只有 JSON、没进过任何 store。
        let orphanID = UUID()
        let orphan = SessionRecord(
            id: orphanID, mode: .offline, source: .importedFile(originalName: "orphan.mp4"),
            createdAt: Date(timeIntervalSince1970: 2000), updatedAt: Date(timeIntervalSince1970: 2000),
            takes: [TakeRecord(audioFileName: "o.wav", duration: 1,
                               segments: [TranscriptSegment(start: 0, end: 1, text: "孤儿")], status: .done)])
        let dir = tempRoot.appendingPathComponent(orphanID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder.audioCap.encode(orphan).write(to: dir.appendingPathComponent("session.json"))

        // 新 store（库已存在）loadAll → 孤儿应被补录，原会话也还在。
        let store2 = makeStore()
        store2.loadAll()

        XCTAssertNotNil(store2.session(normal.id))
        XCTAssertNotNil(store2.session(orphanID))
        await store2.hydrate(orphanID)
        XCTAssertEqual(store2.session(orphanID)?.takes.first?.segments.first?.text, "孤儿")
    }

    // MARK: - 重命名

    /// 重命名写内存：title 改用自定义名，customName 记录下来。
    func testRenameUpdatesTitle() {
        let store = makeStore()
        let session = store.create(mode: .offline, source: .liveCapture(processName: "Safari"))
        XCTAssertEqual(store.session(session.id)?.title, "Safari")

        store.rename(sessionID: session.id, to: "会议记录")

        XCTAssertEqual(store.session(session.id)?.customName, "会议记录")
        XCTAssertEqual(store.session(session.id)?.title, "会议记录")
    }

    /// 重命名后重开 store（模拟重启）：自定义名应从 SQLite 的 name 列（v2 迁移）恢复。
    func testRenamePersistsAcrossReload() {
        let store1 = makeStore()
        let session = store1.create(mode: .offline, source: .liveCapture(processName: "Safari"))
        store1.rename(sessionID: session.id, to: "会议记录")

        let store2 = makeStore()
        store2.loadAll()

        XCTAssertEqual(store2.session(session.id)?.customName, "会议记录")
        XCTAssertEqual(store2.session(session.id)?.title, "会议记录")
    }

    /// 首尾空白会被去掉；结果为空视为清除自定义名，title 回落到来源名。
    func testRenameToBlankClearsCustomName() {
        let store = makeStore()
        let session = store.create(mode: .offline, source: .importedFile(originalName: "clip.mov"))
        store.rename(sessionID: session.id, to: "  临时  ")
        XCTAssertEqual(store.session(session.id)?.title, "临时")

        store.rename(sessionID: session.id, to: "   ")

        XCTAssertNil(store.session(session.id)?.customName)
        XCTAssertEqual(store.session(session.id)?.title, "clip.mov")
    }

    /// 重命名要落进 JSON 备份镜像（可导出/可重建 DB）。
    func testRenameIsMirroredToJSON() throws {
        let store = makeStore()
        let session = store.create(mode: .offline, source: .liveCapture(processName: "Safari"))
        store.rename(sessionID: session.id, to: "会议记录")

        let jsonURL = store.directory(for: session.id).appendingPathComponent("session.json")
        let decoded = try JSONDecoder.audioCap.decode(SessionRecord.self, from: Data(contentsOf: jsonURL))
        XCTAssertEqual(decoded.customName, "会议记录")
        XCTAssertEqual(decoded.title, "会议记录")
    }

    // MARK: - 分组

    /// 新建分组 + 把会话移入；分组与会话的 groupID 都记在内存里。
    func testCreateGroupAndAssignSession() {
        let store = makeStore()
        let session = store.create(mode: .offline, source: .liveCapture(processName: "Safari"))
        let group = store.createGroup(name: "工作")
        XCTAssertNotNil(group)
        XCTAssertEqual(store.groups.count, 1)

        store.setGroup(sessionID: session.id, to: group!.id)
        XCTAssertEqual(store.session(session.id)?.groupID, group!.id)
    }

    /// 空名建组视为无效，返回 nil、不落库。
    func testCreateGroupWithBlankNameFails() {
        let store = makeStore()
        XCTAssertNil(store.createGroup(name: "   "))
        XCTAssertTrue(store.groups.isEmpty)
    }

    /// 分组与归属在重启后从 SQLite 恢复。
    func testGroupsAndMembershipPersistAcrossReload() {
        let store1 = makeStore()
        let session = store1.create(mode: .offline, source: .liveCapture(processName: "Safari"))
        let group = store1.createGroup(name: "工作")!
        store1.setGroup(sessionID: session.id, to: group.id)

        let store2 = makeStore()
        store2.loadAll()

        XCTAssertEqual(store2.groups.map(\.name), ["工作"])
        XCTAssertEqual(store2.session(session.id)?.groupID, group.id)
    }

    /// 删除分组只删组本身：组内会话回落为未分组，会话本身保留。
    func testDeleteGroupUngroupsSessionsButKeepsThem() {
        let store = makeStore()
        let session = store.create(mode: .offline, source: .liveCapture(processName: "Safari"))
        let group = store.createGroup(name: "工作")!
        store.setGroup(sessionID: session.id, to: group.id)

        store.deleteGroup(group.id)

        XCTAssertTrue(store.groups.isEmpty)
        XCTAssertNotNil(store.session(session.id))          // 会话还在
        XCTAssertNil(store.session(session.id)?.groupID)     // 但已未分组
    }

    /// 删除分组后重启：SQLite 外键 onDelete:.setNull 应让成员会话的 groupId 恢复为空。
    func testDeleteGroupNullsMembershipAcrossReload() {
        let store1 = makeStore()
        let session = store1.create(mode: .offline, source: .liveCapture(processName: "Safari"))
        let group = store1.createGroup(name: "工作")!
        store1.setGroup(sessionID: session.id, to: group.id)
        store1.deleteGroup(group.id)

        let store2 = makeStore()
        store2.loadAll()

        XCTAssertTrue(store2.groups.isEmpty)
        XCTAssertNil(store2.session(session.id)?.groupID)
    }

    /// 重命名分组在重启后保留。
    func testRenameGroupPersists() {
        let store1 = makeStore()
        let group = store1.createGroup(name: "工作")!
        store1.renameGroup(group.id, to: "会议")

        let store2 = makeStore()
        store2.loadAll()
        XCTAssertEqual(store2.groups.first?.name, "会议")
    }

    /// 归属写进 session.json 备份镜像（可重建 DB）；分组本身写进 groups.json 备份镜像。
    func testGroupIsMirroredToJSON() throws {
        let store = makeStore()
        let session = store.create(mode: .offline, source: .liveCapture(processName: "Safari"))
        let group = store.createGroup(name: "工作")!
        store.setGroup(sessionID: session.id, to: group.id)

        let sessionJSON = store.directory(for: session.id).appendingPathComponent("session.json")
        let decoded = try JSONDecoder.audioCap.decode(SessionRecord.self, from: Data(contentsOf: sessionJSON))
        XCTAssertEqual(decoded.groupID, group.id)

        let groupsJSON = store.sessionsRoot.appendingPathComponent("groups.json")
        let groups = try JSONDecoder.audioCap.decode([SessionGroup].self, from: Data(contentsOf: groupsJSON))
        XCTAssertEqual(groups.map(\.name), ["工作"])
    }

    /// DB 丢失、仅剩 JSON 备份镜像时：reconcile 能从 groups.json + session.json 把分组结构整套重建。
    func testGroupsRebuiltFromJSONMirrorsAfterDBLoss() async throws {
        let store1 = makeStore()
        let session = store1.create(mode: .offline, source: .importedFile(originalName: "a.mp4"))
        let take = try XCTUnwrap(store1.addTake(sessionID: session.id, audioFileName: "t.wav"))
        store1.updateTake(sessionID: session.id, takeID: take.id) {
            $0.segments = [TranscriptSegment(start: 0, end: 1, text: "hi")]
            $0.status = .done
        }
        let group = store1.createGroup(name: "工作")!
        store1.setGroup(sessionID: session.id, to: group.id)

        // 删掉 SQLite 主存储，只留 JSON 备份镜像（session.json + groups.json）。
        try FileManager.default.removeItem(at: store1.sessionsRoot.appendingPathComponent("sessions.sqlite"))

        let store2 = makeStore()
        store2.loadAll()

        XCTAssertEqual(store2.groups.map(\.name), ["工作"])
        XCTAssertEqual(store2.session(session.id)?.groupID, group.id)
    }
}
