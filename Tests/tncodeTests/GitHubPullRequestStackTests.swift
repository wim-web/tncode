import Foundation
import XCTest
@testable import tncode

final class GitHubPullRequestStackTests: XCTestCase {
    func testDiscoversLayersAndDistinguishesUnsupportedFromFailedReads() async throws {
        let fixture = try Fixture()
        try fixture.installStack()
        let stack = try await fixture.load()
        XCTAssertEqual(stack.number, 7)
        XCTAssertEqual(stack.base, "main")
        XCTAssertEqual(stack.layers.map(\.number), [11, 12, 13, 14])
        XCTAssertEqual(stack.layers.map(\.state), [.merged, .open, .open, .open])
        XCTAssertEqual(stack.selectedIndex, 2)
        XCTAssertEqual(stack.mergeLayers.map(\.number), [12, 13])
        XCTAssertEqual(stack.rebaseLayers.map(\.number), [12, 13, 14])
        XCTAssertEqual(stack.selected.title, "Layer 13")

        try fixture.write("missing", "mode")
        let unavailable = try await fixture.reader.pullRequestStack(for: fixture.reference)
        XCTAssertNil(unavailable)

        try fixture.write("forbidden", "mode")
        do {
            _ = try await fixture.reader.pullRequestStack(for: fixture.reference)
            XCTFail("Access denial must block standalone merge")
        } catch GitHubReader.ReadError.accessDenied {}
    }

    func testRejectsAmbiguousMembershipAndMismatchedDetails() async throws {
        let fixture = try Fixture()
        try fixture.installStack(duplicateLayer: true)
        do {
            _ = try await fixture.load()
            XCTFail("Duplicate layers must block stack actions")
        } catch GitHubStackError.invalidResponse {}

        try fixture.installStack()
        try fixture.installStack(identity: 9, updateList: false)
        do {
            _ = try await fixture.load()
            XCTFail("A different stack detail response must not replace the listed stack")
        } catch GitHubStackError.changed {}
        XCTAssertTrue(try fixture.writes().isEmpty)
    }

    func testPinsSelectedLayerForAsyncMergeAndPollsItsTicket() async throws {
        let fixture = try Fixture()
        try fixture.installStack()
        try fixture.installAccess()
        let stack = try await fixture.load()
        let access = try await fixture.reader.pullRequestStackAccess(for: stack, shownHead: Fixture.selectedHead)
        XCTAssertEqual(access.mergeMethods, [.squash])
        XCTAssertTrue(access.canEnableAutoMerge)

        try fixture.write("hold", "mode")
        let firstMerge = Task {
            try await fixture.reader.runPullRequestStackAction(.merge(.squash), stack: stack, shownHead: Fixture.selectedHead)
        }
        defer { firstMerge.cancel() }
        for _ in 0..<100 {
            if try !fixture.writes().isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        do {
            _ = try await fixture.reader.runPullRequestStackAction(.merge(.squash), stack: stack, shownHead: Fixture.selectedHead)
            XCTFail("Only one merge can submit while GitHub is processing the stack")
        } catch GitHubStackError.busy {}
        try fixture.write("ok", "mode")
        let result = try await firstMerge.value
        guard case .enqueued = result else { return XCTFail("Expected a queued merge") }
        let writes = try fixture.writes()
        XCTAssertEqual(writes.filter { $0.contains("merge_method=squash") }.count, 1)
        XCTAssertTrue(writes[0].contains("/pulls/13/merge-async"))
        XCTAssertTrue(writes[0].contains("sha=\(Fixture.selectedHead)"))
        XCTAssertTrue(writes[1].contains("/pulls/13/merge-async/00000000-1111-2222-3333-444444444444"))
        XCTAssertFalse(writes.joined().contains("/pulls/14/"))
    }

    func testBlocksWritesWhenAnyLayerOrTheDisplayedHeadChanges() async throws {
        let fixture = try Fixture()
        try fixture.installStack()
        try fixture.installAccess()
        let stack = try await fixture.load()
        do {
            _ = try await fixture.reader.runPullRequestStackAction(.merge(.squash), stack: stack, shownHead: Fixture.otherHead)
            XCTFail("The head shown in the panel must match")
        } catch GitHubStackError.changed {}
        try fixture.installStack(lowerHead: Fixture.otherHead)
        do {
            _ = try await fixture.reader.runPullRequestStackAction(.merge(.squash), stack: stack, shownHead: Fixture.selectedHead)
            XCTFail("A lower layer changed after confirmation")
        } catch GitHubStackError.changed {}
        XCTAssertTrue(try fixture.writes().isEmpty)
    }

    func testUsesStackAutoMergeMutationsOnSelectedLayerOnly() async throws {
        let fixture = try Fixture()
        try fixture.installStack()
        try fixture.installAccess()
        let stack = try await fixture.load()
        let armed = try await fixture.reader.runPullRequestStackAction(
            .enableAutoMerge(.squash), stack: stack, shownHead: Fixture.selectedHead
        )
        guard case .autoMergeEnabled = armed else { return XCTFail("Expected auto-merge to be enabled") }

        try fixture.installAccess(armed: true, autoMergeAllowed: false)
        let cancelled = try await fixture.reader.runPullRequestStackAction(
            .cancelAutoMerge, stack: stack, shownHead: Fixture.selectedHead
        )
        guard case .autoMergeCancelled = cancelled else { return XCTFail("Expected auto-merge to be cancelled") }

        let writes = try fixture.writes().joined(separator: "\n")
        XCTAssertEqual(writes.components(separatedBy: "includeStack: true").count - 1, 2)
        XCTAssertEqual(writes.components(separatedBy: "id=PR_fixture13").count - 1, 2)
        XCTAssertTrue(writes.contains("expectedHeadOid: $head"))
        XCTAssertTrue(writes.contains("head=\(Fixture.selectedHead)"))
        XCTAssertFalse(writes.contains("merge-async"))
    }

    func testDraftAndReadOnlyLayersCannotMerge() async throws {
        let fixture = try Fixture()
        try fixture.installStack(lowerDraft: true)
        try fixture.installAccess()
        let draft = try await fixture.load()
        XCTAssertFalse(draft.canMergeLayers)
        do {
            _ = try await fixture.reader.runPullRequestStackAction(.merge(.squash), stack: draft, shownHead: Fixture.selectedHead)
            XCTFail("A lower draft must block merge")
        } catch GitHubStackError.unavailable {}

        try fixture.installStack()
        try fixture.installAccess(permission: "TRIAGE")
        let stack = try await fixture.load()
        let access = try await fixture.reader.pullRequestStackAccess(for: stack, shownHead: Fixture.selectedHead)
        XCTAssertFalse(access.canMerge)
        XCTAssertFalse(access.canRebase)
        do {
            _ = try await fixture.reader.runPullRequestStackAction(.rebase, stack: stack, shownHead: Fixture.selectedHead)
            XCTFail("Triage permission must not permit rebase")
        } catch GitHubStackError.unavailable {}
        XCTAssertTrue(try fixture.writes().isEmpty)
    }

    private final class Fixture {
        static let lowerHead = String(repeating: "b", count: 40)
        static let selectedHead = String(repeating: "c", count: 40)
        static let otherHead = String(repeating: "e", count: 40)

        let directory: URL
        let reader: GitHubReader
        let reference: GitHubPullRequestReference

        init() throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tncode-gh-stack-\(UUID())")
            let owner = "fixture-\(UUID().uuidString.lowercased())"
            let repository = try XCTUnwrap(GitHubRepository(owner: owner[...], name: "stack"))
            self.directory = directory
            reference = try XCTUnwrap(GitHubPullRequestReference(repository: repository, number: 13))
            reader = GitHubReader(directory: directory.path, environment: [
                "PATH": "\(directory.path):/usr/bin:/bin",
                "STACK_FIXTURE": directory.path,
            ])
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try write("", "writes")
            try write("ok", "mode")
            try write(Self.gh, "gh")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent("gh").path)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func load() async throws -> GitHubPullRequestStack {
            let stack = try await reader.pullRequestStack(for: reference)
            return try XCTUnwrap(stack)
        }

        func write(_ text: String, _ name: String) throws {
            try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        func writes() throws -> [String] {
            try String(contentsOf: directory.appendingPathComponent("writes"), encoding: .utf8)
                .components(separatedBy: "\nEND\n").filter { !$0.isEmpty }
        }

        func installStack(identity: Int = 72, lowerHead: String = Fixture.lowerHead, lowerDraft: Bool = false,
                          duplicateLayer: Bool = false, updateList: Bool = true) throws {
            let layers = [
                layer(11, head: String(repeating: "a", count: 40), merged: true),
                layer(12, head: lowerHead, draft: lowerDraft),
                layer(13, head: Self.selectedHead),
                layer(duplicateLayer ? 13 : 14, head: String(repeating: "d", count: 40)),
            ].joined(separator: ",")
            let list = """
            {"number":7,"id":\(identity),"base":{"ref":"main"},"pull_requests":[\(layers)]}
            """
            let details = """
            {"number":7,"id":"\(identity)","base":"main","pull_requests":[\(layers)]}
            """
            if updateList { try write("[\(list)]", "list.json") }
            try write(details, "stack.json")
        }

        func installAccess(permission: String = "WRITE", armed: Bool = false, autoMergeAllowed: Bool = true) throws {
            let autoMerge = armed ? #"{"mergeMethod":"SQUASH"}"# : "null"
            try write("""
            {"data":{"repository":{"nameWithOwner":"\(reference.repository.slug)","viewerPermission":"\(permission)",
              "mergeCommitAllowed":false,"squashMergeAllowed":true,"rebaseMergeAllowed":false,"autoMergeAllowed":\(autoMergeAllowed),
              "pullRequest":{"id":"PR_fixture13","number":13,"headRefOid":"\(Self.selectedHead)",
                "state":"OPEN","isDraft":false,"mergeStateStatus":"BLOCKED","autoMergeRequest":\(autoMerge)}}}}
            """, "access.json")
        }

        private func layer(_ number: Int, head: String, merged: Bool = false, draft: Bool = false) -> String {
            let mergedAt = merged ? #""2026-01-01T00:00:00Z""# : "null"
            return """
            {"number":\(number),"title":"Layer \(number)","draft":\(draft),"state":"\(merged ? "closed" : "open")",
             "head":{"ref":"branch-\(number)","sha":"\(head)"},"merged_at":\(mergedAt)}
            """
        }

        private static let gh = #"""
        #!/bin/sh
        set -eu
        case "$1/$2/$3/$4" in
          api/--hostname/github.com/--method) ;;
          *) exit 2 ;;
        esac
        log() { printf '%s\nEND\n' "$*" >> "$STACK_FIXTURE/writes"; }
        case "$5 $6" in
          "GET repos/"*"/stacks?pull_request=13")
            case "$(cat "$STACK_FIXTURE/mode")" in
              missing) echo 'gh: Not Found (HTTP 404)' >&2; exit 1 ;;
              forbidden) echo 'gh: Forbidden (HTTP 403)' >&2; exit 1 ;;
            esac
            cat "$STACK_FIXTURE/list.json" ;;
          "GET repos/"*"/stacks/7") cat "$STACK_FIXTURE/stack.json" ;;
          "POST graphql")
            case "$8" in
              "query=query StackAccess"*) cat "$STACK_FIXTURE/access.json" ;;
              "query=mutation EnableStackAutoMerge"*)
                log "$@"
                echo '{"data":{"enablePullRequestAutoMerge":{"pullRequest":{"id":"PR_fixture13","number":13}}}}' ;;
              "query=mutation DisableStackAutoMerge"*)
                log "$@"
                echo '{"data":{"disablePullRequestAutoMerge":{"pullRequest":{"id":"PR_fixture13","number":13}}}}' ;;
              *) exit 2 ;;
            esac ;;
          "PUT repos/"*"/pulls/13/merge-async")
            log "$@"
            echo '{"status":"pending","details":{"uuid":"00000000-1111-2222-3333-444444444444"}}' ;;
          "GET repos/"*"/pulls/13/merge-async/"*)
            log "$@"
            count=0
            while [ "$(cat "$STACK_FIXTURE/mode")" = hold ]; do
              count=$((count + 1))
              [ "$count" -lt 100 ] || exit 2
              sleep .05
            done
            echo '{"status":"enqueued","details":{}}' ;;
          *) exit 2 ;;
        esac
        """#
    }
}
