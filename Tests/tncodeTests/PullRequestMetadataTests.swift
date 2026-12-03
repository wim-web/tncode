import Foundation
import XCTest
@testable import tncode

final class PullRequestMetadataTests: XCTestCase {
    func testPermissionsAreCheckedBeforeEveryWrite() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }

        let denied = try await fixture.reader.pullRequestMetadata(for: fixture.reference)
        XCTAssertFalse(denied.canEdit)
        XCTAssertFalse(denied.canChangeBase)
        XCTAssertFalse(denied.canLabel)
        XCTAssertFalse(denied.canRequestReview)

        try await fixture.expectDenied(.title(from: "Draft", to: "Revised"))
        try await fixture.expectDenied(.description(from: "Original body", to: "Revised body"))
        try await fixture.expectDenied(.base(from: "main", to: "release"))
        try await fixture.expectDenied(.label("Needs review", applied: true))
        try await fixture.expectDenied(.reviewer(.user(login: "reader"), requested: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.writeLog.path))

        try fixture.configure(permission: "TRIAGE", canEdit: true)
        let triage = try await fixture.reader.pullRequestMetadata(for: fixture.reference)
        XCTAssertTrue(triage.canEdit)
        XCTAssertTrue(triage.canChangeBase)
        XCTAssertTrue(triage.canLabel)
        XCTAssertFalse(triage.canRequestReview)
        try await fixture.expectDenied(.reviewer(.user(login: "reader"), requested: true))

        try fixture.configure(permission: "WRITE", canEdit: true, state: "MERGED")
        try await fixture.expectDenied(.base(from: "main", to: "release"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.writeLog.path))
    }

    func testSearchThenEditRoundTripThroughExplicitGitHubEndpoints() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.configure(permission: "MAINTAIN", canEdit: true)
        let before = try await fixture.reader.pullRequestMetadata(for: fixture.reference)
        XCTAssertTrue(before.canRequestReview)
        XCTAssertEqual(before.author, "author")
        XCTAssertEqual(before.createdAt, Date(timeIntervalSince1970: 1_704_067_200))
        XCTAssertEqual([before.additions, before.deletions, before.changedFiles], [32, 4, 2])
        XCTAssertEqual(before.reviews.map(\.state), [.approved])

        let branches = try await fixture.reader.pullRequestMetadataCandidates(.base, matching: "release", for: fixture.reference)
        XCTAssertEqual(branches.values, [.branch("release/2026")])
        XCTAssertFalse(branches.hasMore)
        let labels = try await fixture.reader.pullRequestMetadataCandidates(.labels, matching: "space", for: fixture.reference)
        XCTAssertEqual(labels.values, [.label(.init(name: "with space/#", color: "ff0033"))])
        let users = try await fixture.reader.pullRequestMetadataCandidates(.reviewers, matching: "Read", for: fixture.reference)
        XCTAssertEqual(users.values, [.reviewer(.user(login: "reader"), displayName: "Reader Name")])
        XCTAssertTrue(users.hasMore)

        let description = "@literal\r\n\r\n**Markdown** and `code`\r\n\r\n  - [ ] Review"
        let edits: [GitHubPullRequestMetadataChange] = [
            .title(from: before.title, to: "Revised title"),
            .description(from: before.body, to: description),
            .base(from: before.baseRef, to: "release/2026"),
            .label("with space/#", applied: true),
            .reviewer(.user(login: "reader"), requested: true),
        ]
        for edit in edits {
            try await fixture.reader.changePullRequestMetadata(edit, for: fixture.reference)
        }
        let revised = try await fixture.reader.pullRequestMetadata(for: fixture.reference)
        XCTAssertEqual(revised.title, "Revised title")
        XCTAssertEqual(revised.body, description)
        XCTAssertEqual(revised.baseRef, "release/2026")
        XCTAssertEqual(revised.labels.map(\.name), ["with space/#"])
        XCTAssertEqual(Set(revised.reviewers), [.team(slug: "maintainers"), .user(login: "reader")])

        let task = try XCTUnwrap(PullRequestMarkdownBlock.parse(revised.body, baseURL: fixture.reference.url)
            .compactMap(\.task).first)
        let checked = try XCTUnwrap(task.settingChecked(true, in: revised.body, expected: description))
        try await fixture.reader.changePullRequestMetadata(.description(from: revised.body, to: checked), for: fixture.reference)
        let saved = try await fixture.reader.pullRequestMetadata(for: fixture.reference)
        XCTAssertEqual(Array(saved.body.utf8), Array("@literal\r\n\r\n**Markdown** and `code`\r\n\r\n  - [x] Review".utf8))

        do {
            try await fixture.reader.changePullRequestMetadata(.description(from: description, to: "stale"), for: fixture.reference)
            XCTFail("Writing over a concurrent description change should fail")
        } catch GitHubPullRequestMetadataError.changed {}

        for edit: GitHubPullRequestMetadataChange in [
            .description(from: checked, to: ""),
            .label("with space/#", applied: false),
            .reviewer(.user(login: "reader"), requested: false),
            .reviewer(.team(slug: "maintainers"), requested: false),
        ] {
            try await fixture.reader.changePullRequestMetadata(edit, for: fixture.reference)
        }
        let final = try await fixture.reader.pullRequestMetadata(for: fixture.reference)
        XCTAssertEqual(final.body, "")
        XCTAssertTrue(final.labels.isEmpty)
        XCTAssertTrue(final.reviewers.isEmpty)
        XCTAssertEqual(try String(contentsOf: fixture.writeLog, encoding: .utf8).split(separator: "\n").count, 10)
    }

    private struct Fixture {
        let root: URL
        let reader: GitHubReader
        let reference = GitHubPullRequestReference(url: "https://github.com/fixture/workspace/pull/21")!
        var writeLog: URL { root.appendingPathComponent("writes") }

        init() throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pr-metadata-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let cli = root.appendingPathComponent("gh")
            try Self.script.write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            reader = GitHubReader(directory: root.path, environment: ["PATH": root.path + ":/usr/bin:/bin"])
            try configure(permission: "READ", canEdit: false)
        }

        func configure(permission: String, canEdit: Bool, state: String = "OPEN") throws {
            let item: [String: Any] = [
                "number": reference.number,
                "url": reference.url.absoluteString,
                "viewerCanUpdate": canEdit,
                "title": "Draft",
                "body": "Original body",
                "state": state,
                "baseRefName": "main",
                "author": ["login": "author"],
                "createdAt": "2024-01-01T00:00:00Z",
                "additions": 32, "deletions": 4, "changedFiles": 2,
                "labels": ["nodes": []],
                "latestReviews": ["nodes": [
                    ["author": ["login": "approved-reviewer"], "state": "APPROVED", "isMinimized": false],
                    ["author": ["login": "minimized-reviewer"], "state": "COMMENTED", "isMinimized": true],
                ]],
                "reviewRequests": ["nodes": [["requestedReviewer": ["__typename": "Team", "slug": "maintainers"]]]],
            ]
            let data = try JSONSerialization.data(withJSONObject: ["viewerPermission": permission, "pullRequest": item])
            try data.write(to: root.appendingPathComponent("metadata.json"))
        }

        func expectDenied(_ change: GitHubPullRequestMetadataChange) async throws {
            do {
                try await reader.changePullRequestMetadata(change, for: reference)
                XCTFail("GitHub permission check should deny the edit")
            } catch GitHubReader.ReadError.accessDenied {}
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }

        private static let script = #"""
        #!/usr/bin/ruby
        require 'json'

        def option(name)
          ARGV.fetch(ARGV.index(name) + 1)
        end

        abort unless ARGV[0] == 'api' && option('--hostname') == 'github.com'
        path = ARGV[1]
        data = JSON.parse(File.read('metadata.json'))
        item = data.fetch('pullRequest')
        if path == 'graphql'
          query, owner, repo = ARGV.values_at(5, 7, 9)
          abort unless owner == 'owner=fixture' && repo == 'name=workspace'
          if query.include?('query NativePullRequestMetadataCandidates(')
            field, expected, node, more =
              if query.include?('refs(refPrefix: "refs/heads/"')
                ['refs', 'release', { name: 'release/2026' }, false]
              elsif query.include?('labels(first:')
                ['labels', 'space', { name: 'with space/#', color: 'ff0033' }, false]
              elsif query.include?('assignableUsers(first:')
                ['assignableUsers', 'Read', { login: 'reader', name: 'Reader Name' }, true]
              else
                abort
              end
            abort unless ARGV.last == "search=#{expected}"
            data = { field => { nodes: [node], pageInfo: { hasNextPage: more } } }
          else
            abort unless query.include?('query NativePullRequestMetadata(') && ARGV.last == 'number=21'
          end
          puts JSON.generate(data: { repository: data })
          exit
        end

        method = option('--method')
        abort unless !ARGV.include?('--input') || option('--header') == 'Content-Type: application/json'
        payload = ARGV.include?('--input') ? JSON.parse(File.read(option('--input'))) : {}
        labels = item.fetch('labels').fetch('nodes')
        reviewers = item.fetch('reviewRequests').fetch('nodes')
        case [method, path]
        when ['PATCH', 'repos/fixture/workspace/pulls/21']
          mapping = { 'title' => 'title', 'body' => 'body', 'base' => 'baseRefName' }
          abort unless payload.size == 1
          payload.each { |key, value| item[mapping.fetch(key)] = value }
        when ['POST', 'repos/fixture/workspace/issues/21/labels']
          labels.concat(payload.fetch('labels').map { |label| { 'name' => label } })
        when ['DELETE', 'repos/fixture/workspace/issues/21/labels/with%20space%2F%23']
          labels.reject! { |label| label.fetch('name') == 'with space/#' }
        when ['POST', 'repos/fixture/workspace/pulls/21/requested_reviewers'],
             ['DELETE', 'repos/fixture/workspace/pulls/21/requested_reviewers']
          if payload.key?('team_reviewers')
            abort unless method != 'DELETE' || payload.fetch('reviewers') == []
            key, type, value = ['slug', 'Team', payload.fetch('team_reviewers').fetch(0)]
          else
            abort unless payload.size == 1
            key, type, value = ['login', 'User', payload.fetch('reviewers').fetch(0)]
          end
          reviewer = { 'requestedReviewer' => { '__typename' => type, key => value } }
          method == 'POST' ? reviewers.push(reviewer) : reviewers.delete(reviewer)
        else
          abort "unexpected fake gh request #{method} #{path}"
        end

        File.write('metadata.json', JSON.generate(data))
        File.open('writes', 'a') { |file| file.puts("#{method} #{path}") }
        puts '{}'
        """#
    }
}
