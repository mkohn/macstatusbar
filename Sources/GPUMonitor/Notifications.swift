import AppKit
import UserNotifications

struct PullRequestEvent: Equatable {
    let title: String
    let body: String
    var url: URL?
}

/// What changed between two refreshes that is worth a notification. The first refresh, or the
/// first after the watched repos change, has nothing to compare with and reports nothing.
func pullRequestEvents(
    mine: (old: PullRequestList?, new: PullRequestList?),
    watched: (old: PullRequestList?, new: PullRequestList?),
    requested: (old: PullRequestList?, new: PullRequestList?) = (nil, nil),
    lastUpdated: Date?
) -> [PullRequestEvent] {
    var events: [PullRequestEvent] = []
    if let old = mine.old, let new = mine.new {
        let before = Dictionary(old.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for pull in new.nodes {
            guard let previous = before[pull.id] else { continue }
            func add(_ title: String) {
                events.append(PullRequestEvent(title: title, body: pull.summary, url: pull.url))
            }
            if pull.checkResult != previous.checkResult {
                switch pull.checkResult {
                case .passed: add("Checks passed")
                case .failed: add("Checks failed")
                default: break
                }
            }
            if let review = pull.latestReview, review.id != previous.latestReview?.id,
               review.author?.login != pull.author?.login {
                let reviewer = review.author?.login ?? "Someone"
                switch review.state {
                case "APPROVED": add("\(reviewer) approved")
                case "CHANGES_REQUESTED": add("\(reviewer) requested changes")
                default: add("\(reviewer) reviewed")
                }
            }
        }
    }
    if let old = requested.old, let new = requested.new {
        let known = Set(old.nodes.map(\.id))
        events += new.nodes.filter { !known.contains($0.id) }
            .map { PullRequestEvent(title: "Review requested", body: $0.summary, url: $0.url) }
    }
    if let old = watched.old, let new = watched.new, let lastUpdated {
        // Lists hold the 30 most recently updated, so an old pull request can appear for the
        // first time; only recently created ones are new. The margin allows for clock differences.
        // One that leaves the review requests, once reviewed, isn't new either.
        let others = (mine.new?.nodes ?? []) + (requested.old?.nodes ?? []) + (requested.new?.nodes ?? [])
        let known = Set((old.nodes + others).map(\.id))
        let opened = new.nodes.filter {
            !known.contains($0.id) && ($0.created ?? .distantPast) > lastUpdated.addingTimeInterval(-600)
        }
        if opened.count > 3 {
            events.append(PullRequestEvent(title: "\(opened.count) new pull requests", body: "In repos you watch"))
        } else {
            events += opened.map { PullRequestEvent(title: "New pull request", body: $0.summary, url: $0.url) }
        }
    }
    return events
}

/// Remembers which workflows are broken on each default branch. Comparing one refresh with the
/// last isn't enough: while a new commit's runs are in progress, the old failure isn't listed.
struct BranchAlerts {
    private var failing: [String: Set<String>] = [:]
    private var seen: Set<String> = []
    private var hasBaseline = false

    /// A workflow stays failed until it passes. The first call only records what is there.
    mutating func events(for branches: [MainBranch], since lastChecked: Date?) -> [PullRequestEvent] {
        var events: [PullRequestEvent] = []
        for branch in branches {
            let before = failing[branch.repo] ?? []
            var now = before
            var broke: [MainBranch.Run] = []
            for run in branch.runs {
                switch run.state {
                case .failed: if now.insert(run.workflow).inserted { broke.append(run) }
                case .passed: now.remove(run.workflow)
                default: break
                }
            }
            failing[branch.repo] = now
            // A repo seen for the first time only counts if it broke since the last refresh.
            if !seen.contains(branch.repo) {
                let recent = (lastChecked ?? .distantFuture).addingTimeInterval(-600)
                broke.removeAll { $0.started < recent }
            }
            seen.insert(branch.repo)
            guard hasBaseline else { continue }
            if let first = broke.first {
                events.append(PullRequestEvent(
                    title: "\(branch.branch) failed",
                    body: "\(branch.repo): \(broke.map(\.workflow).joined(separator: ", "))", url: first.url))
            } else if !before.isEmpty, now.isEmpty {
                events.append(PullRequestEvent(
                    title: "\(branch.branch) recovered", body: branch.repo, url: branch.runs.first?.url))
            }
        }
        hasBaseline = true
        return events
    }
}

@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    /// Off until turned on in Settings, which is when macOS asks for permission.
    nonisolated static let settingKey = "notifyPulls"

    func start() { UNUserNotificationCenter.current().delegate = self }

    /// Returns a message if notifications can't be shown.
    func requestPermission() async -> String? {
        do {
            let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            if allowed { return nil }
        } catch {
            log.error("Notification permission failed: \(error.localizedDescription, privacy: .public)")
        }
        return "Allow notifications for GPU Monitor in System Settings, then try again."
    }

    func send(_ events: [PullRequestEvent]) {
        for event in events {
            let content = UNMutableNotificationContent()
            content.title = event.title
            content.body = event.body
            content.sound = .default
            if let url = event.url { content.userInfo = ["url": url.absoluteString] }
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request) { error in
                if let error { log.error("Notification failed: \(error.localizedDescription, privacy: .public)") }
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions { [.banner, .list, .sound] }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let text = response.notification.request.content.userInfo["url"] as? String,
              let url = URL(string: text), GitHub.isWebLink(url) else { return }
        await MainActor.run { _ = NSWorkspace.shared.open(url) }
    }
}
