import SwiftUI
import AVKit
import AVFoundation

/// 播放导入的视频/音频文件，并把 Transcript 的分段字幕跟播放进度同步显示；
/// VideoPlayer 自带的控制条即可控制播放进度（拖动/播放/暂停）。
/// 下方分段列表点击可直接跳转播放位置。
@MainActor
struct MediaTranscriptPlayerView: View {
    let url: URL
    let transcript: Transcript

    @State private var player: AVPlayer
    @State private var currentTime: TimeInterval = 0
    @State private var timeObserver: Any?
    @State private var activeSegmentID: TranscriptSegment.ID?

    init(url: URL, transcript: Transcript) {
        self.url = url
        self.transcript = transcript
        _player = State(initialValue: AVPlayer(url: url))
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

            List(transcript.segments) { seg in
                SegmentRow(segment: seg, isActive: seg.id == activeSegmentID) {
                    seek(to: seg.start)
                }
            }
            .frame(minHeight: 160, maxHeight: 260)
        }
        .onAppear { installTimeObserver() }
        .onDisappear { removeTimeObserver() }
    }

    private var currentSubtitle: String? {
        transcript.segments.first { currentTime >= $0.start && currentTime < $0.end }?.text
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
                activeSegmentID = transcript.segments.first { currentTime >= $0.start && currentTime < $0.end }?.id
            }
        }
    }

    private func removeTimeObserver() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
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
