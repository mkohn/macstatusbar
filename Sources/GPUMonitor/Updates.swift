import Foundation

struct Release: Decodable, Equatable {
    let tag_name: String
    let html_url: URL

    var version: String { tag_name.hasPrefix("v") ? String(tag_name.dropFirst()) : tag_name }

    /// Compares number by number, so 1.10 is newer than 1.9.
    func isNewer(than current: String) -> Bool {
        version.compare(current, options: .numeric) == .orderedDescending
    }
}

/// Looks for a newer release when the dropdown opens. It only links to it; nothing is installed.
@MainActor
final class UpdateModel: ObservableObject {
    private static let interval: TimeInterval = 6 * 3600

    @Published private(set) var available: Release?

    private let current: String?
    private let fetch: () async throws -> Release
    private var lastChecked: Date?

    /// A development build has no version, so there's nothing to compare with.
    init(
        current: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
        fetch: @escaping () async throws -> Release = GitHub.latestRelease
    ) {
        self.current = current
        self.fetch = fetch
    }

    func checkIfOld() async {
        guard let current, lastChecked.map({ Date().timeIntervalSince($0) > Self.interval }) ?? true else { return }
        lastChecked = Date()
        do {
            let release = try await fetch()
            available = release.isNewer(than: current) ? release : nil
        } catch {
            // Not worth a warning: the next check will try again.
            log.notice("Update check failed: \(error.localizedDescription, privacy: .private)")
        }
    }
}

extension GitHub {
    static func latestRelease() async throws -> Release {
        let output = try await gh(["api", "--hostname", "github.com", "repos/mkohn/macstatusbar/releases/latest"])
        guard output.status == 0 else { throw GitHubError(message: failureMessage(output)) }
        return try JSONDecoder().decode(Release.self, from: output.stdout)
    }
}
