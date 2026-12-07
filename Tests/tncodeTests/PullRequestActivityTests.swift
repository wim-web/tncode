import Foundation
import XCTest
@testable import tncode

@MainActor
final class PullRequestActivityTests: XCTestCase {
    func testCommentAndStateChangePreservesOnlyUnpostedDrafts() async throws {
        let session = PullRequestActivitySession()
        session.comment = "Ready to close"
        var posted: [String] = []
        var transitions = 0

        await assertFails(.rejected) {
            try await session.postComment({ _ in throw GitHubPullRequestActivityError.rejected },
                                          then: { transitions += 1 })
        }
        XCTAssertEqual(session.comment, "Ready to close")
        XCTAssertEqual(transitions, 0)

        let failure = GitHubPullRequestActionError.changed
        await assertFails(.commentPosted(failure.localizedDescription)) {
            try await session.postComment({ posted.append($0) }, then: {
                transitions += 1
                throw failure
            })
        }
        XCTAssertEqual(session.comment, "")
        await assertFails(.invalidComment) {
            try await session.postComment({ posted.append($0) }, then: { transitions += 1 })
        }
        XCTAssertEqual(posted, ["Ready to close"])
        XCTAssertEqual(transitions, 1)

        session.comment = "Reopening for review"
        try await session.postComment({ posted.append($0) }, then: { transitions += 1 })
        XCTAssertEqual(posted.last, "Reopening for review")
        XCTAssertEqual(transitions, 2)
        XCTAssertTrue(session.comment.isEmpty)
    }

    func testTimelineAndNestedRepliesArePagedAndFilterKeepsHumanRepliesToBots() async throws {
        let fixture = try Fixture()
        let top = fixture.comment("comment", kind: "IssueComment", actor: "alice", day: 1)
        let bot = fixture.comment("finding", actor: "checker[bot]", day: 2)
        let human = fixture.comment("456", actor: "alice", day: 4)
        var review = fixture.comment("review", kind: "PullRequestReview", actor: "bob", day: 3)
        review["state"] = "CHANGES_REQUESTED"
        let commit: [String: Any] = [
            "id": "commit", "__typename": "PullRequestCommit",
            "commit": ["oid": fixture.head, "messageHeadline": "Fix the fixture", "committedDate": "2026-01-02T12:00:00Z"]
        ]
        try fixture.response("Timeline", fields: ["timelineItems": fixture.page([review, top], next: "timeline-page")])
        try fixture.response("Timeline-timeline-page", fields: ["timelineItems": fixture.page([commit, review])])
        try fixture.response("Threads", fields: [
            "reviewThreads": fixture.page([
                fixture.thread("thread", comments: fixture.page([bot], next: "reply-page"))
            ], next: "threads-page")
        ])
        try fixture.response("Threads-threads-page", fields: [
            "reviewThreads": fixture.page([
                fixture.thread("resolved", comments: fixture.page([fixture.comment("resolved-comment", day: 5)]), resolved: true)
            ])
        ])
        try fixture.response("Replies-reply-page", node: [
            "__typename": "PullRequestReviewThread", "id": "thread", "parent": ["id": "pr"],
            "comments": fixture.page([bot, human])
        ])

        let activity = try await fixture.reader.pullRequestActivity(for: fixture.details)
        XCTAssertEqual(activity.entries.map(\.id), ["comment", "thread", "commit", "review", "resolved"])
        let filter = GitHubPullRequestActivity.Filter(findingsOnly: true, unresolvedOnly: true, showBots: false)
        XCTAssertEqual(activity.entries.filter(filter.includes).map(\.id), ["thread"])
        for suffix in ["#discussion_r456", "/files#r456", "/changes#discussion-diff-456R2-R9"] {
            let link = try XCTUnwrap(URL(string: fixture.url + suffix))
            XCTAssertEqual(PullRequestPanelLink(link)?.destination, .timeline)
            XCTAssertEqual(activity.entry(for: link)?.id, "thread")
        }
        XCTAssertNil(activity.entry(for: URL(string: "https://github.com/other/repo/pull/42#discussion_r456")!))
        XCTAssertEqual(Set(try fixture.requests()), [
            "Timeline", "Timeline-timeline-page", "Threads", "Threads-threads-page", "Replies-reply-page"
        ])
    }

    func testTimelineCommitUsesGitAuthorsAvatarWithoutALinkedUser() async throws {
        let fixture = try Fixture()
        let avatar = "https://avatars.githubusercontent.com/u/42?s=56"
        func commit(_ id: String, oid: String, author: [String: Any]) -> [String: Any] {
            ["id": id, "__typename": "PullRequestCommit",
             "commit": ["oid": oid, "messageHeadline": id, "committedDate": "2026-01-02T12:00:00Z", "author": author]]
        }
        let withAvatar = commit("first", oid: fixture.head, author: ["name": "Alice", "avatarUrl": avatar, "user": NSNull()])
        let withoutAvatar = commit("second", oid: String(repeating: "b", count: 40),
                                   author: ["name": "Bob", "user": ["__typename": "User", "login": "bob"]])
        let emptyAvatar = commit("third", oid: String(repeating: "c", count: 40), author: ["avatarUrl": ""])
        try fixture.response("Timeline", fields: ["timelineItems": fixture.page([withAvatar, withoutAvatar, emptyAvatar])])
        try fixture.response("Threads", fields: ["reviewThreads": fixture.page([])])

        let activity = try await fixture.reader.pullRequestActivity(for: fixture.details)
        let rows = activity.entries.map(PullRequestTimelineRow.event)
        XCTAssertEqual(rows.map { $0.avatarURL?.absoluteString }, [avatar, nil, nil])
        XCTAssertEqual(rows.map(\.author), ["Alice", "bob", nil])
        let query = try XCTUnwrap(fixture.payload("Timeline")["query"] as? String)
        XCTAssertTrue(query.contains("avatarUrl(size: 56)"))
    }

    func testFirstPageAndThreadRootsAppearWhileOlderPagesAndNestedRepliesAreBlocked() async throws {
        let fixture = try Fixture()
        let recent = fixture.comment("recent", kind: "IssueComment", day: 5)
        let older = fixture.comment("older", kind: "IssueComment", day: 1)
        try fixture.response("Timeline", fields: ["timelineItems": fixture.page([recent], next: "older")])
        try fixture.response("Timeline-older", fields: ["timelineItems": fixture.page([older])])
        try fixture.response("Threads", fields: ["reviewThreads": fixture.page([
            fixture.thread("thread", comments: fixture.page([fixture.comment("root", day: 2)], next: "more")),
        ])])
        try fixture.response("Replies-more", node: [
            "__typename": "PullRequestReviewThread", "id": "thread", "parent": ["id": "pr"],
            "comments": fixture.page([fixture.comment("123", day: 4)])
        ])
        let gates = ["Timeline-older.hold", "Replies-more.hold"].map { fixture.directory.appendingPathComponent($0) }
        for url in gates { try Data().write(to: url) }
        defer { for url in gates { try? FileManager.default.removeItem(at: url) } }
        let session = PullRequestActivitySession()
        let prefetch = Task { await session.prefetch(reader: fixture.reader, details: fixture.details) }
        try await waitUntil { session.activity(for: fixture.details)?.entries.map(\.id) == ["thread", "recent"] }
        let timeline = Task { await session.prefetch(reader: fixture.reader, details: fixture.details) }
        prefetch.cancel()
        XCTAssertTrue(session.reading)
        for url in gates { try FileManager.default.removeItem(at: url) }
        await timeline.value
        await prefetch.value
        let activity = try XCTUnwrap(session.activity(for: fixture.details))
        XCTAssertEqual(activity.entries.map(\.id), ["older", "thread", "recent"])
        let link = try XCTUnwrap(URL(string: fixture.url + "#discussion_r123"))
        XCTAssertEqual(activity.entry(for: link)?.id, "thread")
        XCTAssertFalse(session.reading)
        let initial = try fixture.requests().sorted()
        XCTAssertEqual(initial, ["Timeline", "Timeline-older", "Threads", "Replies-more"].sorted())
        await session.prefetch(reader: fixture.reader, details: fixture.details)
        XCTAssertEqual(try fixture.requests().sorted(), initial)

        let openedAt = try Date("2026-01-03T00:00:00Z", strategy: .iso8601)
        let rows = PullRequestTimelineRow.ordered(activity.entries, openedAt: openedAt, newestFirst: true)
        XCTAssertEqual(rows.map(\.id), ["group-recent", "lifecycle-opened", "thread", "group-older"])
        XCTAssertTrue(rows[0].contains("recent"))
    }

    func testAHostRefusalShowsT3CodesToastWhileOwnChecksStayInline() async throws {
        let session = PullRequestActivitySession()
        let toasts = ToastCenter(schedulesWakeups: false)
        session.perform({ throw WorkspaceError("Bad gateway") }, failure: .review, toasts: toasts, onSuccess: {})
        try await waitUntil { !session.busy }
        XCTAssertEqual(toasts.toasts.map(\.title), [String(localized: "The review could not be submitted")])
        XCTAssertEqual(toasts.toasts.first?.description,
                       String(localized: "The host refused the review. Your draft is still here to try again."))
        XCTAssertNil(session.error)

        session.perform({ throw GitHubPullRequestActivityError.headChanged }, failure: .review, toasts: toasts,
                        onSuccess: {})
        try await waitUntil { !session.busy }
        XCTAssertEqual(session.error, GitHubPullRequestActivityError.headChanged.localizedDescription)
        XCTAssertEqual(toasts.toasts.count, 1)

        session.perform({ throw GitHubPullRequestActivityError.rejected },
                        failure: PullRequestWriteFailure(.setResolved(threadID: "t", resolved: true)), toasts: toasts,
                        onSuccess: {})
        try await waitUntil { !session.busy }
        XCTAssertEqual(toasts.toasts.first?.title, String(localized: "The conversation could not be updated"))
        XCTAssertNil(session.error)
    }

    func testRetriesIncompleteActivityAndInvalidatesAfterSameHeadWrite() async throws {
        let fixture = try Fixture()
        let session = PullRequestActivitySession()
        try fixture.response("Timeline", fields: ["timelineItems": fixture.page([])])
        try fixture.response("Threads")
        await session.prefetch(reader: fixture.reader, details: fixture.details)
        XCTAssertNotNil(session.readError)
        try fixture.response("Threads", fields: ["reviewThreads": fixture.page([])])
        await session.prefetch(reader: fixture.reader, details: fixture.details)
        XCTAssertNil(session.readError)
        let target = try XCTUnwrap(session.activity(for: fixture.details)?.target)
        session.comment = "Current draft"
        try fixture.response("Subject", fields: ["locked": true])
        let post = {
            try await session.postComment { body in
                try await fixture.reader.writePullRequestActivity(.comment(body), details: fixture.details,
                                                                  expected: target, receipts: fixture.receipts)
            }
        }
        session.perform(post, onSuccess: {})
        try await waitUntil { !session.busy }
        XCTAssertNotNil(session.error)
        XCTAssertEqual(session.comment, "Current draft")
        XCTAssertFalse(try fixture.requests().contains("Write"))

        try fixture.response("Subject")
        try fixture.writeJSON(["data": ["payload": ["commentEdge": ["node": [
            "id": "posted", "issueParent": ["id": "pr"]
        ]]]]], to: "Write.json")
        session.perform(post, onSuccess: {})
        try await waitUntil { !session.busy }
        XCTAssertNil(session.error)
        XCTAssertNil(session.activity(for: fixture.details))
        XCTAssertEqual(session.comment, "")
        try fixture.response("Timeline", fields: ["timelineItems": fixture.page([
            fixture.comment("posted", kind: "IssueComment", day: 6)
        ])])
        await session.prefetch(reader: fixture.reader, details: fixture.details)
        XCTAssertEqual(session.activity(for: fixture.details)?.entries.map(\.id), ["posted"])
        XCTAssertEqual(try fixture.requests().filter { $0 == "Write" }.count, 1)

        var refreshed = fixture.details
        refreshed.updatedAt = Date()
        XCTAssertNil(session.activity(for: refreshed))
        try fixture.response("Timeline", fields: ["timelineItems": fixture.page([])])
        await session.prefetch(reader: fixture.reader, details: refreshed)
        XCTAssertEqual(session.activity(for: refreshed)?.entries.count, 0)
        session.invalidateRead()
        try fixture.response("Threads", fields: ["headRefOid": String(repeating: "b", count: 40)])
        await session.prefetch(reader: fixture.reader, details: refreshed)
        XCTAssertEqual(session.readError, GitHubPullRequestActivityError.headChanged.localizedDescription)
        XCTAssertNil(session.activity(for: refreshed))
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        enum WaitError: Error { case timedOut }
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw WaitError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testReviewPinsHeadAndSubmitsAllNotesInOneRequest() async throws {
        let fixture = try Fixture()
        let target = try await fixture.reader.pullRequestActivityTarget(for: fixture.details)
        try fixture.writeJSON([
            "id": 10, "user": ["node_id": "viewer"], "state": "CHANGES_REQUESTED",
            "commit_id": fixture.head, "html_url": fixture.url + "#pullrequestreview-10"
        ], to: "Review.json")
        let notes = [
            PullRequestLineComment(id: UUID(), headOID: fixture.head, path: "Sources/file name.swift", line: 11,
                                   side: .right, startLine: 9, startSide: .right, body: "Update this range"),
            PullRequestLineComment(id: UUID(), headOID: fixture.head, path: "old.swift", line: 2,
                                   side: .left, startLine: 2, startSide: .left, body: "Keep this line")
        ]
        try await fixture.reader.submitPullRequestReview(
            .requestChanges, body: "Review body", comments: notes, details: fixture.details,
            expected: target, receipts: fixture.receipts
        )
        let posted = try fixture.payload("Review")
        XCTAssertEqual(posted["commit_id"] as? String, fixture.head)
        XCTAssertEqual(posted["event"] as? String, "REQUEST_CHANGES")
        XCTAssertEqual(posted["body"] as? String, "Review body")
        let comments = try XCTUnwrap(posted["comments"] as? [[String: Any]])
        XCTAssertEqual(comments.count, 2)
        XCTAssertEqual(comments[0]["path"] as? String, "Sources/file name.swift")
        XCTAssertEqual(comments[0]["line"] as? Int, 11)
        XCTAssertEqual(comments[0]["start_line"] as? Int, 9)
        XCTAssertEqual(comments[0]["start_side"] as? String, "RIGHT")
        XCTAssertEqual(comments[1]["side"] as? String, "LEFT")
        XCTAssertNil(comments[1]["start_line"])
        XCTAssertNil(comments[1]["start_side"])
        XCTAssertEqual(try fixture.requests().filter { $0 == "Review" }.count, 1)
    }

    func testReviewRefusesSelfApprovalAndChangedHeadAndKeepsMalformedRangesOffTheWire() async throws {
        let fixture = try Fixture()
        try fixture.response("Target", fields: ["viewerDidAuthor": true])
        let target = try await fixture.reader.pullRequestActivityTarget(for: fixture.details)
        XCTAssertFalse(target.allows(.approve))
        await assertFails(.permissionDenied) {
            try await fixture.reader.submitPullRequestReview(
                .approve, body: "", comments: [], details: fixture.details, expected: target, receipts: fixture.receipts
            )
        }
        try fixture.response("Target", fields: ["headRefOid": String(repeating: "b", count: 40)])
        await assertFails(.headChanged) {
            try await fixture.reader.submitPullRequestReview(
                .comment, body: "Hello", comments: [], details: fixture.details, expected: target, receipts: fixture.receipts
            )
        }
        let note = PullRequestLineComment(id: UUID(), headOID: fixture.head, path: "file.swift", line: 9, side: .right,
                                          startLine: 11, startSide: .right, body: "Invalid range")
        await assertFails(.invalidRange) {
            try await fixture.reader.submitPullRequestReview(
                .comment, body: "", comments: [note], details: fixture.details, expected: target, receipts: fixture.receipts
            )
        }
        XCTAssertFalse(try fixture.requests().contains("Review"))
    }

    func testWritesRevalidateSubjectAndPermissionThenPreserveAnAmbiguousAppendReceipt() async throws {
        let fixture = try Fixture()
        let target = try await fixture.reader.pullRequestActivityTarget(for: fixture.details)
        let reply = GitHubPullRequestActivityChange.reply(threadID: "thread", body: "Reply from fixture")
        var node: [String: Any] = [
            "__typename": "PullRequestReviewThread", "id": "thread", "parent": ["id": "other-pr"], "viewerCanReply": true
        ]
        try fixture.response("Subject", node: node)
        await assertFails(.selectionChanged) {
            try await fixture.reader.writePullRequestActivity(reply, details: fixture.details, expected: target, receipts: fixture.receipts)
        }

        node["parent"] = ["id": "pr"]
        node["viewerCanReply"] = false
        try fixture.response("Subject", node: node)
        await assertFails(.permissionDenied) {
            try await fixture.reader.writePullRequestActivity(reply, details: fixture.details, expected: target, receipts: fixture.receipts)
        }
        XCTAssertFalse(try fixture.requests().contains("Write"))

        node["viewerCanReply"] = true
        try fixture.response("Subject", node: node)
        try fixture.writeJSON(["data": ["payload": NSNull()]], to: "Write.json")
        for _ in 0..<2 {
            await assertFails(.acknowledgementLost) {
                try await fixture.reader.writePullRequestActivity(reply, details: fixture.details, expected: target, receipts: fixture.receipts)
            }
        }
        XCTAssertEqual(try fixture.requests().filter { $0 == "Write" }.count, 1)
        let request = try fixture.payload("Write")
        let variables = try XCTUnwrap(request["variables"] as? [String: String])
        XCTAssertEqual(variables, ["id": "thread", "body": "Reply from fixture"])
        XCTAssertTrue((request["query"] as? String)?.contains("addPullRequestReviewThreadReply") == true)
    }

    func testResolveAndReactionConvergeFromFreshViewerState() async throws {
        let fixture = try Fixture()
        let target = try await fixture.reader.pullRequestActivityTarget(for: fixture.details)
        let resolve = GitHubPullRequestActivityChange.setResolved(threadID: "thread", resolved: true)
        try fixture.response("Subject", node: [
            "id": "thread", "__typename": "PullRequestReviewThread", "parent": ["id": "pr"],
            "isResolved": false, "viewerCanResolve": true
        ])
        try fixture.writeJSON(["data": ["payload": ["result": [
            "id": "thread", "isResolved": true, "parent": ["id": "pr"]
        ]]]], to: "Write.json")
        try await fixture.reader.writePullRequestActivity(resolve, details: fixture.details, expected: target, receipts: fixture.receipts)
        XCTAssertTrue((try fixture.payload("Write")["query"] as? String)?.contains("resolveReviewThread") == true)

        let reaction = GitHubPullRequestActivityChange.setReaction(id: "comment", reaction: .heart, selected: true)
        try fixture.response("Subject", node: [
            "id": "comment", "__typename": "IssueComment", "issueParent": ["id": "pr"], "viewerCanReact": true,
            "reactionGroups": [["content": "HEART", "viewerHasReacted": true, "reactors": ["totalCount": 1]]]
        ])
        try await fixture.reader.writePullRequestActivity(reaction, details: fixture.details, expected: target, receipts: fixture.receipts)
        XCTAssertEqual(try fixture.requests().filter { $0 == "Write" }.count, 1)
    }

    private func assertFails(_ expected: GitHubPullRequestActivityError, file: StaticString = #filePath, line: UInt = #line,
                             _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as GitHubPullRequestActivityError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }

    private final class Fixture {
        let directory: URL
        let reader: GitHubReader
        let details: GitHubPullRequestDetails
        let head = String(repeating: "a", count: 40)
        let url = "https://github.com/fixture/activity/pull/42"
        let receipts: UserDefaults
        let suite = "tncode-fixture-\(UUID())"

        init() throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
            self.directory = directory
            receipts = try XCTUnwrap(UserDefaults(suiteName: suite))
            let reference = try XCTUnwrap(GitHubPullRequestReference(url: url))
            details = GitHubPullRequestDetails(
                pullRequest: .init(number: 42, title: "Fixture", state: "OPEN", isDraft: false, author: .init(login: "alice")),
                reference: reference, headRef: "fixture", headOID: head, baseRef: "main", body: "", checks: []
            )
            reader = GitHubReader(directory: directory.path, environment: ["PATH": directory.path + ":/usr/bin:/bin"])
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let cli = directory.appendingPathComponent("gh")
            try Data(Self.script.utf8).write(to: cli)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            try response("Target")
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
            receipts.removePersistentDomain(forName: suite)
        }

        func page(_ nodes: [[String: Any]], next: String? = nil) -> [String: Any] {
            ["nodes": nodes, "pageInfo": ["hasNextPage": next != nil, "endCursor": next as Any? ?? NSNull()]]
        }

        func comment(_ id: String, kind: String = "PullRequestReviewComment", actor: String = "alice", day: Int) -> [String: Any] {
            [
                "id": id, "__typename": kind, "author": ["login": actor, "__typename": actor.hasSuffix("[bot]") ? "Bot" : "User"],
                "url": url + "#discussion_r" + id, "body": id, "createdAt": "2026-01-0\(day)T00:00:00Z",
                "isMinimized": false, "viewerCanReact": true, "viewerCanUpdate": actor == "alice"
            ]
        }

        func thread(_ id: String, comments: [String: Any], resolved: Bool = false) -> [String: Any] {
            [
                "id": id, "path": "src.swift", "line": 8, "isResolved": resolved, "isOutdated": false,
                "viewerCanReply": true, "viewerCanResolve": !resolved, "viewerCanUnresolve": resolved, "comments": comments
            ]
        }

        func response(_ operation: String, fields: [String: Any] = [:], node: [String: Any]? = nil) throws {
            let request = [
                "id": "pr", "number": 42, "url": url, "headRefOid": head, "viewerDidAuthor": false, "locked": false, "state": "OPEN"
            ] as [String: Any]
            var data: [String: Any] = [
                "viewer": ["id": "viewer"], "repository": [
                    "viewerPermission": "READ", "isArchived": false, "pullRequest": request.merging(fields) { _, new in new }
                ]
            ]
            data["node"] = node
            try writeJSON(["data": data], to: operation + ".json")
        }

        func writeJSON(_ payload: [String: Any], to file: String) throws {
            try JSONSerialization.data(withJSONObject: payload).write(to: directory.appendingPathComponent(file))
        }

        func payload(_ operation: String) throws -> [String: Any] {
            let data = try Data(contentsOf: directory.appendingPathComponent(operation + ".request"))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        func requests() throws -> [String] {
            try String(contentsOf: directory.appendingPathComponent("requests"), encoding: .utf8)
                .split(whereSeparator: \.isNewline).map(String.init)
        }

        private static let script = #"""
            #!/bin/sh
            set -eu
            test "$#" = 10
            test "$1" = api
            test "$3:$4:$5:$6:$7:$8:$9" = '--hostname:github.com:--method:POST:--header:Content-Type: application/json:--input'
            test "$GH_HOST:$GH_PROMPT_DISABLED" = github.com:1
            input="${10}"
            case "$2" in
                graphql)
                    query=$(/usr/bin/plutil -extract query raw -o - "$input")
                    op=$(printf '%s\n' "$query" | /usr/bin/sed -n '1s/^[^ ]* PullRequestActivity\([A-Za-z]*\)(.*/\1/p')
                    test -n "$op"
                    if [ "$op" != Write ]; then
                        test "$(/usr/bin/plutil -extract variables.owner raw -o - "$input")" = fixture
                        test "$(/usr/bin/plutil -extract variables.name raw -o - "$input")" = activity
                        test "$(/usr/bin/plutil -extract variables.number raw -o - "$input")" = 42
                        field=after
                        if [ "$op" = Timeline ]; then
                            field=before
                            case "$query" in *'timelineItems(last: 25, before: $before)'*) ;; *) exit 66 ;; esac
                        fi
                        cursor=$(/usr/bin/plutil -extract "variables.$field" raw -o - "$input" 2>/dev/null) || cursor=''
                        if [ -n "$cursor" ]; then op="$op-$cursor"; fi
                    fi
                    ;;
                repos/fixture/activity/pulls/42/reviews) op=Review ;;
                *) exit 67 ;;
            esac
            printf '%s\n' "$op" >> requests
            /bin/cp "$input" "$op.request"
            while [ -f "$op.hold" ]; do /bin/sleep 0.02; done
            /bin/cat "$op.json"
            """#
    }
}
