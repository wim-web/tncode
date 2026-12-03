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
                                        body: "", checks: checks), feedback: [])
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
}
