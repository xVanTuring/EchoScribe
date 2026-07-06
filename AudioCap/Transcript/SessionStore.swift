import Foundation
import OSLog

/// 所有 session 的持久化存储与内存态唯一真相来源。
///
/// 存储分层（SQLite 主 + JSON 备份镜像）：
///   ~/Library/Application Support/AudioCap/Sessions/sessions.sqlite   ← 主存储（GRDB）
///   ~/Library/Application Support/AudioCap/Sessions/<id>/session.json ← 备份镜像（可读/导出/重建 DB）
///   ~/Library/Application Support/AudioCap/Sessions/<id>/<take-audio> ← 音频文件
///
/// 内存里 `sessions` 持有的是**轻量记录**：takes 的状态/时长/task_id 都在，但 `segments`
/// （数据大头）默认为空——列表和启动只需要轻量元数据，不解码 segments，所以再多历史也不卡。
/// 打开某个会话详情时才 `hydrate(_:)` 从 SQLite 按需读回该会话的 segments。
///
/// 方法均假定在主线程调用；后台代码通过 DispatchQueue.main.async 回调进来
/// （跟仓库里 onMain(_:) 的惯例保持一致）。
@Observable
final class SessionStore {

    private(set) var sessions: [SessionRecord] = []

    private let logger = Logger(subsystem: kAppSubsystem, category: "SessionStore")
    private let fm = FileManager.default
    let sessionsRoot: URL

    /// SQLite 主存储（GRDB）。仅在极端 FS 故障下开库失败时为 nil，此时退化为纯内存态（无持久化）。
    @ObservationIgnored private let db: SessionDatabase?
    /// 已经从 DB 读回过 segments 的会话，避免详情页每次重绘都重复读库。
    @ObservationIgnored private var hydratedSessionIDs: Set<UUID> = []

    private static let sessionFileName = "session.json"
    private static let databaseFileName = "sessions.sqlite"

    /// root 为 nil 时用真实的 Application Support 目录；测试传一个临时目录进来，
    /// 不碰用户真实数据。
    init(root: URL? = nil) {
        let sessionsRoot = root ?? URL.applicationSupport.appendingPathComponent("Sessions", isDirectory: true)
        self.sessionsRoot = sessionsRoot
        try? FileManager.default.createDirectory(at: sessionsRoot, withIntermediateDirectories: true)
        do {
            self.db = try SessionDatabase(fileURL: sessionsRoot.appendingPathComponent(Self.databaseFileName))
        } catch {
            self.db = nil
            logger.error("Failed to open SQLite, falling back to in-memory only: \(error, privacy: .public)")
        }
    }

    func directory(for sessionID: UUID) -> URL {
        sessionsRoot.appendingPathComponent(sessionID.uuidString, isDirectory: true)
    }

    func audioURL(sessionID: UUID, take: TakeRecord) -> URL {
        directory(for: sessionID).appendingPathComponent(take.audioFileName)
    }

    // MARK: - 加载

    func loadAll() {
        reconcileOrphanJSON()
        var loaded = (try? db?.loadLightSessions()) ?? []

        // 上次异常退出可能把某个 take 卡在进行中。区分能不能重连：
        //   .transcribing 且存了 offlineTaskID → 服务端任务多半还在跑，保留原状，
        //     交给 TakeTranscriptionRunner.resumeInterrupted 续查同一个任务（断线重连）；
        //   其余进行中态（.recording / .uploading / 没存 id 的 .transcribing）→ 无从重连，
        //     标记失败等重试（上传中断只能重传，录制中断音频可能不完整）。
        // 只改状态、不动 segments（这里是轻量记录），改完写回 DB（不 bump updatedAt，保持排序）。
        for i in loaded.indices {
            for j in loaded[i].takes.indices {
                let newStatus: TakeStatus?
                switch loaded[i].takes[j].status {
                case .transcribing where (loaded[i].takes[j].offlineTaskID?.isEmpty == false):
                    newStatus = nil
                case .recording:
                    newStatus = .failed(message: TakeStatus.recordingInterruptedMessage)
                case .queued, .extracting, .uploading, .transcribing:
                    newStatus = .failed(message: TakeStatus.transcriptionInterruptedMessage)
                default:
                    newStatus = nil
                }
                if let newStatus {
                    loaded[i].takes[j].status = newStatus
                    try? db?.saveTake(loaded[i].takes[j], sessionID: loaded[i].id, ordinal: j, segmentsChanged: false)
                    mirror(loaded[i].id)
                }
            }
        }

        sessions = loaded   // DB 已按 updatedAt 倒序返回
    }

    // MARK: - CRUD

    @discardableResult
    func create(mode: TranscriptionMode, source: SourceKind) -> SessionRecord {
        let now = Date.now
        let record = SessionRecord(mode: mode, source: source, createdAt: now, updatedAt: now)
        try? fm.createDirectory(at: directory(for: record.id), withIntermediateDirectories: true)
        sessions.insert(record, at: 0)
        try? db?.insertSession(record)
        mirror(record.id)
        return record
    }

    @discardableResult
    func addTake(sessionID: UUID, audioFileName: String) -> TakeRecord? {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return nil }
        let take = TakeRecord(audioFileName: audioFileName)
        let ordinal = sessions[idx].takes.count
        sessions[idx].takes.append(take)
        sessions[idx].updatedAt = .now
        try? db?.insertTake(take, sessionID: sessionID, ordinal: ordinal)
        try? db?.touchSession(sessionID, updatedAt: sessions[idx].updatedAt)
        mirror(sessionID)
        return take
    }

    func updateTake(sessionID: UUID, takeID: UUID, _ mutate: (inout TakeRecord) -> Void) {
        guard let sIdx = sessions.firstIndex(where: { $0.id == sessionID }),
              let tIdx = sessions[sIdx].takes.firstIndex(where: { $0.id == takeID }) else { return }

        let before = sessions[sIdx].takes[tIdx]
        mutate(&sessions[sIdx].takes[tIdx])
        let after = sessions[sIdx].takes[tIdx]
        sessions[sIdx].updatedAt = .now

        let segmentsChanged = before.segments != after.segments
        try? db?.saveTake(after, sessionID: sessionID, ordinal: tIdx, segmentsChanged: segmentsChanged)
        try? db?.touchSession(sessionID, updatedAt: sessions[sIdx].updatedAt)

        // JSON 备份镜像只在**结构性**变化时同步写（状态阶段切换、task_id 变化）——
        // 而不是每次进度/partial tick 都写整份 JSON。`.done` 落定时状态阶段变化会触发一次镜像，
        // 那时 segments 已是最终结果，备份即完整。进度/partial 只落 SQLite（主存储）。
        if statusPhase(before.status) != statusPhase(after.status) || before.offlineTaskID != after.offlineTaskID {
            mirror(sessionID)
        }
    }

    /// 重命名会话（用户自定义名）。传入的名字会去掉首尾空白；结果为空视为**清除**自定义名，
    /// title 回落到来源名（进程名 / 导入文件名）。不 bump updatedAt——重命名不改变历史排序。
    func rename(sessionID: UUID, to newName: String) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let customName: String? = trimmed.isEmpty ? nil : trimmed
        guard sessions[idx].customName != customName else { return }
        sessions[idx].customName = customName
        try? db?.renameSession(sessionID, name: customName)
        mirror(sessionID)
    }

    /// 实时录制途中把当前草稿字幕/时长写进**内存记录**驱动详情页实时刷新——刻意**不落 SQLite、
    /// 不 bump updatedAt、不写 JSON 镜像**：录制中的 take 崩溃即弃（音频 PCM 也只在内存里，loadAll
    /// 会把中断的 .recording 标失败），无需持久化；停止时才由 finalize 走 updateTake 落盘为权威结果。
    /// 每 tick 都是新算出的 segments（全新 UUID），这里按下标复用旧 id，避免 SwiftUI 认不出是同一条、
    /// 每 tick 整列表重绘（与 SessionRecord.globalSegments 保留 seg.id 的动机一致）。
    func setLiveDraft(sessionID: UUID, takeID: UUID, segments: [TranscriptSegment], duration: TimeInterval) {
        guard let sIdx = sessions.firstIndex(where: { $0.id == sessionID }),
              let tIdx = sessions[sIdx].takes.firstIndex(where: { $0.id == takeID }) else { return }
        let old = sessions[sIdx].takes[tIdx].segments
        let stabilized = segments.enumerated().map { i, seg in
            i < old.count
                ? TranscriptSegment(id: old[i].id, start: seg.start, end: seg.end, text: seg.text)
                : seg
        }
        sessions[sIdx].takes[tIdx].segments = stabilized
        sessions[sIdx].takes[tIdx].duration = duration
    }

    func session(_ id: UUID) -> SessionRecord? {
        sessions.first { $0.id == id }
    }

    /// 详情用：从 SQLite 按需把该会话的 segments 读回内存记录（列表/启动不会加载 segments）。
    /// 只填充内存里 segments 仍为空的 take——正在转写的 take 其 partial 结果已在内存里，不覆盖。
    ///
    /// 读库 + JSON 解码 + 每句 strip 挪到**后台线程**（`Task.detached`），解码完再回主线程按需
    /// 填充——打开会话时不再同步阻塞 UI（解码耗时随录音时长增长，长录音更明显）。`@MainActor`
    /// 保证 await 前后对 `sessions`/`hydratedSessionIDs` 的读写都在主线程，与 @Observable 语义一致。
    @MainActor
    func hydrate(_ id: UUID) async {
        guard !hydratedSessionIDs.contains(id), let db,
              sessions.contains(where: { $0.id == id }) else { return }
        let map = await Task.detached(priority: .userInitiated) {
            try? db.segments(forSession: id)
        }.value
        guard let map else { return }   // 读库失败：不标记 hydrated，下次打开再试
        // await 期间 sessions 可能已变（新建会话插到 index 0 会挪动其它项），重新定位。
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        for j in sessions[idx].takes.indices where sessions[idx].takes[j].segments.isEmpty {
            if let segs = map[sessions[idx].takes[j].id], !segs.isEmpty {
                sessions[idx].takes[j].segments = segs
            }
        }
        hydratedSessionIDs.insert(id)
    }

    /// loadAll 之后，有多少个 take 是因为上次异常退出被标成中断（而非其他原因失败）——
    /// 用于启动时决定要不要自动/提示恢复。
    var interruptedTakeCount: Int {
        sessions.reduce(0) { $0 + $1.takes.filter(\.wasInterruptedByAppExit).count }
    }

    func delete(sessionID: UUID) {
        sessions.removeAll { $0.id == sessionID }
        hydratedSessionIDs.remove(sessionID)
        try? db?.deleteSession(sessionID)
        try? fm.removeItem(at: directory(for: sessionID))
    }

    // MARK: - JSON ↔ SQLite 对账

    /// 每次 loadAll 前跟磁盘对一次账：把 `Sessions/<id>/session.json` 里**还没进 SQLite** 的会话
    /// 自动补录（老版本升级、备份还原、手动放回目录等都能被拾起）。
    ///
    /// 开销很小、不影响启动速度：只列目录 + 查一次库里已有的 id 集合，**已入库的会话直接按目录名
    /// 跳过、不解码它的 JSON**；只有确实缺失的孤儿 JSON 才会被解码并写入。
    private func reconcileOrphanJSON() {
        guard let db else { return }
        let existing = (try? db.existingSessionIDs()) ?? []
        let dirs = (try? fm.contentsOfDirectory(at: sessionsRoot, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for dir in dirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            let name = dir.lastPathComponent
            // 目录名不是 UUID（比如 sessions.sqlite 的兄弟文件目录）或已经在库里 → 跳过，不解码。
            guard UUID(uuidString: name) != nil, !existing.contains(name) else { continue }
            let jsonURL = dir.appendingPathComponent(Self.sessionFileName)
            guard let data = try? Data(contentsOf: jsonURL),
                  let record = try? JSONDecoder.audioCap.decode(SessionRecord.self, from: data) else { continue }
            do {
                try db.importIfAbsent(record)
                logger.info("Backfilling from JSON a session missing from the DB: \(record.id, privacy: .public)")
            } catch {
                logger.error("Failed to backfill session \(name, privacy: .public): \(error, privacy: .public)")
            }
        }
    }

    // MARK: - JSON 备份镜像

    /// 从 SQLite（主存储，权威）读回该会话的完整记录，写成 `session.json` 备份镜像。
    /// 同步执行但只在结构性变化时调用（见 updateTake），不在进度热路径上。
    private func mirror(_ id: UUID) {
        guard let record = try? db?.fullSession(id),
              let data = try? JSONEncoder.audioCap.encode(record) else { return }
        do {
            try fm.createDirectory(at: directory(for: id), withIntermediateDirectories: true)
            try data.write(to: directory(for: id).appendingPathComponent(Self.sessionFileName), options: .atomic)
        } catch {
            logger.error("Failed to write session.json backup mirror \(id, privacy: .public): \(error, privacy: .public)")
        }
    }

    /// TakeStatus 的「阶段」判别（忽略关联值）：用于判断是否发生了结构性状态切换。
    private func statusPhase(_ status: TakeStatus) -> Int {
        switch status {
        case .recording: 0
        case .queued: 1
        case .extracting: 2
        case .uploading: 3
        case .transcribing: 4
        case .done: 5
        case .failed: 6
        }
    }
}

extension JSONEncoder {
    // .iso8601 默认不带小数秒，同一秒内建的多个 session/take（很常见：一次录制里连续
    // Start/Stop）落盘再读回后会时间戳撞在一起，排序就乱了。用 since1970 的 Double 保留完整精度。
    static let audioCap: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }()
}

extension JSONDecoder {
    static let audioCap: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()
}
