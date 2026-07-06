import Foundation
import OSLog

/// 所有 session 的持久化存储与内存态唯一真相来源。磁盘布局：
///   ~/Library/Application Support/AudioCap/Sessions/<session-id>/session.json
///   ~/Library/Application Support/AudioCap/Sessions/<session-id>/<take-audio-file>
/// 方法均假定在主线程调用；后台代码通过 DispatchQueue.main.async 回调进来
/// （跟仓库里 onMain(_:) 的惯例保持一致）。
@Observable
final class SessionStore {

    private(set) var sessions: [SessionRecord] = []

    private let logger = Logger(subsystem: kAppSubsystem, category: "SessionStore")
    private let fm = FileManager.default
    let sessionsRoot: URL

    private static let sessionFileName = "session.json"

    /// root 为 nil 时用真实的 Application Support 目录；测试传一个临时目录进来，
    /// 不碰用户真实数据。
    init(root: URL? = nil) {
        self.sessionsRoot = root ?? URL.applicationSupport.appendingPathComponent("Sessions", isDirectory: true)
    }

    func directory(for sessionID: UUID) -> URL {
        sessionsRoot.appendingPathComponent(sessionID.uuidString, isDirectory: true)
    }

    func audioURL(sessionID: UUID, take: TakeRecord) -> URL {
        directory(for: sessionID).appendingPathComponent(take.audioFileName)
    }

    // MARK: - 加载

    func loadAll() {
        var loaded: [SessionRecord] = []
        let dirs = (try? fm.contentsOfDirectory(at: sessionsRoot, includingPropertiesForKeys: nil)) ?? []

        for dir in dirs {
            let jsonURL = dir.appendingPathComponent(Self.sessionFileName)
            guard let data = try? Data(contentsOf: jsonURL),
                  var record = try? JSONDecoder.audioCap.decode(SessionRecord.self, from: data) else { continue }

            // 上次异常退出可能把某个 take 卡在进行中。区分能不能重连：
            //   .transcribing 且存了 offlineTaskID → 服务端任务多半还在跑，保留原状，
            //     交给 TakeTranscriptionRunner.resumeInterrupted 续查同一个任务（断线重连）；
            //   其余进行中态（.recording / .uploading / 没存 id 的 .transcribing）→ 无从重连，
            //     标记失败等重试（上传中断只能重传，录制中断音频可能不完整）。
            var mutated = false
            for i in record.takes.indices {
                switch record.takes[i].status {
                case .transcribing where (record.takes[i].offlineTaskID?.isEmpty == false):
                    break
                case .recording:
                    record.takes[i].status = .failed(message: String(localized: "录制中断，请重试"))
                    mutated = true
                case .queued, .uploading, .transcribing:
                    record.takes[i].status = .failed(message: String(localized: "转写中断，请重试"))
                    mutated = true
                default:
                    break
                }
            }

            // 曾经把服务端 prompt 泄漏（`language <Lang><asr_text>`）原样存过盘，这里补一次清理
            for i in record.takes.indices {
                for j in record.takes[i].segments.indices {
                    let cleaned = record.takes[i].segments[j].text.strippingASRPromptLeak()
                    if cleaned != record.takes[i].segments[j].text {
                        record.takes[i].segments[j].text = cleaned
                        mutated = true
                    }
                }
            }

            if mutated { try? write(record) }

            loaded.append(record)
        }

        sessions = loaded.sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: - CRUD

    @discardableResult
    func create(mode: TranscriptionMode, source: SourceKind) -> SessionRecord {
        let now = Date.now
        let record = SessionRecord(mode: mode, source: source, createdAt: now, updatedAt: now)
        try? fm.createDirectory(at: directory(for: record.id), withIntermediateDirectories: true)
        sessions.insert(record, at: 0)
        try? write(record)
        return record
    }

    @discardableResult
    func addTake(sessionID: UUID, audioFileName: String) -> TakeRecord? {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return nil }
        let take = TakeRecord(audioFileName: audioFileName)
        sessions[idx].takes.append(take)
        sessions[idx].updatedAt = .now
        persist(sessions[idx])
        return take
    }

    func updateTake(sessionID: UUID, takeID: UUID, _ mutate: (inout TakeRecord) -> Void) {
        guard let sIdx = sessions.firstIndex(where: { $0.id == sessionID }),
              let tIdx = sessions[sIdx].takes.firstIndex(where: { $0.id == takeID }) else { return }
        mutate(&sessions[sIdx].takes[tIdx])
        sessions[sIdx].updatedAt = .now
        persist(sessions[sIdx])
    }

    func session(_ id: UUID) -> SessionRecord? {
        sessions.first { $0.id == id }
    }

    func delete(sessionID: UUID) {
        sessions.removeAll { $0.id == sessionID }
        try? fm.removeItem(at: directory(for: sessionID))
    }

    // MARK: - 落盘

    private func persist(_ record: SessionRecord) {
        do {
            try write(record)
        } catch {
            logger.error("Failed to persist session \(record.id, privacy: .public): \(error, privacy: .public)")
        }
    }

    private func write(_ record: SessionRecord) throws {
        try fm.createDirectory(at: directory(for: record.id), withIntermediateDirectories: true)
        let data = try JSONEncoder.audioCap.encode(record)
        try data.write(to: directory(for: record.id).appendingPathComponent(Self.sessionFileName), options: .atomic)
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
