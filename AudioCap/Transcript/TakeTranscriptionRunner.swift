import Foundation
import OSLog

/// 驱动"给一个 take 跑分片转写并把结果写回 SessionStore"的唯一入口。
/// 三处调用方——录音刚结束、导入文件提取完 PCM、详情页的重试按钮——都走这里，
/// 保证进度/结果/失败状态只有一套写入逻辑。
@Observable
final class TakeTranscriptionRunner {

    private let config: ASRConfig
    private let logger = Logger(subsystem: kAppSubsystem, category: "TakeTranscriptionRunner")
    private let session: URLSession

    @ObservationIgnored
    private var tasks: [UUID: Task<Void, Never>] = [:]

    /// session 为 nil 时用真实网络配置；测试传一个装了 mock URLProtocol 的 session 进来，
    /// 不打真实的 ASR 服务。
    init(config: ASRConfig, session: URLSession? = nil) {
        self.config = config
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 300
            cfg.timeoutIntervalForResource = 600
            self.session = URLSession(configuration: cfg)
        }
    }

    /// 开始（或重跑）某个 take 的分片转写。duration 为 nil 时保留 take 现有的 duration
    /// （重试场景：音频已经落盘过，时长不变，只是重新转写）。
    func run(sessionID: UUID, takeID: UUID, pcm: Data, duration: TimeInterval?, store: SessionStore) {
        tasks[takeID]?.cancel()

        store.updateTake(sessionID: sessionID, takeID: takeID) { take in
            if let duration { take.duration = duration }
            take.status = .transcribing(done: 0, total: 0)
        }

        let task = Task { [weak self, weak store] in
            guard let self else { return }
            do {
                let segments = try await TakeTranscription.run(pcm: pcm, config: self.config, session: self.session) { done, total in
                    self.onMain {
                        store?.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .transcribing(done: done, total: total) }
                    }
                }
                if Task.isCancelled { return }
                self.onMain {
                    store?.updateTake(sessionID: sessionID, takeID: takeID) {
                        $0.segments = segments
                        $0.status = .done
                    }
                }
            } catch {
                if Task.isCancelled { return }
                self.logger.error("\(error, privacy: .public)")
                self.onMain {
                    store?.updateTake(sessionID: sessionID, takeID: takeID) { $0.status = .failed(message: error.localizedDescription) }
                }
            }
            self.onMain { self.tasks[takeID] = nil }
        }
        tasks[takeID] = task
    }

    /// 重试：从磁盘重新读回这个 take 的 WAV，再跑一遍分片转写。
    func retry(sessionID: UUID, take: TakeRecord, store: SessionStore) {
        let url = store.audioURL(sessionID: sessionID, take: take)
        guard let wav = try? Data(contentsOf: url), let pcm = WAVWriter.stripHeader(wav) else {
            store.updateTake(sessionID: sessionID, takeID: take.id) { $0.status = .failed(message: "找不到对应的音频文件") }
            return
        }
        run(sessionID: sessionID, takeID: take.id, pcm: pcm, duration: nil, store: store)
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
