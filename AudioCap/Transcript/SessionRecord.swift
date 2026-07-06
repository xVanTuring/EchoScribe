import Foundation

/// 一个 session 的来源：现场采集运行中的 App，或导入的音视频文件。
enum SourceKind: Codable, Hashable {
    case liveCapture(processName: String)
    case importedFile(originalName: String)

    var title: String {
        switch self {
        case .liveCapture(let processName): processName
        case .importedFile(let originalName): originalName
        }
    }
}

/// 单个 take（一次 Start→Stop 录制，或一次文件导入）的转写状态。
enum TakeStatus: Codable, Hashable {
    case recording
    /// 离线：已入队，等待空闲的并发额度（可在设置里配置同时跑几个，默认 1）。
    case queued
    /// 离线：整段音频正在上传（fraction 0.0~1.0）。上传完拿到 task_id 后转入 .transcribing。
    case uploading(fraction: Double)
    case transcribing(done: Int, total: Int)
    case done
    case failed(message: String)
}

/// 一次 Start→Stop 录制 / 一次文件导入，对应磁盘上一份单独的音频文件。
struct TakeRecord: Codable, Identifiable, Hashable {
    let id: UUID
    var audioFileName: String   // session 目录内的相对文件名
    var duration: TimeInterval
    var segments: [TranscriptSegment]   // 相对本 take 起点的时间
    var status: TakeStatus
    /// 离线异步任务 id：提交后立刻持久化，App 重启 / 断网重连后据此续查同一个服务端任务
    /// （不必重新上传）。仅离线转写进行中有值，落定（done/failed）后清空。
    var offlineTaskID: String?

    init(id: UUID = UUID(), audioFileName: String, duration: TimeInterval = 0,
         segments: [TranscriptSegment] = [], status: TakeStatus = .recording,
         offlineTaskID: String? = nil) {
        self.id = id
        self.audioFileName = audioFileName
        self.duration = duration
        self.segments = segments
        self.status = status
        self.offlineTaskID = offlineTaskID
    }
}

/// 一次录制/处理的持久化会话：可以包含多个 take（同一屏幕内反复 Start/Stop 累加）。
struct SessionRecord: Codable, Identifiable, Hashable {
    let id: UUID
    var mode: TranscriptionMode
    var source: SourceKind
    var createdAt: Date
    var updatedAt: Date
    var takes: [TakeRecord]

    init(id: UUID = UUID(), mode: TranscriptionMode, source: SourceKind,
         createdAt: Date, updatedAt: Date, takes: [TakeRecord] = []) {
        self.id = id
        self.mode = mode
        self.source = source
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.takes = takes
    }

    var title: String { source.title }

    var totalDuration: TimeInterval { takes.reduce(0) { $0 + $1.duration } }

    /// 把每个 take 内部的相对时间轴，按 take 顺序累加前面 take 的时长，拼成整个 session 的全局时间轴。
    var globalSegments: [TranscriptSegment] {
        var cumulative: TimeInterval = 0
        var result: [TranscriptSegment] = []
        for take in takes {
            for seg in take.segments {
                result.append(TranscriptSegment(start: cumulative + seg.start, end: cumulative + seg.end, text: seg.text))
            }
            cumulative += take.duration
        }
        return result
    }

    /// 会话整体状态：任一 take 失败则失败；有 take 还在录制/转写中则进行中；否则完成。
    var overallStatus: TakeStatus {
        if let failed = takes.first(where: { if case .failed = $0.status { true } else { false } }) {
            return failed.status
        }
        if let inProgress = takes.first(where: {
            switch $0.status {
            case .recording, .queued, .uploading, .transcribing: true
            default: false
            }
        }) {
            return inProgress.status
        }
        return .done
    }

    /// 会话整体上传/转写进度（0~1），供顶部工具栏的进度条使用；不在这两个阶段、
    /// 或转写总量还未知（total == 0）时为 nil（不显示）。
    var overallProgressFraction: Double? {
        switch overallStatus {
        case .uploading(let fraction): fraction
        case .transcribing(let done, let total) where total > 0: Double(done) / Double(total)
        default: nil
        }
    }
}
