import ServiceManagement
import SwiftUI

/// Recent SDKs make `@State` a macro whose plugin ships only with full Xcode.
/// Naming the property wrapper directly keeps Command Line Tools builds working.
typealias LocalState<Value> = SwiftUI.State<Value>

struct DropdownView: View {
    @ObservedObject var stats: StatsModel
    @ObservedObject var pulls: PullRequestModel
    @ObservedObject var updates: UpdateModel
    @LocalState private var showSettings = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MetricRow(name: "CPU", history: readings(\.cpu), color: .blue)
            MetricRow(name: "GPU", history: readings(\.gpu), color: .purple, detail: gpuDetail)
            MetricRow(name: "Memory", history: readings(\.memory), color: .green, detail: memoryDetail,
                      level: stats.latest?.pressure.map(MetricRow.Level.init))
            Divider()
            // Settings replaces the GitHub lists so the dropdown always fits on a laptop screen.
            if showSettings {
                SettingsView(pulls: pulls)
            } else {
                PullRequestsView(pulls: pulls)
                if !pulls.repos.isEmpty {
                    Divider()
                    MainBranchesView(pulls: pulls)
                }
            }
            Divider()
            if let release = updates.available {
                HStack {
                    Text("Version \(release.version) is available").font(.caption)
                    Spacer()
                    Button("Download") { if GitHub.isWebLink(release.html_url) { openURL(release.html_url) } }
                }
            }
            HStack {
                Button(showSettings ? "Hide Settings" : "Settings") { showSettings.toggle() }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 340)
        .background(VisibilityReader { view, visible in
            stats.setVisible(visible, view: view)
            if visible {
                pulls.refreshIfOld()
                Task { await updates.checkIfOld() }
            }
        })
    }

    private func readings(_ value: KeyPath<Sample, Double?>) -> [(time: TimeInterval, value: Double?)] {
        stats.history.map { ($0.time, $0[keyPath: value]) }
    }

    private var gpuDetail: String? {
        stats.latest != nil && stats.latest?.gpu == nil ? "No reading available" : nil
    }

    private var memoryDetail: String? {
        let gb = { (bytes: UInt64) in Double(bytes) / 1_073_741_824 }
        let pressure = switch stats.latest?.pressure {
        case .warning: " · Pressure elevated"
        case .critical: " · Pressure critical"
        default: ""
        }
        return stats.latest?.memoryUsed.map {
            String(format: "%.1f of %.0f GB", gb($0), gb(ProcessInfo.processInfo.physicalMemory)) + pressure
        }
    }
}

/// Reports when the window holding this view is shown or hidden. The menu bar dropdown keeps
/// its window after closing, so `onAppear` and `onDisappear` can't be relied on for this.
struct VisibilityReader: NSViewRepresentable {
    let onChange: @MainActor (ObjectIdentifier, Bool) -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView(onChange: onChange) }
    func updateNSView(_ view: TrackingView, context: Context) {}

    final class TrackingView: NSView {
        private let onChange: @MainActor (ObjectIdentifier, Bool) -> Void
        private var wasVisible = false

        init(onChange: @escaping @MainActor (ObjectIdentifier, Bool) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Not used from a nib") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                center.addObserver(self, selector: #selector(update),
                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            update()
        }

        @objc private func update() {
            let visible = window?.occlusionState.contains(.visible) ?? false
            guard visible != wasVisible else { return }
            wasVisible = visible
            // Deferred because this can run in the middle of a SwiftUI update.
            Task { @MainActor [onChange, id = ObjectIdentifier(self)] in onChange(id, visible) }
        }
    }
}

struct MetricRow: View {
    let name: String
    let history: [(time: TimeInterval, value: Double?)]
    let color: Color
    var detail: String?
    /// Overrides the level worked out from the value.
    var level: Level?

    enum Level {
        case normal, elevated, high

        init(_ pressure: MemoryPressure) {
            self = switch pressure {
            case .normal: .normal
            case .warning: .elevated
            case .critical: .high
            }
        }
    }

    /// The bar, chart and number turn red from 80% up.
    nonisolated static func isHigh(_ value: Double?) -> Bool { (value ?? 0) >= 0.8 }

    private var value: Double? { history.last?.value }
    private var currentLevel: Level { level ?? (Self.isHigh(value) ? .high : .normal) }
    private var isHigh: Bool { currentLevel == .high }
    private var currentColor: Color {
        switch currentLevel {
        case .normal: color
        case .elevated: .orange
        case .high: .red
        }
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text(name).fontWeight(.medium)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Text(percent(value)).monospacedDigit()
                    .fontWeight(isHigh ? .bold : .regular)
                    .foregroundStyle(isHigh ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
            }
            ProgressView(value: value ?? 0).tint(currentColor).opacity(value == nil ? 0.4 : 1)
            Sparkline(readings: history, color: currentColor).frame(height: 28)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue([percent(value), isHigh ? "high" : nil, detail].compactMap { $0 }.joined(separator: ", "))
    }
}

/// Fixed 0–100% scale over two minutes; newest sample at the right edge.
struct Sparkline: View {
    let readings: [(time: TimeInterval, value: Double?)]
    let color: Color

    var body: some View {
        Canvas { context, size in
            for segment in chartSegments(readings) where segment.count > 1 {
                let points = segment.map {
                    CGPoint(x: $0.x * size.width, y: 1 + (size.height - 2) * (1 - $0.y))
                }
                var line = Path()
                line.addLines(points)
                var area = line
                area.addLine(to: CGPoint(x: points[points.count - 1].x, y: size.height))
                area.addLine(to: CGPoint(x: points[0].x, y: size.height))
                area.closeSubpath()
                context.fill(area, with: .color(color.opacity(0.18)))
                context.stroke(line, with: .color(color), lineWidth: 1.5)
            }
        }
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

/// Orange icon with normal text: orange text is too faint in light mode.
struct WarningLabel: View {
    let text: String

    var body: some View {
        Label {
            Text(text).lineLimit(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.caption)
        .help(text)
    }
}

struct PullRequestsView: View {
    @ObservedObject var pulls: PullRequestModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Open pull requests").fontWeight(.medium)
                Spacer()
                if let updated = pulls.lastUpdated {
                    Text("Updated \(updated.formatted(date: .omitted, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if pulls.isLoading { ProgressView().controlSize(.mini) }
                Button { pulls.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .disabled(pulls.isLoading)
                    .help("Refresh")
                    .accessibilityLabel("Refresh pull requests")
            }
            if let problem = pulls.error ?? pulls.warning { WarningLabel(text: problem) }
            // One scroll area for all the sections, so the dropdown still fits on a laptop screen.
            // A scroll view has no natural height here, so only use one for long lists.
            if rowCount > 6 {
                ScrollView { lists.frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 330)
            } else {
                lists
            }
        }
    }

    private var rowCount: Int {
        [pulls.requested, pulls.mine, pulls.watched].map { $0?.nodes.count ?? 0 }.reduce(0, +)
    }

    private var lists: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let requested = pulls.requested, requested.issueCount > 0 {
                section("Review requested", requested, showAuthor: true)
            }
            if let mine = pulls.mine {
                section("Opened by me", mine, showAuthor: false)
            } else if pulls.error == nil {
                Text("Loading…").font(.caption).foregroundStyle(.secondary)
            }
            if !pulls.repos.isEmpty {
                if let watched = pulls.watched {
                    section("Opened by others", watched, showAuthor: true)
                } else if pulls.mine != nil {
                    Text("Opened by others").font(.caption).foregroundStyle(.secondary)
                    Text(pulls.isLoading ? "Loading…" : "Unavailable").font(.caption).foregroundStyle(.tertiary)
                }
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ list: PullRequestList, showAuthor: Bool) -> some View {
        Text("\(title) (\(list.issueCount))").font(.caption).foregroundStyle(.secondary)
        if list.nodes.isEmpty {
            Text(list.issueCount == 0 ? "None open" : "Unavailable").font(.caption).foregroundStyle(.tertiary)
        } else {
            ForEach(list.nodes) { PullRequestRow(pull: $0, showAuthor: showAuthor) }
            if list.issueCount > list.nodes.count {
                Text("Showing \(list.nodes.count) of \(list.issueCount)")
                    .font(.caption).foregroundStyle(.tertiary)
            }
        }
    }
}

struct PullRequestRow: View {
    let pull: PullRequest
    let showAuthor: Bool
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button { if GitHub.isWebLink(pull.url) { openURL(pull.url) } } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: checks.icon).foregroundStyle(checks.color)
                    .help(checks.label).accessibilityLabel(checks.label)
                VStack(alignment: .leading, spacing: 1) {
                    Text(pull.title).lineLimit(1)
                    subtitle.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(pull.title)
    }

    /// What stops or allows a merge comes early, so a long line doesn't cut it off.
    private var subtitle: Text {
        var text = Text("\(pull.repository.nameWithOwner) #\(pull.number)")
        switch pull.mergeState {
        case .conflicts: text = text + Text(" · ") + Text("Merge conflicts").bold().foregroundColor(.red)
        // Only yours: merging someone else's is usually their call.
        case .ready where !showAuthor: text = text + Text(" · ") + Text("Ready to merge").bold().foregroundColor(.primary)
        default: break
        }
        var parts: [String] = []
        if showAuthor, let author = pull.author { parts.append(author.login) }
        if pull.isDraft { parts.append("Draft") }
        switch pull.reviewDecision {
        case "APPROVED": parts.append("Approved")
        case "CHANGES_REQUESTED": parts.append("Changes requested")
        default: break
        }
        return parts.isEmpty ? text : text + Text(" · " + parts.joined(separator: " · "))
    }

    private var checks: (icon: String, color: Color, label: String) {
        switch pull.checkResult {
        case .passed: ("checkmark.circle.fill", .green, "Checks passed")
        case .failed: ("xmark.circle.fill", .red, "Checks failed")
        case .running: ("clock.fill", .orange, "Checks running")
        case .none: ("circle", .secondary, "No checks")
        }
    }
}

struct MainBranchesView: View {
    @ObservedObject var pulls: PullRequestModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("GitHub Actions on main").fontWeight(.medium)
                Spacer()
                if pulls.branches != nil {
                    let count = runCountText(pulls.branches)
                    Text(count.map { "\($0) running" } ?? "Nothing running")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let branches = pulls.branches {
                if branches.isEmpty {
                    Text("No runs").font(.caption).foregroundStyle(.tertiary)
                } else if branches.count > 3 {
                    ScrollView { rows(branches).frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 124)
                } else {
                    rows(branches)
                }
            } else {
                Text(pulls.isLoading ? "Loading…" : "Unavailable").font(.caption).foregroundStyle(.tertiary)
            }
        }
    }

    private func rows(_ branches: [MainBranch]) -> some View {
        VStack(alignment: .leading, spacing: 8) { ForEach(branches) { MainBranchRow(branch: $0) } }
    }
}

struct MainBranchRow: View {
    let branch: MainBranch
    @Environment(\.openURL) private var openURL

    private var run: MainBranch.Run { branch.runs[0] }

    var body: some View {
        Button { if GitHub.isWebLink(run.url) { openURL(run.url) } } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: icon.name).foregroundStyle(icon.color).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(branch.repo).lineLimit(1).truncationMode(.middle)
                    Text(branch.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(branch.repo), \(branch.branch): \(branch.summary)")
    }

    private var icon: (name: String, color: Color) {
        switch run.state {
        case .running: ("play.circle.fill", .blue)
        case .queued: ("clock.fill", .orange)
        case .waiting: ("pause.circle.fill", .orange)
        case .failed: ("xmark.circle.fill", .red)
        case .passed: ("checkmark.circle.fill", .green)
        case .other: ("minus.circle", .secondary)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var pulls: PullRequestModel
    @AppStorage(BarSetting.cpu) private var showCPU = BarSetting.defaultValue
    @AppStorage(BarSetting.gpu) private var showGPU = BarSetting.defaultValue
    @AppStorage(BarSetting.memory) private var showMemory = BarSetting.defaultValue
    @AppStorage(BarSetting.pulls) private var showPulls = BarSetting.defaultValue
    @AppStorage(BarSetting.runs) private var showRuns = BarSetting.defaultValue
    @LocalState private var startAtLogin = LoginItem.isEnabled
    @LocalState private var loginError: String?
    @AppStorage(Notifier.settingKey) private var notifies = false
    @LocalState private var notifyError: String?
    @LocalState private var newRepo = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Show in menu bar").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 9) {
                Toggle("CPU", isOn: $showCPU)
                Toggle("GPU", isOn: $showGPU)
                Toggle("Memory", isOn: $showMemory)
                Toggle("PRs", isOn: $showPulls)
                Toggle("Runs", isOn: $showRuns).help("GitHub Actions running on main, shown only when there are some")
            }
            Text("Watched repos").font(.caption).foregroundStyle(.secondary)
            if pulls.repos.isEmpty {
                Text("None yet, so your pull requests from every repo are shown.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if pulls.repos.count > 5 {
                ScrollView { repoList }.frame(height: 130)
            } else {
                repoList
            }
            HStack {
                TextField("owner/name or owner/*", text: $newRepo).textFieldStyle(.roundedBorder).onSubmit(add)
                    .disabled(pulls.isAdding)
                if pulls.isAdding { ProgressView().controlSize(.mini) }
                Button("Add", action: add).disabled(newRepo.isEmpty || pulls.isAdding)
            }
            if let error = pulls.addError { WarningLabel(text: error) }
            Toggle("Notifications", isOn: Binding(get: { notifies }, set: { setNotifies($0) }))
                .help("Checks and reviews on your pull requests, review requests, new pull requests, and failures on main")
            if let notifyError { WarningLabel(text: notifyError) }
            Toggle("Start at login", isOn: Binding(get: { startAtLogin }, set: { setLogin($0) }))
            if let loginError { WarningLabel(text: loginError) }
            if LoginItem.needsApproval {
                Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
            }
            Text(versionText(Bundle.main.infoDictionary))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .toggleStyle(.checkbox)
        .onAppear { startAtLogin = LoginItem.isEnabled }
    }

    private var repoList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(pulls.repos, id: \.self) { repo in
                HStack {
                    Text(repo).lineLimit(1)
                    Spacer()
                    Button { pulls.remove(repo: repo) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(repo)")
                }
            }
        }
    }

    private func add() {
        guard !newRepo.isEmpty else { return }
        Task { if await pulls.add(repo: newRepo) { newRepo = "" } }
    }

    private func setNotifies(_ enabled: Bool) {
        notifies = enabled
        notifyError = nil
        guard enabled else { return }
        Task {
            notifyError = await Notifier.shared.requestPermission()
            if notifyError != nil { notifies = false }
        }
    }

    private func setLogin(_ enabled: Bool) {
        loginError = LoginItem.set(enabled)
        startAtLogin = LoginItem.isEnabled
    }
}
