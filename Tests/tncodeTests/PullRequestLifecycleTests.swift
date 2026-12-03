import Foundation
import XCTest
@testable import tncode

final class PullRequestLifecycleTests: XCTestCase {
    func testPrimaryControlFollowsRepositoryMethodAndPullRequestState() async throws {
        let fixture = try Fixture(self)
        typealias Control = PullRequestPrimaryControl
        let writable = try await fixture.snapshot()
        XCTAssertEqual(Control.resolve(writable, method: .squash, stack: .standalone, checksPendingOrFailing: false),
                       .action(.merge(.squash)))
        XCTAssertEqual(Control.action(.merge(.squash)).label, GitHubPullRequestAction.merge(.squash).label)
        XCTAssertNil(Control.resolve(writable, method: .merge, stack: .stack, checksPendingOrFailing: false))
        try fixture.pullRequest("mergeStateStatus", "BLOCKED")
        let blocked = try await fixture.snapshot()
        XCTAssertEqual(Control.resolve(blocked, method: .rebase, stack: .standalone, checksPendingOrFailing: true),
                       .action(.enableAutoMerge(.rebase)))
        XCTAssertFalse(blocked.actions.contains(.merge(.rebase)))
        XCTAssertEqual(Control.resolve(blocked, method: .rebase, stack: .checking, checksPendingOrFailing: false),
                       .action(.merge(.rebase)))
        try fixture.pullRequest("autoMergeRequest", ["mergeMethod": "REBASE"])
        let armed = try await fixture.snapshot()
        XCTAssertEqual(Control.resolve(armed, method: .merge, stack: .standalone, checksPendingOrFailing: false),
                       .autoMergeEnabled(.rebase))
        try fixture.pullRequest("autoMergeRequest", NSNull())
        try fixture.repository("viewerPermission", "READ")
        let readOnly = try await fixture.snapshot()
        XCTAssertNil(Control.resolve(readOnly, method: .merge, stack: .standalone, checksPendingOrFailing: true))
        try fixture.pullRequest("isDraft", true)
        let draft = try await fixture.snapshot()
        XCTAssertEqual(Control.resolve(draft, method: nil, stack: .standalone, checksPendingOrFailing: false), .action(.ready))
        try fixture.pullRequest("mergeable", "CONFLICTING")
        let conflict = try await fixture.snapshot()
        XCTAssertEqual(Control.resolve(conflict, method: nil, stack: .standalone, checksPendingOrFailing: false), .resolveConflicts)
        for (state, expected) in [("CLOSED", Control.closed), ("MERGED", .merged)] {
            try fixture.pullRequest("state", state)
            let finished = try await fixture.snapshot()
            XCTAssertEqual(Control.resolve(finished, method: nil, stack: .checking, checksPendingOrFailing: false), expected)
        }
    }

    func testInlineMergeRequiresTwoActivationsWithinThreeSeconds() {
        var confirmation = PullRequestInlineConfirmation()
        let start = ContinuousClock.now
        XCTAssertFalse(confirmation.activate(.action(.merge(.merge)), at: start))
        XCTAssertFalse(confirmation.activate(.action(.merge(.merge)), at: start + .seconds(3)))
        confirmation.cancel()
        XCTAssertFalse(confirmation.activate(.action(.merge(.merge)), at: start + .seconds(4)))
        XCTAssertTrue(confirmation.activate(.action(.merge(.merge)), at: start + .seconds(5)))
        XCTAssertNil(confirmation.deadline)
        XCTAssertFalse(confirmation.activate(.action(.merge(.merge)), at: start + .seconds(5)))
    }

    func testFirstActivationCannotSendAMergeOrEnableAutoMerge() async throws {
        for action in [GitHubPullRequestAction.merge(.squash), .enableAutoMerge(.rebase)] {
            let fixture = try Fixture(self)
            if case .enableAutoMerge = action { try fixture.pullRequest("mergeStateStatus", "BLOCKED") }
            let snapshot = try await fixture.snapshot()
            let operation = action == .merge(.squash) ? "mergePullRequest" : "enablePullRequestAutoMerge"
            var confirmation = PullRequestInlineConfirmation()
            for activation in 1...2 {
                if confirmation.activate(.action(action)) {
                    _ = try await fixture.reader.performPullRequestAction(action, on: snapshot)
                }
                XCTAssertEqual(try fixture.commands(operation).count, activation - 1)
            }
            XCTAssertEqual(try fixture.commands(operation).first?.fields["head"], Fixture.head)
        }
    }

    func testMergeStrategiesPinTheReviewedHead() async throws {
        for method in GitHubPullRequestMergeMethod.allCases {
            let fixture = try Fixture(self)
            let shown = try await fixture.snapshot()
            XCTAssertTrue(shown.actions.contains(.merge(method)))
            try await fixture.check(.merge(method), result: .merged, on: shown)
            let writes = try fixture.commands("mergePullRequest")
            XCTAssertEqual(writes.count, 1)
            XCTAssertEqual(writes.first?.fields["head"], Fixture.head)
            XCTAssertEqual(writes.first?.fields["method"], method.rawValue)
            XCTAssertTrue(writes.first?.fields["query"]?.contains("expectedHeadOid: $head") == true)
            let merged = try await fixture.snapshot()
            XCTAssertEqual(merged.pullRequest.state, "MERGED")
        }
    }

    func testPermissionMethodPolicyAndHeadAreRevalidatedBeforeWriting() async throws {
        let fixture = try Fixture(self)
        let shown = try await fixture.snapshot()
        try fixture.repository("viewerPermission", "READ")
        await fixture.reject(.merge(.merge), on: shown, with: .unavailable)
        try fixture.repository("viewerPermission", "WRITE")
        try fixture.repository("squashMergeAllowed", false)
        await fixture.reject(.merge(.squash), on: shown, with: .unavailable)

        do {
            _ = try await fixture.reader.performPullRequestAction(.merge(.merge), on: shown) {
                throw GitHubPullRequestActionError.unavailable
            }
            XCTFail("Expected the changed view policy to prevent the write")
        } catch {
            XCTAssertEqual(error as? GitHubPullRequestActionError, .unavailable)
        }

        try fixture.pullRequest("headRefOid", String(repeating: "2", count: 40))
        await fixture.reject(.merge(.merge), on: shown, with: .changed)
        XCTAssertTrue(try fixture.commands("mergePullRequest").isEmpty)
    }

    func testGitHubFailureAndMissingAcknowledgementAreReported() async throws {
        let fixture = try Fixture(self)
        let shown = try await fixture.snapshot()
        try fixture.configure("mutationError", "Head changed (HTTP 409)")
        do {
            _ = try await fixture.reader.performPullRequestAction(.merge(.merge), on: shown)
            XCTFail("Expected GitHub to reject the merge")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Head changed (HTTP 409)")
        }

        try fixture.configure("mutationError", NSNull())
        try fixture.configure("unconfirmed", true)
        await fixture.reject(.merge(.merge), on: shown, with: .unconfirmed)
        XCTAssertEqual(try fixture.commands("mergePullRequest").count, 2)
    }

    func testAutoMergeAndMergeQueueUsePinnedActions() async throws {
        let fixture = try Fixture(self)
        try fixture.pullRequest("mergeStateStatus", "BLOCKED")
        let shown = try await fixture.snapshot()
        XCTAssertFalse(shown.actions.contains(.merge(.squash)))
        try await fixture.check(.enableAutoMerge(.squash), result: .autoMergeEnabled, on: shown)
        let armed = try await fixture.snapshot()
        XCTAssertEqual(armed.pullRequest.autoMergeRequest?.mergeMethod, .squash)
        try fixture.repository("autoMergeAllowed", false)
        try await fixture.check(.disableAutoMerge, result: .saved, on: armed)
        let cancelled = try await fixture.snapshot()
        XCTAssertNil(cancelled.pullRequest.autoMergeRequest)
        try fixture.pullRequest("isMergeQueueEnabled", true)
        let queued = try await fixture.snapshot()
        XCTAssertFalse(queued.actions.contains(.merge(.merge)))
        try await fixture.check(.enqueue, result: .mergeQueued, on: queued)
        let enqueued = try await fixture.snapshot()
        XCTAssertFalse(enqueued.actions.contains(.enqueue))
        try await fixture.check(.dequeue, result: .mergeDequeued, on: enqueued)
        let dequeued = try await fixture.snapshot()
        XCTAssertFalse(dequeued.pullRequest.isInMergeQueue)
        let writes = try fixture.commands("enablePullRequestAutoMerge")
        XCTAssertEqual(writes.map { $0.fields["head"] }, [Fixture.head, Fixture.head])
        XCTAssertEqual(writes.map { $0.fields["method"] }, ["SQUASH", nil])
    }

    func testBranchUpdateUsesDistinctPinnedStrategiesAndSkipsCurrentBranch() async throws {
        for method in [GitHubPullRequestUpdateMethod.merge, .rebase] {
            let fixture = try Fixture(self)
            try fixture.configure("behindBy", 4)
            try await fixture.check(.updateBranch(method), result: .branchUpdateRequested)
            let writes = try fixture.commands("updatePullRequestBranch")
            XCTAssertEqual(writes.count, 1)
            XCTAssertEqual(writes.first?.fields["method"], method.rawValue)
            XCTAssertEqual(writes.first?.fields["head"], Fixture.head)
            XCTAssertTrue(writes.first?.fields["query"]?.contains("updateMethod: $method") == true)
            try await fixture.check(.updateBranch(method), result: .branchAlreadyCurrent)
            XCTAssertEqual(try fixture.commands("updatePullRequestBranch").count, 1)
        }
    }

    func testAuthorCanToggleDraftCloseReopenAndChangeForkAccess() async throws {
        let fixture = try Fixture(self)
        try fixture.repository("viewerPermission", "READ")
        try fixture.makeFork()
        try await fixture.check(.maintainerEdits(true), result: .saved)
        let allowed = try await fixture.snapshot()
        XCTAssertTrue(allowed.pullRequest.maintainerCanModify)
        try await fixture.check(.maintainerEdits(false), result: .saved)
        try await fixture.check(.draft, result: .saved)
        let draft = try await fixture.snapshot()
        XCTAssertTrue(draft.pullRequest.isDraft)
        XCTAssertFalse(draft.actions.contains(.merge(.merge)))
        try await fixture.check(.ready, result: .saved, on: draft)
        try await fixture.check(.close, result: .saved)
        let closed = try await fixture.snapshot()
        XCTAssertEqual(closed.pullRequest.state, "CLOSED")
        try await fixture.check(.reopen, result: .saved, on: closed)
        let reopened = try await fixture.snapshot()
        XCTAssertEqual(reopened.pullRequest.state, "OPEN")
        XCTAssertFalse(reopened.pullRequest.isDraft)
        XCTAssertFalse(reopened.pullRequest.maintainerCanModify)
    }

    func testDeleteOnlyRemovesAnUnchangedNonDefaultSourceRefAndRevertLinksNewPR() async throws {
        let fixture = try Fixture(self)
        try fixture.pullRequest("state", "MERGED")
        try fixture.makeFork()
        let observed = try await fixture.snapshot()
        try fixture.pullRequest("headRef", ["target": ["oid": String(repeating: "0", count: 40)]])
        await fixture.reject(.deleteBranch, on: observed, with: .changed)
        XCTAssertTrue(try fixture.commands("updateRefs").isEmpty)
        try fixture.pullRequest("headRef", ["target": ["oid": Fixture.head]])
        try fixture.pullRequest("headRepository", [
            "id": "R_fork", "nameWithOwner": "author/fork", "viewerPermission": "WRITE",
            "defaultBranchRef": ["name": "feature/pr"]
        ])
        await fixture.reject(.deleteBranch, on: observed, with: .unavailable)
        try fixture.makeFork()
        try await fixture.check(.deleteBranch, result: .branchDeleted, on: observed)
        let writes = try fixture.commands("updateRefs")
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.fields["repository"], "R_fork")
        XCTAssertEqual(writes.first?.fields["ref"], "refs/heads/feature/pr")
        XCTAssertEqual(writes.first?.fields["head"], Fixture.head)
        XCTAssertTrue(writes.first?.fields["query"]?.contains("beforeOid: $head") == true)
        let reverted = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/work/pull/43"))
        try await fixture.check(.revert, result: .reverted(reverted))
    }

    func testWorkflowApprovalsMatchTheForkAndRejectAmbiguousHeads() async throws {
        let fixture = try Fixture(self)
        try fixture.makeFork()
        try fixture.configure("workflowRuns", [
            fixture.workflow(11), fixture.workflow(12, numbers: [42]),
            fixture.workflow(13, source: "other/fork"), fixture.workflow(14, numbers: [47]),
        ])
        let snapshot = try await fixture.snapshot()
        try fixture.configure("ambiguousWorkflows", true)
        do {
            _ = try await fixture.reader.pullRequestWorkflowRunsAwaitingApproval(on: snapshot)
            XCTFail("Expected ambiguous fork head to be rejected")
        } catch {
            XCTAssertEqual(error as? GitHubPullRequestActionError, .unsafeWorkflowMatch)
        }
        try fixture.configure("ambiguousWorkflows", false)
        let runs = try await fixture.reader.pullRequestWorkflowRunsAwaitingApproval(on: snapshot)
        XCTAssertEqual(runs.map(\.id), [11, 12])
        try await fixture.check(.approveWorkflows, result: .workflowsApproved(2), on: snapshot, runs: runs.map(\.id))
        let remaining = try await fixture.reader.pullRequestWorkflowRunsAwaitingApproval(on: snapshot)
        XCTAssertEqual(remaining.map(\.id), [])
        XCTAssertEqual(try fixture.commands("workflowApprove:11").count, 1)
        XCTAssertEqual(try fixture.commands("workflowApprove:12").count, 1)
        XCTAssertTrue(try fixture.commands("workflowApprove:14").isEmpty)
    }

    func testWorkflowApprovalStopsAfterHeadMovesDuringBatch() async throws {
        let fixture = try Fixture(self)
        try fixture.makeFork()
        try fixture.configure("workflowRuns", [fixture.workflow(11), fixture.workflow(12)])
        try fixture.configure("workflowHeadAfterApproval", String(repeating: "8", count: 40))
        let snapshot = try await fixture.snapshot()
        await fixture.reject(
            .approveWorkflows, on: snapshot,
            with: .workflowApprovalInterrupted(1, GitHubPullRequestActionError.changed.localizedDescription),
            runs: [11, 12]
        )
        XCTAssertEqual(try fixture.commands("workflowApprove:11").count, 1)
        XCTAssertTrue(try fixture.commands("workflowApprove:12").isEmpty)
    }

    func testConcurrentWritesForSamePullRequestAreRejected() async throws {
        let fixture = try Fixture(self)
        let shown = try await fixture.snapshot()
        try fixture.configure("holdWrite", true)
        let first = Task { try await fixture.reader.performPullRequestAction(.merge(.merge), on: shown) }
        defer { first.cancel() }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: fixture.file.path + ".started") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.file.path + ".started"))
        await fixture.reject(.merge(.merge), on: shown, with: .inProgress)
        try Data().write(to: fixture.file.appendingPathExtension("release"))
        let result = try await first.value
        XCTAssertEqual(result, .merged)
        XCTAssertEqual(try fixture.commands("mergePullRequest").count, 1)
    }

    func testMergePreferenceUsesCurrentThenRepositoryThenGlobalThenAllowedFallback() {
        typealias Method = GitHubPullRequestMergeMethod
        XCTAssertEqual(Method.preferred(from: [.merge, .squash, .rebase],
                                        current: .rebase, repositoryDefault: .squash, lastSelected: .merge), .rebase)
        XCTAssertEqual(Method.preferred(from: [.merge, .squash],
                                        current: .rebase, repositoryDefault: .squash, lastSelected: .merge), .squash)
        XCTAssertEqual(Method.preferred(from: [.merge, .rebase],
                                        current: nil, repositoryDefault: .squash, lastSelected: .rebase), .rebase)
        XCTAssertEqual(Method.preferred(from: [.squash],
                                        current: nil, repositoryDefault: nil, lastSelected: .merge), .squash)
        XCTAssertNil(Method.preferred(from: [], current: .rebase, repositoryDefault: .merge, lastSelected: .squash))
    }

    struct Fixture {
        static let head = String(repeating: "1", count: 40)
        let directory: URL
        let file: URL
        let reader: GitHubReader
        let reference: GitHubPullRequestReference

        init(_ test: XCTestCase) throws {
            reference = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/work/pull/42"))
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("pr-lifecycle-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            test.addTeardownBlock { [directory] in try FileManager.default.removeItem(at: directory) }
            file = directory.appendingPathComponent("fixture.json")
            let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("scripts/fixtures/github-pr-lifecycle")
            let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
            reader = GitHubReader(directory: directory.path, environment: [
                "PATH": "\(fixture.path):\(path)", "GH_LIFECYCLE_FIXTURE": file.path
            ])
            try save(["behindBy": 0, "repository": [
                "viewerPermission": "WRITE", "mergeCommitAllowed": true, "squashMergeAllowed": true,
                "rebaseMergeAllowed": true, "autoMergeAllowed": true, "pullRequest": [
                    "id": "PR_action", "url": reference.url.absoluteString, "state": "OPEN", "isDraft": false,
                    "headRefOid": Self.head, "headRefName": "feature/pr", "baseRefName": "main",
                    "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "isMergeQueueEnabled": false,
                    "isInMergeQueue": false, "viewerCanClose": true, "viewerCanReopen": true,
                    "viewerCanUpdate": true, "viewerCanUpdateBranch": true, "viewerDidAuthor": false,
                    "isCrossRepository": false, "maintainerCanModify": false,
                    "headRef": ["target": ["oid": Self.head]],
                    "headRepository": [
                        "id": "R_work", "nameWithOwner": "fixture/work", "viewerPermission": "WRITE",
                        "defaultBranchRef": ["name": "main"],
                    ],
                    "headRepositoryOwner": ["login": "fixture", "__typename": "User"],
                ],
            ]])
        }

        func makeFork() throws {
            try pullRequest("viewerDidAuthor", true)
            try pullRequest("isCrossRepository", true)
            try pullRequest("headRepository", [
                "id": "R_fork", "nameWithOwner": "author/fork", "viewerPermission": "WRITE",
                "defaultBranchRef": ["name": "main"]
            ])
            try pullRequest("headRepositoryOwner", ["login": "author", "__typename": "User"])
        }

        func workflow(_ id: Int, source: String = "author/fork", numbers: [Int] = []) -> [String: Any] {
            [
                "id": id, "name": "CI \(id)", "status": "completed", "conclusion": "action_required",
                "head_sha": Self.head, "head_branch": "feature/pr", "head_repository": ["full_name": source],
                "pull_requests": numbers.map { ["number": $0] },
            ]
        }

        func snapshot() async throws -> GitHubPullRequestLifecycle {
            try await reader.pullRequestLifecycle(for: reference)
        }

        func check(
            _ action: GitHubPullRequestAction, result: GitHubPullRequestActionResult,
            on observed: GitHubPullRequestLifecycle? = nil, runs: [Int] = [], file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let shown: GitHubPullRequestLifecycle
            if let observed { shown = observed } else { shown = try await snapshot() }
            let actual = try await reader.performPullRequestAction(action, on: shown, workflowRunIDs: runs)
            XCTAssertEqual(actual, result, file: file, line: line)
        }

        func reject(
            _ action: GitHubPullRequestAction, on observed: GitHubPullRequestLifecycle,
            with expected: GitHubPullRequestActionError, runs: [Int] = [], file: StaticString = #filePath,
            line: UInt = #line
        ) async {
            do {
                let result = try await reader.performPullRequestAction(action, on: observed, workflowRunIDs: runs)
                XCTFail("Expected rejection, got \(result)", file: file, line: line)
            } catch {
                XCTAssertEqual(error as? GitHubPullRequestActionError, expected, file: file, line: line)
            }
        }

        struct Command: Decodable {
            let operation: String
            let fields: [String: String]
        }

        func commands(_ matching: String) throws -> [Command] {
            let log = try String(contentsOf: file.appendingPathExtension("log"), encoding: .utf8)
            return try log.split(separator: "\n").map {
                try JSONDecoder().decode(Command.self, from: Data($0.utf8))
            }.filter { $0.operation == matching }
        }

        func configure(_ key: String, _ value: Any) throws {
            var data = try read()
            data[key] = value
            try save(data)
        }

        func repository(_ key: String, _ value: Any) throws {
            var data = try read()
            var repository = try XCTUnwrap(data["repository"] as? [String: Any])
            repository[key] = value
            data["repository"] = repository
            try save(data)
        }

        func pullRequest(_ key: String, _ value: Any) throws {
            var data = try read()
            var repository = try XCTUnwrap(data["repository"] as? [String: Any])
            var pr = try XCTUnwrap(repository["pullRequest"] as? [String: Any])
            pr[key] = value
            repository["pullRequest"] = pr
            data["repository"] = repository
            try save(data)
        }

        private func save(_ data: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: data).write(to: file)
        }

        private func read() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        }
    }
}
