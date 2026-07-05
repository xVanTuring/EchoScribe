import Foundation
import OSLog

/// 驱动"给一个 take 跑分片转写并把结果写回 SessionStore"的唯一入口。
/// 三处调用方——录音刚结束、导入文件提取完 PCM、详情页的重试按钮——都走这里，
/// 保证进度/结果/失败状态只有一套写入逻辑。
@Observable
final class TakeTranscriptionRunner {

    private let logger = Logger(subsystem: kAppSubsystem, category: "TakeTranscriptionRunner")
    /// 离线转写后端（API 格式适配层）；只依赖 OfflineASRBackend 抽象。
    private let backend: OfflineASRBackend

    @ObservationIgnored
    private var tasks: [UUID: Task<Void, Never>] = [:]

    /// session 为 nil 时用真实网络配置；测试传一个装了 mock URLProtocol 的 session 进来，
    /// 不打真实的 ASR 服务。
    init(config: ASRConfig, session: URLSession? = nil) {
        let urlSession: URLSession
        if let session {
            urlSession = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 300
            cfg.timeoutIntervalForResource = 600
            urlSession = URLSession(configuration: cfg)
        }
        self.backend = QwenASRBackend(config: config, session: urlSession)
    }

    /// 开始（或重跑）某个 take 的分片转写。duration 为 nil 时保留 take 现有的 duration
    /// （重试场景：音频已经落盘过，时长不变，只是重新转写）。
    func run(sessionID: UUID, takeID: UUID, pcm: Data, duration: TimeInterval?, store: SessionStore) {
        tasks[takeID]?.cancel()

        store.updateTake(sessionID: sessionID, takeID: takeID) { take in
            if let duration { take.duration = duration }
            take.offlineTaskID = nil            // 新一轮，清掉上一轮可能残留的 task_id
            take.status = .uploading(fraction: 0)
        }
        logger.info("take \(takeID, privacy: .public) 开始离线转写：\(pcm.count) PCM 字节")

        let task = Task { [weak self, weak store] in
            guard let self else { return }
            do {
                let segments = try await TakeTranscription.run(
                    pcm: pcm,
                    backend: self.backend,
                    onUpload: { fraction in
                        self.onMain {
                            store?.updateTake(sessionID: sessionID, takeID: takeID) {
                                // 上传进度只在还处于「上传中」时写，避免迟到的回调覆盖已进入的转写态
                                if case .uploading = $0.status { $0.status = .uploading(fraction: fraction) }
                            }
                        }
                    },
                    onTaskID: { taskID in
                        self.logger.info("take \(takeID, privacy: .public) 拿到 task_id=\(taskID, privacy: .public)，已持久化")
                        self.onMain {
                            store?.updateTake(sessionID: sessionID, takeID: takeID) {
                                $0.offlineTaskID = taskID
                                $0.status = .transcribing(done: 0, total: 0)
                            }
                        }
                    },
                    onPartial: { segs in
                        // 边转边把已识别的句子写回 take，详情页实时显示；只在转写中覆盖，别踩掉终态。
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
                self.logger.info("take \(takeID, privacy: .public) 转写完成：\(segments.count) 段")
                self.onMain {
                    store?.updateTake(sessionID: sessionID, takeID: takeID) {
                        $0.segments = segments
                        $0.status = .done
                        $0.offlineTaskID = nil
                    }
                }
            } catch {
                if Task.isCancelled { return }
                self.logger.error("take \(takeID, privacy: .public) 转写失败：\(error, privacy: .public)")
                self.onMain {
                    store?.updateTake(sessionID: sessionID, takeID: takeID) {
                        $0.status = .failed(message: error.localizedDescription)
                        $0.offlineTaskID = nil
                    }
                }
            }
            self.onMain { self.tasks[takeID] = nil }
        }
        tasks[takeID] = task
    }

    /// App 启动（loadAll 之后）调用一次：把上次异常退出时卡在「转写中」且存了 task_id 的 take
    /// 续查回来——服务端那个异步任务多半还在跑，不必重新上传整段音频（断线重连）。
    /// SessionStore.loadAll 已把不可重连的中断态（录制中 / 上传中 / 没存 id 的转写中）标了失败。
    func resumeInterrupted(store: SessionStore) {
        for session in store.sessions {
            for take in session.takes {
                guard case .transcribing = take.status,
                      let taskID = take.offlineTaskID, !taskID.isEmpty else { continue }
                logger.info("恢复中断的离线任务：take \(take.id, privacy: .public) task_id=\(taskID, privacy: .public)")
                resumePolling(sessionID: session.id, takeID: take.id, taskID: taskID, duration: take.duration, store: store)
            }
        }
    }

    /// 续查一个已提交的服务端任务（不重新上传）。服务端已丢失该任务（404）时，自动回退到
    /// 从磁盘音频重新上传（retry）。
    private func resumePolling(sessionID: UUID, takeID: UUID, taskID: String, duration: TimeInterval, store: SessionStore) {
        tasks[takeID]?.cancel()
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
                self.logger.info("take \(takeID, privacy: .public) 重连转写完成：\(segments.count) 段")
                self.onMain {
                    store?.updateTake(sessionID: sessionID, takeID: takeID) {
                        $0.segments = segments
                        $0.status = .done
                        $0.offlineTaskID = nil
                    }
                }
            } catch is OfflineTaskGone {
                // 服务端已经没这个任务了 → 从磁盘音频重新上传。
                self.logger.info("take \(takeID, privacy: .public) 服务端任务已过期，改为重新上传")
                self.onMain {
                    guard let store, let take = store.session(sessionID)?.takes.first(where: { $0.id == takeID }) else { return }
                    self.retry(sessionID: sessionID, take: take, store: store)
                }
                return  // 交接给 retry，它会重建这条 task
            } catch {
                if Task.isCancelled { return }
                self.logger.error("take \(takeID, privacy: .public) 重连转写失败：\(error, privacy: .public)")
                self.onMain {
                    store?.updateTake(sessionID: sessionID, takeID: takeID) {
                        $0.status = .failed(message: error.localizedDescription)
                        $0.offlineTaskID = nil
                    }
                }
            }
            self.onMain { self.tasks[takeID] = nil }
        }
        tasks[takeID] = task
    }

    /// 重试 / 离线重转：从磁盘读回这个 take 的音频文件，提取 16kHz 单声道再走离线转写。
    /// take 音频现在是原始质量文件（现场录制的 AAC、或导入的任意格式），统一用
    /// MediaFileTranscriber 解码提取，跟"导入文件"完全同一条路径。
    func retry(sessionID: UUID, take: TakeRecord, store: SessionStore) {
        let url = store.audioURL(sessionID: sessionID, take: take)
        // 立刻进入"转写中"，一是给 UI 即时反馈（解码大文件可能要一会儿），
        // 二是从上一个失败/完成态里切出来，避免观察者误以为已经落定。
        store.updateTake(sessionID: sessionID, takeID: take.id) { $0.status = .transcribing(done: 0, total: 0) }
        Task { [weak self, weak store] in
            guard let self, let store else { return }
            do {
                let (pcm, duration) = try await MediaFileTranscriber.extractPCM16Mono16k(url: url)
                self.onMain { self.run(sessionID: sessionID, takeID: take.id, pcm: pcm, duration: duration, store: store) }
            } catch {
                self.logger.error("\(error, privacy: .public)")
                self.onMain {
                    store.updateTake(sessionID: sessionID, takeID: take.id) { $0.status = .failed(message: "找不到对应的音频文件") }
                }
            }
        }
    }

    /// 历史里"离线高精度重转"：把整个 session 的每个 take 重新读回音频、走离线接口重转，
    /// 用带真实时间戳的结果覆盖原来的（实时草稿）时间轴。实时录制的 take 也已把音频落盘，
    /// 所以同样能重转。
    func retranscribeOffline(sessionID: UUID, store: SessionStore) {
        guard let session = store.session(sessionID) else { return }
        for take in session.takes {
            retry(sessionID: sessionID, take: take, store: store)
        }
    }

    /// 导入一个视频/音频文件：拷贝进新 session 目录当作它唯一的 take，提取音轨后跑分片转写。
    /// 拷贝是同步的（本地磁盘，很快），失败时同步返回 nil；提取+转写在后台跑，不阻塞主线程。
    @discardableResult
    func importFile(url: URL, store: SessionStore) -> UUID? {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

        let newSession = store.create(mode: .offline, source: .importedFile(originalName: url.lastPathComponent))
        let ext = url.pathExtension.isEmpty ? "dat" : url.pathExtension
        let destURL = store.directory(for: newSession.id).appendingPathComponent("source.\(ext)")

        do {
            try FileManager.default.copyItem(at: url, to: destURL)
        } catch {
            logger.error("Failed to copy imported file: \(error, privacy: .public)")
            store.delete(sessionID: newSession.id)
            return nil
        }

        guard let take = store.addTake(sessionID: newSession.id, audioFileName: destURL.lastPathComponent) else {
            return nil
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                let (pcm, duration) = try await MediaFileTranscriber.extractPCM16Mono16k(url: destURL)
                self.onMain {
                    self.run(sessionID: newSession.id, takeID: take.id, pcm: pcm, duration: duration, store: store)
                }
            } catch {
                self.logger.error("\(error, privacy: .public)")
                self.onMain {
                    store.updateTake(sessionID: newSession.id, takeID: take.id) { $0.status = .failed(message: error.localizedDescription) }
                }
            }
        }

        return newSession.id
    }

    private func onMain(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }
}
