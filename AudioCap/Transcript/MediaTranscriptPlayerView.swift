import SwiftUI
import AVKit
import AVFoundation
import CoreMedia
import AppKit

/// 视频画面上叠加字幕（burned-in caption）是否显示。内嵌播放器和弹出窗口共享同一个实例，
/// 所以在任一处切换、两处都同步；@Observable 让两棵 SwiftUI 树（含 NSHostingView 里那棵）都跟着刷新。
@Observable
final class VideoCaptionOptions {
    var isVisible: Bool = true
}

/// 播放一个 session 的音频/视频（单个 take 直接播放；多个 take 用 AVMutableComposition
/// 无缝拼接成一条连续时间轴），并把 segments（已经是全局时间轴）跟播放进度同步显示；
/// VideoPlayer 自带的控制条即可控制播放进度（拖动/播放/暂停）。
/// 下方分段列表点击可直接跳转播放位置；视频区/字幕列表高度跟随窗口自适应。
/// 视频画面上的字幕可用「字幕」按钮开关（内嵌与弹出窗口共享同一开关）。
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

    // 视频画面上的字幕是否显示（内嵌播放器与弹出窗口共享同一开关）。
    @State private var captionOptions = VideoCaptionOptions()

    // 未播放时封面显示的视频首帧（从文件导出）。纯音频没有画面则为 nil，回退到只有播放按钮的封面。
    @State private var thumbnail: NSImage?
    // 视频宽高比（宽/高），用来让画框贴合视频、避免大片留白；纯音频/未知为 nil（用紧凑高度）。
    @State private var videoAspect: CGFloat?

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
                VStack(spacing: 12) {
                    // 视频控件的尺寸 = 视频画面按比例缩放后的矩形本身，视频**完全填满控件、零黑边**；
                    // 控件居中，左右/上下多出来的是详情页的**空白背景**（不是控件内部的黑边）。
                    // 纯音频没画面 → 紧凑一条。
                    if let aspect = videoAspect {
                        videoArea
                            .aspectRatio(aspect, contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: min(geo.size.height * 0.6, 460))
                    } else {
                        videoArea
                            .frame(maxWidth: .infinity)
                            .frame(height: 120)
                    }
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
                        isDetached ? "Bring Back Here" : "Open in Window",
                        systemImage: isDetached ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
                    )
                }
                .controlSize(.small)

                Button {
                    toggleSubtitlePanel()
                } label: {
                    Label(
                        isSubtitlePanelVisible ? "Hide Floating Subtitles" : "Floating Subtitles",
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
            await loadThumbnail()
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

    @ViewBuilder
    private var videoArea: some View {
        Group {
            if isDetached {
                ContentUnavailableView {
                    Label("Video Popped Out", systemImage: "rectangle.on.rectangle")
                } description: {
                    Text("Playback continues in its own window, with audio and captions staying in sync. Closing that window brings it back here automatically.")
                } actions: {
                    Button("Bring Back Here") { closeDetachedWindow() }
                }
            } else if isActivated {
                ZStack(alignment: .bottom) {
                    SystemVideoPlayer(player: player, captionOptions: captionOptions)
                    if captionOptions.isVisible, let text = currentSubtitle {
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
        // 视频比例不满时的留白 = 窗口背景色（跟随主题），圆角画面 —— 参考苹果 Developer app 的观感。
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    /// 未激活时的静态封面：不实例化 AVPlayerItem，所以切换会话到这一步是零延迟、不会闪。
    /// 显示视频首帧（纯音频没有则只有播放按钮）+ 居中的圆形播放按钮，点一下 activate() 加载并播放。
    private var coverPlaceholder: some View {
        ZStack {
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)   // 外层已按视频比例定框，这里填满即可、无边
            }
            if isLoading {
                ProgressView().controlSize(.large).tint(.white)
            } else {
                playButton
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { playFromStart() }
    }

    /// 居中的圆形播放按钮：统一用**毛玻璃模糊**（`.thinMaterial`）——比液态玻璃更耐看，
    /// 任意封面上也看得清。
    private var playButton: some View {
        Image(systemName: "play.fill")
            .font(.system(size: 26, weight: .semibold))
            .foregroundStyle(.white)
            .offset(x: 2)                 // 三角形视觉居中
            .frame(width: 72, height: 72)
            .background(.thinMaterial, in: Circle())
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
            // 抬到 AVKit 系统控制条（进度/音量，浮在视频底部 ~44pt）之上，避免视觉重叠。
            .padding(.bottom, 64)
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
        // 故意**不**清空 thumbnail / videoAspect：切换会话时若先清成 nil，视频区会瞬间缩成音频紧凑态
        // （120pt）、封面变空白，等新缩略图加载好（~100ms）再弹回视频比例高度 —— 整个详情页高度重排
        // 两次 = 肉眼可见的「整页闪一下」。保留上一个作为过渡，让 loadThumbnail 拿到新值后直接覆盖：
        // 视频→视频（比例相同）切换高度基本不变，不再闪。
        refreshDetachedContentIfNeeded()
    }

    /// 导出第一个 take 的首帧作为封面 + 记下视频宽高比（异步，不阻塞）。纯音频保持 nil（紧凑封面）。
    private func loadThumbnail() async {
        // .task(id: urls) 会在会话切换时取消并重跑，所以到这里 urls 仍是这次的，直接赋值即可。
        if let url = urls.first {
            let image = await Self.firstFrame(of: url)
            thumbnail = image
            videoAspect = (image != nil && image!.size.height > 0) ? image!.size.width / image!.size.height : nil
        } else {
            thumbnail = nil
            videoAspect = nil
        }
        refreshDetachedContentIfNeeded()   // 弹窗开着时，用新算出的比例更新窗口的锁定比例
    }

    nonisolated private static func firstFrame(of url: URL) async -> NSImage? {
        let asset = AVURLAsset(url: url)
        // 纯音频（无视频轨）没画面，别白生成。
        guard let videoTracks = try? await asset.loadTracks(withMediaType: .video),
              !videoTracks.isEmpty else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        // 取 0.2s 而非第 0 帧——首帧常是全黑/淡入。
        let time = CMTime(seconds: 0.2, preferredTimescale: 600)
        guard let cgImage = try? await generator.image(at: time).image else { return nil }
        // 用真实像素尺寸建 NSImage：既保证渲染清晰，也让 .size 能算出正确宽高比。
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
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
                detachedWindow.show(title: title, content: AnyView(DetachedVideoContentView(player: player, segments: segments, captionOptions: captionOptions)), aspect: videoAspect)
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
        detachedWindow.updateContent(AnyView(DetachedVideoContentView(player: player, segments: segments, captionOptions: captionOptions)), aspect: videoAspect)
    }

    /// 把多个 take 的音频文件依次拼接成一条无缝时间轴（都是纯音频轨，不涉及视频拼接）。
    private static func makeCompositionItem(urls: [URL]) async throws -> AVPlayerItem {
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw "Failed to create the merged audio track"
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

/// 用 AppKit 的 `AVPlayerView` 承载视频，保留**系统原生控制条**（进度/时间/音量/全屏/AirPlay），
/// 并通过 `actionPopUpButtonMenu` 在控制条里加一个原生动作按钮，菜单里放「字幕」显示开关。
/// 这是原生 macOS 往系统控制条加控件的唯一官方途径——UIKit 的 `transportBarCustomMenuItems`
/// （苹果 Developer app 那种直接 CC 图标用的）在 AppKit AVKit 里并不存在。
private struct SystemVideoPlayer: NSViewRepresentable {
    let player: AVPlayer
    let captionOptions: VideoCaptionOptions

    func makeCoordinator() -> Coordinator { Coordinator(captionOptions: captionOptions) }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect   // 保持比例、居中
        view.actionPopUpButtonMenu = context.coordinator.menu
        // 让画面比例不满时的留白（letterbox/pillarbox）用**窗口背景色**而不是刺眼纯黑，
        // 跟随明暗主题，视觉上像「两侧空白」而不是黑边（参考苹果 Developer app）。
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
        view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor   // 跟随主题切换
        context.coordinator.captionOptions = captionOptions
        context.coordinator.syncMenuState()   // 别处（若有）切换后，让栏里菜单的勾选跟上
    }

    /// 持有那一个「字幕」菜单项，处理它的点击（toggle 共享的 captionOptions）并同步勾选态。
    @MainActor
    final class Coordinator: NSObject {
        var captionOptions: VideoCaptionOptions
        let menu = NSMenu()
        private let captionItem = NSMenuItem(title: String(localized: "Captions"), action: nil, keyEquivalent: "")

        init(captionOptions: VideoCaptionOptions) {
            self.captionOptions = captionOptions
            super.init()
            captionItem.target = self
            captionItem.action = #selector(toggleCaption)
            menu.addItem(captionItem)
            syncMenuState()
        }

        func syncMenuState() {
            captionItem.state = captionOptions.isVisible ? .on : .off
        }

        @objc private func toggleCaption() {
            captionOptions.isVisible.toggle()
            syncMenuState()
        }
    }
}

/// 弹出窗口里的播放内容：视频 + 底部字幕叠层，自带一份独立的时间观察者（AVPlayer 允许
/// 多个观察者同时挂着），不需要跟内嵌视图共享 currentTime——两边各自订阅同一个 player。
private struct DetachedVideoContentView: View {
    let player: AVPlayer
    let segments: [TranscriptSegment]
    let captionOptions: VideoCaptionOptions

    @State private var currentTime: TimeInterval = 0
    @State private var timeObserver: Any?

    var body: some View {
        ZStack(alignment: .bottom) {
            SystemVideoPlayer(player: player, captionOptions: captionOptions)
            if captionOptions.isVisible, let text = currentSubtitle {
                Text(text)
                    .font(.title2.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                    .foregroundStyle(.white)
                    // 抬到 AVKit 系统控制条之上，避免和进度/音量重叠。
                    .padding(.bottom, 64)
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
    /// 已经应用到窗口的视频宽高比，避免每次刷新内容都重新 setContentSize（那样会打断用户的手动缩放）。
    private var appliedAspect: CGFloat?
    /// 用户直接点窗口原生关闭按钮时触发（而不是调用方主动调 close()）。
    var onClose: (() -> Void)?

    func show(title: String, content: AnyView, aspect: CGFloat?) {
        if let window {
            hostingView?.rootView = content
            applyAspect(aspect, to: window)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let hostingView = NSHostingView(rootView: content)
        self.hostingView = hostingView

        // 初始尺寸按视频比例给（宽 760，按比例算高），音频用默认 760×500。
        let w: CGFloat = 760
        let h: CGFloat = (aspect.flatMap { $0 > 0 ? w / $0 : nil }) ?? 500
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: w, height: h),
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

        applyAspect(aspect, to: window)
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }

    /// 把窗口缩放锁定到视频比例——用户缩放时只能等比例变，视频（resizeAspect）就永远填满窗口、
    /// 没有 letterbox 黑边。只有比例**变化**时才主动 setContentSize，避免打断用户的手动缩放。
    /// 音频（无比例）解除锁定，自由缩放。
    private func applyAspect(_ aspect: CGFloat?, to window: NSWindow) {
        guard let aspect, aspect > 0 else {
            window.resizeIncrements = NSSize(width: 1, height: 1)   // 解除比例锁
            appliedAspect = nil
            return
        }
        let changed = appliedAspect != aspect
        window.contentAspectRatio = NSSize(width: aspect, height: 1)
        if changed, let content = window.contentView, content.bounds.width > 0 {
            let cw = content.bounds.width
            window.setContentSize(NSSize(width: cw, height: (cw / aspect).rounded()))
        }
        appliedAspect = aspect
    }

    /// 会话切换、或转写中新 segments 到达时，刷新窗口里的内容（同一个 player 已经在播新内容了，
    /// 这里只是让字幕跟着换成新的 segments）。
    func updateContent(_ content: AnyView, aspect: CGFloat?) {
        hostingView?.rootView = content
        if let window { applyAspect(aspect, to: window) }
    }

    func close() {
        window?.close()
        window = nil
        hostingView = nil
        closeObserver = nil
        appliedAspect = nil
    }
}
