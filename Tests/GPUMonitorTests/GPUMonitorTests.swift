import Foundation
import Testing
@testable import GPUMonitor

@Suite struct DisplayTests {
    @Test func percentText() {
        #expect(percent(nil) == "–")
        #expect(percent(0) == "0%")
        #expect(percent(0.096) == "10%")
        #expect(percent(1) == "100%")
    }

    @Test func highUseStartsAt80Percent() {
        #expect(!MetricRow.isHigh(nil))
        #expect(!MetricRow.isHigh(0.79))
        #expect(MetricRow.isHigh(0.8))
        #expect(MetricRow.isHigh(1))
    }

    @Test func versionShowsTheCommit() {
        #expect(versionText(["CFBundleShortVersionString": "1.2", "GPUMonitorCommit": "abc1234"]) == "Version 1.2 (abc1234)")
        #expect(versionText(["CFBundleShortVersionString": "1.2"]) == "Version 1.2")
        #expect(versionText(nil) == "Development build")
    }

    @Test func barTextShowsOnlyChosenParts() {
        #expect(barText(cpu: "9%", gpu: "10%", memory: nil, pulls: "3") == "CPU \u{2007}9%  GPU 10%  PR 3")
        #expect(barText(cpu: nil, gpu: nil, memory: nil, pulls: nil).isEmpty)
    }

    @Test func failedRefreshMarksTheCount() {
        #expect(pullCountText(3, failed: false) == "3")
        #expect(pullCountText(3, failed: true) == "3!")
        #expect(pullCountText(nil, failed: false) == "–")
    }

    @Test func chartBreaksAtMissingReadingsAndSleep() {
        #expect(chartSegments([]).isEmpty)
        let missing = chartSegments([(0, 0.1), (2, nil), (4, 0.2), (6, 0.3)])
        #expect(missing.map(\.count) == [1, 2])
        let slept = chartSegments([(0, 0.1), (2, 0.1), (60, 0.2), (62, 0.2)])
        #expect(slept.map(\.count) == [2, 2])
        #expect(slept.last?.last == ChartPoint(x: 1, y: 0.2))
    }
}

@Suite struct StatsTests {
    typealias Ticks = SystemReader.CPUTicks

    @Test func cpuUsageFromTicks() {
        let old = Ticks(busy: 100, total: 1000)
        #expect(cpuUsage(from: old, to: Ticks(busy: 150, total: 1100)) == 0.5)
        #expect(cpuUsage(from: old, to: old) == nil)
        #expect(cpuUsage(from: old, to: Ticks(busy: 5, total: 50)) == nil)
    }

    @Test @MainActor func barUpdatesEveryOtherSample() {
        let bar = BarReadings()
        bar.update(Sample(time: 0, gpu: 0.1))
        #expect(bar.values.gpu == "10%")
        bar.update(Sample(time: 2, cpu: 0.2, gpu: 0.2))
        #expect(bar.values.cpu == "20%")
        bar.update(Sample(time: 4, cpu: 0.3, gpu: 0.3))
        #expect(bar.values.cpu == "20%")
        bar.update(Sample(time: 6, cpu: 0.4, gpu: 0.4))
        #expect(bar.values.cpu == "40%")
    }

    @Test @MainActor func publishesHistoryOnlyWhileVisible() {
        let stats = StatsModel()
        let view = ObjectIdentifier(stats)
        stats.sample()
        #expect(stats.history.isEmpty)
        stats.setVisible(true, view: view)
        #expect(stats.history.count == 2)
        stats.sample()
        #expect(stats.history.count == 3)
        stats.setVisible(false, view: view)
        stats.sample()
        #expect(stats.history.count == 3)
    }
}

@Suite struct GitHubTests {
    @Test(arguments: [
        ("cli/cli", "cli/cli"),
        (" https://github.com/cli/cli/pulls ", "cli/cli"),
        ("https://GitHub.com/cli/cli.git", "cli/cli"),
        ("github.com/cli/cli?tab=readme#top", "cli/cli"),
        ("git@github.com:cli/cli.git", "cli/cli"),
        ("ssh://git@github.com/a_b/c.d", "a_b/c.d"),
        ("mkohn/*", "mkohn/*"),
    ])
    func acceptsRepo(input: String, expected: String) {
        #expect(GitHub.parseRepo(input) == expected)
    }

    @Test(arguments: ["", "cli", "cli/", "cli/..", "cli/.", "cli/.git", "a b/c", "*", "*/*", "*/cli", "cli/c*", "cli/**", "o/n author:x",
                      "github.com/cli", "https://gitlab.com/a/b"])
    func rejectsRepo(input: String) {
        #expect(GitHub.parseRepo(input) == nil)
    }

    private static let pull = """
    {"title":"T","url":"https://github.com/a/b/pull/1","number":1,"isDraft":false,"reviewDecision":null,
     "author":null,"repository":{"nameWithOwner":"a/b"},"commits":{"nodes":[{"commit":{"statusCheckRollup":null}}]}}
    """

    private func output(_ json: String, status: Int32 = 0, stderr: String = "") -> CommandOutput {
        CommandOutput(status: status, stdout: Data(json.utf8), stderr: Data(stderr.utf8))
    }

    @Test func partialErrorKeepsUsableResults() throws {
        let result = try GitHub.parse(output("""
        {"data":{"mine":{"issueCount":3,"nodes":[\(Self.pull),null,{}]},"watched":null,"repo0":null},
         "errors":[{"message":"Could not resolve to a Repository"}]}
        """, status: 1, stderr: "gh: Could not resolve"))
        #expect(result.mine?.issueCount == 3)
        #expect(result.mine?.nodes.map(\.number) == [1])
        #expect(result.watched == nil)
        #expect(result.warning == "Could not resolve to a Repository")
    }

    @Test func ownerWildcardSearchesAllTheirRepos() {
        #expect(GitHub.searchTerm("a/b") == "repo:a/b")
        #expect(GitHub.searchTerm("a/*") == "user:a")
        let query = GitHub.query(repos: ["a/b", "c/*"])
        #expect(query.contains("$name0") && !query.contains("$name1"))
        #expect(query.contains("repo1: repositoryOwner(login: $owner1)"))
    }

    @Test func watchedReposLimitBothLists() {
        let all = GitHub.searches(repos: [])
        #expect(all.mine.hasSuffix("sort:updated-desc author:@me") && all.watched == nil)
        #expect(all.requested.hasSuffix(" review-requested:@me"))
        let some = GitHub.searches(repos: ["a/b", "c/*"])
        #expect(some.mine.hasSuffix(" repo:a/b user:c author:@me"))
        #expect(some.watched?.hasSuffix(" repo:a/b user:c -author:@me -review-requested:@me") == true)
        #expect(some.requested.hasSuffix(" repo:a/b user:c review-requested:@me"))
    }

    @Test func missingOwnerGivesAWarning() throws {
        let json = #"{"data":{"mine":{"issueCount":0,"nodes":[]},"watched":null,"repo0":{},"repo1":null}}"#
        let result = try GitHub.parse(output(json), repos: ["a/*", "gone/*"])
        #expect(result.warning == "No GitHub user or organization is named gone.")
        #expect(result.mine != nil)
    }

    @Test func failuresGiveReadableMessages() {
        func message(_ output: CommandOutput) -> String? {
            do { _ = try GitHub.parse(output); return nil } catch { return error.localizedDescription }
        }
        #expect(message(output("", status: 4, stderr: "To get started")) ==
            "Not signed in to GitHub. In Terminal, run: gh auth login")
        #expect(message(output("", status: 1, stderr: "offline\ndebug detail")) == "offline")
        #expect(message(output("<html>")) == "Unexpected response from GitHub.")
        #expect(message(output(#"{"errors":[{"message":"Rate limited"}]}"#, status: 1)) == "Rate limited")
        #expect(message(CommandOutput(status: 15, timedOut: true)) == "GitHub didn't respond in time.")
    }

    @Test func onlyGitHubPagesOpen() throws {
        func link(_ url: String) throws -> Bool { GitHub.isWebLink(try #require(URL(string: url))) }
        #expect(try link("https://github.com/a/b/pull/1"))
        #expect(try !link("file:///Applications/Calculator.app"))
        #expect(try !link("https://github.com.example.com/a"))
    }

    @Test func childEnvironmentDropsEverythingUnneeded() {
        let result = GitHub.environment(from: [
            "HOME": "/h", "HTTPS_PROXY": "p", "GH_TOKEN": "t", "GH_HOST": "x", "CLAUDE_CODE_MESSAGING_TOKEN": "t",
        ])
        #expect(result["HOME"] == "/h")
        #expect(result["HTTPS_PROXY"] == "p")
        #expect(result.keys.allSatisfy { !$0.contains("TOKEN") && $0 != "GH_HOST" })
    }
}

@Suite struct MainBranchTests {
    private func suite(_ workflow: String, _ status: String, _ conclusion: String? = nil, minute: Int,
                       branch: String = "main") -> String {
        """
        {"status":"\(status)","conclusion":\(conclusion.map { "\"\($0)\"" } ?? "null"),"branch":{"name":"\(branch)"},
         "workflowRun":{"url":"https://github.com/a/b/actions/runs/\(minute)",
         "createdAt":"2026-12-31T10:\(minute):00Z","workflow":{"name":"\(workflow)"}}}
        """
    }

    private func repo(_ name: String, _ suites: String...) -> String {
        """
        {"nameWithOwner":"\(name)","defaultBranchRef":{"name":"main","target":{"checkSuites":{"nodes":[\(suites.joined(separator: ","))]}}}}
        """
    }

    private func parse(_ json: String, status: Int32 = 0) throws -> (branches: [MainBranch], warning: String?) {
        try GitHub.parseBranches(CommandOutput(status: status, stdout: Data(json.utf8)))
    }

    private func branches(_ repos: String...) throws -> [MainBranch] {
        try parse(#"{"data":{"repo0":{"repositories":{"nodes":[\#(repos.joined(separator: ","))]}}}}"#).branches
    }

    @Test func runningComesFirstAndIsCounted() throws {
        let list = try branches(
            repo("a/passed", suite("CI", "COMPLETED", "SUCCESS", minute: 50)),
            repo("a/failed", suite("CI", "COMPLETED", "FAILURE", minute: 10)),
            repo("a/busy", suite("CI", "COMPLETED", "FAILURE", minute: 11), suite("Deploy", "QUEUED", minute: 13),
                 suite("Tests", "IN_PROGRESS", minute: 12)))
        #expect(list.map(\.repo) == ["a/busy", "a/failed", "a/passed"])
        #expect(list[0].runs.map(\.workflow) == ["Tests", "Deploy", "CI"])
        #expect(list[0].summary.hasPrefix("Tests running since "))
        #expect(list.map(\.summary).suffix(2) == ["CI failed", "Passed"])
        #expect(runCountText(list) == "2")
    }

    @Test func onlyTheLatestRunOfAWorkflowCounts() throws {
        let fixed = try branches(repo("a/b", suite("CI", "COMPLETED", "SUCCESS", minute: 20),
                                      suite("CI", "COMPLETED", "FAILURE", minute: 10)))
        #expect(fixed.first?.runs.map(\.state) == [.passed])
        #expect(runCountText(fixed) == nil)
    }

    @Test func otherBranchesAndDependabotResultsAreLeftOut() throws {
        #expect(try branches(
            repo("a/b", suite("CI", "IN_PROGRESS", minute: 10, branch: "feature")),
            repo("a/c", suite("Dependabot Updates", "COMPLETED", "FAILURE", minute: 10)),
            repo("a/d")).isEmpty)
        #expect(try branches(repo("a/c", suite("Dependabot Updates", "IN_PROGRESS", minute: 10))).count == 1)
    }

    @Test func waitingForApprovalIsNotRunning() throws {
        let list = try branches(repo("a/b", suite("Deploy", "WAITING", minute: 10)))
        #expect(list.first?.summary == "Deploy waiting for approval")
        #expect(runCountText(list) == nil)
    }

    @Test func missingReposKeepTheRest() throws {
        let one = repo("a/b", suite("CI", "COMPLETED", "SUCCESS", minute: 10))
        let result = try parse("""
        {"data":{"repo0":\(one),"repo1":null,"repo2":{"repositories":{"nodes":[\(one),null,
         {"nameWithOwner":"a/empty","defaultBranchRef":null}]}}},"errors":[{"message":"Could not resolve"}]}
        """, status: 1)
        #expect(result.branches.map(\.repo) == ["a/b"])
        #expect(result.warning == "Could not resolve")
        #expect(throws: GitHubError.self) { try parse("<html>", status: 1) }
    }

    @Test func queryUsesNamesOnlyForSingleRepos() {
        let query = GitHub.branchQuery(repos: ["a/b", "c/*"])
        #expect(query.contains("query($owner0: String!, $name0: String!, $owner1: String!)"))
        #expect(GitHub.repoArguments(["a/b", "c/*"]) == ["-f", "owner0=a", "-f", "name0=b", "-f", "owner1=c"])
    }
}

@Suite struct NotificationTests {
    private let checked = Date(timeIntervalSince1970: 1_800_000_000)

    private func pull(_ number: Int, checks: String? = nil, review: (id: String, state: String, by: String)? = nil,
                      age: TimeInterval = 86400) throws -> PullRequest {
        let rollup = checks.map { #"{"state":"\#($0)"}"# } ?? "null"
        let reviews = review.map { #"{"id":"\#($0.id)","state":"\#($0.state)","author":{"login":"\#($0.by)"}}"# } ?? ""
        let created = checked.addingTimeInterval(-age).formatted(.iso8601)
        let json = """
        {"title":"T","url":"https://github.com/a/b/pull/\(number)","number":\(number),"isDraft":false,
         "reviewDecision":null,"author":{"login":"me"},"repository":{"nameWithOwner":"a/b"},"createdAt":"\(created)",
         "reviews":{"nodes":[\(reviews)]},"commits":{"nodes":[{"commit":{"statusCheckRollup":\(rollup)}}]}}
        """
        return try JSONDecoder().decode(PullRequest.self, from: Data(json.utf8))
    }

    private func list(_ pulls: PullRequest...) -> PullRequestList {
        PullRequestList(issueCount: pulls.count, nodes: pulls)
    }

    private func titles(mine: (PullRequestList?, PullRequestList?) = (nil, nil),
                        watched: (PullRequestList?, PullRequestList?) = (nil, nil)) -> [String] {
        pullRequestEvents(mine: mine, watched: watched, lastUpdated: checked).map(\.title)
    }

    @Test func checksFinishing() throws {
        let running = list(try pull(1, checks: "PENDING"))
        let passed = list(try pull(1, checks: "SUCCESS")), failed = list(try pull(1, checks: "FAILURE"))
        let errored = list(try pull(1, checks: "ERROR"))
        #expect(titles(mine: (running, passed)) == ["Checks passed"])
        #expect(titles(mine: (running, failed)) == ["Checks failed"])
        #expect(titles(mine: (failed, errored)).isEmpty)
        #expect(titles(mine: (passed, running)).isEmpty)
        #expect(titles(mine: (nil, passed)).isEmpty)
    }

    @Test func reviewsFromOthers() throws {
        let none = list(try pull(1))
        let approved = list(try pull(1, review: ("r1", "APPROVED", "ann")))
        let changes = list(try pull(1, review: ("r2", "CHANGES_REQUESTED", "bo")))
        let own = list(try pull(1, review: ("r3", "COMMENTED", "me")))
        #expect(titles(mine: (none, approved)) == ["ann approved"])
        #expect(titles(mine: (approved, approved)).isEmpty)
        #expect(titles(mine: (approved, changes)) == ["bo requested changes"])
        #expect(titles(mine: (none, own)).isEmpty)
    }

    @Test func newInWatchedRepos() throws {
        let first = try pull(1), fresh = try pull(2, age: -60), oldButUnseen = try pull(3)
        let old = list(first)
        #expect(titles(watched: (old, list(first, fresh))) == ["New pull request"])
        #expect(titles(watched: (old, list(first, oldButUnseen))).isEmpty)
        #expect(titles(watched: (nil, list(fresh))).isEmpty)
        #expect(titles(mine: (list(), list(fresh)), watched: (old, list(fresh))).isEmpty)
        let many = PullRequestList(issueCount: 5, nodes: try (2...6).map { try pull($0, age: -60) })
        #expect(titles(watched: (old, many)) == ["5 new pull requests"])
    }

    @Test func reviewRequests() throws {
        let one = try pull(1), two = try pull(2, age: -60)
        func events(_ old: PullRequestList?, _ new: PullRequestList,
                    watched: (PullRequestList?, PullRequestList?) = (nil, nil)) -> [String] {
            pullRequestEvents(mine: (nil, nil), watched: watched, requested: (old, new), lastUpdated: checked).map(\.title)
        }
        #expect(events(list(one), list(one, two)) == ["Review requested"])
        #expect(events(nil, list(one)).isEmpty)
        // Reviewed: it moves to the others' list, which isn't a new pull request.
        #expect(events(list(two), list(), watched: (list(), list(two))).isEmpty)
    }

    @Test(arguments: [
        ("CONFLICTING", "DIRTY", false, PullRequest.MergeState.conflicts),
        ("MERGEABLE", "CLEAN", false, .ready),
        ("MERGEABLE", "CLEAN", true, .other),
        ("MERGEABLE", "BLOCKED", false, .other),
        ("UNKNOWN", "UNKNOWN", false, .other),
    ])
    func mergeState(mergeable: String, status: String, draft: Bool, expected: PullRequest.MergeState) throws {
        let json = """
        {"title":"T","url":"https://github.com/a/b/pull/1","number":1,"isDraft":\(draft),
         "repository":{"nameWithOwner":"a/b"},"mergeable":"\(mergeable)","mergeStateStatus":"\(status)"}
        """
        #expect(try JSONDecoder().decode(PullRequest.self, from: Data(json.utf8)).mergeState == expected)
    }

    @Test(arguments: [true, false]) @MainActor func respectsTheSetting(enabled: Bool) async throws {
        var lists = [list(try pull(1, checks: "PENDING")), list(try pull(1, checks: "SUCCESS"))]
        var sent: [String] = []
        let defaults = MemoryDefaults([])
        defaults.set(enabled, forKey: Notifier.settingKey)
        let model = PullRequestModel(defaults: defaults, automatic: false,
                                     fetch: { _ in GitHub.Result(mine: lists.removeFirst()) },
                                     notify: { sent += $0.map(\.title) })
        for _ in 0..<2 {
            model.refresh()
            for _ in 0..<500 where model.isLoading { try await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(sent == (enabled ? ["Checks passed"] : []))
    }
}

@Suite struct BranchAlertTests {
    private let checked = Date(timeIntervalSince1970: 1_800_000_000)

    private func branch(_ runs: (String, MainBranch.Run.State)..., repo: String = "a/b",
                        age: TimeInterval = 60) throws -> MainBranch {
        let url = try #require(URL(string: "https://github.com/a/b/actions/runs/1"))
        let list = runs.map {
            MainBranch.Run(workflow: $0.0, state: $0.1, url: url, started: checked.addingTimeInterval(-age))
        }
        return try #require(MainBranch(repo: repo, branch: "main", runs: list))
    }

    @Test func failureAndRecoveryAlertOnce() throws {
        var alerts = BranchAlerts()
        func titles(_ branch: MainBranch) -> [String] { alerts.events(for: [branch], since: checked).map(\.title) }
        #expect(titles(try branch(("CI", .passed))).isEmpty)
        #expect(titles(try branch(("CI", .failed))) == ["main failed"])
        #expect(titles(try branch(("CI", .failed))).isEmpty)
        // A new commit is building, so the old failure isn't listed. That's not a recovery.
        #expect(titles(try branch(("CI", .running))).isEmpty)
        #expect(titles(try branch(("Lint", .passed))).isEmpty)
        #expect(titles(try branch(("CI", .failed))).isEmpty)
        #expect(titles(try branch(("CI", .passed))) == ["main recovered"])
    }

    @Test func oldFailuresStayQuiet() throws {
        var alerts = BranchAlerts()
        #expect(alerts.events(for: [try branch(("CI", .failed))], since: nil).isEmpty)
        let old = try branch(("CI", .failed), repo: "a/old", age: 86400)
        #expect(alerts.events(for: [old], since: checked).isEmpty)
        let new = try branch(("CI", .failed), repo: "a/new")
        #expect(alerts.events(for: [new], since: checked).map(\.body) == ["a/new: CI"])
    }
}

@Suite @MainActor struct UpdateTests {
    private func release(_ tag: String) throws -> Release {
        Release(tag_name: tag, html_url: try #require(URL(string: "https://github.com/a/b/releases/tag/\(tag)")))
    }

    @Test func comparesVersionsByNumber() throws {
        #expect(try release("v1.10").isNewer(than: "1.9"))
        #expect(try release("v1.3.1").isNewer(than: "1.3"))
        #expect(try !release("v1.3").isNewer(than: "1.3"))
        #expect(try !release("v1.2").isNewer(than: "1.3"))
    }

    @Test func offersOnlyNewerReleasesAndNotForDevelopmentBuilds() async throws {
        let latest = try release("v1.4")
        var calls = 0
        let old = UpdateModel(current: "1.3", fetch: { calls += 1; return latest })
        await old.checkIfOld()
        await old.checkIfOld()
        #expect(old.available == latest && calls == 1)
        let current = UpdateModel(current: "1.4", fetch: { latest })
        await current.checkIfOld()
        #expect(current.available == nil)
        let development = UpdateModel(current: nil, fetch: { calls += 1; return latest })
        await development.checkIfOld()
        #expect(development.available == nil && calls == 1)
    }
}

@Suite struct CommandTests {
    private func shell(_ script: String, timeout: TimeInterval = 20) async throws -> CommandOutput {
        try await runCommand(URL(fileURLWithPath: "/bin/sh"), ["-c", script],
                             environment: ["PATH": "/usr/bin:/bin"], timeout: timeout)
    }

    @Test func returnsOutputAndStatus() async throws {
        let result = try await shell("echo out; echo err >&2; exit 3")
        #expect(String(decoding: result.stdout, as: UTF8.self) == "out\n")
        #expect(String(decoding: result.stderr, as: UTF8.self) == "err\n")
        #expect(result.status == 3)
        #expect(!result.timedOut)
    }

    @Test func largeErrorOutputDoesNotBlock() async throws {
        let result = try await shell("head -c 300000 /dev/zero >&2; echo done")
        #expect(result.status == 0)
        #expect(result.stderr.count == 300_000)
    }

    @Test func commandIgnoringTerminationIsKilled() async throws {
        let start = Date()
        let result = try await shell("trap '' TERM; while :; do sleep 0.2; done", timeout: 0.5)
        #expect(result.timedOut)
        #expect(Date().timeIntervalSince(start) < 8)
    }

    @Test func leftoverChildDoesNotHoldTheCall() async throws {
        let start = Date()
        _ = try await shell("sleep 10 & echo hi")
        #expect(Date().timeIntervalSince(start) < 6)
    }
}

/// Keeps test settings out of ~/Library/Preferences.
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any]

    init(_ repos: [String]) {
        values = ["watchedRepos": repos]
        super.init(suiteName: nil)!
    }

    override func object(forKey key: String) -> Any? { values[key] }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
}

@Suite @MainActor struct PullRequestModelTests {
    private struct Offline: LocalizedError { var errorDescription: String? { "offline" } }

    private func defaults(_ repos: [String] = []) -> UserDefaults { MemoryDefaults(repos) }

    private func settle(_ model: PullRequestModel) async {
        for _ in 0..<500 where model.isLoading { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func failureKeepsOldListAndSetsError() async {
        var online = true
        let model = PullRequestModel(defaults: defaults(), automatic: false, fetch: { _ in
            if !online { throw Offline() }
            return GitHub.Result(mine: PullRequestList(issueCount: 2, nodes: []))
        })
        model.refresh(); await settle(model)
        #expect(model.mine?.issueCount == 2 && model.error == nil && model.lastUpdated != nil)
        online = false
        model.refresh(); await settle(model)
        #expect(model.mine?.issueCount == 2 && model.error == "offline")
        online = true
        model.refresh(); await settle(model)
        #expect(model.error == nil)
    }

    @Test func repoChangeDuringFetchTriggersOneMore() async {
        var requests: [[String]] = []
        let model = PullRequestModel(defaults: defaults(), automatic: false, fetch: { repos in
            requests.append(repos)
            try await Task.sleep(for: .milliseconds(50))
            return GitHub.Result(mine: PullRequestList(issueCount: 0, nodes: []),
                                 watched: PullRequestList(issueCount: repos.count, nodes: []))
        }, resolve: { $0 })
        model.refresh()
        #expect(await model.add(repo: "a/b"))
        #expect(await model.add(repo: "c/d"))
        #expect(model.watched == nil && model.mine == nil)
        await settle(model)
        #expect(requests == [[], ["a/b", "c/d"]])
        #expect(model.watched?.issueCount == 2)
    }

    @Test func addReportsProblems() async {
        let model = PullRequestModel(defaults: defaults(), automatic: false, fetch: { _ in GitHub.Result() },
                                     resolve: { _ in throw Offline() })
        #expect(await !model.add(repo: "nope"))
        #expect(model.addError == "Use owner/name, or owner/* for all of an owner's repos.")
        #expect(await !model.add(repo: "a/b"))
        #expect(model.addError == "Couldn't add a/b: offline")
        #expect(model.repos.isEmpty && !model.isAdding)
    }

    @Test func invalidSavedReposAreIgnored() {
        let model = PullRequestModel(defaults: defaults(["a/b", "o/n author:x"]), automatic: false)
        #expect(model.repos == ["a/b"])
    }
}
