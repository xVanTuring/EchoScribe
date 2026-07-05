import XCTest
@testable import AudioCap

final class AudioSegmenterTests: XCTestCase {
    private let sampleRate = 16000

    private func toneData(seconds: Double, amplitude: Int16 = 20000) -> Data {
        let count = Int(seconds * Double(sampleRate))
        var samples = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let phase = Double(i) * 440.0 / Double(sampleRate) * 2 * Double.pi
            samples[i] = Int16(Double(amplitude) * sin(phase))
        }
        return samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func silenceData(seconds: Double) -> Data {
        Data(count: Int(seconds * Double(sampleRate)) * 2)
    }

    func testEmptyPCMReturnsNoChunks() {
        XCTAssertTrue(AudioSegmenter.segments(pcm: Data()).isEmpty)
    }

    func testShortAudioProducesSingleChunkCoveringFullDuration() {
        let pcm = toneData(seconds: 5)
        let chunks = AudioSegmenter.segments(pcm: pcm, sampleRate: sampleRate, minDuration: 8, targetDuration: 16, maxDuration: 24)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].start, 0, accuracy: 0.001)
        XCTAssertEqual(chunks[0].end, 5, accuracy: 0.01)
    }

    /// 覆盖多种总时长，验证结构性不变量：从 0 开始、首尾相接无缝无重叠、覆盖到总时长、
    /// 每段自己的 pcm 字节数跟它声称的时长吻合、没有任何一段短于 minDuration 的一半
    /// （末段过短会被合并进前一段，这条不变量间接验证了合并逻辑生效）。
    func testChunksAreContiguousAndCoverFullDurationAcrossVariousLengths() {
        let minDuration = 8.0, targetDuration = 16.0, maxDuration = 24.0
        for totalSeconds in [24.1, 30.0, 50.3, 100.05, 16.0, 0.5] {
            let pcm = toneData(seconds: totalSeconds)
            let chunks = AudioSegmenter.segments(pcm: pcm, sampleRate: sampleRate, minDuration: minDuration, targetDuration: targetDuration, maxDuration: maxDuration)

            XCTAssertFalse(chunks.isEmpty, "总时长 \(totalSeconds)s 不应该切出 0 段")
            XCTAssertEqual(chunks.first?.start ?? -1, 0, accuracy: 0.001, "总时长 \(totalSeconds)s")

            let totalDuration = Double(pcm.count / 2) / Double(sampleRate)
            XCTAssertEqual(chunks.last?.end ?? -1, totalDuration, accuracy: 0.001, "总时长 \(totalSeconds)s")

            for i in 0..<(chunks.count - 1) {
                XCTAssertEqual(chunks[i].end, chunks[i + 1].start, accuracy: 0.0001, "总时长 \(totalSeconds)s：chunk \(i) 和 \(i+1) 之间不连续")
            }

            for chunk in chunks {
                let expectedSamples = Int(((chunk.end - chunk.start) * Double(sampleRate)).rounded())
                XCTAssertLessThanOrEqual(abs(chunk.pcm.count / 2 - expectedSamples), 1, "总时长 \(totalSeconds)s")
            }

            if chunks.count > 1 {
                for chunk in chunks {
                    XCTAssertGreaterThanOrEqual(chunk.end - chunk.start, minDuration / 2, "总时长 \(totalSeconds)s：不应该有过短的段（末段合并逻辑应该已经处理）")
                }
            }
        }
    }

    /// 语义正确性：切片应该倾向于在安静点下刀，而不是在响的地方硬切。
    func testPrefersSilenceForCutPoint() {
        var pcm = toneData(seconds: 18)
        pcm.append(silenceData(seconds: 2))
        pcm.append(toneData(seconds: 18))

        let chunks = AudioSegmenter.segments(pcm: pcm, sampleRate: sampleRate, minDuration: 8, targetDuration: 16, maxDuration: 24)

        let cutNearSilence = chunks.dropLast().contains { chunk in
            (17.5...20.5).contains(chunk.end)
        }
        XCTAssertTrue(cutNearSilence, "应该有一刀落在 18~20s 的静音区间附近，实际切点：\(chunks.map(\.end))")
    }
}
