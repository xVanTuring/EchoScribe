import Foundation

/// 侧栏里的一层分组（文件夹）。会话通过 `SessionRecord.groupID` 归入某个分组；
/// 分组只有名字，不嵌套（需求：一层即可）。id 稳定、createdAt 决定分组之间的显示顺序。
struct SessionGroup: Codable, Identifiable, Hashable {
    let id: UUID
    var name: String
    var createdAt: Date

    init(id: UUID = UUID(), name: String, createdAt: Date) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
    }
}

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
    /// 离线：已经拿到并发额度，正在从原始音频文件解码提取 16kHz 单声道 PCM
    /// （导入文件 / 重试 / 离线重转都要走这步，大文件可能耗时几秒）——跟 .queued
    /// 的区别是这一步已经在真正处理，不是干等额度。
    case extracting
    /// 离线：整段音频正在上传（fraction 0.0~1.0）。上传完拿到 task_id 后转入 .transcribing。
    case uploading(fraction: Double)
    case transcribing(done: Int, total: Int)
    case done
    case failed(message: String)

    /// SessionStore.loadAll 把上次异常退出时卡住的 take 标成 .failed 时用的两条固定文案。
    /// 单独抽出来是因为「中断可自动重跑」需要跟其他原因的失败（网络错误、服务端拒绝等）区分开，
    /// 而 TakeStatus 本身没有为这个区分单开一个 case（不想再牵一遍两处穷举 switch，见
    /// SessionDetailView.takeRow / SessionListView.SessionRow.statusBadge）。
    static let recordingInterruptedMessage = String(localized: "Recording was interrupted, please try again")
    static let transcriptionInterruptedMessage = String(localized: "Transcription was interrupted, please try again")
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

    /// 上次异常退出时被 loadAll 标成中断（而非真正的转写/网络失败），audio 已经在磁盘上
    /// 完好或部分完好，可以直接用 TakeTranscriptionRunner.retry 重新提交，不需要用户判断。
    var wasInterruptedByAppExit: Bool {
        if case .failed(let message) = status {
            return message == TakeStatus.recordingInterruptedMessage || message == TakeStatus.transcriptionInterruptedMessage
        }
        return false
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
    /// 用户手动重命名的会话名。为 nil（未重命名）时 title 回落到来源名（进程名 / 导入文件名）。
    /// 可选属性：老版本 session.json 缺这个键也能正常解码（decodeIfPresent → nil）。
    var customName: String?
    /// 所属分组的 id；nil = 未分组（侧栏顶部平铺）。分组本身存在 `SessionStore.groups`。
    /// 同样是可选属性，老 session.json 缺键解码为 nil（未分组）。
    var groupID: UUID?

    init(id: UUID = UUID(), mode: TranscriptionMode, source: SourceKind,
         createdAt: Date, updatedAt: Date, takes: [TakeRecord] = [],
         customName: String? = nil, groupID: UUID? = nil) {
        self.id = id
        self.mode = mode
        self.source = source
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.takes = takes
        self.customName = customName
        self.groupID = groupID
    }

    var title: String { customName ?? source.title }

    var totalDuration: TimeInterval { takes.reduce(0) { $0 + $1.duration } }

    /// 把每个 take 内部的相对时间轴，按 take 顺序累加前面 take 的时长，拼成整个 session 的全局时间轴。
    var globalSegments: [TranscriptSegment] {
        var cumulative: TimeInterval = 0
        var result: [TranscriptSegment] = []
        for take in takes {
            for seg in take.segments {
                // 沿用原 segment 的 id：globalSegments 会在详情页 body 里被反复求值，
                // 每次新生成 UUID 会让 SwiftUI 认不出是同一条、整列表重绘卡顿。
                result.append(TranscriptSegment(id: seg.id, start: cumulative + seg.start, end: cumulative + seg.end, text: seg.text))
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
            case .recording, .queued, .extracting, .uploading, .transcribing: true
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
