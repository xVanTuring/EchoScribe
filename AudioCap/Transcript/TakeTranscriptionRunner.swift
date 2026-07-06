import Foundation
import OSLog

/// 驱动"给一个 take 跑离线转写并把结果写回 SessionStore"的唯一入口。
/// 录音刚结束、导入文件、拖入文件、详情页重试——都走这里，进度/结果/失败只有一套写入逻辑。
///
/// 并发调度：所有新发起的离线任务先入队（`.queued`），按 `maxConcurrent`（可在设置里配置，
/// 默认 1）取出执行；一个跑完再放下一个。拖入多个文件时就按这个额度并发。断线重连的续查
/// （`resumeInterrupted`）只是轮询已提交的服务端任务、不重新上传，不占并发额度、不排队。
@Observable
final class TakeTranscriptionRunner {

    private let logger = Logger(subsystem: kAppSubsystem, category: "TakeTranscriptionRunner")
    /// 测试注入的固定后端；正常运行为 nil，改由 `backend` 按当前 config.engine 现选。
    private let injectedBackend: OfflineASRBackend?
    private let config: ASRConfig?
    private let urlSession: URLSession

    /// 离线转写后端（API 格式适配层）；只依赖 OfflineASRBackend 抽象。按当前引擎（远程/本地）现选，
    /// 所以用户在设置里切换引擎后，下一个任务就用新引擎，无需重建 runner。
    private var backend: OfflineASRBackend {
        if let injectedBackend { return injectedBackend }
        guard let config else { return QwenASRBackend(config: ASRConfig(), session: urlSession) }
        switch config.engine {
        case .local:  return LocalASRBackend(config: config)
        case .remote: return QwenASRBackend(config: config, session: urlSession)
        }
    }

    // MARK: - 并发调度（全部只在主线程访问）

    /// 一个待执行/在执行的离线任务。`extract` 产出 (16k/mono PCM, 时长?)——录音结束场景直接返回
    /// 已有 PCM，导入/重试场景则从磁盘解码提取（这一步也算在并发额度内，避免同时解码多个大文件）。
    private struct Job {
        let id: Int
        let sessionID: UUID
        let takeID: UUID
        let store: SessionStore
        let extract: () async throws -> (pcm: Data, duration: TimeInterval?)
    }

    @ObservationIgnored private var maxConcurrent: Int
    @ObservationIgnored private var pending: [Job] = []
    @ObservationIgnored private var running: [Int: (takeID: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var nextJobID = 0
    /// 断线重连的续查任务（不占并发额度，另行跟踪）。
    @ObservationIgnored private var resumeTasks: [UUID: Task<Void, Never>] = [:]

    /// session 为 nil 时用真实网络配置；测试传一个装了 mock URLProtocol 的 session 进来，
    /// 不打真实的 ASR 服务。
    init(config: ASRConfig, session: URLSession? = nil) {
        self.maxConcurrent = max(1, config.offlineConcurrency)
        if let session {
            self.urlSession = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 300
            cfg.timeoutIntervalForResource = 600
            self.urlSession = URLSession(configuration: cfg)
        }
        self.config = config
        self.injectedBackend = nil
    }

    /// 测试注入用：直接给一个后端实现和并发数，不走真实网络。
    init(backend: OfflineASRBackend, concurrency: Int = 1) {
        self.injectedBackend = backend
        self.config = nil
        self.urlSession = URLSession(configuration: .default)
        self.maxConcurrent = max(1, concurrency)
    }

    /// 设置变更时更新并发额度（提高时立刻放行排队中的任务）。
    func updateConcurrency(_ n: Int) {
        onMain {
            self.maxConcurrent = max(1, n)
            self.pump()
        }
    }

    // MARK: - 对外入口（都最终汇到 submit）

    /// 开始（或重跑）某个 take 的离线转写。duration 为 nil 时保留 take 现有时长
    /// （重试场景：音频已经落盘过，时长不变，只是重新转写）。
    func run(sessionID: UUID, takeID: UUID, pcm: Data, duration: TimeInterval?, store: SessionStore) {
        submit(sessionID: sessionID, takeID: takeID, store: store) { (pcm, duration) }
    }

    /// 重试 / 离线重转：从磁盘读回这个 take 的音频文件，提取 16kHz 单声道再走离线转写。
    /// take 音频是原始质量文件（现场录制的 AAC、或导入的任意格式），统一用
    /// MediaFileTranscriber 解码提取，跟"导入文件"完全同一条路径（解码在并发额度内进行）。
    func retry(sessionID: UUID, take: TakeRecord, store: SessionStore) {
        let url = store.audioURL(sessionID: sessionID, take: take)
        submit(sessionID: sessionID, takeID: take.id, store: store) {
            let (pcm, duration) = try await MediaFileTranscriber.extractPCM16Mono16k(url: url)
            return (pcm, duration)
        }
    }

    /// 历史里"离线高精度重转"：整个 session 每个 take 重新读回音频、走离线接口重转，
    /// 用带真实时间戳的结果覆盖原来的（实时草稿）时间轴。
    func retranscribeOffline(sessionID: UUID, store: SessionStore) {
        guard let session = store.session(sessionID) else { return }
        for take in session.takes {
            retry(sessionID: sessionID, take: take, store: store)
        }
    }

    /// 导入一个视频/音频文件：新建 session 并立刻在列表里显示（`.queued`），把大文件的**拷贝**
    /// 挪到后台线程做——一次拖入多个大文件时不再把主线程占死、UI 卡住。拷完再入队按并发额度转写。
    /// 明显打不开的文件同步返回 nil（不留空 session）；成功返回新 session id（供 UI 选中）。
    @discardableResult
    func importFile(url: URL, store: SessionStore) -> UUID? {
        // 在 drop 的访问窗口内开启安全作用域，并持有到后台拷贝结束（跨 async 保住读权限）。
        let didAccess = url.startAccessingSecurityScopedResource()
        // 只看元数据、不拷数据的快速可达性检查：坏输入立即 nil，保持"拿不到就不建 session"的契约。
        guard (try? url.checkResourceIsReachable()) == true else {
            if didAccess { url.stopAccessingSecurityScopedResource() }
            return nil
        }

        let newSession = store.create(mode: .offline, source: .importedFile(originalName: url.lastPathComponent))
        let ext = url.pathExtension.isEmpty ? "dat" : url.pathExtension
        let destURL = store.directory(for: newSession.id).appendingPathComponent("source.\(ext)")

        guard let take = store.addTake(sessionID: newSession.id, audioFileName: destURL.lastPathComponent) else {
            if didAccess { url.stopAccessingSecurityScopedResource() }
            store.delete(sessionID: newSession.id)
            return nil
        }
        let sessionID = newSession.id
        let takeID = take.id
        store.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .queued }

        // 拷贝在后台做（不卡主线程）；拷完再回主线程入队转写。多个文件各自后台拷贝并行进行。
        Task.detached { [weak self, weak store] in
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
            guard let self else { return }
            do {
                try FileManager.default.copyItem(at: url, to: destURL)
            } catch {
                self.logger.error("Failed to copy the imported file: \(error, privacy: .public)")
                self.onMain { store?.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .failed(message: String(localized: "Unable to read this file")) } }
                return
            }
            self.onMain {
                guard let store else { return }
                self.submit(sessionID: sessionID, takeID: takeID, store: store) {
                    let (pcm, duration) = try await MediaFileTranscriber.extractPCM16Mono16k(url: destURL)
                    return (pcm, duration)
                }
            }
        }
        return sessionID
    }

    // MARK: - 队列调度

    /// 入队一个离线任务：立刻标记 `.queued`，等有空闲额度再 `pump` 出来执行。
    private func submit(
        sessionID: UUID, takeID: UUID, store: SessionStore,
        extract: @escaping () async throws -> (pcm: Data, duration: TimeInterval?)
    ) {
        cancelExisting(takeID: takeID)
        store.updateTake(sessionID: sessionID, takeID: takeID) {
            $0.offlineTaskID = nil       // 新一轮，清掉上一轮可能残留的 task_id
            $0.status = .queued
        }
        nextJobID += 1
        pending.append(Job(id: nextJobID, sessionID: sessionID, takeID: takeID, store: store, extract: extract))
        logger.info("take \(takeID, privacy: .public) queued (waiting \(self.pending.count), running \(self.running.count)/\(self.maxConcurrent))")
        pump()
    }

    /// 有空闲额度就从队首取任务开跑。
    private func pump() {
        while running.count < maxConcurrent, !pending.isEmpty {
            let job = pending.removeFirst()
            let task = Task { [weak self] in
                guard let self else { return }
                await self.performJob(job)
                self.onMain {
                    self.running[job.id] = nil
                    self.pump()
                }
            }
            running[job.id] = (job.takeID, task)
        }
    }

    /// 同一个 take 再次入队/被取消时，清掉它旧的队列项与在跑任务（含续查任务）。
    private func cancelExisting(takeID: UUID) {
        pending.removeAll { $0.takeID == takeID }
        for (_, r) in running where r.takeID == takeID { r.task.cancel() }
        resumeTasks[takeID]?.cancel()
        resumeTasks[takeID] = nil
    }

    /// 真正执行一个任务：提取 PCM → 上传 → 轮询，进度/部分结果/最终结果写回 store。
    private func performJob(_ job: Job) async {
        let store = job.store
        let sessionID = job.sessionID
        let takeID = job.takeID
        do {
            try Task.checkCancellation()
            onMain {
                store.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .extracting }
            }
            let (pcm, duration) = try await job.extract()
            try Task.checkCancellation()
            logger.info("take \(takeID, privacy: .public) starting offline transcription: \(pcm.count) PCM bytes")
            onMain {
                store.updateTake(sessionID: sessionID, takeID: takeID) {
                    if let duration { $0.duration = duration }
                    $0.status = .uploading(fraction: 0)
                }
            }

            let segments = try await TakeTranscription.run(
                pcm: pcm,
                backend: self.backend,
                onUpload: { fraction in
                    self.onMain {
                        store.updateTake(sessionID: sessionID, takeID: takeID) {
                            // 上传进度只在还处于「上传中」时写，避免迟到的回调覆盖已进入的转写态
                            if case .uploading = $0.status { $0.status = .uploading(fraction: fraction) }
                        }
                    }
                },
                onTaskID: { taskID2 in
                    self.logger.info("take \(takeID, privacy: .public) got task_id=\(taskID2, privacy: .public), persisted")
                    self.onMain {
                        store.updateTake(sessionID: sessionID, takeID: takeID) {
                            $0.offlineTaskID = taskID2
                            $0.status = .transcribing(done: 0, total: 0)
                        }
                    }
                },
                onPartial: { segs in
                    // 边转边把已识别的句子写回 take，详情页实时显示；只在转写中覆盖，别踩掉终态。
                    self.onMain {
                        store.updateTake(sessionID: sessionID, takeID: takeID) {
                            if case .transcribing = $0.status { $0.segments = segs }
                        }
                    }
                },
                onProgress: { done, total in
                    self.onMain {
                        store.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .transcribing(done: done, total: total) }
                    }
                }
            )
            try Task.checkCancellation()
            logger.info("take \(takeID, privacy: .public) transcription done: \(segments.count) segments")
            onMain {
                store.updateTake(sessionID: sessionID, takeID: takeID) {
                    $0.segments = segments
                    $0.status = .done
                    $0.offlineTaskID = nil
                }
            }
        } catch is CancellationError {
            logger.info("take \(takeID, privacy: .public) transcription cancelled / superseded by a new task")
        } catch {
            logger.error("take \(takeID, privacy: .public) transcription failed: \(error, privacy: .public)")
            onMain {
                store.updateTake(sessionID: sessionID, takeID: takeID) {
                    $0.status = .failed(message: error.localizedDescription)
                    $0.offlineTaskID = nil
                }
            }
        }
    }

    /// 把上次异常退出被 SessionStore.loadAll 标成中断（非其他原因失败）的 take 全部重新提交。
    /// 供设置里的「自动恢复」策略、或「提示后一键恢复」横幅的确认按钮调用。返回实际提交的数量。
    @discardableResult
    func retryAllInterrupted(store: SessionStore) -> Int {
        var count = 0
        for session in store.sessions {
            for take in session.takes where take.wasInterruptedByAppExit {
                retry(sessionID: session.id, take: take, store: store)
                count += 1
            }
        }
        return count
    }

    // MARK: - 断线重连（不占并发额度）

    /// App 启动（loadAll 之后）调用一次：把上次异常退出时卡在「转写中」且存了 task_id 的 take
    /// 续查回来——服务端那个异步任务多半还在跑，不必重新上传整段音频。
    func resumeInterrupted(store: SessionStore) {
        for session in store.sessions {
            for take in session.takes {
                guard case .transcribing = take.status,
                      let taskID = take.offlineTaskID, !taskID.isEmpty else { continue }
                logger.info("Resuming interrupted offline task: take \(take.id, privacy: .public) task_id=\(taskID, privacy: .public)")
                resumePolling(sessionID: session.id, takeID: take.id, taskID: taskID, duration: take.duration, store: store)
            }
        }
    }

    /// 续查一个已提交的服务端任务（不重新上传）。服务端已丢失该任务（404）时，自动回退到
    /// 从磁盘音频重新上传（retry，会重新入队）。
    private func resumePolling(sessionID: UUID, takeID: UUID, taskID: String, duration: TimeInterval, store: SessionStore) {
        resumeTasks[takeID]?.cancel()
        store.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .transcribing(done: 0, total: 0) }

        let task = Task { [weak self, weak store] in
            guard let self else { return }
            do {
                let segments = try await TakeTranscription.resume(
                    taskID: taskID,
                    duration: duration,
                    backend: self.backend,
                    onPartial: { segs in
                        self.onMain {
                            store?.updateTake(sessionID: sessionID, takeID: takeID) {
                                if case .transcribing = $0.status { $0.segments = segs }
                            }
                        }
                    },
                    onProgress: { done, total in
                        self.onMain {
                            store?.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .transcribing(done: done, total: total) }
                        }
                    }
                )
                if Task.isCancelled { return }
                self.logger.info("take \(takeID, privacy: .public) reconnected transcription done: \(segments.count) segments")
                self.onMain {
                    store?.updateTake(sessionID: sessionID, takeID: takeID) {
                        $0.segments = segments
                        $0.status = .done
                        $0.offlineTaskID = nil
                    }
                }
            } catch is OfflineTaskGone {
                // 服务端已经没这个任务了 → 从磁盘音频重新上传（重新入队）。
                self.logger.info("take \(takeID, privacy: .public) server task expired, re-uploading instead")
                self.onMain {
                    guard let store, let take = store.session(sessionID)?.takes.first(where: { $0.id == takeID }) else { return }
                    self.retry(sessionID: sessionID, take: take, store: store)
                }
                return  // 交接给 retry
            } catch is CancellationError {
                return
            } catch {
                self.logger.error("take \(takeID, privacy: .public) reconnected transcription failed: \(error, privacy: .public)")
                self.onMain {
                    store?.updateTake(sessionID: sessionID, takeID: takeID) {
                        $0.status = .failed(message: error.localizedDescription)
                        $0.offlineTaskID = nil
                    }
                }
            }
            self.onMain { self.resumeTasks[takeID] = nil }
        }
        resumeTasks[takeID] = task
    }

    private func onMain(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }
}
