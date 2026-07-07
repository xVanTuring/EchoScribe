import XCTest
@testable import AudioCap

/// `AudioProcessController.resolveCaptureProcess` 的纯逻辑测试：把「窗口 owner pid + bundle」
/// 解析成真正可采集音频的进程（重点是 Chrome 等把音频放在 helper 子进程的情况）。
final class AudioProcessResolveTests: XCTestCase {

    private func proc(_ pid: pid_t, _ bundle: String?, audioActive: Bool = false) -> AudioProcess {
        AudioProcess(id: pid, kind: .app, name: bundle ?? "pid\(pid)",
                     audioActive: audioActive, bundleID: bundle, bundleURL: nil, objectID: 0)
    }

    /// 普通 App：窗口进程自己就在发声，精确 pid 命中。
    func testExactPidMatchForNormalApp() {
        let apps = [proc(100, "com.apple.Music", audioActive: true),
                    proc(200, "com.apple.Safari")]
        let r = AudioProcessController.resolveCaptureProcess(ownerPID: 100, ownerBundleID: "com.apple.Music", in: apps)
        XCTAssertEqual(r?.id, 100)
    }

    /// Chrome：窗口 owner 是主进程（未发声），真正发声的是 helper 子进程（bundle 前缀相同）——
    /// 应解析到那个正在发声的 helper，而不是主进程。
    func testPrefersAudioActiveHelperForChrome() {
        let apps = [
            proc(100, "com.google.Chrome", audioActive: false),                 // 主进程（窗口 owner）
            proc(101, "com.google.Chrome.helper", audioActive: false),          // 一个安静的 helper
            proc(102, "com.google.Chrome.helper", audioActive: true),           // 正在出声的 audio 服务
        ]
        let r = AudioProcessController.resolveCaptureProcess(ownerPID: 100, ownerBundleID: "com.google.Chrome", in: apps)
        XCTAssertEqual(r?.id, 102)
    }

    /// 同族都没在发声：回落到精确 pid（主进程）。
    func testFallsBackToExactPidWhenNoFamilyAudioActive() {
        let apps = [proc(100, "com.google.Chrome"),
                    proc(101, "com.google.Chrome.helper")]
        let r = AudioProcessController.resolveCaptureProcess(ownerPID: 100, ownerBundleID: "com.google.Chrome", in: apps)
        XCTAssertEqual(r?.id, 100)
    }

    /// 主进程不在音频列表、但同族 helper 在：回落到同族（挑发声的）。
    func testFallsBackToFamilyWhenExactMissing() {
        let apps = [proc(102, "com.google.Chrome.helper", audioActive: true)]
        let r = AudioProcessController.resolveCaptureProcess(ownerPID: 100, ownerBundleID: "com.google.Chrome", in: apps)
        XCTAssertEqual(r?.id, 102)
    }

    /// bundle 前缀不能误伤别的 App：`com.google.ChromeOther` 不算 `com.google.Chrome` 的子进程。
    func testPrefixDoesNotLeakToUnrelatedBundle() {
        let apps = [proc(100, "com.google.Chrome"),
                    proc(300, "com.google.ChromeOther", audioActive: true)]
        let r = AudioProcessController.resolveCaptureProcess(ownerPID: 100, ownerBundleID: "com.google.Chrome", in: apps)
        XCTAssertEqual(r?.id, 100)   // 不会跑去选 300
    }

    /// 没有 bundle 信息时也别崩：纯按 pid。
    func testNoBundleFallsBackToPid() {
        let apps = [proc(100, nil, audioActive: true)]
        let r = AudioProcessController.resolveCaptureProcess(ownerPID: 100, ownerBundleID: nil, in: apps)
        XCTAssertEqual(r?.id, 100)
    }

    // MARK: - resolveByName（历史「再录一段」按进程名重新解析）

    func testResolveByNamePrefersAudioActive() {
        let apps = [proc(100, "com.a", audioActive: false).renamed("Firefox"),
                    proc(101, "com.a", audioActive: true).renamed("Firefox")]
        let r = AudioProcessController.resolveByName("Firefox", in: apps)
        XCTAssertEqual(r?.id, 101)
    }

    func testResolveByNameReturnsNilWhenAbsent() {
        let apps = [proc(100, "com.a").renamed("Safari")]
        XCTAssertNil(AudioProcessController.resolveByName("Firefox", in: apps))
    }
}

private extension AudioProcess {
    func renamed(_ newName: String) -> AudioProcess {
        var copy = self; copy.name = newName; return copy
    }
}
