import ServiceManagement
import SwiftUI

@main
struct GPUMonitorApp: App {
    @StateObject private var stats = StatsModel()
    @StateObject private var pulls = PullRequestModel()

    init() { LoginItem.enableOnFirstLaunch() }

    var body: some Scene {
        MenuBarExtra {
            DropdownView(stats: stats, pulls: pulls)
        } label: {
            BarLabel(stats: stats, pulls: pulls)
        }
        .menuBarExtraStyle(.window)
    }
}

enum BarSetting {
    static let cpu = "showCPU", gpu = "showGPU", memory = "showMemory", pulls = "showPulls"
}

struct BarLabel: View {
    @ObservedObject var stats: StatsModel
    @ObservedObject var pulls: PullRequestModel
    @AppStorage(BarSetting.cpu) private var showCPU = true
    @AppStorage(BarSetting.gpu) private var showGPU = true
    @AppStorage(BarSetting.memory) private var showMemory = true
    @AppStorage(BarSetting.pulls) private var showPulls = true

    var body: some View {
        if text.isEmpty {
            Image(systemName: "gauge.with.dots.needle.50percent")
                .accessibilityLabel("GPU Monitor")
        } else {
            Text(text).monospacedDigit()
        }
    }

    private var text: String {
        var parts: [String] = []
        if showCPU { parts.append("CPU " + padded(stats.latest?.cpu)) }
        if showGPU { parts.append("GPU " + padded(stats.latest?.gpu)) }
        if showMemory { parts.append("MEM " + padded(stats.latest?.memory)) }
        if showPulls { parts.append("PR " + (pulls.mine.map { "\($0.issueCount)" } ?? "–")) }
        return parts.joined(separator: "  ")
    }

    /// Pads with a digit-width space so the item doesn't jump around at 9% → 10%.
    private func padded(_ value: Double?) -> String {
        let text = percent(value)
        return text.count < 3 ? "\u{2007}" + text : text
    }
}

func percent(_ value: Double?) -> String {
    value.map { "\(Int(($0 * 100).rounded()))%" } ?? "–"
}

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    /// On by default, but only once installed: a build folder is not a stable login path.
    static func enableOnFirstLaunch() {
        let key = "didSetUpLoginItem"
        let parent = Bundle.main.bundleURL.deletingLastPathComponent().lastPathComponent
        guard parent == "Applications", !UserDefaults.standard.bool(forKey: key) else { return }
        do {
            try SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: key)
        } catch {
            NSLog("Could not enable start at login: \(error)")
        }
    }

    static func set(_ enabled: Bool) throws {
        if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}
