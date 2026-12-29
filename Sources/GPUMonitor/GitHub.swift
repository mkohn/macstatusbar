import Combine
import Foundation

struct PullRequest: Decodable, Identifiable {
    struct Repo: Decodable { let nameWithOwner: String }
    struct Author: Decodable { let login: String }
    struct Commits: Decodable {
        struct Node: Decodable { let commit: Commit }
        struct Commit: Decodable { let statusCheckRollup: Rollup? }
        struct Rollup: Decodable { let state: String }
        let nodes: [Node]
    }

    let title: String
    let url: URL
    let number: Int
    let isDraft: Bool
    let reviewDecision: String?
    let author: Author?
    let repository: Repo
    let commits: Commits

    var id: URL { url }
    var checks: String? { commits.nodes.first?.commit.statusCheckRollup?.state }
}

struct PullRequestList: Decodable {
    let issueCount: Int
    let nodes: [PullRequest]
    static let empty = PullRequestList(issueCount: 0, nodes: [])
}

struct GitHubError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Uses the GitHub CLI's existing sign-in, so the app never handles a token.
enum GitHub {
    private static let executable = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    private static let query = """
    query($mine: String!, $watched: String!, $hasWatched: Boolean!) {
      mine: search(query: $mine, type: ISSUE, first: 30) { ...list }
      watched: search(query: $watched, type: ISSUE, first: 30) @include(if: $hasWatched) { ...list }
    }
    fragment list on SearchResultItemConnection {
      issueCount
      nodes { ... on PullRequest {
        title url number isDraft reviewDecision
        author { login }
        repository { nameWithOwner }
        commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
      } }
    }
    """

    static func fetch(repos: [String]) async throws -> (mine: PullRequestList, watched: PullRequestList) {
        struct Response: Decodable {
            struct Body: Decodable { let mine: PullRequestList; let watched: PullRequestList? }
            let data: Body
        }
        let base = "is:pr is:open archived:false sort:updated-desc"
        let watched = ([base] + repos.map { "repo:\($0)" }).joined(separator: " ")
        let data = try await run([
            "api", "graphql",
            "-f", "query=\(query)",
            "-f", "mine=\(base) author:@me",
            "-f", "watched=\(watched)",
            "-F", "hasWatched=\(!repos.isEmpty)",
        ])
        let body = try JSONDecoder().decode(Response.self, from: data).data
        return (body.mine, body.watched ?? .empty)
    }

    /// Checks that a repo exists and is visible, returning its canonical name.
    static func resolve(repo: String) async throws -> String {
        struct Response: Decodable { let full_name: String }
        let data = try await run(["api", "repos/\(repo)"])
        return try JSONDecoder().decode(Response.self, from: data).full_name
    }

    private static func run(_ arguments: [String]) async throws -> Data {
        guard let executable else {
            throw GitHubError(message: "GitHub CLI not found. Install it with: brew install gh")
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                let output = Pipe(), errors = Pipe()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = errors
                do {
                    try process.run()
                    let timeout = DispatchWorkItem { process.terminate() }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timeout)
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    let errorData = errors.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    timeout.cancel()

                    guard process.terminationStatus == 0 else {
                        let text = String(decoding: errorData, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        throw GitHubError(message: text.isEmpty ? "GitHub request failed or timed out." : text)
                    }
                    continuation.resume(returning: data)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

@MainActor
final class PullRequestModel: ObservableObject {
    static let interval: TimeInterval = 120
    private static let reposKey = "watchedRepos"

    @Published private(set) var mine: PullRequestList?
    @Published private(set) var watched: PullRequestList = .empty
    @Published private(set) var error: String?
    @Published private(set) var isLoading = false
    @Published private(set) var repos = UserDefaults.standard.stringArray(forKey: reposKey) ?? []

    private var timer: Timer?
    private var needsRefresh = false

    init() {
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        refresh()
    }

    func refresh() {
        // A repo change during a request queues one more, so results match the list.
        guard !isLoading else { needsRefresh = true; return }
        isLoading = true
        Task {
            do {
                let result = try await GitHub.fetch(repos: repos)
                mine = result.mine
                watched = result.watched
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
            isLoading = false
            if needsRefresh { needsRefresh = false; refresh() }
        }
    }

    /// Accepts "owner/name" or a github.com URL. Returns an error message, or nil on success.
    func add(repo input: String) async -> String? {
        var name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = name.range(of: "github.com/") { name = String(name[range.upperBound...]) }
        name = name.split(separator: "/").prefix(2).joined(separator: "/")
        if name.hasSuffix(".git") { name.removeLast(4) }
        guard name.wholeMatch(of: #/[A-Za-z0-9_-]+\/[A-Za-z0-9._-]+/#) != nil else {
            return "Use the form owner/name."
        }
        do {
            let resolved = try await GitHub.resolve(repo: name)
            if !repos.contains(resolved) { save(repos + [resolved]) }
            return nil
        } catch {
            return "Couldn't add \(name): \(error.localizedDescription)"
        }
    }

    func remove(repo: String) { save(repos.filter { $0 != repo }) }

    private func save(_ list: [String]) {
        repos = list
        UserDefaults.standard.set(list, forKey: Self.reposKey)
        refresh()
    }
}
