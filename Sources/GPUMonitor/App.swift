import OSLog
import ServiceManagement
import SwiftUI

let log = Logger(subsystem: "local.gpumonitor", category: "app")

@main
struct GPUMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            DropdownView(stats: delegate.stats, pulls: delegate.pulls, updates: delegate.updates)
        } label: {
            BarLabel(readings: delegate.stats.bar, pulls: delegate.pulls)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Owns the models, so a new sample redraws only the views that show it, not the whole scene.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let stats = StatsModel()
    let pulls = PullRequestModel()
    let updates = UpdateModel()
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        LoginItem.enableOnFirstLaunch()
        Notifier.shared.start()
    }

    /// macOS hides menu bar items that don't fit. Opening the app again shows the same
    /// controls in a window, so Settings and Quit are always reachable.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if window == nil {
            let content = NSHostingController(rootView: DropdownView(stats: stats, pulls: pulls, updates: updates))
            let window = NSWindow(contentViewController: content)
            window.title = "GPU Monitor"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        return false
    }
}

enum BarSetting {
    static let cpu = "showCPU", gpu = "showGPU", memory = "showMemory", pulls = "showPulls", runs = "showRuns"
    static let defaultValue = true
}

struct BarLabel: View {
    @ObservedObject var readings: BarReadings
    @ObservedObject var pulls: PullRequestModel
    @AppStorage(BarSetting.cpu) private var showCPU = BarSetting.defaultValue
    @AppStorage(BarSetting.gpu) private var showGPU = BarSetting.defaultValue
    @AppStorage(BarSetting.memory) private var showMemory = BarSetting.defaultValue
    @AppStorage(BarSetting.pulls) private var showPulls = BarSetting.defaultValue
    @AppStorage(BarSetting.runs) private var showRuns = BarSetting.defaultValue

    var body: some View {
        let text = barText(
            cpu: showCPU ? readings.values.cpu : nil,
            gpu: showGPU ? readings.values.gpu : nil,
            memory: showMemory ? readings.values.memory : nil,
            pulls: showPulls ? pullCountText(pulls.mine?.issueCount, failed: pulls.error != nil) : nil,
            runs: showRuns && pulls.error == nil ? runCountText(pulls.branches) : nil
        )
        if text.isEmpty {
            Image(systemName: "gauge.with.dots.needle.50percent")
                .accessibilityLabel("GPU Monitor")
        } else {
            Text(text).monospacedDigit()
        }
    }
}

/// Nil parts are hidden. Percentages are padded with a digit-width space so the item
/// doesn't jump around at 9% → 10%.
func barText(cpu: String?, gpu: String?, memory: String?, pulls: String?, runs: String? = nil) -> String {
    func padded(_ text: String) -> String { text.count < 3 ? "\u{2007}" + text : text }
    return [
        cpu.map { "CPU " + padded($0) },
        gpu.map { "GPU " + padded($0) },
        memory.map { "MEM " + padded($0) },
        pulls.map { "PR " + $0 },
        runs.map { "RUN " + $0 },
    ].compactMap { $0 }.joined(separator: "  ")
}

/// "3!" means the last refresh failed, so the count may be out of date.
func pullCountText(_ count: Int?, failed: Bool) -> String {
    (count.map(String.init) ?? "–") + (failed ? "!" : "")
}

/// Nil when nothing is running, so it takes no space in the menu bar.
func runCountText(_ branches: [MainBranch]?) -> String? {
    let count = (branches ?? []).map(\.activeCount).reduce(0, +)
    return count > 0 ? String(count) : nil
}

/// "Version 1.2 (73bade7)". The commit is recorded by scripts/build.sh.
func versionText(_ info: [String: Any]?) -> String {
    guard let version = info?["CFBundleShortVersionString"] as? String else { return "Development build" }
    let commit = (info?["GPUMonitorCommit"] as? String).map { " (\($0))" } ?? ""
    return "Version \(version)\(commit)"
}

func percent(_ value: Double?) -> String {
    value.map { "\(Int(($0 * 100).rounded()))%" } ?? "–"
}

@MainActor
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    static var needsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    /// A build folder is not a stable login path: the next build deletes it.
    private static var isInstalled: Bool {
        Bundle.main.bundleURL.deletingLastPathComponent().lastPathComponent == "Applications"
    }

    /// On by default, but tried only once, so it never overrides a later choice to turn it off.
    static func enableOnFirstLaunch() {
        let key = "didSetUpLoginItem"
        guard isInstalled, !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        do {
            try SMAppService.mainApp.register()
        } catch {
            log.error("Could not enable start at login: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Returns a message if the change didn't take effect.
    static func set(_ enabled: Bool) -> String? {
        if enabled, !isInstalled { return "Move GPU Monitor to the Applications folder first." }
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            if !needsApproval { return error.localizedDescription }
        }
        return enabled && needsApproval ? "Allow GPU Monitor under Login Items in System Settings." : nil
    }
}
