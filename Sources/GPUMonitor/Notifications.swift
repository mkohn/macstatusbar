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
    if let old = watched.old, let new = watched.new, let lastUpdated {
        // Lists hold the 30 most recently updated, so an old pull request can appear for the
        // first time; only recently created ones are new. The margin allows for clock differences.
        let known = Set((old.nodes + (mine.new?.nodes ?? [])).map(\.id))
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
