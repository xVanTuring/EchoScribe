import Foundation
import AVFoundation
import CoreMedia
import OSLog

/// 离线导入文件转写：从任意视频/音频文件里提取音轨 → 按近似静音点切成若干段
/// （构造时间轴，因为后端不返回时间戳）→ 逐段调用 /v1/audio/transcriptions
/// → 拼成带时间轴的 Transcript，供导出字幕 / 播放同步使用。
@Observable
final class MediaFileTranscriber {

    enum Status: Equatable {
        case idle
        case extracting
        case transcribing(done: Int, total: Int)
        case done
        case failed
    }

    private(set) var status: Status = .idle
    private(set) var errorMessage: String?
    private(set) var transcript: Transcript?
    private(set) var sourceURL: URL?
    private(set) var sourceDuration: TimeInterval = 0

    private let config: ASRConfig
    private let logger = Logger(subsystem: kAppSubsystem, category: "MediaFileTranscriber")
    private let session: URLSession

    @ObservationIgnored
    private var task: Task<Void, Never>?
    @ObservationIgnored
    private var accessedURL: URL?

    init(config: ASRConfig) {
        self.config = config
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 300
        cfg.timeoutIntervalForResource = 600
        self.session = URLSession(configuration: cfg)
    }

    /// 开始处理一个导入文件。同一实例只跑一个任务；重复调用会先取消上一个。
    /// 文件的安全范围访问权在整个实例生命周期内持有（转写 + 后续播放都要读它）。
    func start(url: URL) {
        cancel()
        accessedURL?.stopAccessingSecurityScopedResource()

        let didAccess = url.startAccessingSecurityScopedResource()
        accessedURL = didAccess ? url : nil

        sourceURL = url
        transcript = nil
        errorMessage = nil
        sourceDuration = 0
        status = .extracting

        task = Task { [weak self] in
            guard let self else { return }
            do {
                let (pcm, duration) = try await Self.extractPCM16Mono16k(url: url)
                if Task.isCancelled { return }
                self.onMain { self.sourceDuration = duration }

                let chunks = AudioSegmenter.segments(pcm: pcm)
                var segments: [TranscriptSegment] = []
                for (index, chunk) in chunks.enumerated() {
                    if Task.isCancelled { return }
                    self.onMain { self.status = .transcribing(done: index, total: chunks.count) }

                    let wav = WAVWriter.pcm16Mono(chunk.pcm, sampleRate: 16000)
                    let result = try await OfflineTranscriptionAPI.transcribe(wav: wav, config: self.config, session: self.session)
                    if !result.text.isEmpty {
                        segments.append(TranscriptSegment(start: chunk.start, end: chunk.end, text: result.text))
                    }
                }

                if Task.isCancelled { return }
                self.onMain {
                    self.transcript = Transcript(segments: segments)
                    self.status = .done
                }
            } catch {
                if Task.isCancelled { return }
                self.logger.error("\(error, privacy: .public)")
                self.onMain {
                    self.errorMessage = error.localizedDescription
                    self.status = .failed
                }
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    private func onMain(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }

    deinit {
        task?.cancel()
        accessedURL?.stopAccessingSecurityScopedResource()
    }

    // MARK: - 音轨提取

    private static func extractPCM16Mono16k(url: URL) async throws -> (Data, TimeInterval) {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds

        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw "文件不包含可用的音频轨道"
        }

        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        guard reader.canAdd(output) else { throw "无法读取音频轨道" }
        reader.add(output)

        guard reader.startReading() else {
            throw reader.error?.localizedDescription ?? "读取音频失败"
        }

        var pcm = Data()
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var length = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPointer)
            if status == kCMBlockBufferNoErr, let dataPointer {
                pcm.append(Data(bytes: dataPointer, count: length))
            }
        }

        if reader.status == .failed {
            throw reader.error?.localizedDescription ?? "读取音频失败"
        }

        return (pcm, duration)
    }
}
