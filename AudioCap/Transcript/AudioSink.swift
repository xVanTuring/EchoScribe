import Foundation

/// 音频消费端的统一接口。ProcessTapRecorder 把重采样后的 16kHz 单声道 PCM
/// 推给具体实现（实时流式 / 离线整段）。
///
/// - `wantsFloat32`: true → 交付 float32 小端裸流（实时 Qwen 流式接口需要）；
///                    false → 交付 int16 小端（离线封 WAV 用）。
protocol AudioSink: AnyObject {
    var wantsFloat32: Bool { get }
    /// 录制开始时调用一次（清空状态、建立会话等）
    func sinkStart(sampleRate: Int)
    /// 每个音频缓冲（已重采样为 16kHz 单声道）到达时调用
    func sinkAudio(_ data: Data)
    /// 录制结束时调用一次（收尾、finish、上传等）
    func sinkStop()
}

extension Data {
    /// 追加 UTF-8 字符串（用于拼装 multipart / WAV 头）
    mutating func appendString(_ s: String) {
        if let d = s.data(using: .utf8) { append(d) }
    }
}

/// 极简 WAV(PCM) 封装工具。
enum WAVWriter {
    /// 把 16-bit 小端单声道 PCM 裸数据封成标准 WAV 文件字节。
    static func pcm16Mono(_ pcm: Data, sampleRate: Int) -> Data {
        let channels = 1
        let bitsPerSample = 16
        let byteRate = sampleRate * channels * bitsPerSample / 8
        let blockAlign = channels * bitsPerSample / 8

        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }

        d.appendString("RIFF")
        u32(UInt32(36 + pcm.count))     // ChunkSize
        d.appendString("WAVE")

        d.appendString("fmt ")
        u32(16)                         // Subchunk1Size (PCM)
        u16(1)                          // AudioFormat = PCM
        u16(UInt16(channels))
        u32(UInt32(sampleRate))
        u32(UInt32(byteRate))
        u16(UInt16(blockAlign))
        u16(UInt16(bitsPerSample))

        d.appendString("data")
        u32(UInt32(pcm.count))
        d.append(pcm)
        return d
    }

    /// 从 pcm16Mono 封装的 WAV 字节里还原出裸 PCM 数据（找到 "data" chunk 取其内容）。
    static func stripHeader(_ wav: Data) -> Data? {
        let marker = Data("data".utf8)
        guard let range = wav.range(of: marker) else { return nil }
        let sizeStart = range.upperBound
        guard wav.count >= sizeStart + 4 else { return nil }
        let sizeBytes = wav[sizeStart..<(sizeStart + 4)]
        let size = sizeBytes.withUnsafeBytes { $0.load(as: UInt32.self) }.littleEndian
        let dataStart = sizeStart + 4
        let dataEnd = min(dataStart + Int(size), wav.count)
        guard dataEnd >= dataStart else { return nil }
        return wav.subdata(in: dataStart..<dataEnd)
    }
}
