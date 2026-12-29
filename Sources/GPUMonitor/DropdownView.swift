import SwiftUI

/// Recent SDKs make `@State` a macro whose plugin ships only with full Xcode.
/// Naming the property wrapper directly keeps Command Line Tools builds working.
typealias LocalState<Value> = SwiftUI.State<Value>

struct DropdownView: View {
    @ObservedObject var stats: StatsModel
    @ObservedObject var pulls: PullRequestModel
    @LocalState private var showSettings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MetricRow(name: "CPU", value: stats.latest?.cpu, history: stats.history.map(\.cpu), color: .blue)
            MetricRow(name: "GPU", value: stats.latest?.gpu, history: stats.history.map(\.gpu), color: .purple)
            MetricRow(name: "Memory", value: stats.latest?.memory, history: stats.history.map(\.memory),
                      color: .green, detail: memoryDetail)
            Divider()
            // Settings replaces the PR list so the dropdown always fits on a laptop screen.
            if showSettings { SettingsView(pulls: pulls) } else { PullRequestsView(pulls: pulls) }
            Divider()
            HStack {
                Button(showSettings ? "Hide Settings" : "Settings") { showSettings.toggle() }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private var memoryDetail: String {
        let gb = { (bytes: UInt64) in Double(bytes) / 1_073_741_824 }
        return String(format: "%.1f of %.0f GB", gb(stats.memoryUsed), gb(stats.memoryTotal))
    }
}

struct MetricRow: View {
    let name: String
    let value: Double?
    let history: [Double?]
    let color: Color
    var detail: String?

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text(name).fontWeight(.medium)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Text(percent(value)).monospacedDigit()
            }
            ProgressView(value: value ?? 0).tint(color)
            Sparkline(values: history, color: color).frame(height: 28)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue([percent(value), detail].compactMap { $0 }.joined(separator: ", "))
    }
}

/// Fixed 0–100% scale; newest sample at the right edge.
struct Sparkline: View {
    let values: [Double?]
    let color: Color

    var body: some View {
        Canvas { context, size in
            let step = size.width / CGFloat(StatsModel.capacity - 1)
            let offset = StatsModel.capacity - values.count
            let points = values.enumerated().compactMap { index, value in
                value.map { CGPoint(x: CGFloat(index + offset) * step, y: 1 + (size.height - 2) * (1 - $0)) }
            }
            guard let first = points.first, let last = points.last, points.count > 1 else { return }
            var line = Path()
            line.addLines(points)
            var area = line
            area.addLine(to: CGPoint(x: last.x, y: size.height))
            area.addLine(to: CGPoint(x: first.x, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .color(color.opacity(0.18)))
            context.stroke(line, with: .color(color), lineWidth: 1.5)
        }
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

struct PullRequestsView: View {
    @ObservedObject var pulls: PullRequestModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Open pull requests").fontWeight(.medium)
                Spacer()
                if pulls.isLoading { ProgressView().controlSize(.mini) }
                Button { pulls.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .disabled(pulls.isLoading)
                    .help("Refresh")
                    .accessibilityLabel("Refresh pull requests")
            }
            if let error = pulls.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).lineLimit(4)
            }
            if let mine = pulls.mine {
                section("Opened by me", mine, showAuthor: false)
                if !pulls.repos.isEmpty { section("Watched repos", pulls.watched, showAuthor: true) }
            } else if pulls.error == nil {
                Text("Loading…").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ list: PullRequestList, showAuthor: Bool) -> some View {
        Text("\(title) (\(list.issueCount))").font(.caption).foregroundStyle(.secondary)
        if list.nodes.isEmpty {
            Text("None open").font(.caption).foregroundStyle(.tertiary)
        } else {
            let rows = VStack(alignment: .leading, spacing: 8) {
                ForEach(list.nodes) { PullRequestRow(pull: $0, showAuthor: showAuthor) }
                if list.issueCount > list.nodes.count {
                    Text("Showing the \(list.nodes.count) most recently updated")
                        .font(.caption).foregroundStyle(.tertiary)
                }
            }
            // A scroll view has no natural height here, so only use one for long lists.
            if list.nodes.count > 4 {
                ScrollView { rows.frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 160)
            } else {
                rows
            }
        }
    }
}

struct PullRequestRow: View {
    let pull: PullRequest
    let showAuthor: Bool
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button { openURL(pull.url) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: checks.icon).foregroundStyle(checks.color)
                    .help(checks.label).accessibilityLabel(checks.label)
                VStack(alignment: .leading, spacing: 1) {
                    Text(pull.title).lineLimit(1)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(pull.title)
    }

    private var subtitle: String {
        var parts = ["\(pull.repository.nameWithOwner) #\(pull.number)"]
        if showAuthor, let author = pull.author { parts.append(author.login) }
        if pull.isDraft { parts.append("Draft") }
        switch pull.reviewDecision {
        case "APPROVED": parts.append("Approved")
        case "CHANGES_REQUESTED": parts.append("Changes requested")
        default: break
        }
        return parts.joined(separator: " · ")
    }

    private var checks: (icon: String, color: Color, label: String) {
        switch pull.checks {
        case "SUCCESS": ("checkmark.circle.fill", .green, "Checks passed")
        case "FAILURE", "ERROR": ("xmark.circle.fill", .red, "Checks failed")
        case "PENDING", "EXPECTED": ("clock.fill", .yellow, "Checks running")
        default: ("circle", .secondary, "No checks")
        }
    }
}

struct SettingsView: View {
    @ObservedObject var pulls: PullRequestModel
    @AppStorage(BarSetting.cpu) private var showCPU = true
    @AppStorage(BarSetting.gpu) private var showGPU = true
    @AppStorage(BarSetting.memory) private var showMemory = true
    @AppStorage(BarSetting.pulls) private var showPulls = true
    @LocalState private var startAtLogin = LoginItem.isEnabled
    @LocalState private var loginError: String?
    @LocalState private var newRepo = ""
    @LocalState private var repoError: String?
    @LocalState private var isAdding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Show in menu bar").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 14) {
                Toggle("CPU", isOn: $showCPU)
                Toggle("GPU", isOn: $showGPU)
                Toggle("Memory", isOn: $showMemory)
                Toggle("PRs", isOn: $showPulls)
            }
            Text("Watched repos").font(.caption).foregroundStyle(.secondary)
            ForEach(pulls.repos, id: \.self) { repo in
                HStack {
                    Text(repo).lineLimit(1)
                    Spacer()
                    Button { pulls.remove(repo: repo) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(repo)")
                }
            }
            HStack {
                TextField("owner/name", text: $newRepo).textFieldStyle(.roundedBorder).onSubmit(add)
                Button("Add", action: add).disabled(newRepo.isEmpty || isAdding)
            }
            if let repoError { Text(repoError).font(.caption).foregroundStyle(.orange) }
            Toggle("Start at login", isOn: Binding(get: { startAtLogin }, set: setLogin))
            if let loginError { Text(loginError).font(.caption).foregroundStyle(.orange) }
        }
        .toggleStyle(.checkbox)
        .onAppear { startAtLogin = LoginItem.isEnabled }
    }

    private func add() {
        guard !newRepo.isEmpty, !isAdding else { return }
        isAdding = true
        Task {
            repoError = await pulls.add(repo: newRepo)
            if repoError == nil { newRepo = "" }
            isAdding = false
        }
    }

    private func setLogin(_ enabled: Bool) {
        do {
            try LoginItem.set(enabled)
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        startAtLogin = LoginItem.isEnabled
    }
}
