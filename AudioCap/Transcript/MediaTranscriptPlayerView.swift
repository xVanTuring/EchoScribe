import SwiftUI
import AVKit
import AVFoundation
import CoreMedia
import AppKit

/// 播放一个 session 的音频（单个 take 直接播放；多个 take 用 AVMutableComposition
/// 无缝拼接成一条连续时间轴），并把 segments（已经是全局时间轴）跟播放进度同步显示；
/// VideoPlayer 自带的控制条即可控制播放进度（拖动/播放/暂停）。
/// 下方分段列表点击可直接跳转播放位置；视频区高度可以拖拽调整（自己实现的拖拽手柄，不用
/// VSplitView——这个视图外层总是嵌在一个无界高度的 ScrollView 里，NSSplitView 在那种上下文里
/// 分隔条只显示光标、实际拖不动，手写 DragGesture 直接改 @State 里的高度就没这问题）；
/// 视频还能弹出到独立窗口播放（同一个 AVPlayer，不是另开一路），窗口原生可拖拽缩放/最大化。
@MainActor
struct MediaTranscriptPlayerView: View {
    let title: String
    let urls: [URL]
    let segments: [TranscriptSegment]

    // player 只创建一次、常驻。换 session（urls 变了）时 resetForNewSession() 卸下内容回到封面态、
    // 不整个重建这个视图——周围的滚动位置/按钮/分段列表状态都还在。真正播放靠 activate() 懒加载
    // （点封面/分段才建 AVPlayerItem），这样切换会话时视频区零加载延迟、不闪。
    @State private var player = AVPlayer()
    @State private var currentTime: TimeInterval = 0
    @State private var timeObserver: Any?
    @State private var activeSegmentID: TranscriptSegment.ID?
    @State private var isLoading = false

    // 播放器是否已激活。默认 false —— 视频区先只显示一张静态封面，**不实例化 AVPlayerItem**。
    // 用户点封面（或点某个分段）才 activate()：加载本地文件的 moov 采样表有几十~几百 ms 延迟，
    // 切换会话时若每次都自动加载，视频区就会黑一下（闪烁）。懒加载后，切换会话只是回到封面、
    // 完全不碰 player，从根上消除切换闪烁。
    @State private var isActivated = false

    // 悬浮字幕（外部窗口，随播放进度累加显示，类似实时字幕）
    @State private var subtitleModel: PlaybackSubtitleModel
    @State private var subtitlePanel: PlaybackSubtitlePanel?
    @State private var isSubtitlePanelVisible = false

    // 弹出播放（独立可缩放窗口，跟内嵌视图共用同一个 player）
    @State private var detachedWindow = DetachedVideoWindowController()
    @State private var isDetached = false

    init(title: String, urls: [URL], segments: [TranscriptSegment]) {
        self.title = title
        self.urls = urls
        self.segments = segments
        _subtitleModel = State(initialValue: PlaybackSubtitleModel(segments: segments))
    }

    var body: some View {
        VStack(spacing: 12) {
            // 视频/封面区与字幕列表的高度**跟随窗口自适应**（不再用手动拖拽手柄）：
            // GeometryReader 拿到这块的有界总高，视频区按比例分（带上下限），字幕列表填满剩余。
            // 想要更大画面 → 拉大整个窗口，或用下方「在窗口中打开」弹出独立可缩放窗口。
            GeometryReader { geo in
                VStack(spacing: 0) {
                    videoArea
                        .frame(height: videoAreaHeight(for: geo.size.height))
                    segmentList
                        // 字幕列表填满视频区下方的剩余空间，成为详情页里**唯一**的滚动区（外层不再套
                        // ScrollView，见 SessionDetailView / SessionListView.detail）——一个窗口只有一个
                        // 滚动条。前提：本视图待在**有界高度**容器里，maxHeight:.infinity 才会解析成确定的
                        // 剩余高度，内部 ScrollView+LazyVStack 拿到有界视口、只构建可见行（长录音才不卡；
                        // 实测有界 6ms vs 无界 448ms，见 SessionPerformanceTests.viewRender）。
                        // ⚠️ 不要把本视图放进无界高度的 ScrollView / Form，否则会退化成一次性全建 → 卡死。
                        .frame(maxHeight: .infinity)
                }
            }

            HStack {
                Spacer()
                Button {
                    toggleDetached()
                } label: {
                    Label(
                        isDetached ? "收回到这里" : "在窗口中打开",
                        systemImage: isDetached ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
                    )
                }
                .controlSize(.small)

                Button {
                    toggleSubtitlePanel()
                } label: {
                    Label(
                        isSubtitlePanelVisible ? "隐藏悬浮字幕" : "悬浮字幕",
                        systemImage: isSubtitlePanelVisible ? "text.bubble.fill" : "text.bubble"
                    )
                }
                .controlSize(.small)
            }
        }
        // 切换会话（urls 变）时只做**重置**：卸下 player 内容、回到封面，不自动加载 —— 消除切换闪烁。
        // 例外：弹出窗口正开着时，把新会话内容加载进去，别让弹窗空着（弹窗才是当前的播放面）。
        .task(id: urls) {
            resetForNewSession()
            if isDetached { await activate() }
        }
        .onChange(of: segments) {
            subtitleModel.segments = segments
            refreshDetachedContentIfNeeded()
        }
        .onDisappear {
            removeTimeObserver()
            subtitlePanel?.close()
            subtitlePanel = nil
            detachedWindow.close()
            isDetached = false
        }
    }

    /// 视频/封面区随容器高度自适应：占 ~42%，但夹在 [180, 380] 之间，避免窗口太矮时糊成一条、
    /// 或太高时占掉过多本该留给字幕列表的空间。
    private func videoAreaHeight(for total: CGFloat) -> CGFloat {
        min(max(total * 0.42, 180), 380)
    }

    @ViewBuilder
    private var videoArea: some View {
        if isDetached {
            ContentUnavailableView {
                Label("视频已弹出播放", systemImage: "rectangle.on.rectangle")
            } description: {
                Text("在独立窗口里继续播放，音频和字幕保持同步；关掉那个窗口会自动收回到这里。")
            } actions: {
                Button("收回到这里") { closeDetachedWindow() }
            }
        } else if isActivated {
            ZStack(alignment: .bottom) {
                VideoPlayer(player: player)
                if let text = currentSubtitle {
                    subtitleCaption(text)
                }
                // 首次加载本文件的 moov 采样表有短暂延迟，给个提示，不然看起来像没反应。
                if isLoading {
                    ProgressView()
                        .controlSize(.large)
                        .padding(16)
                        .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
                }
            }
        } else {
            coverPlaceholder
        }
    }

    /// 未激活时的静态封面：不实例化 AVPlayerItem，所以切换会话到这一步是零延迟、不会闪。
    /// 点封面（或点任意分段）才 activate() 加载并开始播放。
    private var coverPlaceholder: some View {
        ZStack {
            LinearGradient(colors: [Color.black.opacity(0.88), Color.black.opacity(0.62)],
                           startPoint: .top, endPoint: .bottom)
            if isLoading {
                ProgressView().controlSize(.large).tint(.white)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(.white.opacity(0.92))
                    Text("点击播放")
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { playFromStart() }
    }

    private var segmentList: some View {
        // 用 ScrollView + LazyVStack 而不是 List：这个视图外层始终嵌在别的滚动容器里
        // （历史详情的 ScrollView / 新建页的 Form），List 嵌在滚动容器里拿不到有界高度、
        // 内部不滚动、超出部分会被裁掉够不到。ScrollView 在嵌套时能正常独立滚动。
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(segments) { seg in
                        SegmentRow(segment: seg, isActive: seg.id == activeSegmentID) {
                            seek(to: seg.start)
                        }
                        .id(seg.id)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            .onChange(of: activeSegmentID) { _, id in
                // 播放到哪句就把哪句滚进视野（只在跨句边界时触发，不打断手动滚动的常态）。
                guard let id else { return }
                withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private var currentSubtitle: String? {
        segments.first { currentTime >= $0.start && currentTime < $0.end }?.text
    }

    private func subtitleCaption(_ text: String) -> some View {
        Text(text)
            .font(.title3.weight(.medium))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
            .foregroundStyle(.white)
            .padding(.bottom, 32)
            .allowsHitTesting(false)
    }

    /// 点分段跳转：播放器可能还停在封面态（切换会话后默认不加载），先 activate 加载再 seek 播放。
    private func seek(to time: TimeInterval) {
        Task {
            await activate()
            // 在 async 上下文里 seek(to:) 会解析到 AVPlayer 的 async 重载，需 await。
            await player.seek(to: CMTime(seconds: time, preferredTimescale: 600))
            player.play()
        }
    }

    /// 点封面：激活并从当前位置（切换后为 0）开始播放。
    private func playFromStart() {
        Task {
            await activate()
            player.play()
        }
    }

    private func installTimeObserver() {
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            // 回调已通过 queue: .main 保证在主线程执行，用 assumeIsolated 告知类型检查器。
            MainActor.assumeIsolated {
                currentTime = time.seconds
                subtitleModel.currentTime = time.seconds
                activeSegmentID = segments.first { currentTime >= $0.start && currentTime < $0.end }?.id
            }
        }
    }

    private func removeTimeObserver() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
    }

    /// 切换会话（urls 变）时的**重置**：卸下 player 内容、摘掉观察者、回到封面态，**不加载新内容**。
    /// 加载推迟到用户点封面/分段时的 activate()，这样切换会话时视频区零延迟、不闪。
    private func resetForNewSession() {
        removeTimeObserver()   // 摘掉上一个 session 的观察者，不然会一直堆积。
        player.pause()
        player.replaceCurrentItem(with: nil)
        isActivated = false
        isLoading = false
        currentTime = 0
        activeSegmentID = nil
        subtitleModel.currentTime = 0
        refreshDetachedContentIfNeeded()
    }

    /// 首次真正加载并接管播放：建 AVPlayerItem（多 take 拼接是异步的）、挂时间观察者。幂等——
    /// 已激活 / 正在加载都直接返回，避免重复加载或观察者堆积。由点封面 / 点分段 / 弹出播放触发。
    private func activate() async {
        guard !isActivated, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        let item: AVPlayerItem?
        if urls.isEmpty {
            item = nil
        } else if urls.count == 1 {
            // 不需要样本级精确时长（默认 true 才需要）——近似值只读 mvhd 头，省点解析开销，播放够用。
            let asset = AVURLAsset(url: urls[0], options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
            item = AVPlayerItem(asset: asset)
        } else {
            item = try? await Self.makeCompositionItem(urls: urls)
        }

        player.replaceCurrentItem(with: item)
        removeTimeObserver()    // 双保险：并发/重入时不留旧观察者
        installTimeObserver()   // 用的是这次调用时最新的 segments，不会停留在旧值
        isActivated = true
        refreshDetachedContentIfNeeded()
    }

    private func toggleSubtitlePanel() {
        if isSubtitlePanelVisible {
            subtitlePanel?.close()
            isSubtitlePanelVisible = false
        } else {
            let panel = subtitlePanel ?? PlaybackSubtitlePanel(model: subtitleModel)
            subtitlePanel = panel
            panel.onClose = { isSubtitlePanelVisible = false }
            panel.show()
            isSubtitlePanelVisible = true
        }
    }

    private func toggleDetached() {
        if isDetached {
            closeDetachedWindow()
        } else {
            Task {
                await activate()   // 弹窗播放需要 player 已加载内容
                detachedWindow.onClose = { isDetached = false }
                detachedWindow.show(title: title, content: AnyView(DetachedVideoContentView(player: player, segments: segments)))
                isDetached = true
            }
        }
    }

    private func closeDetachedWindow() {
        detachedWindow.close()
        isDetached = false
    }

    private func refreshDetachedContentIfNeeded() {
        guard isDetached else { return }
        detachedWindow.updateContent(AnyView(DetachedVideoContentView(player: player, segments: segments)))
    }

    /// 把多个 take 的音频文件依次拼接成一条无缝时间轴（都是纯音频轨，不涉及视频拼接）。
    private static func makeCompositionItem(urls: [URL]) async throws -> AVPlayerItem {
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw "无法创建拼接音轨"
        }

        var cursor = CMTime.zero
        for url in urls {
            let asset = AVURLAsset(url: url)
            guard let assetTrack = try await asset.loadTracks(withMediaType: .audio).first else { continue }
            let duration = try await asset.load(.duration)
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: assetTrack, at: cursor)
            cursor = CMTimeAdd(cursor, duration)
        }

        return AVPlayerItem(asset: composition)
    }
}

private struct SegmentRow: View {
    let segment: TranscriptSegment
    let isActive: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 8) {
                Text(timeLabel(segment.start))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 56, alignment: .leading)
                Text(segment.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())   // 整行（含留白）都可点，而不只是文字
        }
        .buttonStyle(.plain)
        .background(isActive ? Color.accentColor.opacity(0.15) : Color.clear)
    }

    private func timeLabel(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

/// 弹出窗口里的播放内容：视频 + 底部字幕叠层，自带一份独立的时间观察者（AVPlayer 允许
/// 多个观察者同时挂着），不需要跟内嵌视图共享 currentTime——两边各自订阅同一个 player。
private struct DetachedVideoContentView: View {
    let player: AVPlayer
    let segments: [TranscriptSegment]

    @State private var currentTime: TimeInterval = 0
    @State private var timeObserver: Any?

    var body: some View {
        ZStack(alignment: .bottom) {
            VideoPlayer(player: player)
            if let text = currentSubtitle {
                Text(text)
                    .font(.title2.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                    .foregroundStyle(.white)
                    .padding(.bottom, 28)
                    .allowsHitTesting(false)
            }
        }
        .frame(minWidth: 480, minHeight: 320)
        .onAppear {
            let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
            timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
                MainActor.assumeIsolated { currentTime = time.seconds }
            }
        }
        .onDisappear {
            if let timeObserver { player.removeTimeObserver(timeObserver) }
        }
    }

    private var currentSubtitle: String? {
        segments.first { currentTime >= $0.start && currentTime < $0.end }?.text
    }
}

/// 视频弹出到独立窗口播放：跟内嵌视图共用同一个 AVPlayer（不是另开一路播放，进度/音频
/// 天然保持同步），窗口是普通可缩放/可最大化的 NSWindow——想要更大画面时拖大或点绿色按钮
/// 最大化即可，不需要把整个 app 主窗口都塞给播放器。
@MainActor
final class DetachedVideoWindowController {
    private var window: NSWindow?
    private var hostingView: NSHostingView<AnyView>?
    private var closeObserver: WindowCloseObserver?
    /// 用户直接点窗口原生关闭按钮时触发（而不是调用方主动调 close()）。
    var onClose: (() -> Void)?

    func show(title: String, content: AnyView) {
        if let window {
            hostingView?.rootView = content
            window.makeKeyAndOrderFront(nil)
            return
        }

        let hostingView = NSHostingView(rootView: content)
        self.hostingView = hostingView

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 500),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.contentView = hostingView
        window.isReleasedWhenClosed = false

        let observer = WindowCloseObserver { [weak self] in self?.onClose?() }
        window.delegate = observer
        closeObserver = observer

        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }

    /// 会话切换、或转写中新 segments 到达时，刷新窗口里的内容（同一个 player 已经在播新内容了，
    /// 这里只是让字幕跟着换成新的 segments）。
    func updateContent(_ content: AnyView) {
        hostingView?.rootView = content
    }

    func close() {
        window?.close()
        window = nil
        hostingView = nil
        closeObserver = nil
    }
}
