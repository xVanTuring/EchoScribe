import Foundation

/// 把 float32 单声道裸流转换成 int16 单声道裸流。两者采样率/声道数相同，
/// 只是采样格式不同，逐样本 clamp+缩放即可，不需要额外的 AVAudioConverter。
enum PCMFormatConversion {
    static func float32ToInt16(_ data: Data) -> Data {
        data.withUnsafeBytes { raw -> Data in
            let floats = raw.bindMemory(to: Float32.self)
            var out = Data(capacity: floats.count * MemoryLayout<Int16>.size)
            for sample in floats {
                let clamped = max(-1, min(1, sample))
                var v = Int16(clamped * Float32(Int16.max)).littleEndian
                withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
            }
            return out
        }
    }
}
