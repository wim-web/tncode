import Foundation
import XCTest
@testable import tncode

final class PullRequestStateTests: XCTestCase {
    func testPartialGraphQLReadsKeepDataOnlyForExpectedFieldErrors() throws {
        func response(_ errors: [[String: Any]]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["data": ["repository": ["name": "example"]], "errors": errors])
        }
        let hiddenReviewer: [String: Any] = ["type": "FORBIDDEN",
            "path": ["repository", "items", "nodes", 2, "reviewRequests", "nodes", 0, "requestedReviewer"] as [Any]]
        let missingRef: [String: Any] = ["type": "NOT_FOUND", "path": ["repository", "pullRequest", "baseRef", "compare"]]
        let deniedPR: [String: Any] = ["type": "FORBIDDEN", "path": ["repository", "pullRequest"]]
        XCTAssertNotNil(GitHubPartialRead.requestedReviewer.responseData(try response([hiddenReviewer])))
        XCTAssertNotNil(GitHubPartialRead.baseComparison.responseData(try response([missingRef])))
        XCTAssertNil(GitHubPartialRead.requestedReviewer.responseData(try response([hiddenReviewer, deniedPR])))
        XCTAssertNil(GitHubPartialRead.baseComparison.responseData(try response([deniedPR])))
    }

    func testChecksWatchWaitsForRunningJobsAndBoundsEmptyHeads() throws {
        let reference = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/repo/pull/7"))
        let start = Date(timeIntervalSince1970: 10_000)
        func snapshot(_ states: [String], head: String = "one") throws -> PullRequestWatchSnapshot {
            let checks = try states.enumerated().map { index, status in
                let data = try JSONSerialization.data(withJSONObject: ["name": "job-\(index)", "status": status])
                return try JSONDecoder().decode(GitHubCheck.self, from: data)
            }
            return .init(details: .init(pullRequest: .init(number: 7, title: "PR", state: "OPEN", isDraft: false, author: nil),
                                        reference: reference, headRef: "branch", headOID: head, baseRef: "main",
                                        body: "", checks: checks), feedback: [], workflowApprovals: [], mergeQueue: nil)
        }
        let empty = try snapshot([])
        let watching = PullRequestWatchCursor(empty, now: start)
        XCTAssertTrue(watching.isWaitingForChecks(at: start.addingTimeInterval(899)))
        let expired = watching.advance(empty, reference: reference, now: start.addingTimeInterval(901))
        XCTAssertFalse(expired.cursor.isWaitingForChecks(at: start.addingTimeInterval(901)))
        XCTAssertNotNil(expired.wake)
        XCTAssertNil(expired.cursor.advance(empty, reference: reference, now: start.addingTimeInterval(960)).wake)
        let pushed = expired.cursor.advance(try snapshot([], head: "two"), reference: reference, now: start.addingTimeInterval(960))
        XCTAssertTrue(pushed.cursor.isWaitingForChecks(at: start.addingTimeInterval(960)))
        let running = PullRequestWatchCursor(try snapshot(["FAILURE", "IN_PROGRESS"]), now: start)
        XCTAssertTrue(running.isWaitingForChecks(at: start))
        let finished = running.advance(try snapshot(["FAILURE", "SUCCESS"]), reference: reference, now: start)
        XCTAssertFalse(finished.cursor.isWaitingForChecks(at: start))
        XCTAssertNotNil(finished.wake)
    }

    func testWatchReportsApprovalOncePerHeadAndHoldsUntilTheRunFinishes() throws {
        let reference = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/repo/pull/7"))
        let runURL = reference.repository.cliName + "/actions/runs/123"
        let start = Date(timeIntervalSince1970: 10_000)
        func check(_ name: String, _ status: String, url: String) throws -> GitHubCheck {
            let data = try JSONSerialization.data(withJSONObject: ["name": name, "status": status, "detailsUrl": "https://\(url)"])
            return try JSONDecoder().decode(GitHubCheck.self, from: data)
        }
        let green = try check("lint", "SUCCESS", url: "ci.example/test")
        let approval = try check("CI", "ACTION_REQUIRED", url: runURL)
        let job = try check("build", "SUCCESS", url: runURL + "/job/4")
        let otherJob = try check("test", "IN_PROGRESS", url: reference.repository.cliName + "/actions/runs/124/job/5")
        func snapshot(_ checks: [GitHubCheck], head: String = "one", workflowRead: Bool = true) -> PullRequestWatchSnapshot {
            .init(details: .init(pullRequest: .init(number: 7, title: "PR", state: "OPEN", isDraft: false, author: nil),
                                 reference: reference, headRef: "branch", headOID: head, baseRef: "main",
                                 body: "", checks: checks),
                  feedback: [], workflowApprovals: workflowRead ? [] : nil, mergeQueue: nil)
        }
        let gated = snapshot([green, approval])
        let alreadyGated = PullRequestWatchCursor(gated, now: start)
        XCTAssertNil(alreadyGated.advance(gated, reference: reference).wake)

        let initial = PullRequestWatchCursor(snapshot([green]), now: start)
        let waiting = initial.advance(gated, reference: reference)
        XCTAssertEqual(waiting.wake?.changes, ["Checks are waiting for approval or action from a maintainer."])
        XCTAssertFalse(waiting.cursor.isWaitingForChecks(at: start))
        let restored = try JSONDecoder().decode(PullRequestWatchCursor.self, from: JSONEncoder().encode(waiting.cursor))

        let unavailable = restored.advance(snapshot([green], workflowRead: false), reference: reference)
        XCTAssertNil(unavailable.wake)
        let omitted = unavailable.cursor.advance(snapshot([green]), reference: reference)
        XCTAssertNil(omitted.wake)
        XCTAssertNil(omitted.cursor.advance(gated, reference: reference).wake)
        let running = omitted.cursor.advance(snapshot([green, job, otherJob]), reference: reference)
        XCTAssertNil(running.wake)
        let completed = running.cursor.advance(snapshot([green, job]), reference: reference)
        XCTAssertEqual(completed.wake?.changes, ["The pull request checks passed."])
        XCTAssertNil(completed.cursor.advance(gated, reference: reference).wake)
        XCTAssertEqual(completed.cursor.advance(snapshot([green, approval], head: "two"), reference: reference).wake?.changes,
                       waiting.wake?.changes)
    }

    func testWatchBaselinesQueueHistoryAndRetainsEventIDAcrossMissingReads() throws {
        let reference = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/repo/pull/7"))
        let start = Date(timeIntervalSince1970: 10_000.5)
        let details = GitHubPullRequestDetails(
            pullRequest: .init(number: 7, title: "PR", state: "OPEN", isDraft: false, author: nil),
            reference: reference, headRef: "branch", headOID: "one", baseRef: "main", body: "", checks: []
        )
        func snapshot(_ queue: PullRequestWatchSnapshot.MergeQueue?) -> PullRequestWatchSnapshot {
            .init(details: details, feedback: [], workflowApprovals: [], mergeQueue: queue)
        }
        func removal(_ id: String, at seconds: TimeInterval, reason: String?) -> PullRequestWatchSnapshot {
            snapshot(.init(removal: .init(id: id, date: Date(timeIntervalSince1970: seconds), reason: reason)))
        }
        let initial = PullRequestWatchCursor(snapshot(nil), now: start)
        let old = initial.advance(removal("old", at: 9_999, reason: "CI failed"), reference: reference, now: start)
        XCTAssertNil(old.wake)
        let first = removal("first", at: 10_000, reason: "CI failed")
        let expected = ["The pull request was removed from the merge queue without merging: CI failed."]
        XCTAssertEqual(initial.advance(first, reference: reference, now: start).wake?.changes, expected)
        let dropped = old.cursor.advance(first, reference: reference, now: start)
        XCTAssertEqual(dropped.wake?.changes, expected)
        let unknown = dropped.cursor.advance(snapshot(nil), reference: reference, now: start)
        let empty = unknown.cursor.advance(snapshot(.init(removal: nil)), reference: reference, now: start)
        let restored = try JSONDecoder().decode(PullRequestWatchCursor.self, from: JSONEncoder().encode(empty.cursor))
        XCTAssertNil(restored.advance(first, reference: reference, now: start).wake)
        let second = restored.advance(removal("second", at: 9_999, reason: nil), reference: reference, now: start)
        XCTAssertEqual(second.wake?.changes, ["The pull request was removed from the merge queue without merging."])
        XCTAssertNil(second.cursor.advance(removal("landed", at: 10_002, reason: "merged"), reference: reference, now: start).wake)

        let legacyData = Data("""
        {"head":"one","checks":"none","failureIDs":[],"conflicting":false,"feedbackIDs":[]}
        """.utf8)
        let legacy = try JSONDecoder().decode(PullRequestWatchCursor.self, from: legacyData)
        let baseline = legacy.advance(first, reference: reference, now: start)
        XCTAssertNil(baseline.wake)
        XCTAssertNotNil(baseline.cursor.advance(removal("second", at: 10_001, reason: nil),
                                                reference: reference, now: start).wake)
    }

    func testWatchReactsToEachChangeAsTheSettingsSay() throws {
        let reference = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/repo/pull/7"))
        let start = Date(timeIntervalSince1970: 10_000)
        func snapshot(_ states: [String] = ["SUCCESS"], head: String = "one", state: String = "OPEN",
                      mergeability: String = "MERGEABLE", feedback: [String] = []) throws -> PullRequestWatchSnapshot {
            let checks = try states.enumerated().map { index, status in
                let data = try JSONSerialization.data(withJSONObject: ["name": "job-\(index)", "status": status])
                return try JSONDecoder().decode(GitHubCheck.self, from: data)
            }
            return .init(details: .init(pullRequest: .init(number: 7, title: "PR", state: state, isDraft: false, author: nil),
                                        reference: reference, headRef: "branch", headOID: head, baseRef: "main",
                                        body: "", checks: checks, mergeability: mergeability),
                         feedback: feedback.map { .init(id: $0, byViewer: false) }, workflowApprovals: [], mergeQueue: nil)
        }
        func watch(automatic: Bool? = nil, manual: Bool? = nil, _ snapshot: PullRequestWatchSnapshot) -> ThreadPullRequestWatch {
            .init(id: UUID(), reference: reference, until: .checks, cursor: .init(snapshot, now: start),
                  automatic: automatic, manual: manual)
        }
        func advance(_ watch: ThreadPullRequestWatch, _ snapshot: PullRequestWatchSnapshot,
                     _ preferences: ThreadPullRequestPreferences = .defaults)
            -> (cursor: PullRequestWatchCursor, wake: PullRequestWatchWake?, ended: Bool) {
            watch.cursor.advance(snapshot, reference: reference, now: start) { watch.reaction(to: $0, preferences: preferences) }
        }

        // The defaults fix conflicts and failing checks and stay quiet about the rest.
        let pending = try snapshot(["IN_PROGRESS"])
        for started in [watch(automatic: true, pending), watch(manual: true, pending)] {
            let broken = advance(started, try snapshot(["FAILURE"], mergeability: "CONFLICTING", feedback: ["comment:1"]))
            XCTAssertEqual(broken.wake?.changes, ["The pull request has merge conflicts.", "New failing checks: 1."])
            XCTAssertEqual(broken.wake?.fixes, [.conflicts, .failedChecks])
            XCTAssertTrue(broken.wake?.prompt.contains("Do not rebase or force-push.") == true)
            XCTAssertTrue(broken.wake?.prompt.contains("find the cause in the failure logs") == true)
            XCTAssertFalse(broken.wake?.prompt.contains("New comments and reviews:") == true)
            XCTAssertNil(advance(started, try snapshot(feedback: ["comment:1"])).wake)
            let merged = advance(started, try snapshot(state: "MERGED"))
            XCTAssertNil(merged.wake)
            XCTAssertTrue(merged.ended)
        }

        // Ignored changes still move the cursor, so a later choice to report does not replay them.
        var chatty = ThreadPullRequestPreferences()
        for event in PullRequestWatchEvent.allCases { chatty.setReaction(.report, to: event) }
        let automatic = watch(automatic: true, pending)
        var seen = automatic
        seen.cursor = advance(automatic, try snapshot(feedback: ["comment:1"])).cursor
        XCTAssertNil(advance(seen, try snapshot(feedback: ["comment:1"]), chatty).wake)
        let reported = advance(automatic, try snapshot(["FAILURE"], mergeability: "CONFLICTING", feedback: ["comment:1"]), chatty)
        XCTAssertEqual(reported.wake?.changes.count, 3)
        XCTAssertNil(reported.wake?.fixes)
        XCTAssertTrue(reported.wake?.prompt.contains("A watch notification alone does not authorize a merge or other write.") == true)
        XCTAssertEqual(advance(automatic, try snapshot(), chatty).wake?.changes, ["The pull request checks passed."])
        XCTAssertEqual(advance(automatic, try snapshot(state: "CLOSED"), chatty).wake?.changes, ["The pull request was closed."])

        // A watch the agent asked for hears of everything and still fixes what the settings allow.
        let requested = watch(pending)
        let all = advance(requested, try snapshot(["FAILURE"], feedback: ["comment:1"]))
        XCTAssertEqual(all.wake?.changes, ["New pull request comments or reviews: 1.", "New failing checks: 1."])
        XCTAssertEqual(all.wake?.fixes, [.failedChecks])
        XCTAssertEqual(advance(requested, try snapshot(state: "MERGED")).wake?.changes, ["The pull request was merged."])
        var careful = ThreadPullRequestPreferences()
        careful.setReaction(.act, to: .feedback)
        careful.setReaction(.ignore, to: .failedChecks)
        let addressed = advance(requested, try snapshot(["FAILURE"], feedback: ["comment:1"]), careful)
        XCTAssertEqual(addressed.wake?.fixes, [.feedback])
        XCTAssertEqual(addressed.wake?.changes.count, 2)
        XCTAssertTrue(addressed.wake?.prompt.contains("Do not reply on GitHub or resolve review threads.") == true)
    }

    func testWatchStopsFixingChecksThatKeepFailing() throws {
        let reference = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/repo/pull/7"))
        let start = Date(timeIntervalSince1970: 10_000)
        func snapshot(_ states: [String], head: String) throws -> PullRequestWatchSnapshot {
            let checks = try states.enumerated().map { index, status in
                let data = try JSONSerialization.data(withJSONObject: ["name": "job-\(index)", "status": status])
                return try JSONDecoder().decode(GitHubCheck.self, from: data)
            }
            return .init(details: .init(pullRequest: .init(number: 7, title: "PR", state: "OPEN", isDraft: false, author: nil),
                                        reference: reference, headRef: "branch", headOID: head, baseRef: "main",
                                        body: "", checks: checks), feedback: [], workflowApprovals: [], mergeQueue: nil)
        }
        let fix: (PullRequestWatchEvent) -> PullRequestWatchReaction = { ThreadPullRequestPreferences.defaults.reaction(to: $0) }
        var cursor = PullRequestWatchCursor(try snapshot(["IN_PROGRESS", "IN_PROGRESS"], head: "head-0"), now: start)
        for attempt in 1...PullRequestWatchCursor.repairLimit {
            // A second failure on the same head belongs to the same fix.
            let first = cursor.advance(try snapshot(["FAILURE", "IN_PROGRESS"], head: "head-\(attempt)"),
                                       reference: reference, now: start, reactions: fix)
            XCTAssertEqual(first.wake?.fixes, [.failedChecks], "Fix \(attempt)")
            let second = first.cursor.advance(try snapshot(["FAILURE", "FAILURE"], head: "head-\(attempt)"),
                                              reference: reference, now: start, reactions: fix)
            XCTAssertEqual(second.wake?.fixes, [.failedChecks], "Fix \(attempt)")
            cursor = try JSONDecoder().decode(PullRequestWatchCursor.self, from: JSONEncoder().encode(second.cursor))
        }
        let stopped = cursor.advance(try snapshot(["FAILURE", "IN_PROGRESS"], head: "last"), reference: reference, now: start,
                                     reactions: fix)
        XCTAssertNil(stopped.wake?.fixes)
        XCTAssertEqual(stopped.wake?.changes, ["New failing checks: 1.",
                                               "Automatic fixes stopped: the checks still fail after 3 fixes."])
        let again = stopped.cursor.advance(try snapshot(["FAILURE", "FAILURE"], head: "last"), reference: reference, now: start,
                                           reactions: fix)
        XCTAssertEqual(again.wake?.changes, ["New failing checks: 1."])
        XCTAssertNil(again.wake?.fixes)

        // Passing checks start the count again.
        let green = again.cursor.advance(try snapshot(["SUCCESS", "SUCCESS"], head: "green"), reference: reference, now: start,
                                         reactions: fix)
        XCTAssertNil(green.wake)
        let later = green.cursor.advance(try snapshot(["FAILURE", "SUCCESS"], head: "later"), reference: reference, now: start,
                                         reactions: fix)
        XCTAssertEqual(later.wake?.fixes, [.failedChecks])
    }

    func testWatchReactionsStoreOnlyChoicesThatDifferFromTheDefaults() throws {
        var preferences = ThreadPullRequestPreferences()
        XCTAssertEqual(PullRequestWatchEvent.allCases.map(preferences.reaction),
                       [.act, .act, .ignore, .ignore, .ignore])
        preferences.setReaction(.report, to: .feedback)
        preferences.setReaction(.ignore, to: .conflicts)
        // Passing checks and a finished pull request leave nothing to fix.
        preferences.setReaction(.act, to: .closed)
        XCTAssertEqual(preferences.reaction(to: .closed), .ignore)
        let restored = try JSONDecoder().decode(ThreadPullRequestPreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertEqual(restored, preferences)
        XCTAssertEqual(restored.reaction(to: .feedback), .report)
        XCTAssertEqual(restored.reaction(to: .conflicts), .ignore)
        XCTAssertEqual(restored.reaction(to: .failedChecks), .act)
        preferences.setReaction(.ignore, to: .feedback)
        preferences.setReaction(.act, to: .conflicts)
        XCTAssertEqual(preferences, .defaults)

        let stray = Data(#"{"proactivePanels":false,"settleOnMerge":true,"keepPullRequests":false,"watchReactions":{"closed":"act"}}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(ThreadPullRequestPreferences.self, from: stray).reaction(to: .closed), .ignore)
        let wake = Data(#"{"id":"\#(UUID().uuidString)","reference":\#(String(decoding: try JSONEncoder().encode(XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/repo/pull/7"))), as: UTF8.self)),"changes":["The pull request was merged."]}"#.utf8)
        let legacy = try JSONDecoder().decode(PullRequestWatchWake.self, from: wake)
        XCTAssertNil(legacy.fixes)
        XCTAssertTrue(legacy.prompt.hasSuffix("A watch notification alone does not authorize a merge or other write."))
    }
}
