import SwiftUI
import AppKit
import ServiceManagement

// MARK: - Autopilot while Super Mac is closed
//
// The app bundle carries a launch agent (Contents/Library/LaunchAgents/app.supermac.autopilot.plist)
// that macOS starts once an hour. It runs this same binary with `--autopilot`: no window, no menu bar.
// It does the scheduled check only when one is due, and only when the app itself isn't running
// (the open app runs Autopilot on its own). Then it quits.

enum BackgroundAgent {
    static let plist = "app.supermac.autopilot.plist"
    static var service: SMAppService { SMAppService.agent(plistName: plist) }

    /// Turns the agent on while a schedule is set, off when Autopilot is off.
    @MainActor static func sync() {
        let want = Prefs.shared.autoScan != .off
        let s = service
        if want, s.status != .enabled, s.status != .requiresApproval {
            try? s.register()
        } else if !want, s.status == .enabled || s.status == .requiresApproval {
            try? s.unregister()
        }
    }

    static var needsApproval: Bool { service.status == .requiresApproval }
    static var isOn: Bool { service.status == .enabled }
}

enum Headless {
    @MainActor static func run() async {
        // The open app already runs Autopilot; never do it twice.
        let me = getpid()
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "app.supermac.mac")
            .filter { $0.processIdentifier != me }
        guard others.isEmpty else { return }

        let p = Prefs.shared
        guard p.autoScan != .off else { return }
        DiskForecast.shared.sample()
        Automation.shared.checkDisk()
        if let next = p.nextAutoRun, Date() >= next {
            await Automation.shared.runNow(automatic: true)
        }
        // Give a posted notification time to reach Notification Center before the process ends.
        try? await Task.sleep(for: .seconds(3))
    }
}

#if !TESTING
@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--autopilot") {
            Task { @MainActor in
                await Headless.run()
                exit(0)
            }
            dispatchMain()
        } else {
            SuperMacApp.main()
        }
    }
}
#endif
