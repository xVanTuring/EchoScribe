import Foundation
import GRDB
import OSLog

/// SQLite（GRDB）持久层：**主存储**，负责快速的列表加载与按需查询。
///
/// 设计要点（配合 `SessionStore`）：
///  - `session` / `take` 两张表只存**轻量元数据**（状态、时长、task_id、音频文件名等），
///    列表和启动 `loadAll` 只读这两张表——**不碰 segments**，所以再多历史也不卡。
///  - 每个 take 的 `segments`（词/句级时间戳，数据大头）单独存 `takeSegments` 表的一个 blob，
///    只有打开某个会话详情时才按需读回（`fullSession` / `segments(forSession:)`）。
///  - 每个 `session.json` 仍作为**备份镜像**由 `SessionStore` 写盘（可读、可导出、可重建 DB）。
///
/// 老版本（纯 JSON）升级上来的数据由一次性 migration（`importLegacyJSON`）扫 `Sessions/*/session.json`
/// 导入本库；migration 被 GRDB 记录，只跑一次。
/// `@unchecked Sendable`：唯一的实例存储是 `dbQueue`（GRDB `DatabaseQueue`，内部串行化、
/// 设计上就允许跨线程并发访问）和 `logger`（Sendable），都是 `let`。这样 `hydrate` 才能把
/// 读库+解码丢到后台线程执行，不阻塞主线程。
final class SessionDatabase: @unchecked Sendable {

    private let dbQueue: DatabaseQueue
    private let logger = Logger(subsystem: kAppSubsystem, category: "SessionDatabase")

    /// segments / TakeStatus / SourceKind 存进列时用的 JSON 编解码（都不含 Date，用普通 coder）。
    private static let jsonEncoder = JSONEncoder()
    private static let jsonDecoder = JSONDecoder()

    /// - Parameter fileURL: SQLite 文件路径（父目录需已存在）。
    init(fileURL: URL) throws {
        self.dbQueue = try DatabaseQueue(path: fileURL.path)
        try migrator.migrate(dbQueue)
    }

    // MARK: - Schema / migration

    private var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()

        m.registerMigration("v1_schema") { db in
            try db.create(table: "session") { t in
                t.primaryKey("id", .text)
                t.column("mode", .text).notNull()          // TranscriptionMode.rawValue
                t.column("source", .text).notNull()        // SourceKind 的 JSON
                t.column("createdAt", .double).notNull()   // timeIntervalSince1970
                t.column("updatedAt", .double).notNull().indexed()
            }
            try db.create(table: "take") { t in
                t.primaryKey("id", .text)
                t.column("sessionId", .text).notNull()
                    .references("session", onDelete: .cascade)
                t.column("ordinal", .integer).notNull()    // take 在 session 内的顺序
                t.column("audioFileName", .text).notNull()
                t.column("duration", .double).notNull()
                t.column("status", .text).notNull()        // TakeStatus 的 JSON
                t.column("offlineTaskId", .text)
            }
            try db.create(indexOn: "take", columns: ["sessionId"])
            try db.create(table: "takeSegments") { t in
                t.primaryKey("takeId", .text)
                    .references("take", onDelete: .cascade)
                t.column("data", .blob).notNull()          // [TranscriptSegment] 的 JSON
            }
        }

        // 用户可手动重命名会话；空列（NULL）表示未重命名、title 回落到来源名。
        m.registerMigration("v2_add_name") { db in
            try db.alter(table: "session") { t in
                t.add(column: "name", .text)
            }
        }

        // 侧栏一层分组：sessionGroup 表存分组本身，session.groupId 指向所属分组
        // （NULL = 未分组）。删除分组时把成员会话的 groupId 置空（不级联删会话）。
        m.registerMigration("v3_add_groups") { db in
            try db.create(table: "sessionGroup") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("createdAt", .double).notNull()
            }
            try db.alter(table: "session") { t in
                t.add(column: "groupId", .text)
                    .references("sessionGroup", onDelete: .setNull)
            }
        }

        return m
    }

    // MARK: - 读

    /// 列表 / 启动用：所有会话按 updatedAt 倒序，takes 只带元数据（segments 为空）。不读 blob。
    func loadLightSessions() throws -> [SessionRecord] {
        try dbQueue.read { db in
            let sessionRows = try SessionRow
                .order(Column("updatedAt").desc)
                .fetchAll(db)
            return try sessionRows.map { s in
                let takeRows = try TakeRow
                    .filter(Column("sessionId") == s.id)
                    .order(Column("ordinal"))
                    .fetchAll(db)
                return Self.record(from: s, takes: takeRows.map(Self.lightTake(from:)))
            }
        }
    }

    /// 详情用：单个会话的完整记录（含 segments）。
    func fullSession(_ id: UUID) throws -> SessionRecord? {
        try dbQueue.read { db in
            guard let s = try SessionRow.fetchOne(db, key: id.uuidString) else { return nil }
            let takeRows = try TakeRow
                .filter(Column("sessionId") == s.id)
                .order(Column("ordinal"))
                .fetchAll(db)
            let takes = try takeRows.map { t -> TakeRecord in
                let blob = try SegmentsRow.fetchOne(db, key: t.id)?.data
                return Self.fullTake(from: t, segments: Self.decodeSegments(blob))
            }
            return Self.record(from: s, takes: takes)
        }
    }

    /// 某会话每个 take 的 segments（hydrate 用），key 为 takeID。
    func segments(forSession id: UUID) throws -> [UUID: [TranscriptSegment]] {
        try dbQueue.read { db in
            let takeIDs = try String.fetchAll(
                db, sql: "SELECT id FROM take WHERE sessionId = ?", arguments: [id.uuidString])
            var result: [UUID: [TranscriptSegment]] = [:]
            for tid in takeIDs {
                guard let uuid = UUID(uuidString: tid) else { continue }
                let blob = try SegmentsRow.fetchOne(db, key: tid)?.data
                result[uuid] = Self.decodeSegments(blob)
            }
            return result
        }
    }

    /// 库里已有的 session id（字符串形式）。用于 loadAll 时跟磁盘上的 `Sessions/<id>/`
    /// 目录对账，把还没进库的会话（老版本升级、备份还原、手动放回等）自动补录。
    func existingSessionIDs() throws -> Set<String> {
        try dbQueue.read { db in
            Set(try String.fetchAll(db, sql: "SELECT id FROM session"))
        }
    }

    // MARK: - 分组读写

    /// 所有分组，按 createdAt 升序（分组之间的显示顺序稳定，新建的排在后面）。
    func loadGroups() throws -> [SessionGroup] {
        try dbQueue.read { db in
            try GroupRow.order(Column("createdAt")).fetchAll(db).map(Self.group(from:))
        }
    }

    func insertGroup(_ group: SessionGroup) throws {
        try dbQueue.write { db in try Self.groupRow(from: group).insert(db) }
    }

    /// 补录一个还不在库里的分组（从 groups.json 备份镜像重建 DB 时用）。已存在则跳过。
    func importGroupIfAbsent(_ group: SessionGroup) throws {
        try dbQueue.write { db in
            guard try GroupRow.fetchOne(db, key: group.id.uuidString) == nil else { return }
            try Self.groupRow(from: group).insert(db)
        }
    }

    func renameGroup(_ id: UUID, name: String) throws {
        try dbQueue.write { db in
            try db.execute(sql: "UPDATE sessionGroup SET name = ? WHERE id = ?",
                           arguments: [name, id.uuidString])
        }
    }

    /// 删除分组：成员会话的 groupId 由外键 `onDelete: .setNull` 自动置空（会话本身保留）。
    func deleteGroup(_ id: UUID) throws {
        _ = try dbQueue.write { db in try GroupRow.deleteOne(db, key: id.uuidString) }
    }

    /// 把会话归入分组（groupID 为 nil 则移出分组）。不动 updatedAt——移动分组不改历史排序。
    func setSessionGroup(_ sessionID: UUID, groupID: UUID?) throws {
        try dbQueue.write { db in
            try db.execute(sql: "UPDATE session SET groupId = ? WHERE id = ?",
                           arguments: [groupID?.uuidString, sessionID.uuidString])
        }
    }

    // MARK: - 写

    func insertSession(_ record: SessionRecord) throws {
        try dbQueue.write { db in try Self.sessionRow(from: record).insert(db) }
    }

    /// 整条会话（含 takes 与 segments）补录进库；库里已有同 id 则跳过（幂等）。
    func importIfAbsent(_ record: SessionRecord) throws {
        try dbQueue.write { db in try Self.insert(record, into: db) }
    }

    func insertTake(_ take: TakeRecord, sessionID: UUID, ordinal: Int) throws {
        try dbQueue.write { db in
            try Self.takeRow(from: take, sessionID: sessionID, ordinal: ordinal).insert(db)
            if !take.segments.isEmpty {
                try SegmentsRow(takeId: take.id.uuidString, data: Self.encodeSegments(take.segments)).insert(db)
            }
        }
    }

    /// upsert 一个 take 的元数据；`segmentsChanged` 时一并 upsert 它的 segments blob。
    func saveTake(_ take: TakeRecord, sessionID: UUID, ordinal: Int, segmentsChanged: Bool) throws {
        try dbQueue.write { db in
            try Self.takeRow(from: take, sessionID: sessionID, ordinal: ordinal)
                .save(db)          // insert or update on TEXT primary key
            if segmentsChanged {
                try SegmentsRow(takeId: take.id.uuidString, data: Self.encodeSegments(take.segments)).save(db)
            }
        }
    }

    func touchSession(_ id: UUID, updatedAt: Date) throws {
        try dbQueue.write { db in
            try db.execute(sql: "UPDATE session SET updatedAt = ? WHERE id = ?",
                           arguments: [updatedAt.timeIntervalSince1970, id.uuidString])
        }
    }

    /// 只改会话名（不动 updatedAt，重命名不应把会话顶到列表最前）。name 为 nil 清除自定义名。
    func renameSession(_ id: UUID, name: String?) throws {
        try dbQueue.write { db in
            try db.execute(sql: "UPDATE session SET name = ? WHERE id = ?",
                           arguments: [name, id.uuidString])
        }
    }

    func deleteSession(_ id: UUID) throws {
        _ = try dbQueue.write { db in try SessionRow.deleteOne(db, key: id.uuidString) }
    }

    // MARK: - 行类型（GRDB 记录）

    private struct SessionRow: Codable, FetchableRecord, PersistableRecord {
        static let databaseTableName = "session"
        var id: String
        var mode: String
        var source: String
        var createdAt: Double
        var updatedAt: Double
        var name: String?      // 用户自定义会话名；NULL = 未重命名
        var groupId: String?   // 所属分组 id；NULL = 未分组
    }

    private struct GroupRow: Codable, FetchableRecord, PersistableRecord {
        static let databaseTableName = "sessionGroup"
        var id: String
        var name: String
        var createdAt: Double
    }

    private struct TakeRow: Codable, FetchableRecord, PersistableRecord {
        static let databaseTableName = "take"
        var id: String
        var sessionId: String
        var ordinal: Int
        var audioFileName: String
        var duration: Double
        var status: String
        var offlineTaskId: String?
    }

    private struct SegmentsRow: Codable, FetchableRecord, PersistableRecord {
        static let databaseTableName = "takeSegments"
        var takeId: String
        var data: Data
    }

    // MARK: - domain ⇄ row 映射

    private static func sessionRow(from r: SessionRecord) -> SessionRow {
        SessionRow(
            id: r.id.uuidString,
            mode: r.mode.rawValue,
            source: encodeJSON(r.source),
            createdAt: r.createdAt.timeIntervalSince1970,
            updatedAt: r.updatedAt.timeIntervalSince1970,
            name: r.customName,
            groupId: r.groupID?.uuidString
        )
    }

    private static func groupRow(from g: SessionGroup) -> GroupRow {
        GroupRow(id: g.id.uuidString, name: g.name, createdAt: g.createdAt.timeIntervalSince1970)
    }

    private static func group(from r: GroupRow) -> SessionGroup {
        SessionGroup(
            id: UUID(uuidString: r.id) ?? UUID(),
            name: r.name,
            createdAt: Date(timeIntervalSince1970: r.createdAt)
        )
    }

    private static func takeRow(from t: TakeRecord, sessionID: UUID, ordinal: Int) -> TakeRow {
        TakeRow(
            id: t.id.uuidString,
            sessionId: sessionID.uuidString,
            ordinal: ordinal,
            audioFileName: t.audioFileName,
            duration: t.duration,
            status: encodeJSON(t.status),
            offlineTaskId: t.offlineTaskID
        )
    }

    private static func record(from s: SessionRow, takes: [TakeRecord]) -> SessionRecord {
        SessionRecord(
            id: UUID(uuidString: s.id) ?? UUID(),
            mode: TranscriptionMode(rawValue: s.mode) ?? .offline,
            source: decodeJSON(s.source) ?? .importedFile(originalName: ""),
            createdAt: Date(timeIntervalSince1970: s.createdAt),
            updatedAt: Date(timeIntervalSince1970: s.updatedAt),
            takes: takes,
            customName: s.name,
            groupID: s.groupId.flatMap(UUID.init(uuidString:))
        )
    }

    private static func lightTake(from t: TakeRow) -> TakeRecord {
        makeTake(from: t, segments: [])
    }

    private static func fullTake(from t: TakeRow, segments: [TranscriptSegment]) -> TakeRecord {
        makeTake(from: t, segments: segments)
    }

    private static func makeTake(from t: TakeRow, segments: [TranscriptSegment]) -> TakeRecord {
        TakeRecord(
            id: UUID(uuidString: t.id) ?? UUID(),
            audioFileName: t.audioFileName,
            duration: t.duration,
            segments: segments,
            status: (decodeJSON(t.status) as TakeStatus?) ?? .failed(message: ""),
            offlineTaskID: t.offlineTaskId
        )
    }

    /// 导入/迁移：整条会话（含 takes 与 segments）写入。已存在则跳过（幂等）。
    private static func insert(_ record: SessionRecord, into db: Database) throws {
        guard try SessionRow.fetchOne(db, key: record.id.uuidString) == nil else { return }
        try sessionRow(from: record).insert(db)
        for (ordinal, take) in record.takes.enumerated() {
            try takeRow(from: take, sessionID: record.id, ordinal: ordinal).insert(db)
            if !take.segments.isEmpty {
                try SegmentsRow(takeId: take.id.uuidString, data: encodeSegments(take.segments)).insert(db)
            }
        }
    }

    // MARK: - JSON helpers

    private static func encodeJSON<T: Encodable>(_ value: T) -> String {
        (try? jsonEncoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    private static func decodeJSON<T: Decodable>(_ string: String) -> T? {
        guard let data = string.data(using: .utf8) else { return nil }
        return try? jsonDecoder.decode(T.self, from: data)
    }

    private static func encodeSegments(_ segments: [TranscriptSegment]) -> Data {
        (try? jsonEncoder.encode(segments)) ?? Data("[]".utf8)
    }

    /// 读回 segments 时顺手清理服务端 prompt 泄漏（`language <Lang><asr_text>`）——
    /// 老数据可能带着落盘，读出来统一 strip 一遍。
    private static func decodeSegments(_ blob: Data?) -> [TranscriptSegment] {
        guard let blob, var segs = try? jsonDecoder.decode([TranscriptSegment].self, from: blob) else { return [] }
        for i in segs.indices {
            segs[i].text = segs[i].text.strippingASRPromptLeak()
        }
        return segs
    }
}
