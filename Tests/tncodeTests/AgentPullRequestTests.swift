import XCTest
@testable import tncode

@MainActor
final class AgentPullRequestTests: XCTestCase {
    func testRepositoryGuardApprovalAndCancelledMergeUseMockCLI() async throws {
        let fixture = try PullRequestAgentFixture()
        defer { fixture.close() }
        let model = fixture.open()
        defer { model.terminate() }
        let worker = try XCTUnwrap(fixture.workers.last, model.error ?? "Missing worker")
        let prompt = try worker.start(in: model)
        let wrong = try worker.invoke(.read, arguments: ["url": "https://github.com/fixture/other/pull/42"],
                                      thread: fixture.owner, prompt: prompt)
        try await until { worker.result(wrong) != nil }
        XCTAssertTrue(try XCTUnwrap(worker.result(wrong)?.error).contains("fixture/workspace"))

        let merge = ["number": 42, "expectedHeadSha": String(repeating: "a", count: 40)] as [String: Any]
        let cancelled = try worker.invoke(.merge, arguments: merge, thread: fixture.owner, prompt: prompt)
        try await until { model.pendingToolApproval?.requestID == cancelled.uuidString }
        XCTAssertNil(fixture.writes)
        try worker.emitJSON(["type": "pullRequestToolCancelled", "requestID": cancelled.uuidString,
                             "threadID": fixture.owner.uuidString, "turnID": prompt.turnID.uuidString])
        XCTAssertNil(model.pendingToolApproval)
        model.respond(to: cancelled.uuidString, with: .approve)
        XCTAssertNil(fixture.writes)

        let approved = try worker.invoke(.merge, arguments: merge, thread: fixture.owner, prompt: prompt)
        try await until { model.pendingToolApproval?.requestID == approved.uuidString }
        XCTAssertTrue(try XCTUnwrap(model.pendingToolApproval?.details).contains("https://github.com/fixture/workspace/pull/42"))
        model.respond(to: approved.uuidString, with: .approve)
        try await until { worker.result(approved) != nil }
        XCTAssertNil(worker.result(approved)?.error)
        XCTAssertEqual(fixture.writes, "merge\n")
    }

    func testToolApprovalsListEveryToolThatAsks() {
        let asking = PullRequestTool.allCases.filter(\.needsApproval).map(\.rawValue)
            + IssueTool.allCases.filter(\.needsApproval).map(\.rawValue)
            + [AutomationToolRequest.Name.save, .delete].map(\.rawValue)
        XCTAssertEqual(Set(AppToolApproval.allCases.map(\.rawValue)), Set(asking))
        XCTAssertEqual(AppToolApproval.allCases.count, asking.count)
    }

    func testToolTurnedOffInToolApprovalsRunsWithoutAskingInSupervised() async throws {
        let fixture = try PullRequestAgentFixture()
        defer { fixture.close() }
        let model = fixture.open()
        defer { model.terminate() }
        let worker = try XCTUnwrap(fixture.workers.last, model.error ?? "Missing worker")
        let prompt = try worker.start(in: model)
        let merge = ["number": 42, "expectedHeadSha": String(repeating: "a", count: 40)] as [String: Any]

        try model.updateToolApproval(.mergePullRequest, asks: false)
        XCTAssertEqual(model.workspace.toolsWithoutApproval, [PullRequestTool.merge.rawValue])
        let unasked = try worker.invoke(.merge, arguments: merge, thread: fixture.owner, prompt: prompt)
        try await until { worker.result(unasked) != nil }
        XCTAssertNil(worker.result(unasked)?.error)
        XCTAssertNil(model.pendingToolApproval)
        XCTAssertEqual(fixture.writes, "merge\n")

        try model.updateToolApproval(.mergePullRequest, asks: true)
        XCTAssertNil(model.workspace.toolsWithoutApproval)
        let asked = try worker.invoke(.merge, arguments: merge, thread: fixture.owner, prompt: prompt)
        try await until { model.pendingToolApproval?.requestID == asked.uuidString }
        model.respond(to: asked.uuidString, with: .decline)
        try await until { worker.result(asked) != nil }
        XCTAssertTrue(try XCTUnwrap(worker.result(asked)?.error).contains("declined"))
        XCTAssertEqual(fixture.writes, "merge\n")
    }

    func testImmediateMergeDoesNotEnrollInMergeQueue() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        try fixture.phase("queue")
        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        let turn = try worker.start(in: model)
        let args: [String: Any] = ["number": 42, "expectedHeadSha": fixture.head, "auto": false]
        let immediate = try worker.invoke(.merge, arguments: args, thread: fixture.owner, prompt: turn)
        try await until { worker.result(immediate) != nil }
        XCTAssertNotNil(worker.result(immediate)?.error)
        XCTAssertNil(fixture.writes)

        let auto = try worker.invoke(.merge, arguments: args.merging(["auto": true]) { _, value in value },
                                     thread: fixture.owner, prompt: turn)
        try await until { worker.result(auto) != nil }
        XCTAssertEqual(try worker.value(auto)["state"] as? String, "open")
        XCTAssertEqual(fixture.writes, "auto\n")
    }

    func testStackMergePinsEveryOpenLayerBeforeApproval() async throws {
        let fixture = try PullRequestAgentFixture()
        defer { fixture.close() }
        let lowerHead = String(repeating: "b", count: 40)
        try fixture.stack(lowerHead: lowerHead)
        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        let turn = try worker.start(in: model)
        let args: [String: Any] = ["number": 42, "expectedHeadSha": fixture.head, "stack": true]
        let changed = try worker.invoke(.merge, arguments: args, thread: fixture.owner, prompt: turn)
        try await until { model.pendingToolApproval?.requestID == changed.uuidString }
        XCTAssertTrue(try XCTUnwrap(model.pendingToolApproval?.details).contains("#41 at " + lowerHead))
        try fixture.stack(lowerHead: String(repeating: "c", count: 40))
        model.respond(to: changed.uuidString, with: .approve)
        try await until { worker.result(changed) != nil }
        XCTAssertNotNil(worker.result(changed)?.error)
        XCTAssertNil(fixture.writes)

        let pinned = try worker.invoke(.merge, arguments: args, thread: fixture.owner, prompt: turn)
        try await until { model.pendingToolApproval?.requestID == pinned.uuidString }
        model.respond(to: pinned.uuidString, with: .approve)
        try await until { worker.result(pinned) != nil }
        XCTAssertEqual(try worker.value(pinned)["state"] as? String, "merged")
        XCTAssertEqual(fixture.writes, "merge-stack\n")
    }

    func testTargetlessReadUsesForkUpstreamAndRejectsAmbiguity() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        try fixture.git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", "commit", "--allow-empty", "-m", "Fixture"])
        try fixture.git(["branch", "-M", "topic"])
        try fixture.git(["remote", "add", "contributor", "https://github.com/contributor/workspace.git"])
        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        let turn = try worker.start(in: model)

        let ambiguous = try worker.invoke(.read, arguments: [:], thread: fixture.owner, prompt: turn)
        try await until { worker.result(ambiguous) != nil }
        XCTAssertTrue(try XCTUnwrap(worker.result(ambiguous)?.error).contains("multiple remotes"))
        try fixture.git(["update-ref", "refs/remotes/contributor/topic", "HEAD"])
        try fixture.git(["branch", "--set-upstream-to=contributor/topic", "topic"])
        try fixture.git(["branch", "-m", "local-name"])
        let fork = try worker.invoke(.read, arguments: [:], thread: fixture.owner, prompt: turn)
        try await until { worker.result(fork) != nil }
        XCTAssertEqual(try worker.value(fork)["number"] as? Int, 42)
    }

    func testReadsReachPageTwoAndRespectResolvedFilter() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        try fixture.installActivity()
        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        let turn = try worker.start(in: model)
        let id = try worker.invoke(.read, arguments: ["number": 42, "include": ["comments", "threads", "reviews"]],
                                   thread: fixture.owner, prompt: turn)
        try await until { worker.result(id) != nil }
        let first = try worker.value(id)
        XCTAssertEqual((first["comments"] as? [[String: Any]])?.last?["id"] as? String, "resolved-comment")
        XCTAssertTrue((first["comments"] as? [[String: Any]])?.contains { $0["id"] as? String == "page-two" } == true)
        XCTAssertEqual((first["threads"] as? [[String: Any]])?.map { $0["id"] as? String }, ["open-thread"])
        XCTAssertEqual(first["unresolvedThreads"] as? Int, 1)

        let cursor = try XCTUnwrap(first["reviewsNextCursor"] as? String)
        let second = try worker.invoke(.read, arguments: ["number": 42, "cursor": cursor], thread: fixture.owner, prompt: turn)
        try await until { worker.result(second) != nil }
        XCTAssertEqual((try worker.value(second)["reviews"] as? [[String: Int]])?.first?["id"], 11)

        let resolved = try worker.invoke(.read, arguments: ["number": 42, "include": ["threads"], "includeResolved": true],
                                         thread: fixture.owner, prompt: turn)
        try await until { worker.result(resolved) != nil }
        XCTAssertEqual((try worker.value(resolved)["threads"] as? [[String: Any]])?.count, 2)
    }

    func testDiffCursorPreservesPatchAndRefusesAChangedHead() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        let patch = String(repeating: "+仕上げ", count: 12_000)
        try patch.write(to: fixture.root.appendingPathComponent("diff"), atomically: true, encoding: .utf8)
        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        let turn = try worker.start(in: model)

        let first = try worker.invoke(.read, arguments: ["number": 42, "include": ["diff"]], thread: fixture.owner, prompt: turn)
        try await until { worker.result(first) != nil }
        let firstPage = try XCTUnwrap(try worker.value(first)["diff"] as? [String: Any])
        let cursor = try XCTUnwrap(firstPage["nextCursor"] as? String)
        XCTAssertEqual(firstPage["truncated"] as? Bool, true)

        let options: [String: Any] = ["number": 42, "cursor": cursor]
        let next = try worker.invoke(.read, arguments: options, thread: fixture.owner, prompt: turn)
        try await until { worker.result(next) != nil }
        let nextPage = try XCTUnwrap(try worker.value(next)["diff"] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(firstPage["patch"] as? String) + XCTUnwrap(nextPage["patch"] as? String), patch)
        XCTAssertEqual(nextPage["truncated"] as? Bool, false)
        try fixture.phase("head-changed")

        let outdated = try worker.invoke(.read, arguments: options, thread: fixture.owner, prompt: turn)
        try await until { worker.result(outdated) != nil }
        XCTAssertNotNil(worker.result(outdated)?.error)
    }

    func testRespondReportsPartialReplyAndCanRetryResolutionAlone() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        try fixture.installActivity()
        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        let turn = try worker.start(in: model)
        let args: [String: Any] = ["number": 42, "reviewThreadId": "open-thread", "resolved": true]
        try fixture.installActivitySubject(canResolve: false)
        let reply = try worker.invoke(.respond, arguments: args.merging(["body": "Fixed in the next revision."]) { _, value in value },
                                      thread: fixture.owner, prompt: turn)
        try await until { worker.result(reply) != nil }
        XCTAssertTrue(try XCTUnwrap(worker.result(reply)?.error).contains("Retry without body"))
        XCTAssertEqual(fixture.writes, "reply\n")

        try fixture.installActivitySubject(canResolve: true)
        let resolve = try worker.invoke(.respond, arguments: args, thread: fixture.owner, prompt: turn)
        try await until { worker.result(resolve) != nil }
        let result = try worker.value(resolve)
        XCTAssertEqual(result["replied"] as? Bool, false)
        XCTAssertEqual(result["resolved"] as? Bool, true)
        XCTAssertEqual(fixture.writes, "reply\nresolved\n")
    }

    func testRepositoryListContinuesWithTheSameSearchAndInvolvement() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        try fixture.installList()
        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        let turn = try worker.start(in: model)
        let args: [String: Any] = ["involvement": "authored", "query": "Fixture", "limit": 1]
        let first = try worker.invoke(.list, arguments: args, thread: fixture.owner, prompt: turn)
        try await until { worker.result(first) != nil }
        let result = try worker.value(first)
        XCTAssertEqual((result["pullRequests"] as? [[String: Any]])?.first?["number"] as? Int, 42)
        let cursor = try XCTUnwrap(result["nextCursor"] as? String)
        let next = try worker.invoke(.list, arguments: args.merging(["cursor": cursor]) { _, value in value },
                                     thread: fixture.owner, prompt: turn)
        try await until { worker.result(next) != nil }
        XCTAssertEqual((try worker.value(next)["pullRequests"] as? [[String: Any]])?.first?["number"] as? Int, 43)
        XCTAssertTrue(try worker.value(next)["nextCursor"] is NSNull)

        let foreign = try worker.invoke(.list, arguments: ["involvement": "reviewing", "cursor": cursor],
                                        thread: fixture.owner, prompt: turn)
        try await until { worker.result(foreign) != nil }
        XCTAssertNotNil(worker.result(foreign)?.error)
    }

    func testBulkLinksUseIdentityAndOnlyUnlinkKnownMatchingStates() async throws {
        let fixture = try PullRequestAgentFixture()
        defer { fixture.close() }
        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        let turn = try worker.start(in: model)
        let urls = [
            fixture.url, "https://github.com/Fixture/Workspace/pull/42/files",
            "https://github.com/fixture/workspace/pull/43", "https://github.com/fixture/other/pull/42",
            "https://github.com/fixture/workspace/pull/44",
        ]
        for retry in [false, true] {
            let id = try worker.invoke(.linkBatch, arguments: ["urls": urls], thread: fixture.owner, prompt: turn)
            try await until { model.pendingToolApproval?.requestID == id.uuidString }
            XCTAssertEqual(fixture.savedOwner(model)?.pullRequestLinks.count, retry ? 2 : 0)
            model.respond(to: id.uuidString, with: .approve)
            try await until { worker.result(id) != nil }
            let result = try worker.value(id)
            let linked = try XCTUnwrap(result[retry ? "alreadyLinked" : "linked"] as? [[String: Any]])
            XCTAssertEqual(linked.first?["numbers"] as? [Int], [42, 43])
            XCTAssertEqual(result["linkedCount"] as? Int, 2)
            XCTAssertEqual(result["invalidUrls"] as? [String], [urls[3]])
            XCTAssertEqual((result["failed"] as? [[String: Any]])?.first?["number"] as? Int, 44)
        }
        let filtered = try worker.invoke(.listLinks, arguments: ["states": ["closed"]], thread: fixture.owner, prompt: turn)
        try await until { worker.result(filtered) != nil }
        XCTAssertEqual((try worker.value(filtered)["pullRequests"] as? [[String: Any]])?.first?["number"] as? Int, 43)

        let id = try worker.invoke(.unlinkBatch, arguments: ["states": ["closed", "merged"]], thread: fixture.owner, prompt: turn)
        try await until { model.pendingToolApproval?.requestID == id.uuidString }
        model.respond(to: id.uuidString, with: .approve)
        try await until { worker.result(id) != nil }
        let result = try worker.value(id)
        XCTAssertEqual(result["unlinkedCount"] as? Int, 1)
        XCTAssertEqual(result["remaining"] as? Int, 1)
        XCTAssertEqual(fixture.savedOwner(model)?.pullRequestLinks.map(\.reference.number), [42])
    }

    func testGuideBatchReturnsStartedRunningAndFailedThenReadsStaleness() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        let turn = try worker.start(in: model)
        let targets = [["url": fixture.url], ["url": fixture.url], ["url": "https://github.com/fixture/other/pull/42"]]
        let disabled = try worker.invoke(.writeGuides, arguments: ["pullRequests": targets], thread: fixture.owner, prompt: turn)
        try await until { worker.result(disabled) != nil }
        XCTAssertNotNil(worker.result(disabled)?.error)
        XCTAssertEqual(fixture.workers.count, 1)

        try model.savePullRequestGuideSettings(.init(isEnabled: true))
        let id = try worker.invoke(.writeGuides, arguments: ["pullRequests": targets], thread: fixture.owner, prompt: turn)
        try await until { worker.result(id) != nil }
        let statuses = try XCTUnwrap(try worker.value(id)["guides"] as? [[String: Any]])
        XCTAssertEqual(statuses.map { $0["outcome"] as? String }, ["started", "running", "failed"])
        try await until {
            if case .failed? = model.pullRequestGuides.values.first?.run { return true }
            return fixture.workers.last?.guideRequests.count == 1
        }
        if case .failed(let error, _)? = model.pullRequestGuides.values.first?.run {
            return XCTFail("Guide generation failed: \(error)")
        }
        let guideWorker = try XCTUnwrap(fixture.workers.last)
        XCTAssertFalse(guideWorker === worker)

        let running = try worker.invoke(.readGuide, arguments: ["number": 42], thread: fixture.owner, prompt: turn)
        try await until { worker.result(running) != nil }
        XCTAssertEqual((try worker.value(running)["run"] as? [String: Any])?["headSha"] as? String, fixture.head)
        guideWorker.emit(.reviewGuide("""
            {"stops":[{"title":"Example","summary":"The example changed.","excerpts":[],"files":[{"path":"Example.swift","note":"Review it."}],"notes":[],"questions":[]}]}
            """))
        try await until { model.pullRequestGuides.values.first?.guide != nil }
        try fixture.phase("head-changed")

        let stale = try worker.invoke(.readGuide, arguments: ["number": 42], thread: fixture.owner, prompt: turn)
        try await until { worker.result(stale) != nil }
        let saved = try worker.value(stale)
        XCTAssertEqual(saved["stale"] as? Bool, true)
        XCTAssertNotNil(saved["guide"] as? [String: Any])
        XCTAssertEqual(fixture.workers.count, 2)
    }

    func testAutomaticallyWatchesOnlyNewOpenLinksAndCanStopWatching() async throws {
        let fixture = try PullRequestAgentFixture()
        defer { fixture.close() }
        let model = fixture.open(connect: false)
        let scope = try XCTUnwrap(model.gitHubScope)
        let old = try XCTUnwrap(GitHubPullRequestReference(url: fixture.url))
        let new = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/foreign/pull/42"))
        let closed = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/workspace/pull/43"))

        try await model.linkPullRequest(fixture.url, in: scope, repository: nil)
        try model.updateThreadPullRequestPreferences(.init(watchNewLinksEnabled: true))
        try await model.linkPullRequest(fixture.url, in: scope, repository: nil)
        try await model.linkPullRequest(closed.url.absoluteString, in: scope, repository: nil)
        try await model.linkPullRequest(new.url.absoluteString, in: scope, repository: nil)
        try await until { model.conversation?.pullRequestWatches?.first?.reference == new }
        XCTAssertFalse(model.isWatchingPullRequest(old, in: scope))
        XCTAssertFalse(model.isWatchingPullRequest(closed, in: scope))
        XCTAssertEqual(model.conversation?.pullRequestWatches?.map(\.reference), [new])

        try await model.setPullRequestWatching(false, reference: new, in: scope)
        try await model.linkPullRequest(new.url.absoluteString, in: scope, repository: nil)
        await model.pollPullRequestWatches()
        XCTAssertFalse(model.isWatchingPullRequest(new, in: scope))
        XCTAssertEqual(model.conversation?.pullRequestLinks.count, 3)
        let index = fixture.root.appendingPathComponent(WorkspaceStore.indexName)
        let saved = try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: index))
        XCTAssertTrue(saved.threadPullRequests.watchNewLinks)
        XCTAssertNil(saved.activeProject?.conversations.first?.pullRequestWatches)
    }

    func testAutomaticallyWatchesAgentLinkAndCapturesChecksThatFinishDuringRegistration() async throws {
        let fixture = try PullRequestAgentFixture()
        defer { fixture.close() }
        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        let turn = try worker.start(in: model)
        let scope = try XCTUnwrap(model.gitHubScope)
        let reference = try XCTUnwrap(GitHubPullRequestReference(url: fixture.url))
        try model.updateThreadPullRequestPreferences(.init(watchNewLinksEnabled: true,
                                                           watchReactions: [PullRequestWatchEvent.passedChecks.rawValue: .report]))

        try fixture.blockWatchRegistration()
        let result = try worker.invoke(.link, arguments: ["number": 42], thread: fixture.owner, prompt: turn)
        try await until { model.pendingToolApproval?.requestID == result.uuidString }
        model.respond(to: result.uuidString, with: .approve)
        try await until { worker.result(result) != nil }
        XCTAssertNil(try XCTUnwrap(worker.result(result)).error)
        try await until { fixture.watchRegistrationAttempted }
        XCTAssertTrue(model.isWatchingPullRequest(reference, in: scope))
        XCTAssertNil(model.conversation?.pullRequestWatches)
        try fixture.phase("changed")
        try fixture.unblockWatchRegistration()
        // Let the failed first attempt unwind and then allow the existing poll to retry it.
        for _ in 0..<100 {
            await model.pollPullRequestWatches()
            if model.conversation?.pullRequestWatches?.first != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await model.pollPullRequestWatches()

        let wakes = try XCTUnwrap(model.conversation?.pullRequestWakes)
        XCTAssertEqual(wakes.count, 1)
        XCTAssertTrue(wakes.first?.changes.contains("The pull request checks passed.") == true)
        XCTAssertEqual(worker.prompts.count, 1)
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.pullRequestWakes, wakes)
    }

    func testWatchLeavesChangesTheSettingsIgnoreAndEndsQuietlyOnMerge() async throws {
        let fixture = try PullRequestAgentFixture()
        defer { fixture.close() }
        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        _ = try worker.start(in: model)
        let scope = try XCTUnwrap(model.gitHubScope)
        let reference = try XCTUnwrap(GitHubPullRequestReference(url: fixture.url))
        try model.updateThreadPullRequestPreferences(.init(watchNewLinksEnabled: true))
        try await model.linkPullRequest(fixture.url, in: scope, repository: nil)
        try await until { model.conversation?.pullRequestWatches?.first?.reference == reference }
        XCTAssertEqual(model.conversation?.pullRequestWatches?.first?.automatic, true)

        // By default the conflict is the agent's to fix, and the new comment and passing checks are left alone.
        try fixture.phase("changed")
        await model.pollPullRequestWatches()
        let wake = try XCTUnwrap(model.conversation?.pullRequestWakes?.first)
        XCTAssertEqual(wake.changes, ["The pull request has merge conflicts."])
        XCTAssertEqual(wake.fixes, [.conflicts])
        XCTAssertEqual(model.conversation?.pullRequestWatches?.first?.cursor.checks, .passed)

        try fixture.phase("merged")
        await model.pollPullRequestWatches()
        XCTAssertFalse(model.isWatchingPullRequest(reference, in: scope))
        XCTAssertNil(model.conversation?.pullRequestWatches)
        XCTAssertEqual(model.conversation?.pullRequestWakes, [wake])
        XCTAssertEqual(worker.prompts.count, 1)
    }

    func testAutomaticWatchCanBeUnlinkedBeforeRegistrationAndDoesNotStartAnUntouchedDraft() async throws {
        let fixture = try PullRequestAgentFixture()
        defer { fixture.close() }
        let model = fixture.open(connect: false)
        let scope = try XCTUnwrap(model.gitHubScope)
        let reference = try XCTUnwrap(GitHubPullRequestReference(url: fixture.url))
        let details = try await model.linkedGitHubReader(in: scope).linkedPullRequestDetails(for: reference)
        try model.updateThreadPullRequestPreferences(.init(watchNewLinksEnabled: true))

        try model.linkGitActionsPullRequest(details, created: true, projectID: scope.projectID, threadID: scope.threadID)
        try model.unlinkPullRequest(reference, in: scope)
        await model.pollPullRequestWatches()
        XCTAssertFalse(model.isWatchingPullRequest(reference, in: scope))
        XCTAssertTrue(model.conversation?.pullRequestLinks.isEmpty == true)

        let projects = try await model.pullRequestProjects(for: reference)
        try await model.startPullRequestThread("", details: details, in: try XCTUnwrap(projects.first), from: nil)
        let draft = try XCTUnwrap(model.conversation)
        XCTAssertTrue(draft.isDraft == true)
        try await until { model.conversation?.pullRequestWatches?.first?.reference == reference }
        try fixture.phase("changed")
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.id, draft.id)
        XCTAssertTrue(model.conversation?.isDraft == true)
        XCTAssertNil(model.conversation?.pullRequestWakes)
        XCTAssertTrue(fixture.workers.allSatisfy { $0.prompts.isEmpty })
    }

    func testWatchQueuesForItsOwnerAcrossSelectionAndRestart() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        let scope: ThreadGitHubScope
        let reference: GitHubPullRequestReference
        let pending: PullRequestWatchWake
        do {
            let model = fixture.open()
            let originalWorker = try XCTUnwrap(fixture.workers.last, model.error ?? "Missing worker")
            let active = try originalWorker.start(in: model)
            let watch = try originalWorker.invoke(.watch, arguments: ["number": 42, "until": "merged"],
                                                  thread: fixture.owner, prompt: active)
            try await until { originalWorker.result(watch) != nil }
            XCTAssertNil(originalWorker.result(watch)?.error)
            scope = try XCTUnwrap(model.gitHubScope)
            reference = try XCTUnwrap(model.conversation?.pullRequestLinks.first?.reference)
            XCTAssertTrue(model.isWatchingPullRequest(reference, in: scope))
            let reads = fixture.pullRequestReadCount
            await model.pollPullRequestWatches()
            XCTAssertEqual(fixture.pullRequestReadCount, reads + 1)
            let link = try XCTUnwrap(model.conversation?.pullRequestLinks.first)
            XCTAssertEqual(model.pullRequestStatus(for: link).snapshot?.checks, .pending)
            XCTAssertNil(model.conversation?.pullRequestWakes)
            try fixture.phase("changed")
            await model.pollPullRequestWatches()
            pending = try XCTUnwrap(model.conversation?.pullRequestWakes?.first)
            XCTAssertEqual(pending.changes.count, 3)
            XCTAssertEqual(originalWorker.prompts.count, 1)

            XCTAssertTrue(model.terminate())
        }
        let model = fixture.open(connect: false)
        defer { model.terminate() }
        model.selectConversation(fixture.other, in: scope.projectID)
        let visible = try XCTUnwrap(fixture.workers.last)
        visible.emit(.ready([]))
        await model.pollPullRequestWatches()
        let background = try XCTUnwrap(fixture.workers.last)
        XCTAssertFalse(visible === background)
        XCTAssertEqual(background.open?.threadID, fixture.owner.uuidString)
        XCTAssertEqual(model.conversation?.id, fixture.other)
        background.emit(.ready([]))
        let wake = try XCTUnwrap(background.prompts.first)
        XCTAssertEqual(wake.queuedID, pending.id)
        XCTAssertTrue(wake.text.contains("New pull request comments or reviews"))
        let receipt = ChatMessage(id: wake.turnID.uuidString, role: .user, text: wake.text, queuedID: pending.id)
        background.emit(.finished(turnID: wake.turnID, [receipt], error: nil))
        await model.pollPullRequestWatches()
        XCTAssertTrue(fixture.workers.last === background)
        XCTAssertNil(fixture.savedOwner(model)?.pullRequestWakes)

        try fixture.phase("merged")
        await model.pollPullRequestWatches()
        let terminal = try XCTUnwrap(fixture.workers.last)
        terminal.emit(.ready([receipt]))
        let merged = try XCTUnwrap(terminal.prompts.first)
        XCTAssertTrue(merged.text.contains("was merged"))
        XCTAssertFalse(model.isWatchingPullRequest(reference, in: scope))
        XCTAssertEqual(fixture.savedOwner(model)?.pullRequestLinks.first?.reference, reference)
    }

    func testLinkedItemsWatchAndAgentShareTheCursorAndClearPendingWakes() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        let model = fixture.open()
        let scope = try XCTUnwrap(model.gitHubScope)
        let worker = try XCTUnwrap(fixture.workers.last)
        let active = try worker.start(in: model)
        let reference = try XCTUnwrap(GitHubPullRequestReference(url: fixture.url))
        try await model.linkPullRequest(fixture.url, in: scope, repository: nil)
        try await model.setPullRequestWatching(true, reference: reference, in: scope)
        let registration = try XCTUnwrap(model.conversation?.pullRequestWatches?.first)

        let reads = fixture.pullRequestReadCount
        let result = try worker.invoke(.watch, arguments: ["number": 42, "until": "merged"],
                                       thread: fixture.owner, prompt: active)
        try await until { worker.result(result) != nil }
        XCTAssertNil(worker.result(result)?.error)
        XCTAssertEqual(model.conversation?.pullRequestWatches?.map(\.id), [registration.id])
        XCTAssertEqual(model.conversation?.pullRequestWatches?.first?.cursor, registration.cursor)
        XCTAssertEqual(model.conversation?.pullRequestWatches?.first?.until, .merged)
        XCTAssertEqual(fixture.pullRequestReadCount, reads)

        try fixture.phase("changed")
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.pullRequestWakes?.count, 1)
        try await model.setPullRequestWatching(false, reference: reference, in: scope)
        await model.pollPullRequestWatches()
        let index = try Data(contentsOf: fixture.root.appendingPathComponent(WorkspaceStore.indexName))
        let persisted = try JSONDecoder().decode(Workspace.self, from: index).activeProject?.conversations.first
        XCTAssertNil(persisted?.pullRequestWatches)
        XCTAssertNil(persisted?.pullRequestWakes)
        XCTAssertEqual(persisted?.pullRequestLinks.first?.source, .manual)
        XCTAssertEqual(worker.prompts.count, 1)
    }

    func testUnlinkCancelsPendingWakeForAnExplicitCrossRepositoryWatch() async throws {
        let fixture = try PullRequestAgentFixture()
        defer { fixture.close() }
        let model = fixture.open()
        let scope = try XCTUnwrap(model.gitHubScope)
        let worker = try XCTUnwrap(fixture.workers.last)
        _ = try worker.start(in: model)
        let url = "https://github.com/fixture/foreign/pull/42"
        let reference = try XCTUnwrap(GitHubPullRequestReference(url: url))
        try await model.linkPullRequest(url, in: scope, repository: nil)
        try await model.setPullRequestWatching(true, reference: reference, in: scope)
        try fixture.phase("changed")
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.pullRequestWakes?.first?.reference, reference)
        try model.unlinkPullRequest(reference, in: scope)
        await model.pollPullRequestWatches()
        XCTAssertTrue(model.selectedPullRequestLinks(in: scope).isEmpty)
        XCTAssertNil(model.conversation?.pullRequestWatches)
        XCTAssertNil(model.conversation?.pullRequestWakes)
        XCTAssertEqual(worker.prompts.count, 1)
        XCTAssertNil(fixture.writes)
    }

    func testWatchReadsPendingActionsAndMergeQueueRemovalWithoutChangingGreenChecks() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        try fixture.phase("watch-signals")
        try fixture.watchSignalResponses(approvalPending: false, queueRemoved: false)
        let wake: PullRequestWatchWake
        do {
            let model = fixture.open()
            let worker = try XCTUnwrap(fixture.workers.last)
            _ = try worker.start(in: model)
            let scope = try XCTUnwrap(model.gitHubScope)
            let reference = try XCTUnwrap(GitHubPullRequestReference(url: fixture.url))
            try await model.linkPullRequest(fixture.url, in: scope, repository: nil)
            try await model.setPullRequestWatching(true, reference: reference, in: scope)
            XCTAssertNil(model.conversation?.pullRequestWakes)

            try fixture.watchSignalResponses(approvalPending: true, queueRemoved: true)
            await model.pollPullRequestWatches()
            let link = try XCTUnwrap(model.conversation?.pullRequestLinks.first)
            XCTAssertEqual(model.pullRequestStatus(for: link).snapshot?.checks, .passed)
            wake = try XCTUnwrap(model.conversation?.pullRequestWakes?.first)
            XCTAssertEqual(wake.changes, [
                "Checks are waiting for approval or action from a maintainer.",
                "The pull request was removed from the merge queue without merging: Queue checks failed.",
            ])

            try fixture.watchSignalResponses(approvalPending: nil, queueRemoved: nil)
            await model.pollPullRequestWatches()
            try fixture.watchSignalResponses(approvalPending: false, queueRemoved: false)
            await model.pollPullRequestWatches()
            try fixture.watchSignalResponses(approvalPending: true, queueRemoved: true)
            XCTAssertEqual(model.conversation?.pullRequestWakes, [wake])
            XCTAssertEqual(worker.prompts.count, 1)
            XCTAssertTrue(model.terminate())
        }

        let reopened = fixture.open(connect: false)
        await reopened.pollPullRequestWatches()
        XCTAssertEqual(fixture.savedOwner(reopened)?.pullRequestWakes, [wake])
        XCTAssertNil(fixture.writes)
    }

    func testDiscoversOnlyTheTrackedForkBranchAndMemoizesUntilCheckoutChanges() async throws {
        let fixture = try PullRequestAgentFixture()
        defer { fixture.close() }
        try fixture.git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                         "commit", "--allow-empty", "-m", "Fixture"])
        try fixture.git(["switch", "-c", "local-name"])
        try fixture.git(["remote", "add", "fork", "https://github.com/contributor/workspace.git"])
        try fixture.git(["update-ref", "refs/remotes/fork/topic", "HEAD"])
        try fixture.git(["branch", "--set-upstream-to=fork/topic", "local-name"])
        try fixture.phase("tracked")
        let model = fixture.open(connect: false)
        let scope = try XCTUnwrap(model.gitHubScope)
        let request = try XCTUnwrap(model.pullRequestDiscoveryRequest(in: scope))

        await model.discoverSelectedPullRequests(request)
        let links = model.selectedPullRequestLinks(in: scope)
        XCTAssertEqual(links.map(\.reference.url.absoluteString), [fixture.url])
        XCTAssertEqual(links.map(\.source), [.branch])
        XCTAssertTrue(model.conversation?.pullRequestLinks.isEmpty == true)
        let reads = fixture.pullRequestReadCount
        await model.discoverSelectedPullRequests(request)
        XCTAssertEqual(fixture.pullRequestReadCount, reads)
        XCTAssertEqual(fixture.stackReadCount, 1)

        try await model.performGitMutation {
            try fixture.git(["update-ref", "-d", "refs/remotes/fork/topic"])
        }
        XCTAssertTrue(model.selectedPullRequestLinks(in: scope).isEmpty)
        await model.discoverSelectedPullRequests(try XCTUnwrap(model.pullRequestDiscoveryRequest(in: scope)))
        XCTAssertTrue(model.selectedPullRequestLinks(in: scope).isEmpty)
        XCTAssertEqual(fixture.pullRequestReadCount, reads)
        try await model.linkPullRequest(fixture.url, in: scope, repository: nil)
        XCTAssertEqual(model.selectedPullRequestLinks(in: scope).map(\.source), [.manual])
    }

    func testStackDismissalSurvivesRediscoveryAndAnExplicitLinkRestoresIt() async throws {
        let fixture = try PullRequestAgentFixture()
        defer { fixture.close() }
        try fixture.stack(lowerHead: fixture.head)
        let scope: ThreadGitHubScope
        let layer: GitHubPullRequestReference
        do {
            let model = fixture.open(connect: false)
            scope = try XCTUnwrap(model.gitHubScope)
            try await model.linkPullRequest(fixture.url, in: scope, repository: nil)
            await model.discoverSelectedPullRequests(try XCTUnwrap(model.pullRequestDiscoveryRequest(in: scope)))
            let links = model.selectedPullRequestLinks(in: scope)
            XCTAssertEqual(links.map(\.reference.number), [42, 41])
            XCTAssertEqual(links.map(\.source), [.manual, .stack])
            XCTAssertEqual(links.compactMap(\.stackPosition?.layer), [2, 1])
            await model.discoverSelectedPullRequests(try XCTUnwrap(model.pullRequestDiscoveryRequest(in: scope)))
            XCTAssertEqual(fixture.stackReadCount, 1)

            layer = try XCTUnwrap(links.last?.reference)
            try model.unlinkPullRequest(layer, in: scope)
            XCTAssertTrue(model.terminate())
        }
        let reopened = fixture.open(connect: false)
        await reopened.discoverSelectedPullRequests(try XCTUnwrap(reopened.pullRequestDiscoveryRequest(in: scope)))
        XCTAssertEqual(reopened.selectedPullRequestLinks(in: scope).map(\.reference.number), [42])
        try await reopened.linkPullRequest(layer.url.absoluteString, in: scope, repository: nil)
        await reopened.discoverSelectedPullRequests(try XCTUnwrap(reopened.pullRequestDiscoveryRequest(in: scope)))
        XCTAssertEqual(reopened.selectedPullRequestLinks(in: scope).map(\.source), [.manual, .manual])
        XCTAssertEqual(reopened.selectedPullRequestLinks(in: scope).compactMap(\.stackPosition?.layer), [2, 1])
    }

    func testAgentIssuesCreateListReadLinkCommentCloseAndReopen() async throws {
        let fixture = try PullRequestAgentFixture()
        defer { fixture.close() }
        fixture.usesIssueCLI = true
        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        let turn = try worker.start(in: model)

        @discardableResult
        func call(_ tool: IssueTool, _ arguments: [String: Any] = [:], approve: Bool = true) async throws -> [String: Any] {
            let id = try worker.invokeGitHub(tool.rawValue, arguments: arguments, thread: fixture.owner, prompt: turn)
            if tool.needsApproval {
                try await until { model.pendingToolApproval?.requestID == id.uuidString }
                model.respond(to: id.uuidString, with: approve ? .approve : .decline)
            }
            try await until { worker.result(id) != nil }
            if !approve {
                XCTAssertTrue(try XCTUnwrap(worker.result(id)?.error).contains("declined"))
                return [:]
            }
            if let error = worker.result(id)?.error {
                throw WorkspaceError("\(tool.rawValue): \(error)")
            }
            return try worker.value(id)
        }

        let firstPage = try await call(.list, ["limit": 1])
        XCTAssertEqual((firstPage["issues"] as? [[String: Any]])?.first?["key"] as? String, "71")
        let secondPage = try await call(.list, ["limit": 1, "cursors": try XCTUnwrap(firstPage["nextCursors"])])
        XCTAssertEqual((secondPage["issues"] as? [[String: Any]])?.first?["key"] as? String, "72")

        let input: [String: Any] = ["title": "Fix issue lifecycle", "body": "Steps and result", "labels": ["bug"], "assignees": ["developer"]]
        try await call(.create, input, approve: false)
        XCTAssertEqual(try fixture.issueActions("create"), 0)
        try fixture.phase("create-lost")
        let created = try await call(.create, input)
        let url = try XCTUnwrap(created["url"] as? String)
        XCTAssertEqual(url, "https://github.com/fixture/workspace/issues/80")
        XCTAssertEqual(try fixture.issueActions("create"), 1)

        let target: [String: Any] = ["url": url]
        let details = try await call(.read, target)
        XCTAssertEqual(details["body"] as? String, "Steps and result")
        XCTAssertEqual(details["assignees"] as? [String], ["developer"])
        XCTAssertEqual((details["states"] as? [[String: Any]])?.compactMap { $0["name"] as? String },
                       ["Open", "Completed", "Not planned", "Duplicate"])
        let targetThread = target.merging(["threadId": fixture.other.uuidString]) { original, _ in original }
        let linked = try await call(.link, targetThread)
        XCTAssertEqual(linked["alreadyLinked"] as? Bool, false)
        let repeated = try await call(.link, targetThread)
        XCTAssertEqual(repeated["alreadyLinked"] as? Bool, true)
        let threadIssues = try await call(.listLinks, ["threadId": fixture.other.uuidString])
        let links = try XCTUnwrap(threadIssues["issues"] as? [[String: Any]])
        XCTAssertEqual(links.first?["source"] as? String, "agent")
        XCTAssertEqual(links.first?["url"] as? String, url)
        XCTAssertTrue(model.conversation?.issueLinks.isEmpty == true)

        try fixture.phase("commit-unreadable")
        try await call(.comment, ["key": "#80", "body": "Verified in the fixture"])
        let commented = try await call(.read, target)
        XCTAssertEqual((commented["comments"] as? [[String: Any]])?.last?["body"] as? String, "Verified in the fixture")
        try fixture.phase("triage")
        try await call(.state, ["url": url, "state": "Not planned"])
        let closed = try await call(.read, target)
        XCTAssertEqual((closed["state"] as? [String: Any])?["closeReason"] as? String, "not-planned")
        try await call(.state, ["url": url, "state": "Open"])
        let reopened = try await call(.read, target)
        XCTAssertEqual((reopened["state"] as? [String: Any])?["category"] as? String, "open")
        let unlinked = try await call(.unlink, targetThread)
        XCTAssertEqual(unlinked["wasLinked"] as? Bool, true)
        let removed = try await call(.listLinks, ["threadId": fixture.other.uuidString])
        XCTAssertEqual((removed["issues"] as? [[String: Any]])?.count, 0)
    }

    func testIssueWriterUsesTheProviderOverrideInItsOwnProject() async throws {
        let fixture = try PullRequestAgentFixture(permission: .auto)
        defer { fixture.close() }
        fixture.usesIssueCLI = true
        do {
            let store = try WorkspaceStore(root: fixture.root)
            var initial = try store.load()
            initial.providers = [Provider.local.rawValue: .init(toolPermission: .fullAccess)]
            initial.projects[0].setPermissionOverride(nil, for: .local)
            try store.save(initial)
        }

        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        let turn = try worker.start(in: model)
        let id = try worker.invokeGitHub(IssueTool.create.rawValue, arguments: ["title": "Create without asking"],
                                          thread: fixture.owner, prompt: turn)
        try await until { worker.result(id) != nil || model.pendingToolApproval != nil }
        XCTAssertNil(model.pendingToolApproval)
        XCTAssertNotNil(worker.result(id))
        XCTAssertNil(worker.result(id)?.error)
        XCTAssertEqual(try fixture.issueActions("create"), 1)
    }

    func testIssueWriterHonorsTheReceivingProjectsProviderOverride() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        fixture.usesIssueCLI = true
        let receivingID = UUID()
        do {
            let store = try WorkspaceStore(root: fixture.root)
            var initial = try store.load()
            var receiving = Project(id: receivingID, path: initial.projects[0].path, title: "Receiving")
            receiving.setPermissionOverride(.supervised, for: .local)
            initial.projects.append(receiving)
            try store.save(initial)
        }

        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        XCTAssertEqual(worker.open?.toolPermission, .fullAccess)
        let turn = try worker.start(in: model)
        let id = try worker.invokeGitHub(IssueTool.create.rawValue,
            arguments: ["title": "Needs approval in receiving project", "projectId": receivingID.uuidString],
            thread: fixture.owner, prompt: turn)
        try await until { model.pendingToolApproval?.requestID == id.uuidString || worker.result(id) != nil }
        XCTAssertEqual(model.pendingToolApproval?.requestID, id.uuidString)
        model.respond(to: id.uuidString, with: .decline)
        try await until { worker.result(id) != nil }
        XCTAssertNotNil(worker.result(id)?.error)
        XCTAssertEqual(try fixture.issueActions("create"), 0)
    }

    func testDelegatedIssueWriterRespectsItsOwnPermissionInAFullAccessProject() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        fixture.usesIssueCLI = true
        do {
            let store = try WorkspaceStore(root: fixture.root)
            var initial = try store.load()
            initial.projects[0].conversations[0].delegatedPermission = .supervised
            try store.save(initial)
        }

        let model = fixture.open()
        let worker = try XCTUnwrap(fixture.workers.last)
        let turn = try worker.start(in: model)
        let id = try worker.invokeGitHub(IssueTool.create.rawValue, arguments: ["title": "Needs approval"],
                                          thread: fixture.owner, prompt: turn)
        try await until { model.pendingToolApproval?.requestID == id.uuidString }
        model.respond(to: id.uuidString, with: .decline)
        try await until { worker.result(id) != nil }
        XCTAssertNotNil(worker.result(id)?.error)
        XCTAssertEqual(try fixture.issueActions("create"), 0)
    }

    func testIdenticalIssueCreationWithNoAcknowledgementDoesNotPostAgainAfterRestart() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        fixture.usesIssueCLI = true
        try fixture.phase("create-unconfirmed")
        for _ in 0..<2 {
            let model = fixture.open()
            let worker = try XCTUnwrap(fixture.workers.last)
            let turn = try worker.start(in: model)
            let id = try worker.invokeGitHub(IssueTool.create.rawValue, arguments: ["title": "Unconfirmed"],
                                            thread: fixture.owner, prompt: turn)
            try await until { worker.result(id) != nil }
            XCTAssertTrue(try XCTUnwrap(worker.result(id)?.error).contains("has not confirmed issue creation"))
            XCTAssertTrue(model.terminate())
        }
        XCTAssertEqual(try fixture.issueActions("create"), 1)
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The PR tool did not respond.")
    }
}

@MainActor
private final class PullRequestAgentFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let owner = UUID()
    let other = UUID()
    private let project = UUID()
    private let key = UUID().uuidString
    var workers: [PullRequestAgentWorker] = []
    var usesIssueCLI = false
    private weak var model: WorkspaceModel?
    private var checkout: URL { root.appendingPathComponent("checkout", isDirectory: true) }

    init(permission: ToolPermission = .supervised) throws {
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = checkout
        process.arguments = ["init", "--quiet"]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw WorkspaceError("Fixture init failed.") }
        let config = checkout.appendingPathComponent(".git/config")
        let text = try String(contentsOf: config, encoding: .utf8)
        try (text + "\n[remote \"origin\"]\n\turl = https://github.com/fixture/workspace.git\n")
            .write(to: config, atomically: true, encoding: .utf8)
        try phase("initial")
        try Data("""
        {
          "projects": [{
            "id": "\(project)", "path": "\(checkout.path)", "title": "Fixture",
            "permission": "\(permission.rawValue)", "allowEdits": false,
            "selectedConversation": "\(owner)", "conversations": [
              {"id": "\(owner)", "title": "Owns watch", "archived": false},
              {"id": "\(other)", "title": "Other thread", "archived": false}
            ]
          }],
          "selectedProject": "\(project)",
          "model": {"provider": "local", "model": "fixture", "endpoint": "http://127.0.0.1:12345/v1", "contextWindow": 8192, "localTools": true}
        }
        """.utf8).write(to: root.appendingPathComponent("workspace.json"))
    }

    var writes: String? { try? String(contentsOf: root.appendingPathComponent("writes"), encoding: .utf8) }
    var pullRequestReadCount: Int {
        (try? String(contentsOf: root.appendingPathComponent("reads"), encoding: .utf8))?.split(separator: "\n").count ?? 0
    }
    var stackReadCount: Int {
        (try? String(contentsOf: root.appendingPathComponent("stack-reads"), encoding: .utf8))?.split(separator: "\n").count ?? 0
    }

    let head = String(repeating: "a", count: 40)
    let url = "https://github.com/fixture/workspace/pull/42"

    func git(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = checkout
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw WorkspaceError("Fixture Git command failed.") }
    }

    private func json(_ object: Any, to file: String) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: root.appendingPathComponent(file))
    }

    var watchRegistrationAttempted: Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent("watch-attempted").path)
    }

    func blockWatchRegistration() throws {
        try Data().write(to: root.appendingPathComponent("watch-blocked"))
    }

    func unblockWatchRegistration() throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent("watch-blocked"))
    }

    func stack(lowerHead: String) throws {
        let layers = [(41, lowerHead), (42, head)].map { number, head in
            ["number": number, "state": "open", "draft": false, "title": "Layer \(number)",
             "head": ["ref": "branch-\(number)", "sha": head]] as [String: Any]
        }
        let stack: [String: Any] = ["number": 7, "id": 123, "base": "main", "pull_requests": layers]
        try json([stack], to: "stacks.json")
        try json(stack, to: "stack.json")
        let access: [String: Any] = [
            "id": "fixture-pr", "number": 42, "headRefOid": head, "state": "OPEN",
            "isDraft": false, "mergeStateStatus": "CLEAN",
        ]
        try json(["data": ["repository": ["nameWithOwner": "fixture/workspace", "viewerPermission": "WRITE",
                                         "squashMergeAllowed": true, "rebaseMergeAllowed": false, "mergeCommitAllowed": false,
                                         "autoMergeAllowed": true, "pullRequest": access]]], to: "stack-access.json")
    }

    func installList() throws {
        for (number, after) in [(42, "page-two"), (43, nil)] {
            let row: [String: Any] = ["number": number, "title": "Fixture", "repository": ["nameWithOwner": "fixture/workspace"],
                                       "author": ["login": "owner"], "isDraft": false, "state": "OPEN", "mergeable": "MERGEABLE",
                                       "headRefName": "topic", "baseRefName": "main", "createdAt": "2026-01-01T00:00:00Z",
                                       "updatedAt": "2026-01-01T00:00:00Z", "additions": 1, "deletions": 0]
            let items: [String: Any] = ["pageInfo": ["hasNextPage": after != nil, "endCursor": after as Any? ?? NSNull()],
                                        "nodes": [row]]
            try json(["data": ["viewer": ["login": "owner"], "items": items]], to: "list-\(number).json")
        }
    }

    func installActivitySubject(canResolve: Bool) throws {
        let target = ["id": "fixture-pr", "number": 42, "url": url, "headRefOid": head,
                      "viewerDidAuthor": false, "locked": false, "state": "OPEN"] as [String: Any]
        let subject = ["id": "open-thread", "__typename": "PullRequestReviewThread", "parent": ["id": "fixture-pr"],
                       "isResolved": false, "viewerCanReply": true, "viewerCanResolve": canResolve] as [String: Any]
        try json(["data": ["viewer": ["id": "viewer"], "node": subject, "repository": [
            "viewerPermission": "WRITE", "isArchived": false, "pullRequest": target,
        ]]], to: "activity-Subject.json")
    }

    func installActivity() throws {
        func page(_ nodes: [[String: Any]], next: String? = nil) -> [String: Any] {
            ["nodes": nodes, "pageInfo": ["hasNextPage": next != nil, "endCursor": next as Any? ?? NSNull()]]
        }
        func comment(_ id: String, day: Int, kind: String = "IssueComment") -> [String: Any] {
            ["id": id, "__typename": kind, "author": ["login": "reviewer", "__typename": "User"], "body": id,
             "createdAt": "2026-01-0\(day)T00:00:00Z", "url": url + "#\(id)",
             "viewerCanUpdate": false, "viewerCanReact": false, "isMinimized": false]
        }
        func thread(_ id: String, comment: [String: Any], resolved: Bool) -> [String: Any] {
            ["id": id, "path": "Example.swift", "line": 1, "isResolved": resolved, "isOutdated": false,
             "viewerCanReply": false, "viewerCanResolve": false, "viewerCanUnresolve": false, "comments": page([comment])]
        }
        func response(_ operation: String, _ fields: [String: Any]) throws {
            let target: [String: Any] = ["id": "fixture-pr", "number": 42, "url": url, "headRefOid": head,
                                         "viewerDidAuthor": false, "locked": false, "state": "OPEN"]
            try json(["data": ["viewer": ["id": "viewer"], "repository": ["viewerPermission": "WRITE", "isArchived": false,
                "pullRequest": target.merging(fields) { _, replacement in replacement }]]], to: "activity-\(operation).json")
        }
        try response("Target", [:])
        try response("Timeline", ["timelineItems": page([comment("first", day: 2)], next: "second")])
        try response("Timeline-second", ["timelineItems": page([comment("page-two", day: 1)])])
        try response("Threads", ["reviewThreads": page([
            thread("open-thread", comment: comment("open-comment", day: 3, kind: "PullRequestReviewComment"), resolved: false),
            thread("resolved-thread", comment: comment("resolved-comment", day: 4, kind: "PullRequestReviewComment"), resolved: true),
        ])])
    }

    func phase(_ value: String) throws {
        try value.write(to: root.appendingPathComponent("phase"), atomically: true, encoding: .utf8)
    }

    func watchSignalResponses(approvalPending: Bool?, queueRemoved: Bool?) throws {
        if let approvalPending {
            let run: [String: Any] = [
                "id": 123, "name": "CI", "status": "completed", "conclusion": "action_required", "head_sha": head,
                "head_branch": "branch", "head_repository": ["full_name": "contributor/workspace"], "pull_requests": []
            ]
            let runs = approvalPending ? [run] : []
            try json(["total_count": runs.count, "workflow_runs": runs], to: "watch-runs.json")
        } else {
            try FileManager.default.removeItem(at: root.appendingPathComponent("watch-runs.json"))
        }
        if let queueRemoved {
            let event = ["id": "removed", "createdAt": "2026-01-01T00:00:00Z", "reason": "  Queue checks failed  "]
            let timeline = ["nodes": queueRemoved ? [event] : []]
            try json(["data": ["repository": ["pullRequest": ["state": "OPEN", "timelineItems": timeline]]]], to: "watch-queue.json")
        } else {
            try FileManager.default.removeItem(at: root.appendingPathComponent("watch-queue.json"))
        }
    }

    func issueActions(_ kind: String) throws -> Int {
        let log = root.appendingPathComponent("issue-requests.jsonl")
        guard FileManager.default.fileExists(atPath: log.path) else { return 0 }
        return try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
            .filter { $0.contains("\"kind\": \"\(kind)\"") }.count
    }

    func open(connect: Bool = true) -> WorkspaceModel {
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let mock = base.appendingPathComponent("scripts/fixtures/\(usesIssueCLI ? "github-issue" : "github-pr-tools")", isDirectory: true)
        let root = self.root
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.pr.fixture",
                                   credentialExists: { _ in true }, readCredential: { _ in self.key },
                                   makeProcess: { _, _ in
            let worker = PullRequestAgentWorker()
            self.workers.append(worker)
            return worker
        }, makeGitHubReader: {
            GitHubReader(directory: $0, environment: ["PATH": mock.path + ":/usr/bin:/bin", "HOME": root.path,
                                                     "PR_FIXTURE_DIR": root.path, "PI_GH_ISSUE_DIR": root.path,
                                                     "PI_GH_FIXTURE_STATE": root.appendingPathComponent("phase").path])
        })
        self.model = model
        if connect {
            model.connect()
            workers.last?.emit(.ready([]))
        }
        return model
    }

    func savedOwner(_ model: WorkspaceModel) -> Conversation? {
        model.workspace.projects.first?.conversations.first { $0.id == owner }
    }

    func close() {
        _ = model?.terminate()
        model = nil
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private final class PullRequestAgentWorker: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private var commands: [any Encodable] = []
    var guideRequests: [GeneratePullRequestGuide] { commands.compactMap { $0 as? GeneratePullRequestGuide } }
    var prompts: [SendPrompt] { commands.compactMap { $0 as? SendPrompt } }
    var open: OpenConversation? { commands.compactMap { $0 as? OpenConversation }.first }

    func send(_ command: any Encodable) throws { commands.append(command) }
    func close() { onEvent = nil; onClose = nil }
    func emit(_ event: PiEvent) { onEvent?(event) }

    func emitJSON(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        emit(try JSONDecoder().decode(PiEvent.self, from: data))
    }

    func start(in model: WorkspaceModel) throws -> SendPrompt {
        model.draft = "Work on the PR"
        model.send()
        return try XCTUnwrap(prompts.last)
    }

    func invoke(_ tool: PullRequestTool, arguments: [String: Any], thread: UUID, prompt: SendPrompt) throws -> UUID {
        try invokeGitHub(tool.rawValue, arguments: arguments, thread: thread, prompt: prompt)
    }

    func invokeGitHub(_ name: String, arguments: [String: Any], thread: UUID, prompt: SendPrompt) throws -> UUID {
        let id = UUID()
        let data = try JSONSerialization.data(withJSONObject: arguments)
        try emitJSON(["type": "pullRequestTool", "name": name, "requestID": id.uuidString,
                      "threadID": thread.uuidString, "turnID": prompt.turnID.uuidString,
                      "argumentsJSON": String(decoding: data, as: UTF8.self)])
        return id
    }

    func value(_ id: UUID) throws -> [String: Any] {
        let result = try XCTUnwrap(result(id))
        let json = try XCTUnwrap(result.resultJSON, result.error ?? "Missing result")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    func result(_ id: UUID) -> PullRequestToolResult? {
        commands.compactMap { $0 as? PullRequestToolResult }.first { $0.requestID == id }
    }
}
