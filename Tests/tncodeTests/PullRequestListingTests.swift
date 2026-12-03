import Foundation
import XCTest
@testable import tncode

@MainActor
final class PullRequestListingTests: XCTestCase {
    func testAllProjectsDeduplicateRepositoriesAndKeepSameNumberTabsIndependent() async throws {
        let fixture = try Fixture()
        let first = try fixture.makeProject("first")
        let mirror = try fixture.makeProject("mirror", remote: "first")
        let second = try fixture.makeProject("second")
        try fixture.writePage("first", nodes: [
            node("first", 42, author: "viewer", checks: "SUCCESS", review: "APPROVED", size: 7),
            node("first", 40, author: "viewer", checks: "FAILURE", size: 22),
        ], cursor: "first-next")
        try fixture.writePage("first-more", nodes: [
            node("first", 42, author: "viewer", checks: "SUCCESS", review: "APPROVED", size: 7),
            node("first", 39, author: "viewer", checks: "SUCCESS", review: "APPROVED", size: 2),
        ])
        try fixture.writePage("second", nodes: [
            node("second", 42, author: "contributor", reviewer: "fixture/team", checks: "PENDING", review: "REVIEW_REQUIRED"),
            node("second", 31, author: "contributor"),
        ])
        try fixture.writePage("second-reviewing", nodes: [["number": 42]], search: true)
        try fixture.writePage("second-search", nodes: [], search: true)
        let model = fixture.model()
        await model.discover([first, mirror, second])
        await model.load(model.request)

        XCTAssertEqual(model.repositories.count, 3)
        XCTAssertEqual(model.scopedSources.map(\.project.projectID), [first.projectID, second.projectID])
        XCTAssertEqual(model.groups.map(\.id), [.authored, .reviewRequested, .others])
        XCTAssertEqual(model.groups.map { $0.entries.map(\.reference.number) }, [[42, 40], [42], [31]])
        XCTAssertEqual(model.groups[1].entries.first?.details.review, .required)
        XCTAssertTrue(model.canLoadMore)
        model.loadMore()
        await model.load(model.request)
        XCTAssertEqual(model.groups.first?.entries.map(\.reference.number), [39, 42, 40])
        XCTAssertFalse(model.canLoadMore)

        let sameNumbers = model.entries.filter { $0.reference.number == 42 }
        XCTAssertEqual(sameNumbers.count, 2)
        let a = try XCTUnwrap(sameNumbers.first?.reference)
        let b = try XCTUnwrap(sameNumbers.last?.reference)
        XCTAssertTrue(model.show(a))
        XCTAssertTrue(model.show(b))
        XCTAssertEqual(model.tabs.map(\.source.project.projectID), [first.projectID, second.projectID])
        XCTAssertEqual(model.selected?.reference, b)
        XCTAssertEqual(try PromptLink(url: b.threadCheckoutURL).pullRequest, b)
        XCTAssertTrue(try fixture.commands().contains(#"review-requested:"viewer""#))

        model.update {
            $0.repository = "fixture/second"
            $0.text = "logi"
        }
        await model.load(model.request)
        XCTAssertEqual(Set(model.entries.map(\.reference.number)), [31, 42])
        XCTAssertEqual(model.selected?.reference, b)

        model.update {
            $0.repository = nil
            $0.text = ""
            $0.projectID = mirror.projectID
        }
        await model.load(model.request)
        XCTAssertEqual(model.scopedSources.first?.project.projectID, mirror.projectID)
        XCTAssertEqual(model.entries.map(\.reference.repository.slug), ["fixture/first", "fixture/first"])
        XCTAssertEqual(model.selected?.reference, b)
        model.close(try XCTUnwrap(model.selected))
        XCTAssertEqual(model.selected?.reference, a)
        model.hideDetails()
        XCTAssertNil(model.selected)
        XCTAssertEqual(model.tabs.map(\.reference), [a])
    }

    func testSearchAndHostedFacetsUseResolvedGitHubQualifiersAndKnownRepository() async throws {
        let fixture = try Fixture()
        let first = try fixture.makeProject("first")
        let second = try fixture.makeProject("second")
        try fixture.writePage("second-search", nodes: [
            node("second", 42, author: "viewer", reviewer: "other", draft: true, checks: "FAILURE",
                 review: "CHANGES_REQUESTED", labels: ["bug"]),
            node("second", 17, author: "other", reviewer: "other", draft: true, checks: "SUCCESS"),
        ], search: true)
        try fixture.writePage("second-number", nodes: [node("second", 42, author: "viewer")], exact: true)
        let model = fixture.model()
        model.update {
            $0.repository = "fixture/first"
            $0.text = #"fix login repo:fixture/second state:all author:@me reviewer:other label:bug,"high priority" -label:wip draft:true review:changes-requested checks:failing"#
        }
        await model.discover([first, second])
        await model.load(model.request)
        XCTAssertEqual(model.entries.map(\.reference.number), [42])
        let commands = try fixture.commands()
        XCTAssertFalse(commands.contains("repo:fixture/first"))
        XCTAssertTrue(commands.contains(#"search=repo:fixture/second is:pr draft:true review:changes_requested status:failure author:"viewer" review-requested:"other" label:"bug","high priority" -label:"wip" "fix login" sort:updated-desc"#))
        let labels = try await model.filterOptions(.label, matching: "bug")
        XCTAssertEqual(labels.values, ["bug", "security bug"])
        let reviewers = try await model.filterOptions(.reviewer, matching: "other")
        XCTAssertEqual(reviewers.values, ["other", "other-bot"])
        XCTAssertTrue(reviewers.hasMore)
        XCTAssertTrue(try fixture.commands().contains("text=other"))

        model.update {
            $0.repository = "fixture/second"
            $0.text = "#42"
        }
        await model.load(model.request)
        XCTAssertEqual(model.entries.map(\.reference.number), [42])
        XCTAssertTrue(try fixture.commands().contains("number=42"))
    }

    func testSavedViewsRestoreFiltersSortAndScopesAndKeepTheSelectedPR() async throws {
        let fixture = try Fixture()
        let project = try fixture.makeProject("first")
        try fixture.writePage("first", nodes: [node("first", 42, author: "viewer")])
        let model = fixture.model()
        await model.discover([project])
        await model.load(model.request)
        let reference = try XCTUnwrap(model.entries.first?.reference)
        XCTAssertTrue(model.show(reference))
        model.update {
            $0.projectID = project.projectID
            $0.involvement = .reviewing
            $0.sort = .blocked
            $0.state = .all
            $0.labels = ["bug", "docs"]
            $0.text = "login"
        }
        let savedPreferences = model.preferences
        XCTAssertTrue(model.saveView(named: " Review queue "))
        let view = try XCTUnwrap(model.activeSavedView)
        XCTAssertFalse(model.saveView(named: "review queue"))
        XCTAssertTrue(model.saveView(named: "Team reviews", renaming: view.id))
        model.update { $0 = .init() }
        XCTAssertEqual(model.selected?.reference, reference)
        model.applyView(try XCTUnwrap(model.views.first))
        XCTAssertEqual(model.preferences, savedPreferences)
        XCTAssertEqual(model.selected?.reference, reference)

        let reopened = fixture.model()
        XCTAssertEqual(reopened.preferences, savedPreferences)
        XCTAssertEqual(reopened.views.map(\.name), ["Team reviews"])
        XCTAssertNil(reopened.selected)
        reopened.update { $0.labels = ["docs", "BUG"] }
        XCTAssertTrue(try XCTUnwrap(reopened.activeSavedView).preferences.matches(reopened.preferences))
        reopened.update { $0.sort = .oldest }
        reopened.updateView(try XCTUnwrap(reopened.views.first))
        XCTAssertEqual(fixture.model().views.first?.preferences.sort, .oldest)
        reopened.deleteView(try XCTUnwrap(reopened.views.first))
        XCTAssertTrue(fixture.model().views.isEmpty)
    }

    private func node(
        _ repository: String, _ number: Int, author: String, reviewer: String? = nil, draft: Bool = false,
        checks: String? = nil, review: String? = nil, size: Int = 12, labels: [String] = []
    ) -> [String: Any] {
        var value: [String: Any] = [
            "number": number, "repository": ["nameWithOwner": "Fixture/\(repository)"], "title": "Fix login",
            "state": "OPEN", "isDraft": draft, "author": ["login": author], "mergeable": "MERGEABLE",
            "createdAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-02T00:00:00Z",
            "additions": size, "deletions": 0, "headRefName": "fix/login", "baseRefName": "main",
            "labels": ["nodes": labels.map { ["name": $0] }],
        ]
        if let reviewer {
            value["reviewRequests"] = ["nodes": [["requestedReviewer": [reviewer.contains("/") ? "combinedSlug" : "login": reviewer]]]]
        }
        if let checks { value["commits"] = ["nodes": [["commit": ["statusCheckRollup": ["state": checks]]]]] }
        if let review { value["reviewDecision"] = review }
        return value
    }
}

@MainActor
private final class Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let defaultsName = "PullRequestListingTests-\(UUID())"
    let defaults: UserDefaults

    init() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let gh = root.appendingPathComponent("gh")
        try """
            #!/bin/sh
            set -eu
            [ "$1" = api ] && [ "$2" = graphql ] && [ "$3" = --hostname ] && [ "$4" = github.com ] || exit 99
            printf '%s\\n' "$*" >> "$FIXTURE/commands"
            if [ "$6" = 'query=query { viewer { login } }' ]; then
                printf '%s\\n' '{"data":{"viewer":{"login":"viewer"}}}'
                exit 0
            fi
            case "$6" in
                *mentionableUsers*) printf '%s\\n' '{"data":{"repository":{"nameWithOwner":"Fixture/second","options":{"pageInfo":{"hasNextPage":true},"nodes":[{"value":"other-bot"}]}}}}'; exit 0 ;;
                *'options: labels'*) printf '%s\\n' '{"data":{"repository":{"nameWithOwner":"Fixture/second","options":{"pageInfo":{"hasNextPage":false},"nodes":[{"value":"security bug"},{"value":"BUG"}]}}}}'; exit 0 ;;
            esac
            name=""
            suffix=""
            for arg in "$@"; do
                case "$arg" in
                    name=*) name="${arg#name=}" ;;
                    'search=repo:fixture/second '*) name=second; suffix=-search ;;
                    after=first-next) suffix=-more ;;
                    number=42) suffix=-number ;;
                esac
            done
            [ -n "$name" ] || exit 98
            case "$6" in
                *'first: 100'*) suffix=-reviewing ;;
            esac
            cat "$FIXTURE/$name$suffix.json"
            """.write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
    }

    deinit {
        UserDefaults(suiteName: defaultsName)?.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: root)
    }

    func model() -> PullRequestListModel {
        let environment = ["PATH": "\(root.path):/usr/bin:/bin", "FIXTURE": root.path]
        return PullRequestListModel(store: .init(defaults: defaults)) { path in
            GitHubReader(directory: path, environment: environment)
        }
    }

    func makeProject(_ title: String, remote: String? = nil) throws -> PullRequestProjectSource {
        let path = root.appendingPathComponent(title, isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        for arguments in [["init", "--quiet"], ["remote", "add", "origin", "https://github.com/fixture/\(remote ?? title).git"]] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.currentDirectoryURL = path
            git.arguments = arguments
            try git.run()
            git.waitUntilExit()
            XCTAssertEqual(git.terminationStatus, 0)
        }
        return .init(projectID: UUID(), title: title, directory: path.path)
    }

    func writePage(
        _ name: String, nodes: [[String: Any]], cursor: String? = nil, search: Bool = false, exact: Bool = false
    ) throws {
        var data: [String: Any] = ["viewer": ["login": "viewer"]]
        let page: [String: Any] = [
            "nodes": nodes, "pageInfo": ["hasNextPage": cursor != nil, "endCursor": cursor as Any? ?? NSNull()],
        ]
        if search { data["items"] = page }
        else if exact { data["repository"] = ["target": nodes.first as Any? ?? NSNull()] }
        else { data["repository"] = ["items": page] }
        try JSONSerialization.data(withJSONObject: ["data": data]).write(to: root.appendingPathComponent("\(name).json"))
    }

    func commands() throws -> String {
        try String(contentsOf: root.appendingPathComponent("commands"), encoding: .utf8)
    }
}
