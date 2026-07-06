import XCTest
import SwiftUI
@testable import AudioCap

/// 历史记录「打开卡死 / 切换很慢」的量化基准。
///
/// 这不是正确性断言，而是把数据层热路径的真实耗时 `print` 出来，用于对比优化前后
/// （避免凭感觉优化）。构造一个「长录音」量级的 session（N 句句子级 segments），逐个测：
///   - `SessionDatabase.segments(forSession:)`：读库 + JSON 解码 + 每句 strip —— hydrate 的主体，会同步阻塞主线程。
///   - `SessionRecord.globalSegments`：每次 body 求值都会重建的 O(N) 数组。
///   - `hasPreview` 的判空方式：当前「建整份数组只为 .isEmpty」 vs「takes.contains{…}」。
///
/// 跑法：
///   xcodebuild -project AudioCap.xcodeproj -scheme AudioCap -configuration Debug \
///     -destination 'platform=macOS' test -only-testing:AudioCapTests/SessionPerformanceTests
/// 在测试日志里 grep "BENCH"。
final class SessionPerformanceTests: XCTestCase {

    /// 「长录音」量级：句子级 segments，约相当于 2 小时录音（每句 ~3.6s）。
    private let N = 2000
    /// 每个基准重复次数，取平均，抹平抖动。
    private let runs = 20

    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioCapPerf-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        tempRoot = nil
        super.tearDown()
    }

    // MARK: - 数据构造

    /// 逼真的句子：真实字幕一句大多十几到几十个汉字，text 长度直接影响 JSON 解码 + strip 成本。
    private func makeSegments(_ n: Int) -> [TranscriptSegment] {
        (0..<n).map { i in
            TranscriptSegment(
                start: Double(i) * 3.6,
                end: Double(i) * 3.6 + 3.4,
                text: "这是第\(i)句转写文本，用来模拟真实会议或视频里一句话的长度和内容密度。")
        }
    }

    private func makeSession(segments: [TranscriptSegment]) -> SessionRecord {
        var s = SessionRecord(
            mode: .offline, source: .importedFile(originalName: "long.mp4"),
            createdAt: Date(timeIntervalSince1970: 1000), updatedAt: Date(timeIntervalSince1970: 1000))
        s.takes = [TakeRecord(audioFileName: "t.wav", duration: Double(segments.count) * 3.6,
                              segments: segments, status: .done)]
        return s
    }

    // MARK: - 计时

    private func benchMillis(_ label: String, _ body: () -> Void) {
        // 预热一次（首次触发的懒初始化不计入）。
        body()
        var samples: [Double] = []
        for _ in 0..<runs {
            let elapsed = ContinuousClock().measure(body)
            samples.append(elapsed.millis)
        }
        let avg = samples.reduce(0, +) / Double(samples.count)
        let mn = samples.min() ?? 0
        let mx = samples.max() ?? 0
        print(String(format: "BENCH %@ N=%d avg=%.3fms min=%.3fms max=%.3fms", label, N, avg, mn, mx))
    }

    // MARK: - 基准

    /// #2：hydrate 主体 —— 从 SQLite 读回该会话所有 take 的 segments blob + 解码 + strip。
    /// 这段是同步跑在主线程上的，直接等于「首次打开一个会话时 UI 被卡住的时长」下限。
    func testBench_segmentDecodeFromDB() throws {
        let db = try SessionDatabase(fileURL: tempRoot.appendingPathComponent("bench.sqlite"))
        let session = makeSession(segments: makeSegments(N))
        try db.insertSession(session)
        try db.insertTake(session.takes[0], sessionID: session.id, ordinal: 0)

        benchMillis("segmentDecodeFromDB") {
            _ = try? db.segments(forSession: session.id)
        }
    }

    /// #2（端到端）：真实 hydrate 路径 —— loadAll（轻量）后首次 hydrate 一个会话的**墙钟**耗时。
    /// hydrate 有缓存（hydratedSessionIDs），每次都得新建 store 才能测「首次」，故不用 measure。
    /// 注意：hydrate 现在把解码放后台线程，这里的墙钟含线程切换开销、但**主线程不再被阻塞**
    /// （主线程占用 ≈ 0，解码成本见 segmentDecodeFromDB）。
    func testBench_hydrateEndToEnd() async throws {
        // 先落盘一个大会话。
        let writer = SessionStore(root: tempRoot)
        let session = writer.create(mode: .offline, source: .importedFile(originalName: "long.mp4"))
        let take = try XCTUnwrap(writer.addTake(sessionID: session.id, audioFileName: "t.wav"))
        writer.updateTake(sessionID: session.id, takeID: take.id) {
            $0.segments = makeSegments(N)
            $0.duration = Double(N) * 3.6
            $0.status = .done
        }

        var samples: [Double] = []
        for _ in 0..<runs {
            let store = SessionStore(root: tempRoot)   // 新实例 → hydrate 缓存是空的
            store.loadAll()
            let clock = ContinuousClock()
            let t0 = clock.now
            await store.hydrate(session.id)
            samples.append((clock.now - t0).millis)
        }
        let avg = samples.reduce(0, +) / Double(samples.count)
        print(String(format: "BENCH hydrateEndToEnd(wall) N=%d avg=%.3fms min=%.3fms max=%.3fms",
                     N, avg, samples.min() ?? 0, samples.max() ?? 0))
    }

    /// #3：globalSegments 一次重建（详情页每次 body 求值、每次转写进度 tick 都会跑）。
    func testBench_globalSegmentsRebuild() {
        let session = makeSession(segments: makeSegments(N))
        benchMillis("globalSegmentsRebuild") {
            _ = session.globalSegments
        }
    }

    /// #3：hasPreview 判空 —— 当前「建整份 globalSegments 再 .isEmpty」 vs 「takes.contains{…}」。
    func testBench_hasPreviewEmptinessCheck() {
        let session = makeSession(segments: makeSegments(N))
        benchMillis("hasPreview_current(globalSegments.isEmpty)") {
            _ = !session.globalSegments.isEmpty
        }
        benchMillis("hasPreview_cheap(takes.contains)") {
            _ = session.takes.contains { !$0.segments.isEmpty }
        }
    }

    /// #1（视图层，本问题的真正嫌疑）：字幕列表在「无界高度」vs「有界高度」下的构建/布局成本。
    ///
    /// 用 `ImageRenderer` 强制同步渲染一份代表性的 `ScrollView { LazyVStack { N 行 } }`：
    ///   - 无界高度（`.frame(height: nil)`）复现「嵌在外层 ScrollView 里」的实际布局 —— LazyVStack
    ///     拿到内容理想高度、退化成一次性构建全部行。
    ///   - 有界高度（`.frame(height: 400)`）是修复后的布局 —— LazyVStack 只构建可见行。
    /// ImageRenderer 是同步全量渲染，绝对值会比屏幕上的增量渲染偏大；关键看两者的**比值/量级差**。
    @MainActor
    func testBench_viewRender_unboundedVsBounded() {
        // 代表性的一行：跟 MediaTranscriptPlayerView.SegmentRow 同构（时间标签 + 文本 + 内边距）。
        // SegmentRow 是 private，测试里用等价结构量级即可。
        let count = 1500
        func list() -> some View {
            LazyVStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { i in
                    HStack(alignment: .top, spacing: 8) {
                        Text("00:00").font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                        Text("这是第\(i)句转写文本，用来模拟真实一句话的长度。")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                }
            }
        }

        func renderMillis(height: CGFloat?, label: String) {
            var samples: [Double] = []
            for run in 0..<4 {
                let content = ScrollView { list() }.frame(width: 600, height: height)
                let renderer = ImageRenderer(content: content)
                let elapsed = ContinuousClock().measure { _ = renderer.nsImage }
                if run > 0 { samples.append(elapsed.millis) }   // run 0 预热
            }
            let avg = samples.reduce(0, +) / Double(max(samples.count, 1))
            print(String(format: "BENCH %@ rows=%d avg=%.1fms min=%.1fms max=%.1fms",
                         label, count, avg, samples.min() ?? 0, samples.max() ?? 0))
        }

        renderMillis(height: nil, label: "viewRender_UNBOUNDED(bug/eager)")
        renderMillis(height: 400, label: "viewRender_BOUNDED(fixed/lazy)")
    }
}

private extension Duration {
    /// Duration → 毫秒（components 给的是 秒 + 阿秒；1ms = 1e15 阿秒）。
    var millis: Double {
        let c = components
        return Double(c.seconds) * 1000 + Double(c.attoseconds) / 1_000_000_000_000_000
    }
}
