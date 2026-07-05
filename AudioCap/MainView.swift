import SwiftUI

/// 权限通过后的主界面：先选转录模式（实时/离线），再进入采集与转录。
@MainActor
struct MainView: View {
    @State private var config = ASRConfig()
    @State private var mode: TranscriptionMode?
    @State private var showSettings = false

    var body: some View {
        Group {
            if let mode {
                ProcessSelectionView(
                    mode: mode,
                    config: config,
                    onChangeMode: { self.mode = nil },
                    onOpenSettings: { showSettings = true }
                )
            } else {
                ModeSelectionView(
                    config: config,
                    onSelect: { self.mode = $0 },
                    onOpenSettings: { showSettings = true }
                )
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(config: config)
        }
    }
}

#if DEBUG
#Preview {
    MainView()
}
#endif
