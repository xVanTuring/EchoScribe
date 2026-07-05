import Foundation

/// 单段切片：起止时间（秒）+ 对应的 16k/mono/int16 PCM 裸数据。
struct AudioChunk {
    var start: TimeInterval
    var end: TimeInterval
    var pcm: Data
}

/// 把整段 16k/mono/int16 PCM 按能量最低点（近似静音）切成若干段，每段目标
/// minDuration~maxDuration。用于"导入文件转写"构造近似时间轴——后端转写接口
/// 不返回时间戳，只能靠客户端分段+分别请求来拼出大致的字幕时间轴。
enum AudioSegmenter {
    static func segments(
        pcm: Data,
        sampleRate: Int = 16000,
        minDuration: TimeInterval = 8,
        targetDuration: TimeInterval = 16,
        maxDuration: TimeInterval = 24
    ) -> [AudioChunk] {
        let bytesPerSample = 2
        let totalSamples = pcm.count / bytesPerSample
        guard totalSamples > 0 else { return [] }

        let frameSamples = max(1, sampleRate / 50) // 20ms 一帧
        let frameEnergies = computeFrameEnergies(pcm: pcm, frameSamples: frameSamples)
        let totalFrames = frameEnergies.count
        guard totalFrames > 0 else { return [] }

        let minFrames = max(1, Int((minDuration * Double(sampleRate)) / Double(frameSamples)))
        let targetFrames = max(minFrames, Int((targetDuration * Double(sampleRate)) / Double(frameSamples)))
        let maxFrames = max(targetFrames, Int((maxDuration * Double(sampleRate)) / Double(frameSamples)))

        var cutFrames = [0]
        var lastCut = 0
        while totalFrames - lastCut > maxFrames {
            let windowEnd = min(lastCut + maxFrames, totalFrames)
            let searchStart = min(lastCut + targetFrames, windowEnd - 1)
            var bestIdx = searchStart
            var bestEnergy = frameEnergies[searchStart]
            for idx in searchStart..<windowEnd where frameEnergies[idx] < bestEnergy {
                bestEnergy = frameEnergies[idx]
                bestIdx = idx
            }
            cutFrames.append(bestIdx)
            lastCut = bestIdx
        }

        var chunks: [AudioChunk] = []
        for i in 0..<cutFrames.count {
            let startFrame = cutFrames[i]
            let endFrame = i + 1 < cutFrames.count ? cutFrames[i + 1] : totalFrames
            guard endFrame > startFrame else { continue }

            let startSample = startFrame * frameSamples
            let endSample = min(endFrame * frameSamples, totalSamples)
            let startByte = startSample * bytesPerSample
            let endByte = endSample * bytesPerSample
            guard endByte > startByte else { continue }

            chunks.append(AudioChunk(
                start: Double(startSample) / Double(sampleRate),
                end: Double(endSample) / Double(sampleRate),
                pcm: pcm.subdata(in: startByte..<endByte)
            ))
        }

        // 末段太短（<minDuration 一半）就并入前一段，避免发一个几乎无声的请求
        if chunks.count > 1, chunks[chunks.count - 1].end - chunks[chunks.count - 1].start < minDuration / 2 {
            let last = chunks.removeLast()
            chunks[chunks.count - 1].end = last.end
            chunks[chunks.count - 1].pcm.append(last.pcm)
        }

        return chunks
    }

    private static func computeFrameEnergies(pcm: Data, frameSamples: Int) -> [Double] {
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            var energies: [Double] = []
            energies.reserveCapacity(samples.count / frameSamples + 1)
            var i = 0
            while i < samples.count {
                let end = Swift.min(i + frameSamples, samples.count)
                var sum: Double = 0
                for j in i..<end { let v = Double(samples[j]); sum += v * v }
                energies.append((sum / Double(end - i)).squareRoot())
                i += frameSamples
            }
            return energies
        }
    }
}
