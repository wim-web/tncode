import Darwin
import Foundation

@main
struct VerifyGitHubPullRequests {
    @MainActor
    static func main() async throws {
        for key in ProcessInfo.processInfo.environment.keys where key.hasPrefix("GIT_") {
            unsetenv(key)
        }
        setenv("GIT_CONFIG_NOSYSTEM", "1", 1)
        setenv("GIT_CONFIG_GLOBAL", "/dev/null", 1)
        setenv("GIT_OPTIONAL_LOCKS", "0", 1)

        let manager = FileManager.default
        if CommandLine.arguments.dropFirst().elementsEqual(["--public-cli"]) {
            try await verifyPublicRepository()
            return
        }
        guard CommandLine.arguments.count == 2 else {
            throw Failure(message: "Pass the path to scripts/fixtures/github-read")
        }
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).standardizedFileURL
        try expect(manager.isExecutableFile(atPath: fixture.appendingPathComponent("gh").path), "fixture gh is executable")
        let temp = manager.temporaryDirectory.appendingPathComponent("pi-github-" + UUID().uuidString)
        try manager.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: temp) }

        let project = temp.appendingPathComponent("project")
        try manager.createDirectory(at: project, withIntermediateDirectories: false)
        _ = try git(project, "init", "-b", "main")
        _ = try git(project, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                    "commit", "--allow-empty", "-m", "Base")
        let worktree = temp.appendingPathComponent("linked worktree")
        _ = try git(project, "worktree", "add", "-b", "fixture", worktree.path)
        _ = try git(worktree, "branch", "fixture-second")
        let directory = worktree.appendingPathComponent("nested $(printf wrong)")
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("staged\n".utf8).write(to: directory.appendingPathComponent("edit.txt"))
        _ = try git(worktree, "add", "--all")
        try Data("working\n".utf8).write(to: directory.appendingPathComponent("edit.txt"))
        let localFile = worktree.appendingPathComponent("src/checkout.swift")
        try manager.createDirectory(at: localFile.deletingLastPathComponent(), withIntermediateDirectories: false)
        let localContents = Data("LOCAL-CHECKOUT\n".utf8)
        try localContents.write(to: localFile)

        let state = temp.appendingPathComponent("state")
        let log = temp.appendingPathComponent("commands")
        let gate = temp.appendingPathComponent("gh-gate")
        let mockRepo = temp.appendingPathComponent("mock-repo")
        try Data("github.com/fixture/workspace".utf8).write(to: mockRepo)
        let env = [
            "PATH": fixture.path + ":/usr/bin:/bin",
            "HOME": temp.path,
            "GH_CONFIG_DIR": temp.appendingPathComponent("isolated-gh-config").path,
            "GH_HOST": "example.invalid",
            "GH_REPO": "example.invalid/other/repo",
            "GH_DEBUG": "api",
            "PI_GH_FIXTURE_STATE": state.path,
            "PI_GH_FIXTURE_LOG": log.path,
            "PI_GH_FIXTURE_GATE": gate.path,
            "PI_GH_FIXTURE_REPO_FILE": mockRepo.path,
        ]
        func mode(_ value: String) throws { try Data(value.utf8).write(to: state, options: .atomic) }
        try mode("initial")
        let service = GitHubReader(directory: directory.path, environment: env)
        try await expectFailure("no github.com fetch remote") { try await service.list(.init(.pullRequests, .open)) }
        let nonGit = GitHubReader(directory: temp.path, environment: env)
        try await expectFailure("read Git remotes") { try await nonGit.list(.init(.pullRequests, .open)) }

        _ = try git(project, "config", "remote.escaped.url",
                    "https://example.invalid/thing (fetch)\norigin\thttps://github.com/fixture/injected.git")
        try await expectFailure("no github.com fetch remote") { try await service.list(.init(.pullRequests, .open)) }
        _ = try git(project, "config", "--remove-section", "remote.escaped")
        _ = try git(project, "remote", "add", "origin", "git@github.com:fixture/workspace.git")
        _ = try git(project, "remote", "add", "next", "https://github.com/fixture/other.git")
        let noCLI = GitHubReader(directory: directory.path, environment: ["PATH": temp.path])
        try await expectFailure("GitHub CLI (gh) is unavailable") { try await noCLI.list(.init(.pullRequests, .open)) }
        try expect(!manager.fileExists(atPath: log.path), "unsupported checkouts and missing gh never launch the mock")

        let before = try snapshot(worktree)
        let listing = try await service.list(.init(.pullRequests, .open))
        try expect(listing.repository.slug == "fixture/workspace", "GitHub origin wins over other remotes")
        try expect(listing.items.map(\.number) == [42, 43], "open PRs have the expected numbers")
        try expect(listing.items.first?.stateLabel == "Draft", "draft status is visible")
        let details = try await service.pullRequestDetails(for: 42, in: listing.repository)
        try expect(details.pullRequest.title == "Update checkout" && details.pullRequest.author?.login == "fixture-author",
                   "details include the selected PR title and author")
        try expect(details.body == "Fixture description" && details.headRef == "fixture-branch" && details.baseRef == "main",
                   "details include the body and branches")
        try expect(details.url.absoluteString == "https://github.com/fixture/workspace/pull/42", "the PR URL matches the checkout and selection")
        try expect(details.checks.map(\.status) == ["FAILURE", "PENDING", "IN_PROGRESS", "SUCCESS"],
                   "check runs and status contexts expose their current states")
        try expect(details.checks[0].url?.absoluteString == "https://checks.example.invalid/build"
                   && details.checks[1].url?.absoluteString == "https://checks.example.invalid/preview",
                   "check and status URLs point to the correct details")
        try expect(details.checks[2].url == nil && details.checks[3].url == nil,
                   "missing and non-web links have no open action")
        let withoutChecks = try await service.pullRequestDetails(for: 43, in: listing.repository)
        try expect(withoutChecks.checks.isEmpty && withoutChecks.pullRequest.author == nil,
                   "a PR without checks or an author still loads")
        let merged = try await service.list(.init(.pullRequests, .merged))
        let closed = try await service.list(.init(.pullRequests, .closed))
        let all = try await service.list(.init(.pullRequests, .all))
        try expect(merged.items.map(\.number) == [41] && closed.items.isEmpty && all.items.count == 3,
                   "the state filter and an empty response work")

        try mode("updated")
        let refreshedList = try await service.list(.init(.pullRequests, .open))
        let refreshedDetails = try await service.pullRequestDetails(for: 42, in: refreshedList.repository)
        try expect(refreshedList.items.map(\.title) == ["Update checkout (updated)"]
                   && refreshedDetails.headRef == "new-head"
                   && refreshedDetails.checks.map(\.status) == ["SUCCESS"],
                   "refresh reads the updated list, head, and checks")
        try mode("missing")
        try await expectFailure("couldn’t find the pull request") {
            try await service.pullRequestDetails(for: 42, in: listing.repository)
        }
        for (fixtureMode, message) in [
            ("no-auth", "gh auth login"), ("forbidden", "denied access"),
            ("network", "Couldn’t reach GitHub"), ("malformed", "unreadable pull request response"),
        ] {
            try mode(fixtureMode)
            try await expectFailure(message) { try await service.list(.init(.pullRequests, .open)) }
        }
        try mode("timeout")
        let deadlineTest = GitHubReader(directory: directory.path, environment: env, timeout: .milliseconds(250))
        try await expectFailure("timed out") { try await deadlineTest.list(.init(.pullRequests, .open)) }
        try mode("initial")
        try await verifyPullRequestFiles(service, details: details, empty: withoutChecks, worktree: worktree, mode: mode, gate: gate)
        try await verifyCheckLogs(service, repository: listing.repository, worktree: worktree, mode: mode, gate: gate, log: log)
        try await verifyPullRequestFilters(service, project: project, mockRepo: mockRepo, env: env, mode: mode, gate: gate, log: log)
        let issueCursor = try await verifyBrowsing(service, mode: mode, gate: gate, log: log)
        let savedFiles = try await service.pullRequestFiles(in: details)
        try expect(snapshot(worktree) == before, "reads preserve refs, Git config, the index, and working changes")
        try expect(Data(contentsOf: localFile) == localContents, "the local file at the forge path stays untouched")

        _ = try git(project, "remote", "set-url", "origin", "https://github.com/fixture/other.git")
        let beforeStale = try Data(contentsOf: log)
        try await expectFailure("repository changed") { try await service.pullRequestDetails(for: 42, in: listing.repository) }
        try await expectFailure("repository changed") { try await service.pullRequestFiles(in: details) }
        try await expectFailure("repository changed") {
            try await service.validatePullRequestFiles(savedFiles, for: details.reference)
        }
        try await expectFailure("repository changed") {
            try await service.list(.init(.issues), after: issueCursor)
        }
        try await expectFailure("repository changed") {
            try await service.issueDetails(for: 71, in: listing.repository)
        }
        try expect(Data(contentsOf: log) == beforeStale, "a stale selection cannot query the new repository")
        _ = try git(project, "remote", "remove", "origin")
        _ = try git(project, "remote", "set-url", "next", "ssh://git@ssh.github.com:443/fixture/workspace.git")
        try mode("initial")
        let soleRemote = try await service.list(.init(.pullRequests, .open))
        try expect(soleRemote.repository == listing.repository, "a sole GitHub remote works without origin")
        _ = try git(project, "remote", "add", "another", "https://github.com/fixture/other.git")
        try await expectFailure("multiple GitHub remotes") { try await service.list(.init(.pullRequests, .open)) }
        _ = try git(project, "remote", "remove", "another")
        _ = try git(project, "remote", "set-url", "next", "https://github.com.example.invalid/fixture/workspace.git")
        try await expectFailure("no github.com fetch remote") { try await service.list(.init(.pullRequests, .open)) }

        guard let physicalPath = directory.path.withCString({ realpath($0, nil) }) else {
            throw Failure(message: "Couldn’t resolve the fixture checkout path")
        }
        defer { free(physicalPath) }
        let prefix = String(cString: physicalPath) + "|"
        let calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        for call in calls {
            try expect(call.hasPrefix(prefix), "gh runs in the selected worktree subdirectory")
            let arguments = call.dropFirst(prefix.count)
            try expect(arguments.hasPrefix("api graphql --hostname github.com ")
                       || (arguments.hasPrefix("api repos/fixture/workspace/pulls/") && arguments.contains(" --hostname github.com --method GET --jq "))
                       || [
                           "api repos/fixture/workspace/actions/jobs/61001 --hostname github.com --method GET",
                           "api repos/fixture/workspace/actions/jobs/61002 --hostname github.com --method GET",
                           "api repos/fixture/workspace/actions/jobs/61001/logs --hostname github.com --method GET --allow-escape-sequences",
                           "api repos/fixture/workspace/actions/jobs/61002/logs --hostname github.com --method GET --allow-escape-sequences",
                           "api repos/fixture/workspace/actions/jobs/61002/logs --hostname github.com --method GET",
                       ].contains(String(arguments))
                       || ((arguments.hasPrefix("pr view ") || arguments.hasPrefix("issue view "))
                           && arguments.hasSuffix("--repo github.com/fixture/workspace")),
                       "only GitHub read commands can reach the mock: \(arguments)")
        }
        print("Verified PR and Issue lists and details, query and label filters, cursor pagination, refresh and retry.")
        print("Verified stale response rejection, selected checkout scope, and preservation of Git state.")
    }

    @MainActor
    private static func verifyPullRequestFiles(
        _ service: GitHubReader, details: GitHubPullRequestDetails, empty: GitHubPullRequestDetails,
        worktree: URL, mode: (String) throws -> Void, gate: URL
    ) async throws {
        let noFiles = try await service.pullRequestFiles(in: empty)
        try expect(noFiles.files.isEmpty && noFiles.fileCount == 0 && noFiles.nextPage == nil, "an empty PR has no file pages")

        try mode("files-denied")
        try await expectFailure("denied access") { try await service.pullRequestFiles(in: details) }
        try mode("files-many")
        let first = try await service.pullRequestFiles(in: details)
        try expect(first.fileCount == 31 && first.files.count == 30 && first.nextPage == 2, "the changed file list is paginated")
        let files = first.files
        try expect(files[0].path == "src/checkout.swift"
                   && files[0].patch == .text("@@ -1 +1 @@\n-old checkout\n+FORGE-CHECKOUT", partial: false),
                   "the selected PR supplies the changed path and patch")
        try expect(files[1].status == "renamed" && files[1].previousPath == "docs/old guide.md",
                   "rename carries both paths")
        try expect(files[2].patch == .unavailable, "a binary file without a patch is listed")
        try expect(files[3].status == "added" && files[3].patch == .text("@@ -0,0 +1 @@\n+FORGE-ADD", partial: false),
                   "the added file shows its additions")
        try expect(files[4].statusLabel == "Deleted"
                   && files[4].patch == .text("@@ -1 +0,0 @@\n-FORGE-DELETE", partial: false),
                   "the deleted file shows its removals")
        try expect(files[5].patch == .tooLarge && files[6].patch == .text("@@ -0,0 +1 @@\n+PARTIAL", partial: true),
                   "the file list retains large patches and labels partial text")

        try mode("files-page-error")
        try await expectFailure("Couldn’t reach GitHub") { try await service.pullRequestFiles(in: details, after: first) }
        try mode("files-many")
        let second = try await service.pullRequestFiles(in: details, after: first)
        try expect(second.files.map(\.path) == ["page-two.swift"]
                   && second.files.first?.patch == .text("+FORGE-PAGE-TWO", partial: false) && second.nextPage == nil,
                   "retry reads the same next page and then stops")
        try mode("files-new-base")
        try await expectFailure("pull request changed") { try await service.validatePullRequestFiles(first, for: details.reference) }
        try mode("files-stale")
        try await expectFailure("pull request changed") { try await service.pullRequestFiles(in: details) }
        try await expectFailure("pull request changed") { try await service.validatePullRequestFiles(first, for: details.reference) }

        try mode("files-short")
        let short = try await service.pullRequestFiles(in: details)
        try expect(short.files.count < short.fileCount && short.nextPage == nil, "a short service response is partial and stops paging")
        try mode("files-limit")
        let large = try await service.pullRequestFiles(in: details)
        let penultimate = GitHubPullRequestFilePage(files: [], revision: large.revision, checkout: large.checkout, nextPage: 100)
        let capped = try await service.pullRequestFiles(in: details, after: penultimate)
        try expect(capped.files.count == 30 && capped.fileCount == 3001 && capped.nextPage == nil,
                   "the list stops at GitHub's 3,000-file limit")

        try mode("files-held")
        let outdated = Task { try await service.pullRequestFiles(in: details) }
        try await waitForMock(gate)
        try mode("files-stale")
        try releaseMock(gate)
        try await expectFailure("pull request changed") { try await outdated.value }
        try clearMockGate(gate)

        try mode("files-held")
        let moved = Task { try await service.pullRequestFiles(in: details) }
        try await waitForMock(gate)
        _ = try git(worktree, "symbolic-ref", "HEAD", "refs/heads/fixture-second")
        try releaseMock(gate)
        try await expectFailure("checkout changed") { try await moved.value }
        try clearMockGate(gate)
        _ = try git(worktree, "symbolic-ref", "HEAD", "refs/heads/fixture")
        try mode("initial")
        print("Verified PR file pages and patches, empty and partial results, retry, and stale head, base and checkout rejection.")
    }

    @MainActor
    private static func verifyCheckLogs(
        _ service: GitHubReader, repository: GitHubRepository, worktree: URL,
        mode: (String) throws -> Void, gate: URL, log: URL
    ) async throws {
        try mode("check-logs")
        let details = try await service.pullRequestDetails(for: 42, in: repository)
        try expect(details.checks.count == 6 && details.checks.filter(\.hasFailureLog).count == 5,
                   "failure logs can be opened from failed checks and running checks stay in the summary")
        let first = try await service.checkLog(for: details.checks[0], in: details)
        let second = try await service.checkLog(for: details.checks[1], in: details)
        try expect(first.text == "ONLY-BUILD-61001" && !first.truncated, "selected build job owns the first log")
        try expect(second.text == "Tests / build\nONLY-TESTS-61002" && !second.truncated,
                   "the second job with the same check name has its own plain-text log")
        let beforeUnsupported = try Data(contentsOf: log)
        for check in details.checks.dropFirst(2) {
            try await expectFailure("no GitHub Actions job log") { try await service.checkLog(for: check, in: details) }
        }
        try expect(Data(contentsOf: log) == beforeUnsupported,
                   "external checks, foreign repositories, deceptive hosts, and running checks launch no log reads")
        let check = details.checks[1]
        try mode("check-logs-legacy-cli")
        let legacy = try await service.checkLog(for: check, in: details)
        try expect(legacy.text == second.text, "an older gh without the escape-sequence flag also returns plain text")
        try mode("check-logs-long")
        let long = try await service.checkLog(for: check, in: details)
        try expect(long.truncated && long.text.split(separator: "\n").count == 200
                   && !long.text.contains("OMIT-START") && long.text.hasSuffix("ONLY-TESTS-61002"),
                   "long logs preserve the final 200 lines past the byte limit")

        for (fixtureMode, message) in [
            ("check-logs-pending", "waiting to start"), ("check-logs-denied", "denied access"),
            ("check-logs-missing", "couldn’t provide this job’s log"), ("check-logs-expired", "couldn’t provide this job’s log"),
            ("check-logs-empty", "couldn’t provide this job’s log"), ("check-logs-mismatched-job", "no longer matches"),
            ("check-logs-mismatched-head", "no longer matches"), ("check-logs-new-head", "no longer matches"),
            ("check-logs-replaced", "no longer matches"),
        ] {
            try mode(fixtureMode)
            try await expectFailure(message) { try await service.checkLog(for: check, in: details) }
        }
        try mode("check-logs")
        let retry = try await service.checkLog(for: check, in: details)
        try expect(retry.text == second.text, "retry shows the selected job log")

        try mode("check-logs-held")
        let pendingLog = Task { try await service.checkLog(for: check, in: details) }
        try await waitForMock(gate)
        _ = try git(worktree, "symbolic-ref", "HEAD", "refs/heads/fixture-second")
        try releaseMock(gate)
        let movedCheckoutLog = try await pendingLog.value
        try expect(movedCheckoutLog.text == second.text, "changing the checkout does not change the selected PR job log")
        try clearMockGate(gate)
        _ = try git(worktree, "symbolic-ref", "HEAD", "refs/heads/fixture")
        try mode("initial")
        print("Verified scoped Actions job logs, bounds and plain text, unavailable logs, retry, and stale PR head rejection across checkouts.")
    }

    @MainActor
    private static func verifyPullRequestFilters(
        _ service: GitHubReader, project: URL, mockRepo: URL, env: [String: String],
        mode: (String) throws -> Void, gate: URL, log: URL
    ) async throws {
        let prs = GitHubBrowserModel(kind: .pullRequests, reader: service)
        await prs.load(prs.request)
        let before = try results(prs)
        let repository = before.repository
        let labels = try await prs.filterOptions(.label, matching: "", in: repository)
        let triage = try await prs.filterOptions(.label, matching: "triage", in: repository)
        let maintenance = try await prs.filterOptions(.author, matching: "maint", in: repository)
        try expect(before.items.map(\.number) == [42, 43] && before.items.first?.author?.login == "fixture-author",
                   "the default list includes both a bug PR and a PR without that label")
        try expect(labels.values == ["bug", "documentation", "needs triage"] && labels.hasMore
                   && triage.values == ["needs triage"] && !triage.hasMore
                   && maintenance.values == ["fixture-maintainer"],
                   "repository option search finds labels and authors absent from the list")
        try mode("wrong-repo")
        try await expectFailure("unreadable pull request response") {
            try await prs.filterOptions(.label, matching: "triage", in: repository)
        }
        try mode("network")
        try await expectFailure("Couldn’t reach GitHub") {
            try await prs.filterOptions(.author, matching: "maint", in: repository)
        }
        try mode("initial")
        let recovered = try await prs.filterOptions(.author, matching: "maint", in: repository)
        try expect(recovered.values == maintenance.values, "option retry keeps the entered search")

        prs.setAuthor("fixture-author", in: repository)
        await prs.load(prs.request)
        try expect(results(prs).items.map(\.number) == [42], "author selection narrows the list")
        prs.setAuthor(nil, in: repository)
        await prs.load(prs.request)
        try expect(results(prs).items.map(\.number) == [42, 43], "Anyone clears the author condition")

        prs.applySearch(filter: .all)
        await prs.load(prs.request)
        let all = try results(prs)
        try expect(all.items.map(\.number) == [42, 43, 41]
                   && all.items.last?.author?.login == "fixture-maintainer" && all.items.last?.labelNames.isEmpty == true,
                   "All includes an unlabeled PR by another author")
        prs.setAuthor("fixture-author", in: repository)
        await prs.load(prs.request)
        try expect(results(prs).items.map(\.number) == [42], "the author filter excludes another author’s PR")
        prs.setAuthor(nil, in: repository)
        await prs.load(prs.request)
        try expect(results(prs).items.map(\.number) == [42, 43, 41], "Anyone restores both authors")
        prs.toggleLabel("bug", in: repository)
        await prs.load(prs.request)
        try expect(results(prs).items.map(\.number) == [42, 44], "the label filter excludes the unlabeled PR")
        prs.clearLabels(in: repository)
        await prs.load(prs.request)
        try expect(results(prs).items.map(\.number) == [42, 43, 41], "Clear labels restores the unlabeled PR")
        prs.applySearch(filter: .open)

        prs.toggleLabel("bug", in: repository)
        await prs.load(prs.request)
        let bugs = try results(prs)
        try expect(bugs.items.map(\.number) == [42] && bugs.next != nil, "selecting bug excludes the documentation PR")
        let next = try require(bugs.next, "selected-label search has a next page")
        try mode("page-error")
        prs.loadMore()
        await prs.load(prs.request)
        guard case .loaded(let retained, .failed) = prs.listing else {
            throw Failure(message: "selected-label page failure should retain the first page")
        }
        try expect(retained.items.map(\.number) == [42], "page failure preserves the filtered rows")
        try mode("initial")
        prs.loadMore()
        await prs.load(prs.request)
        let allBugs = try results(prs)
        try expect(allBugs.items.map(\.number) == [42, 44] && allBugs.next == nil,
                   "page retry preserves the label and does not duplicate rows")

        prs.select(allBugs.items[0], in: repository)
        prs.toggleLabel("needs triage", in: repository)
        await prs.load(prs.request)
        try expect(results(prs).items.map(\.number) == [44] && prs.selection == nil,
                   "adding a spaced label requires both labels and resets selection")
        let cursorLog = try Data(contentsOf: log)
        try await expectFailure("unreadable pull request response") { try await service.list(prs.query, after: next) }
        try expect(Data(contentsOf: log) == cursorLog, "a cursor cannot cross selected label sets")

        prs.setAuthor("fixture-maintainer", in: repository)
        await prs.load(prs.request)
        prs.searchText = "checkout"
        prs.applySearch(filter: .closed)
        await prs.load(prs.request)
        try expect(results(prs).items.isEmpty, "state combines with text, author, and both labels")
        prs.applySearch(filter: .open)
        try mode("network")
        await prs.load(prs.request)
        guard case .failed = prs.listing else { throw Failure(message: "expected initial filtered list error") }
        try mode("initial")
        prs.refresh()
        await prs.load(prs.request)
        try expect(results(prs).items.map(\.number) == [44] && prs.query.text == "checkout",
                   "list retry keeps text, state, author, and selected labels")
        prs.clearLabels(in: repository)
        await prs.load(prs.request)
        try expect(results(prs).items.map(\.number) == [44] && prs.query.pullRequestFilters?.author == "fixture-maintainer",
                   "Clear labels preserves the author and text")
        prs.setAuthor(nil, in: repository)
        await prs.load(prs.request)
        try expect(results(prs).items.map(\.number) == [42, 44], "Anyone also preserves the active text")

        try mode("held")
        prs.refresh()
        let older = prs.request
        let staleList = Task { await prs.load(older) }
        try await waitForMock(gate)
        try mode("initial")
        prs.searchText = ""
        prs.applySearch(filter: .open)
        prs.toggleLabel("bug", in: repository)
        await prs.load(prs.request)
        try releaseMock(gate)
        await staleList.value
        try clearMockGate(gate)
        try expect(results(prs).items.map(\.number) == [42], "an earlier text search cannot replace the label selection")

        try mode("held")
        let staleOptions = Task { try await prs.filterOptions(.label, matching: "bug", in: repository) }
        try await waitForMock(gate)
        _ = try git(project, "remote", "set-url", "origin", "https://github.com/fixture/other.git")
        try Data("github.com/fixture/other".utf8).write(to: mockRepo, options: .atomic)
        try mode("initial")
        try releaseMock(gate)
        try await expectFailure("repository changed") { try await staleOptions.value }
        try clearMockGate(gate)
        let beforeSwitch = try Data(contentsOf: log)
        prs.refresh()
        await prs.load(prs.request)
        try expect(prs.query.pullRequestFilters == nil && Data(contentsOf: log) == beforeSwitch,
                   "refresh drops the old scoped filters before reaching the new repository")
        await prs.load(prs.request)
        let other = try results(prs)
        let otherCheckout = mockRepo.deletingLastPathComponent().appendingPathComponent("other project")
        try FileManager.default.createDirectory(at: otherCheckout, withIntermediateDirectories: false)
        _ = try git(otherCheckout, "init", "-b", "main")
        _ = try git(otherCheckout, "remote", "add", "origin", "https://github.com/fixture/other.git")
        var otherEnv = env
        otherEnv.removeValue(forKey: "PI_GH_FIXTURE_LOG")
        let otherReader = GitHubReader(directory: otherCheckout.path, environment: otherEnv)
        let otherLabels = try await otherReader.pullRequestFilterOptions(.label, matching: "", in: other.repository)
        let otherAuthors = try await otherReader.pullRequestFilterOptions(.author, matching: "", in: other.repository)
        try expect(other.repository.slug == "fixture/other" && other.items.map(\.number) == [52]
                   && otherLabels.values == ["bug", "other only"] && otherAuthors.values == ["other-author"]
                   && prs.loadedFilterValues[.author] == ["other-author"],
                   "another repository supplies its own options, including its own bug label")
        prs.toggleLabel("bug", in: repository)
        try expect(prs.request == nil, "a stale bug choice is ignored even when the new repository has bug")
        prs.toggleLabel("bug", in: other.repository)
        await prs.load(prs.request)
        try expect(results(prs).items.map(\.number) == [52], "the new repository’s bug choice filters its own list")

        _ = try git(project, "remote", "set-url", "origin", "git@github.com:fixture/workspace.git")
        try Data("github.com/fixture/workspace".utf8).write(to: mockRepo, options: .atomic)
        print("Verified selectable Author and Labels, candidate search and retry, scoped bug choices in two remotes, and stale filter responses.")
    }

    @MainActor
    private static func verifyBrowsing(
        _ service: GitHubReader, mode: (String) throws -> Void, gate: URL, log: URL
    ) async throws -> GitHubListPage.Next {
        let issues = GitHubBrowserModel(kind: .issues, reader: service)
        await issues.load(issues.request)
        let first = try results(issues)
        try expect(first.items.map(\.number) == [71, 72] && first.items.first?.labelNames == ["bug"],
                   "open issues include their state and label metadata")
        let cursor = try require(first.next, "issue repository list has a second page")
        issues.select(first.items[0], in: first.repository)
        let originalSelection = issues.selection
        let selected = try await service.issueDetails(for: 71, in: first.repository)
        try expect(selected.title == "Checkout socket timeout" && selected.state == "OPEN"
                   && selected.author?.login == "fixture-reporter" && selected.labels.map(\.name) == ["bug"]
                   && selected.body == "Fixture issue description."
                   && selected.url.absoluteString == "https://github.com/fixture/workspace/issues/71",
                   "issue detail reads the selected issue with its metadata and checkout link")

        try mode("page-error")
        issues.loadMore()
        await issues.load(issues.request)
        guard case .loaded(let retained, .failed(let error)) = issues.listing else {
            throw Failure(message: "next-page error should keep the first page available")
        }
        try expect(retained.items.map(\.number) == [71, 72] && issues.selection?.number == 71
                   && error.contains("Couldn’t reach GitHub"), "page error preserves rows and selected detail")
        try mode("initial")
        issues.loadMore()
        await issues.load(issues.request)
        let appended = try results(issues)
        try expect(appended.items.map(\.number) == [71, 72, 73] && appended.next == nil
                   && issues.selection == originalSelection, "page retry appends once and keeps the open detail")
        let noBody = try await service.issueDetails(for: 73, in: first.repository)
        try expect(noBody.author == nil && noBody.body.isEmpty, "an issue can have no author or body")
        let allIssues = try await service.list(.init(.issues, .all))
        try expect(allIssues.items.map(\.number) == [71, 72, 73, 70],
                   "the All filter includes both open and closed issues")

        let prs = GitHubBrowserModel(kind: .pullRequests, reader: service)
        prs.searchText = "label:bug"
        prs.applySearch(filter: .open)
        await prs.load(prs.request)
        let bugs = try results(prs)
        try expect(bugs.items.map(\.number) == [42] && bugs.items.first?.stateLabel == "Draft"
                   && bugs.items.first?.labelNames == ["bug"] && bugs.next != nil,
                   "PR label search excludes documentation PRs and exposes the next page")
        prs.loadMore()
        prs.loadMore()
        await prs.load(prs.request)
        let allBugs = try results(prs)
        try expect(allBugs.items.map(\.number) == [42, 44] && allBugs.next == nil,
                   "PR next page deduplicates overlapping results and reaches the end")
        prs.searchText = "checkout"
        prs.applySearch(filter: .open)
        await prs.load(prs.request)
        try expect(results(prs).items.map(\.number) == [42, 44], "plain PR search returns matching PRs")
        prs.searchText = "label:bug"
        prs.applySearch(filter: .closed)
        await prs.load(prs.request)
        try expect(results(prs).items.isEmpty && results(prs).next == nil, "state applies to PR search")

        let issueSearch = GitHubListQuery(.issues, text: "label:bug")
        let firstBug = try await service.list(issueSearch)
        let nextBug = try await service.list(issueSearch, after: try require(firstBug.next, "issue search has another page"))
        try expect(firstBug.items.map(\.number) == [71] && nextBug.items.map(\.number) == [73] && nextBug.next == nil,
                   "Issue label search pages through bug issues")
        let phrase = try await service.list(.init(.issues, text: #""slow worker" label:"needs triage""#))
        try expect(phrase.items.map(\.number) == [73], "quoted text and spaced labels travel as one query argument")
        let plain = try await service.list(.init(.issues, text: "socket"))
        try expect(plain.items.map(\.number) == [71], "plain issue search returns the matching row")
        let restricted = try await service.list(.init(.issues, text: "repo:fixture/unrelated OR $(printf wrong)"))
        try expect(restricted.items.isEmpty, "repository and Boolean qualifiers remain literal search words")
        let empty = try await service.list(.init(.issues, text: "empty"))
        try expect(empty.items.isEmpty && empty.next == nil, "a search with no matches has no next page")

        let invalidStart = try Data(contentsOf: log)
        try await expectFailure("paired quotes") { try await service.list(.init(.issues, text: #"label:"needs triage"#)) }
        try await expectFailure("unreadable issue response") { try await service.list(.init(.issues, .closed), after: cursor) }
        try expect(Data(contentsOf: log) == invalidStart, "invalid search and a cursor from another scope launch no gh")

        for (fixtureMode, message) in [
            ("no-auth", "gh auth login"), ("forbidden", "denied access"),
            ("network", "Couldn’t reach GitHub"), ("malformed", "unreadable issue response"),
            ("wrong-repo", "unreadable issue response"),
        ] {
            try mode(fixtureMode)
            try await expectFailure(message) { try await service.list(.init(.issues)) }
        }
        try mode("missing")
        try await expectFailure("couldn’t find the issue") { try await service.issueDetails(for: 71, in: first.repository) }

        try mode("no-auth")
        issues.refresh()
        await issues.load(issues.request)
        guard case .failed(let signIn) = issues.listing else {
            throw Failure(message: "signed-out list should provide a sign-in and retry path")
        }
        try expect(signIn.contains("gh auth login"), "signed-out list gives CLI sign-in guidance")
        try mode("initial")
        issues.refresh()
        await issues.load(issues.request)
        try expect(results(issues).items.map(\.number) == [71, 72] && issues.selection?.number == 71
                   && issues.selection != originalSelection, "retry recovers the list and reloads the selected detail")

        try mode("held")
        issues.loadMore()
        let pageWork = issues.request
        let oldPage = Task { await issues.load(pageWork) }
        try await waitForMock(gate)
        try mode("updated")
        issues.refresh()
        await issues.load(issues.request)
        try releaseMock(gate)
        await oldPage.value
        try clearMockGate(gate)
        let refreshed = try results(issues)
        try expect(refreshed.items.map(\.number) == [71, 72] && refreshed.items.first?.title.hasSuffix("(updated)") == true,
                   "a stale page cannot append to a refreshed listing")
        let newDetail = try await service.issueDetails(for: 71, in: refreshed.repository)
        try expect(newDetail.body == "Updated fixture issue description.", "detail refresh reads the changed issue body")

        try mode("held-error")
        issues.refresh()
        let replaceWork = issues.request
        let oldFailure = Task { await issues.load(replaceWork) }
        try await waitForMock(gate)
        try mode("initial")
        issues.searchText = "label:bug"
        issues.applySearch(filter: .closed)
        await issues.load(issues.request)
        try releaseMock(gate)
        await oldFailure.value
        try expect(results(issues).items.map(\.number) == [70] && issues.selection == nil,
                   "a stale error cannot replace the newer closed label results")
        return cursor
    }

    @MainActor
    private static func results(_ model: GitHubBrowserModel) throws -> GitHubListPage {
        guard case .loaded(let page, .idle) = model.listing else {
            if case .failed(let message) = model.listing { throw Failure(message: message) }
            throw Failure(message: "Expected a completed list")
        }
        return page
    }

    private static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Failure(message: message) }
        return value
    }

    private static func waitForMock(_ gate: URL) async throws {
        let started = gate.appendingPathExtension("started")
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: started.path) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(message: "The paused mock did not start.")
    }

    private static func releaseMock(_ gate: URL) throws {
        let released = gate.appendingPathExtension("release")
        try Data().write(to: released)
    }

    private static func clearMockGate(_ gate: URL) throws {
        try FileManager.default.removeItem(at: gate.appendingPathExtension("release"))
        try FileManager.default.removeItem(at: gate.appendingPathExtension("started"))
    }

    private static func snapshot(_ worktree: URL) throws -> [Data] {
        func metadata(_ name: String) throws -> Data {
            let path = try git(worktree, "rev-parse", "--path-format=absolute", "--git-path", name)
                .trimmingCharacters(in: .newlines)
            guard FileManager.default.fileExists(atPath: path) else { return Data() }
            return try Data(contentsOf: URL(fileURLWithPath: path))
        }
        return [
            Data(try git(worktree, "show-ref").utf8),
            Data(try git(worktree, "config", "--local", "--list").utf8),
            Data(try git(worktree, "diff", "HEAD").utf8),
            Data(try git(worktree, "status", "--porcelain=v1", "--untracked-files=all").utf8),
            try metadata("HEAD"),
            try metadata("index"),
            try metadata("FETCH_HEAD"),
        ]
    }

    private static func git(_ directory: URL, _ arguments: String...) throws -> String {
        let command = Process()
        let output = Pipe()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        command.arguments = ["-C", directory.path] + arguments
        command.standardOutput = output
        try command.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        command.waitUntilExit()
        try expect(command.terminationStatus == 0, "git \(arguments.joined(separator: " ")) succeeded")
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func verifyPublicRepository() async throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("pi-public-forge-" + UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        _ = try git(directory, "init", "--quiet", "--initial-branch=main")
        _ = try git(directory, "remote", "add", "origin", "https://github.com/cli/cli.git")
        let reader = GitHubReader(directory: directory.path)
        for kind in [GitHubBrowseKind.pullRequests, .issues] {
            let first = try await reader.list(.init(kind, .all))
            guard first.repository.slug.lowercased() == "cli/cli", let sample = first.items.first else {
                throw Failure(message: "No sample from the expected public repository")
            }
            let label = first.items.flatMap(\.labelNames).first { !$0.contains("\"") && !$0.contains("\\") } ?? "bug"
            if kind == .pullRequests {
                let labels = try await reader.pullRequestFilterOptions(.label, matching: label, in: first.repository)
                try expect(labels.values.contains { $0.caseInsensitiveCompare(label) == .orderedSame }, "live label choice")
                let authors = try await reader.pullRequestFilterOptions(.author, matching: "", in: first.repository)
                try expect(!authors.values.isEmpty, "live repository author choices")
                guard let author = first.items.reversed().compactMap(\.author?.login).first(where: { !$0.hasSuffix("[bot]") }) else {
                    throw Failure(message: "No author available in the public PR sample")
                }
                let selection = GitHubPullRequestFilters(repository: first.repository, author: author)
                let byAuthor = try await reader.list(.init(kind, .all, pullRequestFilters: selection))
                try expect(!byAuthor.items.isEmpty && byAuthor.items.allSatisfy {
                    $0.author?.login.caseInsensitiveCompare(author) == .orderedSame
                }, "selected public PR author")
                print("repo=\(first.repository.slug) searchedLabelChoices=\(labels.values.count) authorChoices=\(authors.values.count) selectedAuthorPRs=\(byAuthor.items.count)")
            }
            let query = GitHubListQuery(kind, .all, text: "label:\"\(label)\"")
            let filtered = try await reader.list(query)
            try expect(!filtered.items.isEmpty && filtered.items.contains { $0.labelNames.contains(label) }, "live label search")
            var added = 0
            if let next = filtered.next {
                let more = try await reader.list(query, after: next)
                let existing = Set(filtered.items.map(\.number))
                added = more.items.filter { !existing.contains($0.number) }.count
                try expect(added > 0, "another page adds new items")
            }
            let number = switch kind {
            case .pullRequests: try await reader.pullRequestDetails(for: sample.number, in: first.repository).pullRequest.number
            case .issues: try await reader.issueDetails(for: sample.number, in: first.repository).number
            }
            try expect(number == sample.number, "detail belongs to the selected item")
            print("\(kind.rawValue) repo=\(first.repository.slug) first=\(first.items.count) labelMatches=\(filtered.items.count) nextNew=\(added) selectedDetailMatches=true")
        }
    }

    private static func expectFailure<T>(_ message: String, read: () async throws -> T) async throws {
        do {
            _ = try await read()
        } catch {
            try expect(error.localizedDescription.localizedCaseInsensitiveContains(message),
                       "expected \(message), received \(error.localizedDescription)")
            return
        }
        throw Failure(message: "Expected \(message), received a result")
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(message: message) }
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
