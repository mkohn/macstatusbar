import Foundation

/// The GitHub Actions state of one repo's default branch, at its latest commit.
struct MainBranch: Identifiable, Equatable {
    struct Run: Equatable {
        enum State { case running, queued, waiting, failed, passed, other }
        let workflow: String
        let state: State
        let url: URL
        let started: Date

        var isActive: Bool { state == .running || state == .queued }
    }

    let repo: String
    let branch: String
    /// Unfinished runs, plus the latest finished run of each workflow. Most important first.
    let runs: [Run]

    var id: String { repo }
    var activeCount: Int { runs.filter(\.isActive).count }

    /// Describes the most important run, such as "Tests running since 12:38 PM, 1 more".
    var summary: String {
        let run = runs[0], count = runs.filter { $0.state == run.state }.count
        let more = count > 1 ? ", \(count - 1) more" : ""
        let time = run.started.formatted(date: .omitted, time: .shortened)
        switch run.state {
        case .running: return "\(run.workflow) running since \(time)\(more)"
        case .queued: return "\(run.workflow) queued at \(time)\(more)"
        case .waiting: return "\(run.workflow) waiting for approval\(more)"
        case .failed: return "\(run.workflow) failed\(more)"
        case .passed: return "Passed"
        case .other: return "\(run.workflow) didn't finish"
        }
    }

    /// Nil if the branch has no runs to show.
    init?(repo: String, branch: String, runs all: [Run]) {
        let newest = all.sorted { $0.started > $1.started }
        let finished = newest.filter { $0.state.isFinished && $0.workflow != Self.dependabot }
        var seen = Set<String>()
        let latest = finished.filter { seen.insert($0.workflow).inserted }
        let runs = (newest.filter { !$0.state.isFinished } + latest)
            .enumerated().sorted { ($0.element.state.rank, $0.offset) < ($1.element.state.rank, $1.offset) }
            .map(\.element)
        guard !runs.isEmpty else { return nil }
        self.repo = repo
        self.branch = branch
        self.runs = runs
    }

    /// Dependabot's update checks run on the default branch but say nothing about its code,
    /// so their results are left out. They still count while running.
    private static let dependabot = "Dependabot Updates"
}

extension MainBranch.Run.State {
    var isFinished: Bool { [.failed, .passed, .other].contains(self) }
    var rank: Int {
        switch self {
        case .running: 0
        case .queued: 1
        case .failed: 2
        case .waiting: 3
        case .passed: 4
        case .other: 5
        }
    }

    init(status: String, conclusion: String?) {
        self = switch (status, conclusion) {
        case ("COMPLETED", "SUCCESS"): .passed
        case ("COMPLETED", "FAILURE"), ("COMPLETED", "TIMED_OUT"), ("COMPLETED", "STARTUP_FAILURE"): .failed
        case ("COMPLETED", _): .other
        case ("IN_PROGRESS", _): .running
        case ("WAITING", _): .waiting // for someone to approve a deployment, possibly for days
        default: .queued
        }
    }
}

extension GitHub {
    static func fetchBranches(repos: [String]) async throws -> (branches: [MainBranch], warning: String?) {
        try parseBranches(await gh(
            ["api", "graphql", "--hostname", "github.com", "-f", "query=\(branchQuery(repos: repos))"]
                + repoArguments(repos)
        ))
    }

    /// For "owner/*", covers the 50 repos pushed to most recently.
    static func branchQuery(repos: [String]) -> String {
        let lookups = repos.enumerated().map { index, repo in
            owner(of: repo) == nil
                ? "  repo\(index): repository(owner: $owner\(index), name: $name\(index)) { ...branch }"
                : """
                  repo\(index): repositoryOwner(login: $owner\(index)) {
                    repositories(first: 50, ownerAffiliations: OWNER, isArchived: false,
                                 orderBy: {field: PUSHED_AT, direction: DESC}) { nodes { ...branch } }
                  }
                """
        }
        return """
        query(\(repoVariables(repos).joined(separator: ", "))) {
        \(lookups.joined(separator: "\n"))
        }
        fragment branch on Repository {
          nameWithOwner
          defaultBranchRef { name target { ... on Commit {
            checkSuites(last: 20, filterBy: {appId: \(actionsAppID)}) { nodes {
              status conclusion branch { name }
              workflowRun { url createdAt workflow { name } }
            } }
          } } }
        }
        """
    }

    /// GitHub Actions itself, so checks from other services aren't included.
    private static let actionsAppID = 15368

    static func parseBranches(_ output: CommandOutput) throws -> (branches: [MainBranch], warning: String?) {
        struct Suite: Decodable {
            struct Branch: Decodable { let name: String }
            struct Workflow: Decodable { let name: String }
            struct Run: Decodable { let url: URL; let createdAt: String; let workflow: Workflow }
            let status: String
            let conclusion: String?
            let branch: Branch?
            let workflowRun: Run?
        }
        struct Suites: Decodable { let nodes: [Suite?]? }
        struct Target: Decodable { let checkSuites: Suites? }
        struct Ref: Decodable { let name: String; let target: Target? }
        struct Repo: Decodable { let nameWithOwner: String?; let defaultBranchRef: Ref? }
        struct Repos: Decodable { let nodes: [Repo?]? }
        /// Either a repo, or an owner with a list of them.
        struct Lookup: Decodable { let nameWithOwner: String?; let defaultBranchRef: Ref?; let repositories: Repos? }
        struct Problem: Decodable { let message: String }
        struct Response: Decodable { let data: [String: Lookup?]?; let errors: [Problem]? }

        guard let response = try? JSONDecoder().decode(Response.self, from: output.stdout) else {
            throw GitHubError(message: output.status == 0 ? "Unexpected response from GitHub." : failureMessage(output))
        }
        let problem = response.errors?.first.map { summary($0.message) }
        guard let data = response.data else { throw GitHubError(message: problem ?? failureMessage(output)) }

        var branches: [String: MainBranch] = [:] // a repo can be watched by name and through its owner
        for lookup in data.values.compactMap({ $0 }) {
            let repos = [Repo(nameWithOwner: lookup.nameWithOwner, defaultBranchRef: lookup.defaultBranchRef)]
                + (lookup.repositories?.nodes ?? []).compactMap { $0 }
            for repo in repos {
                guard let name = repo.nameWithOwner, let ref = repo.defaultBranchRef else { continue }
                let runs = (ref.target?.checkSuites?.nodes ?? []).compactMap { suite -> MainBranch.Run? in
                    // The same commit can also have runs from other branches.
                    guard let suite, suite.branch?.name == ref.name, let run = suite.workflowRun,
                          let started = try? Date(run.createdAt, strategy: .iso8601) else { return nil }
                    return .init(workflow: run.workflow.name,
                                 state: .init(status: suite.status, conclusion: suite.conclusion),
                                 url: run.url, started: started)
                }
                branches[name] = MainBranch(repo: name, branch: ref.name, runs: runs)
            }
        }
        let sorted = branches.values.sorted {
            let (a, b) = ($0.runs[0], $1.runs[0])
            return a.state.rank != b.state.rank ? a.state.rank < b.state.rank : a.started > b.started
        }
        return (sorted, problem)
    }
}
