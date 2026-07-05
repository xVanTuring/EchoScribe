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

    init(urls: [URL], segments: [TranscriptSegment]) {
        self.urls = urls
        self.segments = segments
        // 单个 take：直接用它的 URL；多个 take：先给个空播放器，.task 里异步拼好 composition 再换上去。
        _player = State(initialValue: urls.count == 1 ? AVPlayer(url: urls[0]) : AVPlayer())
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

            List(segments) { seg in
                SegmentRow(segment: seg, isActive: seg.id == activeSegmentID) {
                    seek(to: seg.start)
                }
            }
            .frame(minHeight: 160, maxHeight: 260)
        }
        .task {
            guard urls.count > 1 else { return }
            if let item = try? await Self.makeCompositionItem(urls: urls) {
                player.replaceCurrentItem(with: item)
            }
        }
        .onAppear { installTimeObserver() }
        .onDisappear { removeTimeObserver() }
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
        }
        .buttonStyle(.plain)
        .listRowBackground(isActive ? Color.accentColor.opacity(0.15) : Color.clear)
    }

    private func timeLabel(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
