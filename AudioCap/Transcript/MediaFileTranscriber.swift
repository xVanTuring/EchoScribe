import Foundation
import AVFoundation
import CoreMedia

/// 从任意视频/音频文件里提取 16k/mono/int16 PCM 与总时长。只负责"提取"，
/// 分片转写统一走 TakeTranscription.run（由 TakeTranscriptionRunner 驱动），
/// 结果写进 SessionStore，不再自己维护一套 @Observable 状态。
enum MediaFileTranscriber {
    static func extractPCM16Mono16k(url: URL) async throws -> (pcm: Data, duration: TimeInterval) {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds

        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw String(localized: "The file contains no usable audio track")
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
        guard reader.canAdd(output) else { throw String(localized: "Unable to read the audio track") }
        reader.add(output)

        guard reader.startReading() else {
            throw reader.error?.localizedDescription ?? String(localized: "Failed to read audio")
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
            throw reader.error?.localizedDescription ?? String(localized: "Failed to read audio")
        }

        return (pcm, duration)
    }
}
