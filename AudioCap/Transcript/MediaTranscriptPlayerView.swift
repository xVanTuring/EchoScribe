import SwiftUI
import AVKit
import AVFoundation
import CoreMedia

/// 播放一个 session 的音频（单个 take 直接播放；多个 take 用 AVMutableComposition
/// 无缝拼接成一条连续时间轴），并把 segments（已经是全局时间轴）跟播放进度同步显示；
/// VideoPlayer 自带的控制条即可控制播放进度（拖动/播放/暂停）。
/// 下方分段列表点击可直接跳转播放位置。
@MainActor
struct MediaTranscriptPlayerView: View {
    let urls: [URL]
    let segments: [TranscriptSegment]

    @State private var player: AVPlayer
    @State private var currentTime: TimeInterval = 0
    @State private var timeObserver: Any?
    @State private var activeSegmentID: TranscriptSegment.ID?

    // 悬浮字幕（外部窗口，随播放进度累加显示，类似实时字幕）
    @State private var subtitleModel: PlaybackSubtitleModel
    @State private var subtitlePanel: PlaybackSubtitlePanel?

    init(urls: [URL], segments: [TranscriptSegment]) {
        self.urls = urls
        self.segments = segments
        // 单个 take：直接用它的 URL；多个 take：先给个空播放器，.task 里异步拼好 composition 再换上去。
        _player = State(initialValue: urls.count == 1 ? AVPlayer(url: urls[0]) : AVPlayer())
        _subtitleModel = State(initialValue: PlaybackSubtitleModel(segments: segments))
    }

    var body: some View {
        VStack(spacing: 12) {
            ZStack(alignment: .bottom) {
                VideoPlayer(player: player)

                if let text = currentSubtitle {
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
            }
            .frame(minHeight: 260)

            HStack {
                Spacer()
                Button {
                    if subtitlePanel == nil {
                        subtitlePanel = PlaybackSubtitlePanel(model: subtitleModel)
                    }
                    subtitlePanel?.show()
                } label: {
                    Label("悬浮字幕", systemImage: "text.bubble")
                }
                .controlSize(.small)
            }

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
                .frame(minHeight: 160, maxHeight: 260)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
                .onChange(of: activeSegmentID) { _, id in
                    // 播放到哪句就把哪句滚进视野（只在跨句边界时触发，不打断手动滚动的常态）。
                    guard let id else { return }
                    withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
        .task {
            guard urls.count > 1 else { return }
            if let item = try? await Self.makeCompositionItem(urls: urls) {
                player.replaceCurrentItem(with: item)
            }
        }
        // 转写中打开的悬浮字幕不能停在初次出现时的那份 partial 上：segments 随后台转写持续增长，
        // 这里同步进 subtitleModel，面板才能跟着看到新到的句子。
        .onChange(of: segments) { subtitleModel.segments = segments }
        .onAppear { installTimeObserver() }
        .onDisappear {
            removeTimeObserver()
            subtitlePanel?.close()
            subtitlePanel = nil
        }
    }

    private var currentSubtitle: String? {
        segments.first { currentTime >= $0.start && currentTime < $0.end }?.text
    }

    private func seek(to time: TimeInterval) {
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600))
        player.play()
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
