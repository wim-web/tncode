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
            url=https://github.com/foreign/repo/pull/18
            mode=default
            [ ! -f "$PR_CODE_FIXTURE/mode" ] || mode=$(cat "$PR_CODE_FIXTURE/mode")
            case "$mode" in
                base-moved) base=dddddddddddddddddddddddddddddddddddddddd ;;
                wrong-repo) url=https://github.com/other/repo/pull/18 ;;
                head-moved) head=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee ;;
            esac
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
                    if [ "$mode" = move-during-page ]; then printf head-moved > "$PR_CODE_FIXTURE/mode"; fi
                    printf '%s' '[{"filename":"@path with space.swift","status":"modified","additions":1,"deletions":1,"patch":"@@ -1 +1 @@\n-before\n+after","patch_too_large":false},{"filename":"asset.bin","status":"modified","additions":0,"deletions":0,"patch_too_large":false}]'
                    ;;
                "repos/foreign/repo/commits/$oid?per_page=30&page=1")
                    printf '{"sha":"%s","files":%s}' "$oid" '[{"filename":"commit.swift","status":"added","additions":1,"deletions":0,"patch":"@@ -0,0 +1 @@\n+added","patch_too_large":false}]'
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
                            nodes='[{"id":"thread","path":"@path with space.swift","line":1,"diffSide":"LEFT","isOutdated":false,"isResolved":false,"comments":{"nodes":[{"id":"comment","body":"check this","author":{"login":"reviewer"}}],"pageInfo":{"hasNextPage":false,"endCursor":null}}}]'
                            page='{"hasNextPage":false,"endCursor":null}'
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
