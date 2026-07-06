import SwiftUI

@MainActor
struct RootView: View {
    @State private var permission = AudioRecordingPermission()

    var body: some View {
        switch permission.status {
        case .authorized:
            MainView()
        case .unknown, .denied:
            PermissionGateView(permission: permission)
        }
    }
}

/// 首次启动 / 未授权时的欢迎与权限引导页。不再是干巴巴的一行表单——
/// app 图标 + 名称 + 一句「为什么需要音频采集权限」的说明，一个显眼的主按钮。
/// 授权后自动切到主界面（状态在 `didBecomeActive` 时自动复查，无需用户手动刷新）。
@MainActor
private struct PermissionGateView: View {
    let permission: AudioRecordingPermission

    private var isDenied: Bool { permission.status == .denied }

    var body: some View {
        VStack(spacing: 28) {
            VStack(spacing: 12) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 84, height: 84)
                Text("EchoScribe")
                    .font(.system(size: 30, weight: .bold))
                Text("Transcribe audio from any app")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            card
        }
        .padding(48)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var card: some View {
        VStack(spacing: 14) {
            Image(systemName: isDenied ? "microphone.slash.fill" : "waveform.badge.mic")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(isDenied ? Color.orange : Color.accentColor)
                .frame(height: 42)

            Text(isDenied ? "Audio Capture Is Turned Off" : "Allow Audio Capture")
                .font(.title2.bold())

            Text(isDenied
                 ? "EchoScribe can't record until you enable it. Open System Settings, turn on EchoScribe under Audio Capture, then come back — access is detected automatically."
                 : "EchoScribe records audio from other apps and your system output, then transcribes it into text. macOS needs your permission before it can listen.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                if isDenied {
                    NSWorkspace.shared.openSystemSettings()
                } else {
                    permission.request()
                }
            } label: {
                Text(isDenied ? "Open System Settings" : "Allow Audio Capture")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 4)

            if isDenied {
                Label("Waiting for access…", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(28)
        .frame(maxWidth: 420)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(.secondary.opacity(0.2), lineWidth: 1)
        )
    }
}

extension NSWorkspace {
    func openSystemSettings() {
        guard let url = urlForApplication(withBundleIdentifier: "com.apple.systempreferences") else {
            assertionFailure("Failed to get System Settings app URL")
            return
        }

        openApplication(at: url, configuration: .init())
    }
}

#if DEBUG
#Preview {
    RootView()
}
#endif
