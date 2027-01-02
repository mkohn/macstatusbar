import AppKit
import Combine
import Foundation

struct PullRequest: Decodable, Identifiable {
    struct Repo: Decodable { let nameWithOwner: String }
    struct Author: Decodable { let login: String }
    struct Commits: Decodable {
        struct Node: Decodable { let commit: Commit }
        struct Commit: Decodable { let statusCheckRollup: Rollup? }
        struct Rollup: Decodable { let state: String }
        let nodes: [Node?]?
    }
    struct Review: Decodable { let id: String; let state: String; let author: Author? }
    struct Reviews: Decodable { let nodes: [Review?]? }
    enum CheckResult { case passed, failed, running, none }

    let title: String
    let url: URL
    let number: Int
    let isDraft: Bool
    let reviewDecision: String?
    let author: Author?
    let repository: Repo
    let commits: Commits?
    let createdAt: String?
    let reviews: Reviews?
    let mergeable: String?
    let mergeStateStatus: String?

    enum MergeState { case conflicts, ready, other }
    /// GitHub works this out lazily, so it can be unknown until a later refresh.
    var mergeState: MergeState {
        if mergeable == "CONFLICTING" { return .conflicts }
        return !isDraft && ["CLEAN", "HAS_HOOKS"].contains(mergeStateStatus) ? .ready : .other
    }
    var id: URL { url }
    var checkResult: CheckResult {
        switch commits?.nodes?.first??.commit.statusCheckRollup?.state {
        case "SUCCESS": .passed
        case "FAILURE", "ERROR": .failed
        case "PENDING", "EXPECTED": .running
        default: .none
        }
    }
    var latestReview: Review? { reviews?.nodes?.last ?? nil }
    var created: Date? { createdAt.flatMap { try? Date($0, strategy: .iso8601) } }
    var summary: String { "\(repository.nameWithOwner) #\(number): \(title)" }
}

struct PullRequestList: Decodable {
    let issueCount: Int
    let nodes: [PullRequest]

    init(issueCount: Int, nodes: [PullRequest]) {
        self.issueCount = issueCount
        self.nodes = nodes
    }

    private enum CodingKeys: CodingKey { case issueCount, nodes }
    private struct Lenient: Decodable {
        let value: PullRequest?
        init(from decoder: Decoder) { value = try? PullRequest(from: decoder) }
    }

    /// GitHub returns null for results the account can't see; skip those and keep the rest.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        issueCount = try container.decode(Int.self, forKey: .issueCount)
        nodes = try container.decodeIfPresent([Lenient?].self, forKey: .nodes)?.compactMap { $0?.value } ?? []
    }
}

struct GitHubError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Uses the GitHub CLI's existing sign-in, so the app never handles a token.
enum GitHub {
    struct Result {
        var mine: PullRequestList?
        var watched: PullRequestList?
        /// Open pull requests waiting for your review.
        var requested: PullRequestList?
        /// Nil if they couldn't be loaded or no repos are watched.
        var branches: [MainBranch]?
        /// Set when GitHub returned only part of what was asked for.
        var warning: String?
    }

    /// Only ever open GitHub pages, whatever a response says.
    static func isWebLink(_ url: URL) -> Bool { url.scheme == "https" && url.host() == "github.com" }

    /// Two requests, so slow or failing Actions results never cost you the pull requests.
    static func fetch(repos: [String]) async throws -> Result {
        guard !repos.isEmpty else { return try await fetchPulls(repos: repos) }
        async let pulls = fetchPulls(repos: repos)
        async let branches = fetchBranches(repos: repos)
        var result = try await pulls
        do {
            let (list, warning) = try await branches
            result.branches = list
            result.warning = result.warning ?? warning
        } catch {
            result.warning = result.warning ?? "GitHub Actions: \(error.localizedDescription)"
        }
        return result
    }

    private static func fetchPulls(repos: [String]) async throws -> Result {
        let searches = searches(repos: repos)
        var arguments = [
            "api", "graphql", "--hostname", "github.com",
            "-f", "query=\(query(repos: repos))",
            "-f", "mine=\(searches.mine)",
            "-f", "requested=\(searches.requested)",
        ]
        if let watched = searches.watched { arguments += ["-f", "watched=\(watched)"] }
        return try parse(await gh(arguments + repoArguments(repos)), repos: repos)
    }

    /// Values for the variables declared by `repoVariables`.
    static func repoArguments(_ repos: [String]) -> [String] {
        repos.enumerated().flatMap { index, repo in
            let parts = repo.split(separator: "/", maxSplits: 1)
            return ["-f", "owner\(index)=\(parts[0])"]
                + (owner(of: repo) == nil ? ["-f", "name\(index)=\(parts[1])"] : [])
        }
    }

    static func repoVariables(_ repos: [String]) -> [String] {
        repos.enumerated().flatMap { index, repo in
            ["$owner\(index): String!"] + (owner(of: repo) == nil ? ["$name\(index): String!"] : [])
        }
    }

    /// Watched repos limit both lists. With none, `mine` covers every repo.
    static func searches(repos: [String]) -> (mine: String, watched: String?, requested: String) {
        // GitHub treats several repo terms as "any of these". Writing OR returns nothing.
        let base = (["is:pr is:open archived:false sort:updated-desc"] + repos.map(searchTerm)).joined(separator: " ")
        // Review requests are listed on their own, so they're left out of `watched`.
        return ("\(base) author:@me",
                repos.isEmpty ? nil : "\(base) -author:@me -review-requested:@me",
                "\(base) review-requested:@me")
    }

    /// The owner in "owner/*", which means all of that owner's repos. Nil for a single repo.
    static func owner(of repo: String) -> String? {
        repo.hasSuffix("/*") ? String(repo.dropLast(2)) : nil
    }

    /// `user:` matches organizations too.
    static func searchTerm(_ repo: String) -> String {
        owner(of: repo).map { "user:\($0)" } ?? "repo:\(repo)"
    }

    /// Checks that a repo or owner exists and is visible, returning its canonical name.
    static func resolve(repo: String) async throws -> String {
        if let owner = owner(of: repo) {
            struct Response: Decodable { let login: String }
            let output = try await gh(["api", "--hostname", "github.com", "users/\(owner)"])
            guard output.status == 0 else { throw GitHubError(message: failureMessage(output)) }
            return try decode(Response.self, from: output.stdout).login + "/*"
        }
        struct Response: Decodable { let full_name: String }
        let output = try await gh(["api", "--hostname", "github.com", "repos/\(repo)"])
        guard output.status == 0 else { throw GitHubError(message: failureMessage(output)) }
        return try decode(Response.self, from: output.stdout).full_name
    }

    /// Search silently ignores repos it can't see, so each one is also looked up by name.
    static func query(repos: [String]) -> String {
        let variables = ["$mine: String!", "$requested: String!"] + (repos.isEmpty ? [] : ["$watched: String!"]) + repoVariables(repos)
        let lookups = repos.enumerated().map { index, repo in
            owner(of: repo) == nil
                ? "  repo\(index): repository(owner: $owner\(index), name: $name\(index)) { nameWithOwner }"
                : "  repo\(index): repositoryOwner(login: $owner\(index)) { login }"
        }
        let watched = !repos.isEmpty ? "  watched: search(query: $watched, type: ISSUE, first: 30) { ...list }" : ""
        return """
        query(\(variables.joined(separator: ", "))) {
          mine: search(query: $mine, type: ISSUE, first: 30) { ...list }
          requested: search(query: $requested, type: ISSUE, first: 30) { ...list }
        \(watched)
        \(lookups.joined(separator: "\n"))
        }
        fragment list on SearchResultItemConnection {
          issueCount
          nodes { ... on PullRequest {
            title url number isDraft reviewDecision createdAt mergeable mergeStateStatus
            author { login }
            repository { nameWithOwner }
            reviews(last: 1, states: [APPROVED, CHANGES_REQUESTED, COMMENTED]) { nodes { id state author { login } } }
            commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
          } }
        }
        """
    }

    /// `gh` exits with an error if GitHub reports any problem, even alongside usable
    /// results, so the output is read before the exit status is trusted.
    static func parse(_ output: CommandOutput, repos: [String] = []) throws -> Result {
        struct Response: Decodable {
            struct Body: Decodable { let mine, watched, requested: PullRequestList? }
            struct Problem: Decodable { let message: String }
            let data: Body?
            let errors: [Problem]?
        }
        if output.status != 0, (try? JSONDecoder().decode(Response.self, from: output.stdout)) == nil {
            throw GitHubError(message: failureMessage(output))
        }
        let response = try decode(Response.self, from: output.stdout)
        let problem = response.errors?.first.map { summary($0.message) } ?? missingOwner(in: output.stdout, repos: repos)
        guard let data = response.data, data.mine != nil || data.watched != nil else {
            throw GitHubError(message: problem ?? failureMessage(output))
        }
        return Result(mine: data.mine, watched: data.watched, requested: data.requested, warning: problem)
    }

    /// GitHub reports a missing repo as an error, but a missing owner only as null.
    private static func missingOwner(in data: Data, repos: [String]) -> String? {
        let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let results = response?["data"] as? [String: Any]
        for (index, repo) in repos.enumerated() where results?["repo\(index)"] is NSNull {
            if let owner = owner(of: repo) { return "No GitHub user or organization is named \(owner)." }
        }
        return nil
    }

    /// Accepts "owner/name", "owner/*", or a github.com web or SSH address. Returns "owner/name"
    /// or "owner/*". Partial patterns such as "owner/a*" aren't possible: GitHub can't search by them.
    static func parseRepo(_ input: String) -> String? {
        let pattern = #/(?:(?:https?://)?(?:www\.)?github\.com/|(?:ssh://)?git@github\.com[:/])?([a-z0-9_-]+)/([a-z0-9._-]+|\*)(?:[/?#].*)?/#
            .ignoresCase()
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text.wholeMatch(of: pattern) else { return nil }
        var name = String(match.2)
        if name.hasSuffix(".git") { name.removeLast(4) }
        guard !["", ".", ".."].contains(name) else { return nil }
        return "\(match.1)/\(name)"
    }

    // MARK: Running gh

    static func gh(_ arguments: [String]) async throws -> CommandOutput {
        // Looked up every time, so installing gh takes effect without a restart.
        let paths = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/opt/local/bin/gh"]
        guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw GitHubError(message: "GitHub CLI not found. Install it with: brew install gh")
        }
        return try await runCommand(
            URL(fileURLWithPath: path), arguments,
            environment: environment(from: ProcessInfo.processInfo.environment)
        )
    }

    /// Passes on only what gh needs. Anything else (tokens, another GitHub host, debug
    /// output) would make the app behave differently depending on how it was launched.
    static func environment(from parent: [String: String]) -> [String: String] {
        let kept = [
            "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "GH_CONFIG_DIR", "XDG_CONFIG_HOME",
            "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy",
        ]
        var result = parent.filter { kept.contains($0.key) }
        result["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        result["GH_PROMPT_DISABLED"] = "1"
        result["GH_NO_UPDATE_NOTIFIER"] = "1"
        result["GH_TELEMETRY"] = "false"
        return result
    }

    static func failureMessage(_ output: CommandOutput) -> String {
        if output.timedOut { return "GitHub didn't respond in time." }
        // gh's documented exit status for "authentication required".
        if output.status == 4 { return "Not signed in to GitHub. In Terminal, run: gh auth login" }
        let text = summary(String(decoding: output.stderr, as: UTF8.self))
        return text.isEmpty ? "The GitHub request failed." : text
    }

    /// First line only, and short enough for the dropdown.
    static func summary(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 200 ? trimmed.prefix(200) + "…" : trimmed
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            log.error("Could not read GitHub response: \(String(describing: error), privacy: .private)")
            throw GitHubError(message: "Unexpected response from GitHub.")
        }
    }
}

struct CommandOutput {
    var status: Int32
    var timedOut = false
    var stdout = Data()
    var stderr = Data()
}

/// Output goes to unlinked temporary files instead of pipes: a file can't fill up and block
/// the command, and a leftover child process can't keep the call waiting.
func runCommand(
    _ executable: URL, _ arguments: [String], environment: [String: String], timeout: TimeInterval = 30
) async throws -> CommandOutput {
    let stdout = try scratchFile(), stderr = try scratchFile()
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = stdout
    process.standardError = stderr

    return try await withCheckedThrowingContinuation { continuation in
        process.terminationHandler = { process in
            func contents(_ file: FileHandle) -> Data {
                try? file.seek(toOffset: 0)
                return (try? file.readToEnd()) ?? Data()
            }
            continuation.resume(returning: CommandOutput(
                status: process.terminationStatus,
                timedOut: process.terminationReason == .uncaughtSignal,
                stdout: contents(stdout),
                stderr: contents(stderr)
            ))
        }
        do {
            try process.run()
        } catch {
            continuation.resume(throwing: error)
            return
        }
        let queue = DispatchQueue.global(qos: .utility)
        queue.asyncAfter(deadline: .now() + timeout) {
            if process.isRunning { process.terminate() }
        }
        queue.asyncAfter(deadline: .now() + timeout + 2) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}

private func scratchFile() throws -> FileHandle {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("gpumonitor-\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
    else { throw GitHubError(message: "Couldn't create a temporary file.") }
    defer { try? FileManager.default.removeItem(at: url) }
    return try FileHandle(forUpdating: url)
}

@MainActor
final class PullRequestModel: ObservableObject {
    static let interval: TimeInterval = 120
    private static let retryDelays: [TimeInterval] = [5, 15, 60]
    private static let reposKey = "watchedRepos"

    /// Nil until loaded. `mine` survives a failed refresh; check `error` before trusting it.
    @Published private(set) var mine: PullRequestList?
    @Published private(set) var watched: PullRequestList?
    @Published private(set) var requested: PullRequestList?
    @Published private(set) var branches: [MainBranch]?
    @Published private(set) var error: String?
    @Published private(set) var warning: String?
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isLoading = false
    @Published private(set) var repos: [String]
    @Published private(set) var isAdding = false
    @Published private(set) var addError: String?

    private let defaults: UserDefaults
    private let fetch: ([String]) async throws -> GitHub.Result
    private let resolve: (String) async throws -> String
    private let notify: @MainActor ([PullRequestEvent]) -> Void
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var retry: Task<Void, Never>?
    private var failures = 0
    private var needsRefresh = false
    private var branchAlerts = BranchAlerts()
    private var branchesChecked: Date?

    init(
        defaults: UserDefaults = .standard,
        automatic: Bool = true,
        fetch: @escaping ([String]) async throws -> GitHub.Result = GitHub.fetch,
        resolve: @escaping (String) async throws -> String = GitHub.resolve,
        notify: @escaping @MainActor ([PullRequestEvent]) -> Void = { Notifier.shared.send($0) }
    ) {
        self.defaults = defaults
        self.fetch = fetch
        self.resolve = resolve
        self.notify = notify
        repos = (defaults.stringArray(forKey: Self.reposKey) ?? []).filter { GitHub.parseRepo($0) == $0 }
        if automatic { startRefreshing() }
    }

    private func startRefreshing() {
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshIfShown() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // The network needs a moment; if this is still too early, the retries cover it.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5))
                self?.refreshIfShown()
            }
        }
        refresh()
    }

    /// With the count hidden and notifications off, opening the dropdown refreshes instead.
    private func refreshIfShown() {
        let showsCount = [BarSetting.pulls, BarSetting.runs].contains {
            defaults.object(forKey: $0) as? Bool ?? BarSetting.defaultValue
        }
        if showsCount || defaults.bool(forKey: Notifier.settingKey) { refresh() }
    }

    func refreshIfOld() {
        if error != nil || lastUpdated.map({ Date().timeIntervalSince($0) > 30 }) ?? true { refresh() }
    }

    func refresh() {
        // A repo change during a request queues one more, so results match the list.
        guard !isLoading else { needsRefresh = true; return }
        retry?.cancel()
        isLoading = true
        let requested = repos
        Task {
            do {
                let result = try await fetch(requested)
                // If the repos changed meanwhile, this answers the wrong question; another is queued.
                if requested == repos { apply(result) }
            } catch {
                warning = nil
                setError(error.localizedDescription)
            }
            isLoading = false
            if needsRefresh {
                needsRefresh = false
                refresh()
            } else if error != nil, failures <= Self.retryDelays.count, timer != nil {
                let delay = Self.retryDelays[failures - 1]
                retry = Task {
                    try? await Task.sleep(for: .seconds(delay))
                    if !Task.isCancelled { refresh() }
                }
            }
        }
    }

    private func apply(_ result: GitHub.Result) {
        var events = pullRequestEvents(
            mine: (mine, result.mine), watched: (watched, result.watched),
            requested: (requested, result.requested), lastUpdated: lastUpdated
        )
        if let list = result.branches {
            events += branchAlerts.events(for: list, since: branchesChecked)
            branchesChecked = Date()
        }
        if !events.isEmpty, defaults.bool(forKey: Notifier.settingKey) { notify(events) }
        if let list = result.mine {
            mine = list
            lastUpdated = Date()
        }
        watched = result.watched
        requested = result.requested
        branches = result.branches
        warning = result.warning
        setError(result.mine == nil ? result.warning ?? "Your pull requests couldn't be loaded." : nil)
    }

    private func setError(_ message: String?) {
        if let message {
            if message != error { log.error("Refresh failed: \(message, privacy: .private)") }
            failures += 1
        } else {
            if error != nil { log.notice("Refresh recovered") }
            failures = 0
        }
        error = message
    }

    /// Returns true if the repo is now watched; otherwise `addError` says why not.
    func add(repo input: String) async -> Bool {
        guard !isAdding else { return false }
        addError = nil
        guard let name = GitHub.parseRepo(input) else {
            addError = "Use owner/name, or owner/* for all of an owner's repos."
            return false
        }
        isAdding = true
        defer { isAdding = false }
        do {
            let resolved = try await resolve(name)
            if !repos.contains(resolved) { save(repos + [resolved]) }
            return true
        } catch {
            addError = "Couldn't add \(name): \(error.localizedDescription)"
            return false
        }
    }

    func remove(repo: String) { save(repos.filter { $0 != repo }) }

    private func save(_ list: [String]) {
        repos = list
        // The old results no longer match the list.
        mine = nil
        watched = nil
        requested = nil
        branches = nil
        branchAlerts = BranchAlerts()
        branchesChecked = nil
        defaults.set(list, forKey: Self.reposKey)
        refresh()
    }
}
