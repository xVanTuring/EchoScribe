import SwiftUI
import AppKit

let kAppSubsystem = "codes.rambo.AudioCap"

@main
struct AudioCapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

/// Enforces a single running instance of AudioCap. Per-process audio capture and
/// TCC-gated process taps don't tolerate being split across two copies of the app,
/// so if AudioCap is already running when another copy launches, hand focus to the
/// existing process and quit immediately — before any window appears.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }

        let current = NSRunningApplication.current
        let others = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != current.processIdentifier }

        // Only step aside for an instance that started before us, so two copies
        // launching at nearly the same moment can't terminate each other.
        let elder = others.first { other in
            guard let ours = current.launchDate else { return true }
            guard let theirs = other.launchDate else { return false }
            return theirs <= ours
        }

        if let elder {
            elder.activate()
            exit(0)
        }
    }
}
