import AVFoundation
import Accelerate

/// 把源音频（如 48kHz 立体声 float32）转换为 ASR 所需的 16kHz 单声道 PCM。
/// 支持两种输出采样格式：
///   - .int16   → 16-bit 小端（离线封 WAV 用）
///   - .float32 → 32-bit 小端裸流（Qwen 实时流式接口用）
final class AudioResampler: @unchecked Sendable {

    enum SampleFormat {
        case int16
        case float32
    }

    let sourceFormat: AVAudioFormat
    let targetSampleRate: Double
    let sampleFormat: SampleFormat
    private let converter: AVAudioConverter
    private let targetFormat: AVAudioFormat

    init(sourceFormat: AVAudioFormat,
         targetSampleRate: Double = 16000,
         sampleFormat: SampleFormat = .int16) throws {
        self.sourceFormat = sourceFormat
        self.targetSampleRate = targetSampleRate
        self.sampleFormat = sampleFormat

        let commonFormat: AVAudioCommonFormat = (sampleFormat == .int16) ? .pcmFormatInt16 : .pcmFormatFloat32
        // int16 用交错，float32 单声道非交错即可（floatChannelData[0] 连续）
        guard let target = AVAudioFormat(
            commonFormat: commonFormat,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: sampleFormat == .int16
        ) else {
            throw "Failed to create target audio format"
        }
        self.targetFormat = target

        guard let conv = AVAudioConverter(from: sourceFormat, to: target) else {
            throw "Failed to create audio converter from \(sourceFormat) to \(target)"
        }
        self.converter = conv
    }

    /// 转换一个缓冲为目标格式的裸 PCM Data。失败返回 nil。
    func convert(_ inputBuffer: AVAudioPCMBuffer) -> Data? {
        let ratio = targetSampleRate / sourceFormat.sampleRate
        let outputFrameCount = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio)

        guard outputFrameCount > 0 else { return nil }

        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: outputFrameCount
        ) else { return nil }

        var error: NSError?
        var hasData = true

        converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if hasData {
                hasData = false
                outStatus.pointee = .haveData
                return inputBuffer
            } else {
                outStatus.pointee = .noDataNow
                return nil
            }
        }

        if error != nil {
            // 音频瞬时抖动可容忍，丢弃该帧即可
            return nil
        }

        let frames = Int(outputBuffer.frameLength)
        guard frames > 0 else { return nil }

        switch sampleFormat {
        case .int16:
            guard let ptr = outputBuffer.int16ChannelData?[0] else { return nil }
            return Data(bytes: ptr, count: frames * MemoryLayout<Int16>.size)
        case .float32:
            guard let ptr = outputBuffer.floatChannelData?[0] else { return nil }
            return Data(bytes: ptr, count: frames * MemoryLayout<Float>.size)
        }
    }
}
