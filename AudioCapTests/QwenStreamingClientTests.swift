import XCTest
@testable import AudioCap

/// QwenStreamingClient 的生命周期回归测试。盯住一个真翻过车的点：录制停止后，采集面板会
/// 立刻收起并释放这个 client（新版「录完直接跳会话详情」的流程），此时 finalize 仍必须把
/// 草稿字幕算出来——曾经它用 `[weak self]`，client 一释放 self 就成 nil，字幕算成空，
/// take 落成「完成但无字幕」。
final class QwenStreamingClientTests: XCTestCase {

    /// 每个 chunk / finish 返回固定累计文本的极简流式后端桩（不打真实网络）。
    private final class StubStreamingBackend: StreamingASRBackend {
        func streamStart() throws -> String { "sid" }
        func streamChunk(sessionID: String, audioFloat32LE: Data) throws -> StreamingPartial {
            StreamingPartial(text: "你好", language: "Chinese")
        }
        func streamFinish(sessionID: String) throws -> StreamingPartial {
            StreamingPartial(text: "你好世界", language: "Chinese")
        }
    }

    func testFinalizeStillProducesSegmentsAfterClientReleased() async {
        var client: QwenStreamingClient? = QwenStreamingClient(backend: StubStreamingBackend())

        client!.sinkStart(sampleRate: 16000)
        client!.sinkAudio(Data(count: 32_000))   // 正好一个 chunk（500ms @ 16k float32）
        client!.sinkStop()

        let done = expectation(description: "finalize completion")
        var segments: [TranscriptSegment] = []
        client!.finalize(duration: 1.0) { segs in
            segments = segs
            done.fulfill()
        }

        // 关键：finalize 之后立刻丢掉唯一的强引用，模拟采集面板收起销毁 client。
        client = nil

        await fulfillment(of: [done], timeout: 5)
        XCTAssertFalse(segments.isEmpty, "client 释放后 finalize 仍应算出草稿字幕，而不是空")
    }
}
