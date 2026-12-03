import Foundation
import XCTest
@testable import tncode

final class PullRequestCodeTests: XCTestCase {
    func testHunksKeepBothSidesAndStageARangeOnTheSelectedSide() throws {
        let diff = PullRequestDiff("""
            @@ -8,4 +20,4 @@ example
             before
            -  old
            -value
            +  new
            +value\u{20}\u{20}
             after
            \\ No newline at end of file
            @@ -30 +50 @@
            -removed
            +added
            """)
        let first = try XCTUnwrap(diff.hunks.first)
        XCTAssertEqual(first.lines.map(\.old), [8, 9, 10, nil, nil, 11])
        XCTAssertEqual(first.lines.map(\.new), [20, nil, nil, 21, 22, 23])
        XCTAssertEqual(first.rows(split: true, ignoringWhitespace: false).map { $0.old?.old }, [8, 9, 10, 11])
        XCTAssertEqual(first.rows(split: true, ignoringWhitespace: false).map { $0.new?.new }, [20, 21, 22, 23])
        XCTAssertEqual(first.rows(split: false, ignoringWhitespace: true).map(\.id), [1, 2, 4, 6])
        XCTAssertEqual(first.rows(split: true, ignoringWhitespace: true, preserving: [
            .init(side: .right, number: 22),
        ]).count, 4)

        let selected = try XCTUnwrap(diff.selection(from: .init(side: .left, number: 10), to: .init(side: .left, number: 9)))
        XCTAssertEqual(selected.lines.map(\.text), ["  old", "value"])
        XCTAssertNil(diff.selection(from: selected.start, to: .init(side: .right, number: 21)))
        XCTAssertNil(diff.selection(from: selected.start, to: .init(side: .left, number: 30)))
        let note = selected.reviewComment(path: "new path", head: "current", body: "review")
        XCTAssertEqual(note.startSide, .left)
        XCTAssertEqual(note.startLine, 9)
        XCTAssertEqual(note.side, .left)
        XCTAssertEqual(note.line, 10)
        XCTAssertEqual(note.path, "new path")
        XCTAssertEqual(note.headOID, "current")
    }

    func testCodeRevealMatchesRenameAndCommitRangesAndRejectsOtherPRs() throws {
        let fixture = try Fixture()
        let source = try file(path: "new #path.swift", previousPath: "old path.swift")
        let left = PullRequestDiff.LineAddress(side: .left, number: 12)
        let right = PullRequestDiff.LineAddress(side: .right, number: 24)
        let anchor = PullRequestCodeReveal.anchor(path: "old path.swift", start: left, end: right)
        let url = try XCTUnwrap(URL(string: "\(fixture.reference.url)/commits/\(Fixture.commit)#\(anchor)"))
        let target = try XCTUnwrap(PullRequestCodeReveal(url: url).target(in: fixture.reference))
        XCTAssertEqual(target.start, left)
        XCTAssertEqual(target.end, right)
        XCTAssertEqual(target.commit, Fixture.commit)
        XCTAssertEqual(target.file?.matches(source), true)
        let other = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/other/repo/pull/18"))
        XCTAssertNil(PullRequestCodeReveal(url: url).target(in: other))
        XCTAssertEqual(PullRequestCodeReveal(path: source.path, line: 1).target(in: fixture.reference)?.file?.matches(source), true)
        XCTAssertEqual(PullRequestCodeReveal(path: source.path, line: 1).target(in: fixture.reference)?.choosesScope, true)
    }

    func testExpandsBothEdgesOfOmittedContextWithTheOriginalLineNumbers() throws {
        let old = (1...65).map { "line \($0)" }
        let new = old.prefix(3) + ["added"] + old[3..<39] + old[40...]
        let diff = PullRequestDiff("""
            @@ -3,0 +4 @@
            +added
            @@ -40 +40,0 @@
            -line 40
            """)
        var context = try PullRequestDiffContext(diff: diff, oldText: old.joined(separator: "\n"),
                                                 newText: new.joined(separator: "\n"))
        let before = try XCTUnwrap(context.gaps[0])
        let middle = try XCTUnwrap(context.gaps[1])
        let after = try XCTUnwrap(context.gaps[2])

        context.expand(before.new, from: .end)
        XCTAssertEqual(expandedLines(context, before: 0).map(\.old), [1, 2, 3])
        context.expand(middle.new, from: .end)
        let bottom = expandedLines(context, before: 1)
        XCTAssertEqual(bottom.compactMap(\.old), Array(20...39))
        XCTAssertEqual(bottom.compactMap(\.new), Array(21...40))
        guard case .hidden(let remainder) = context.sections(before: 1).first else {
            return XCTFail("Expected context between the first hunk and the newly visible lines.")
        }
        context.expand(remainder, from: .start)
        let expanded = expandedLines(context, before: 1)
        XCTAssertEqual(expanded.compactMap(\.old), Array(4...39))
        XCTAssertEqual(expanded.compactMap(\.new), Array(5...40))
        XCTAssertEqual(expanded.map(\.text), Array(old[3..<39]))
        XCTAssertEqual(Set(expanded.map(\.id)).count, expanded.count)
        XCTAssertEqual(expanded.first?.addresses, [.init(side: .left, number: 4), .init(side: .right, number: 5)])

        context.reveal([.init(side: .left, number: 64)])
        XCTAssertEqual(expandedLines(context, before: 2).compactMap(\.new), Array(59...65))
        XCTAssertNil(context.selection(from: .init(side: .left, number: 50), to: .init(side: .left, number: 64)))
        context.expand(after.new.lowerBound..<59, from: .start)
        let selected = try XCTUnwrap(context.selection(from: .init(side: .left, number: 64),
                                                       to: .init(side: .left, number: 50)))
        XCTAssertEqual(selected.lines.map(\.text), Array(old[49..<64]))
        XCTAssertEqual(expandedLines(context, before: 2).compactMap(\.old), Array(41...65))
    }

    func testContextDeclinesClippedHunksAndMismatchedFiles() throws {
        let complete = PullRequestDiff("@@ -1 +1 @@\n-before\n+after")
        XCTAssertNil(PullRequestDiff("@@ -1,2 +1,2 @@\n-before\n+after").contextGaps())
        XCTAssertNil(PullRequestDiff("@@ -5 +4 @@\n-before\n+after").contextGaps())
        XCTAssertNil(PullRequestDiff("@@ -1 +1 @@\n-before\n+after\n+extra").contextGaps())

        for (oldText, newText) in [("different\ntail\n", "after\ntail\n"),
                                   ("before\ntail\n", "after\nsecret change\n"),
                                   ("before\ntail\n", "after\ntail"),
                                   ("before\ncafe\u{301}\n", "after\ncafé\n")] {
            XCTAssertThrowsError(try PullRequestDiffContext(diff: complete, oldText: oldText, newText: newText)) {
                guard case PullRequestDiffContextError.mismatchedFiles = $0 else {
                    return XCTFail("Expected a mismatch, received \($0).")
                }
            }
        }

        let noNewline = PullRequestDiff("@@ -3 +3 @@\n-before\n+after\n\\ No newline at end of file")
        var context = try PullRequestDiffContext(diff: noNewline, oldText: "first\r\n\r\nbefore\r\n",
                                                 newText: "first\r\n\r\nafter")
        let prefix = try XCTUnwrap(context.gaps[0])
        context.expand(prefix.new, from: .end)
        XCTAssertEqual(expandedLines(context, before: 0).map(\.text), ["first", ""])
        XCTAssertNil(context.gaps[1])
    }

    func testRawPatchRecoveryReturnsOnlyTheNamedFileAndRecognizesBinaryMetadata() throws {
        let renamed = try file(path: "docs/new guide.md", previousPath: "docs/old guide.md")
        let binary = try file(path: "résumé.bin", additions: 0)
        let patch = #"""
            diff --git a/docs/other.md b/docs/other.md
            @@ -1 +1 @@
            -other old
            +other new
            diff --git a/docs/old guide.md b/docs/new guide.md
            similarity index 56%
            rename from docs/old guide.md
            rename to docs/new guide.md
            @@ -1 +1 @@
            -old
            +new
            diff --git "a/r\303\251sum\303\251.bin" "b/r\303\251sum\303\251.bin"
            Binary files differ
            """#
        XCTAssertEqual(PullRequestDiff.patch(for: renamed, in: patch), .text("@@ -1 +1 @@\n-old\n+new", partial: false))
        XCTAssertEqual(PullRequestDiff.patch(for: binary, in: patch), .binary)
        XCTAssertEqual(PullRequestDiff.patch(for: try file(path: "missing.md"), in: patch), .unavailable)
    }

    func testTreeFoldsFoldersAndPlacesFilesUnderTheirOwnParent() {
        let files = ["root.swift", "src/feature/patch.swift", "src/other.swift", "Tests/PatchTests.swift"]
        XCTAssertEqual(PullRequestFileTree.rows(for: files, collapsed: ["src/feature"]).map(\.path),
                       ["root.swift", "src", "src/feature", "src/other.swift", "Tests", "Tests/PatchTests.swift"])
        XCTAssertTrue(PullRequestFileTree.isTest(files[3]))
        XCTAssertFalse(PullRequestFileTree.isTest(files[1]))
    }

    func testExplicitCodeReadsWithoutACheckoutAndWritesOnlyTheValidatedGitHubViewedFile() async throws {
        let fixture = try Fixture()
        let reader = fixture.reader
        do {
            _ = try await reader.pullRequestFiles(in: fixture.details)
            XCTFail("The checkout API accepted a missing checkout.")
        } catch GitHubReader.ReadError.checkoutUnavailable {
        }

        let revision = try await reader.pullRequestCodeRevision(in: fixture.details)
        let page = try await reader.pullRequestCodeFiles(in: revision, commit: nil, page: 1)
        XCTAssertEqual(page.total, 2)
        XCTAssertNil(page.nextPage)
        XCTAssertEqual(page.files.map(\.path), ["@path with space.swift", "asset.bin"])
        let changed = try XCTUnwrap(page.files.first)
        let binary = try XCTUnwrap(page.files.last)
        let patch = try await reader.retryPullRequestCodePatch(binary, in: revision, commit: nil)
        XCTAssertEqual(patch, .binary)

        let commits = try await reader.pullRequestCodeCommits(in: revision)
        XCTAssertEqual(commits.map(\.id), [Fixture.head, Fixture.commit])
        let selected = try XCTUnwrap(commits.last)
        let commit = try await reader.pullRequestCodeFiles(in: revision, commit: selected, page: 1)
        XCTAssertEqual(commit.files.map(\.path), ["commit.swift"])
        XCTAssertNil(commit.total)

        let threads = try await reader.pullRequestCodeThreads(in: revision)
        XCTAssertEqual(threads.first?.anchor, .init(side: .left, number: 1))
        XCTAssertEqual(threads.first?.comments.nodes.first??.body, "check this")
        let comment = try XCTUnwrap(threads.first?.comments.nodes.first.flatMap { $0 })
        let discussion = try XCTUnwrap(comment.discussionURL(in: fixture.reference))
        XCTAssertEqual(discussion.absoluteString, "\(fixture.reference.url)#discussion_r123")
        XCTAssertEqual(PullRequestPanelLink(discussion)?.destination, .timeline)
        let otherPR = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/foreign/repo/pull/19"))
        XCTAssertNil(comment.discussionURL(in: otherPR))

        let viewed = try await reader.pullRequestCodeViewedFiles(in: revision)
        XCTAssertEqual(viewed.files[changed.path], .viewed)
        XCTAssertEqual(viewed.files[binary.path], .dismissed)
        XCTAssertFalse(viewed.partial)
        try await reader.setPullRequestCodeFileViewed(changed, viewed: true, in: revision, using: viewed)
        try await reader.setPullRequestCodeFileViewed(changed, viewed: false, in: revision, using: viewed)
        XCTAssertEqual(try fixture.mutations(), "mark\nunmark\n")

        try fixture.setMode("base-moved")
        let changedRevision = try await reader.pullRequestCodeRevision(in: fixture.details)
        do {
            _ = try await reader.pullRequestCodeFiles(in: changedRevision, commit: selected, page: 1)
            XCTFail("A commit from an earlier revision should be rejected.")
        } catch GitHubPullRequestFilesError.revisionChanged {
        }
        do {
            try await reader.setPullRequestCodeFileViewed(changed, viewed: true, in: changedRevision, using: viewed)
            XCTFail("Viewed state from an earlier revision should be rejected.")
        } catch GitHubPullRequestFilesError.revisionChanged {
        }
        XCTAssertEqual(try fixture.mutations(), "mark\nunmark\n")
    }

    func testCodePageRejectsHeadChangesDuringTheReadAndMismatchedRepository() async throws {
        let fixture = try Fixture()
        let reader = fixture.reader
        let revision = try await reader.pullRequestCodeRevision(in: fixture.details)
        try fixture.setMode("move-during-page")
        do {
            _ = try await reader.pullRequestCodeFiles(in: revision, commit: nil, page: 1)
            XCTFail("The page mixed file data from a changed revision.")
        } catch GitHubPullRequestFilesError.revisionChanged {
        }
        try fixture.setMode("wrong-repo")
        do {
            _ = try await reader.pullRequestCodeRevision(in: fixture.details)
            XCTFail("The response belonged to another repository.")
        } catch GitHubReader.ReadError.invalidResponse(.pullRequests) {
        }
    }

    func testContextReadsMergeBaseAndRenamedPathOrSelectedCommitAndParent() async throws {
        let fixture = try Fixture()
        let reader = fixture.reader
        let revision = try await reader.pullRequestCodeRevision(in: fixture.details)
        let page = try await reader.pullRequestCodeFiles(in: revision, commit: nil, page: 1)
        let renamed = try XCTUnwrap(page.files.first)
        let commits = try await reader.pullRequestCodeCommits(in: revision)
        let commit = try XCTUnwrap(commits.last)
        let commitPage = try await reader.pullRequestCodeFiles(in: revision, commit: commit, page: 1)
        let modified = try XCTUnwrap(commitPage.files.first)
        for (file, selected) in [(renamed, nil), (modified, commit)] {
            guard case let .text(patch, false) = file.patch else { return XCTFail("Expected a complete fixture patch.") }
            var context = try await reader.pullRequestCodeContext(
                for: file, diff: PullRequestDiff(patch), in: revision, commit: selected
            )
            let tail = try XCTUnwrap(context.gaps[1])
            context.expand(tail.new, from: .start)
            XCTAssertEqual(expandedLines(context, before: 1).map(\.text), ["tail"])
        }
    }

    func testContextRejectsUnverifiedContentAndAHeadChangeDuringTheRead() async throws {
        let fixture = try Fixture()
        let reader = fixture.reader
        let revision = try await reader.pullRequestCodeRevision(in: fixture.details)
        let page = try await reader.pullRequestCodeFiles(in: revision, commit: nil, page: 1)
        let file = try XCTUnwrap(page.files.first)
        guard case let .text(patch, false) = file.patch else { return XCTFail("Expected a complete fixture patch.") }
        let diff = PullRequestDiff(patch)
        try fixture.setMode("bad-blob")
        do {
            _ = try await reader.pullRequestCodeContext(for: file, diff: diff, in: revision, commit: nil)
            XCTFail("The blob claimed a hash that belongs to different text.")
        } catch PullRequestDiffContextError.fileUnavailable {
        }
        try fixture.setMode("move-during-context")
        do {
            _ = try await reader.pullRequestCodeContext(for: file, diff: diff, in: revision, commit: nil)
            XCTFail("The payload arrived after the head moved.")
        } catch GitHubPullRequestFilesError.revisionChanged {
        }
    }

    @MainActor
    func testPanelPrefetchJoinsOpenAndRevisitingFileUsesTheSamePatch() async throws {
        let fixture = try Fixture()
        let session = PullRequestCodeSession()
        try fixture.setMode("slow-page")
        async let warm: Void = session.prefetch(reader: fixture.reader, details: fixture.details)
        async let open: Void = session.activate(reader: fixture.reader, details: fixture.details, selectedCommit: nil, reveal: nil)
        _ = await (warm, open)
        let file = try XCTUnwrap(session.files.first)
        let requests = try fixture.requests()
        XCTAssertEqual(requests.filter { $0.contains("/files?") }.count, 1)
        XCTAssertEqual(requests.filter { $0.hasSuffix("pulls/18") }.count, 2)
        XCTAssertFalse(requests.contains("graphql"))

        XCTAssertTrue(session.isFolded(file.path))
        let reveal = PullRequestCodeReveal(path: file.path, line: 1)
        await session.activate(reader: fixture.reader, details: fixture.details, selectedCommit: nil, reveal: reveal)
        let first = try XCTUnwrap(session.selection)
        let document = session.document(for: file)
        XCTAssertFalse(session.isFolded(file.path))
        XCTAssertEqual(document.diff?.hunks.first?.lines.last?.text, "after")
        await session.activate(reader: fixture.reader, details: fixture.details, selectedCommit: nil, reveal: reveal)
        XCTAssertEqual(session.selection, first)
        XCTAssertTrue(session.document(for: file) === document)
        await session.activate(reader: fixture.reader, details: fixture.details, selectedCommit: nil,
                               reveal: PullRequestCodeReveal(path: file.path, line: 1))
        XCTAssertNotEqual(session.selection?.id, first.id)
        XCTAssertEqual(try fixture.requests(), requests)
    }

    @MainActor
    func testDetailsRevisionSkipsRedundantReadAndRejectsBaseMovement() async throws {
        let fixture = try Fixture()
        var details = fixture.details
        details.baseOID = String(repeating: "c", count: 40)
        details.changedFiles = 2
        let session = PullRequestCodeSession()
        await session.prefetch(reader: fixture.reader, details: details)
        XCTAssertEqual(session.files.count, 2)
        XCTAssertEqual(try fixture.requests(), [
            "repos/foreign/repo/pulls/18/files?per_page=30&page=1",
            "repos/foreign/repo/pulls/18",
        ])
        // A different base with the same head starts a new read. The fixture still serves the old base.
        details.baseOID = String(repeating: "d", count: 40)
        await session.prefetch(reader: fixture.reader, details: details)
        XCTAssertTrue(session.files.isEmpty)
        XCTAssertTrue(session.pageError is GitHubPullRequestFilesError)
        try fixture.setMode("base-moved")
        await session.activate(reader: fixture.reader, details: details, selectedCommit: nil, reveal: nil)
        XCTAssertEqual(session.snapshot?.base, details.baseOID)
    }

    @MainActor
    func testPanelRetainsManualCommitAcrossTabVisitsAndRetriesFailedPrefetch() async throws {
        let fixture = try Fixture()
        let session = PullRequestCodeSession()
        try fixture.setMode("page-failure")
        await session.prefetch(reader: fixture.reader, details: fixture.details)
        XCTAssertNotNil(session.pageError)
        XCTAssertTrue(session.files.isEmpty)
        try fixture.setMode("default")
        await session.activate(reader: fixture.reader, details: fixture.details, selectedCommit: nil, reveal: nil)
        XCTAssertNil(session.pageError)
        session.selectCommit(Fixture.commit)
        await session.loadSelection(reader: fixture.reader, details: fixture.details)
        XCTAssertEqual(session.files.map(\.path), ["commit.swift"])
        session.select(path: "commit.swift")
        let requests = try fixture.requests()
        await session.activate(reader: fixture.reader, details: fixture.details, selectedCommit: nil, reveal: nil)
        XCTAssertEqual(session.commitOID, Fixture.commit)
        XCTAssertEqual(session.selection?.path, "commit.swift")
        XCTAssertEqual(try fixture.requests(), requests)
        session.invalidate()
        XCTAssertNil(session.selection)
        XCTAssertTrue(session.files.isEmpty)
        await session.prefetch(reader: fixture.reader, details: fixture.details)
        XCTAssertEqual(session.files.count, 2)
        XCTAssertGreaterThan(try fixture.requests().count, requests.count)
    }

    private func expandedLines(_ context: PullRequestDiffContext, before index: Int) -> [PullRequestDiff.Line] {
        context.sections(before: index).flatMap { section in
            if case .lines(_, let lines) = section { return lines }
            return []
        }
    }

    private func file(path: String, previousPath: String? = nil, additions: Int = 1) throws -> GitHubPullRequestFile {
        var raw: [String: Any] = [
            "filename": path, "status": "modified", "additions": additions, "deletions": additions, "patch_too_large": false,
        ]
        raw["previous_filename"] = previousPath
        return try JSONDecoder().decode(GitHubPullRequestFile.self, from: JSONSerialization.data(withJSONObject: raw))
    }

    private final class Fixture {
        static let head = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        static let commit = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

        let root: URL
        let reader: GitHubReader
        let reference: GitHubPullRequestReference
        let details: GitHubPullRequestDetails

        init() throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("pr-code-\(UUID())")
            self.root = root
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let gh = root.appendingPathComponent("gh")
            try Data(Self.script.utf8).write(to: gh)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
            reader = GitHubReader(directory: root.appendingPathComponent("nonexistent-checkout").path, environment: [
                "PATH": root.path + ":/usr/bin:/bin",
                "PR_CODE_FIXTURE": root.path,
                "GH_REPO": "malicious/other",
                "GIT_DIR": root.appendingPathComponent(".git").path,
            ])
            let reference = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/foreign/repo/pull/18"))
            self.reference = reference
            let pr = GitHubPullRequest(number: 18, title: "Remote change", state: "OPEN", isDraft: false, author: nil)
            details = GitHubPullRequestDetails(
                pullRequest: pr, reference: reference, headRef: "code", headOID: Self.head, baseRef: "main", body: "", checks: []
            )
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func setMode(_ mode: String) throws {
            try Data(mode.utf8).write(to: root.appendingPathComponent("mode"))
        }

        func requests() throws -> [String] {
            try String(contentsOf: root.appendingPathComponent("requests"), encoding: .utf8)
                .split(separator: "\n").map(String.init)
        }

        func mutations() throws -> String {
            try String(contentsOf: root.appendingPathComponent("mutations"), encoding: .utf8)
        }

        private static let script = #"""
            #!/bin/sh
            set -eu
            test "$PWD" = /
            test -z "${GH_REPO-}${GIT_DIR-}"
            test "$GH_HOST" = github.com
            test "$1" = api
            test "$3 $4" = "--hostname github.com"
            head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
            base=cccccccccccccccccccccccccccccccccccccccc
            oid=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
            parent=dddddddddddddddddddddddddddddddddddddddd
            merge_base=ffffffffffffffffffffffffffffffffffffffff
            url=https://github.com/foreign/repo/pull/18
            mode=default
            [ ! -f "$PR_CODE_FIXTURE/mode" ] || mode=$(cat "$PR_CODE_FIXTURE/mode")
            case "$mode" in
                base-moved) base=dddddddddddddddddddddddddddddddddddddddd ;;
                wrong-repo) url=https://github.com/other/repo/pull/18 ;;
                head-moved) head=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee ;;
            esac
            printf '%s\n' "$2" >> "$PR_CODE_FIXTURE/requests"
            case "$2" in
                repos/foreign/repo/pulls/18)
                    case "$7" in
                        --jq)
                            printf '{"number":18,"html_url":"%s","head":{"sha":"%s"},"base":{"sha":"%s"},"changed_files":2}' "$url" "$head" "$base"
                            ;;
                        -H)
                            test "$8" = "Accept: application/vnd.github.diff"
                            cat <<'DIFF'
            diff --git a/asset.bin b/asset.bin
            Binary files differ
            DIFF
                            ;;
                        *) exit 70 ;;
                    esac
                    ;;
                'repos/foreign/repo/pulls/18/files?per_page=30&page=1')
                    if [ "$mode" = slow-page ]; then sleep 0.1; fi
                    if [ "$mode" = page-failure ]; then exit 1; fi
                    if [ "$mode" = move-during-page ]; then printf head-moved > "$PR_CODE_FIXTURE/mode"; fi
                    printf '%s' '[{"filename":"@path with space.swift","previous_filename":"old ? #é.swift","status":"renamed","additions":1,"deletions":1,"patch":"@@ -1 +1 @@\n-before\n+after","patch_too_large":false},{"filename":"asset.bin","status":"modified","additions":0,"deletions":0,"patch_too_large":false}]'
                    ;;
                "repos/foreign/repo/commits/$oid?per_page=30&page=1")
                    printf '{"sha":"%s","files":%s}' "$oid" '[{"filename":"commit.swift","status":"modified","additions":1,"deletions":1,"patch":"@@ -1 +1 @@\n-commit-before\n+commit-after","patch_too_large":false}]'
                    ;;
                "repos/foreign/repo/commits/$oid")
                    printf '{"sha":"%s","parents":["%s"]}' "$oid" "$parent"
                    ;;
                "repos/foreign/repo/compare/$base...$head?per_page=1&page=2")
                    printf '{"mergeBase":"%s"}' "$merge_base"
                    ;;
                graphql)
                    test "$5" = -f
                    case "$6" in
                        *'entries: commits('*)
                            if [ "$#" -eq 16 ]; then
                                test "${16}" = after=next
                                nodes=$(printf '[{"commit":{"oid":"%s","messageHeadline":"Latest"}}]' "$head")
                                page='{"hasNextPage":false,"endCursor":null}'
                            else
                                nodes=$(printf '[{"commit":{"oid":"%s","messageHeadline":"Earlier"}}]' "$oid")
                                page='{"hasNextPage":true,"endCursor":"next"}'
                            fi
                            ;;
                        *'entries: files('*)
                            nodes='[{"path":"@path with space.swift","viewerViewedState":"VIEWED"},{"path":"asset.bin","viewerViewedState":"DISMISSED"}]'
                            page='{"hasNextPage":false,"endCursor":null}'
                            ;;
                        *'entries: reviewThreads('*)
                            nodes='[{"id":"thread","path":"@path with space.swift","line":1,"diffSide":"LEFT","isOutdated":false,"isResolved":false,"comments":{"nodes":[{"id":"comment","body":"check this","author":{"login":"reviewer"},"url":"https://github.com/foreign/repo/pull/18/files#discussion_r123"}],"pageInfo":{"hasNextPage":false,"endCursor":null}}}]'
                            page='{"hasNextPage":false,"endCursor":null}'
                            ;;
                        *'old: object(expression:'*)
                            test "$7 $8 $9 ${10}" = "-f owner=foreign -f name=repo"
                            test "${11} ${12}" = "--jq .data.repository"
                            case "$6" in
                                *"old: object(expression: \"$merge_base:old ? #\\u00e9.swift\")"*"new: object(expression: \"$head:@path with space.swift\")"*)
                                    old_word=before new_word=after
                                    old_blob=985885595a5fa950514e5db2b07305da6795f929
                                    new_blob=e644e936cd40ea2b9bcfb9546ef9fa37e3bc6664
                                    ;;
                                *"old: object(expression: \"$parent:commit.swift\")"*"new: object(expression: \"$oid:commit.swift\")"*)
                                    old_word=commit-before new_word=commit-after
                                    old_blob=7e2451a90169de2f8b7515931499ab624a02c53d
                                    new_blob=14df73ef499823a0daf51b70bba852a9d6cbc21f
                                    ;;
                                *) exit 73 ;;
                            esac
                            if [ "$mode" = bad-blob ]; then old_blob=$new_blob; fi
                            if [ "$mode" = move-during-context ]; then printf head-moved > "$PR_CODE_FIXTURE/mode"; fi
                            printf '{"nameWithOwner":"Foreign/Repo","old":{"oid":"%s","text":"%s\\ntail\\n","byteSize":%s,"isBinary":false,"isTruncated":false},"new":{"oid":"%s","text":"%s\\ntail\\n","byteSize":%s,"isBinary":false,"isTruncated":false}}' \
                                "$old_blob" "$old_word" "$((${#old_word} + 6))" "$new_blob" "$new_word" "$((${#new_word} + 6))"
                            exit 0
                            ;;
                        *'unmarkFileAsViewed('*|*'markFileAsViewed('*)
                            test "$7 $8 $9 ${10}" = "-f id=PR_18 -f path=@path with space.swift"
                            case "$6" in
                                *'unmarkFileAsViewed('*) printf 'unmark\n' >> "$PR_CODE_FIXTURE/mutations" ;;
                                *) printf 'mark\n' >> "$PR_CODE_FIXTURE/mutations" ;;
                            esac
                            printf '{"clientMutationId":null}'
                            exit 0
                            ;;
                        *) exit 71 ;;
                    esac
                    test "$7 $8 $9 ${10} ${11} ${12}" = "-f owner=foreign -f name=repo -F number=18"
                    printf '{"id":"PR_18","url":"%s","headRefOid":"%s","baseRefOid":"%s","entries":{"nodes":%s,"pageInfo":%s}}' "$url" "$head" "$base" "$nodes" "$page"
                    ;;
                *) exit 72 ;;
            esac
            """#
    }
}
