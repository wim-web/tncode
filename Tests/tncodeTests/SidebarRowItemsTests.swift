import XCTest
@testable import tncode

/// The items on a sidebar row besides its pull requests, as T3 Code's default layout has them: the machine, running
/// terminals and subagents, and linked issues.
@MainActor
final class SidebarRowItemsTests: XCTestCase {
    func testMachineKindFollowsTheAppleProductNameOrModelIdentifier() {
        typealias Machine = SidebarEnvironment.Machine
        XCTAssertEqual(Machine(productName: "MacBook Pro (14-inch, 2021)"), .laptop)
        XCTAssertEqual(Machine(productName: "MacBookAir10,1"), .laptop)
        XCTAssertEqual(Machine(productName: "Mac mini (2023)"), .macMini)
        XCTAssertEqual(Machine(productName: "Macmini9,1"), .macMini)
        XCTAssertEqual(Machine(productName: "Mac Studio (2023)"), .macStudio)
        XCTAssertEqual(Machine(productName: "iMac (24-inch, M1, 2021)"), .desktop)
        XCTAssertEqual(Machine(productName: "MacPro7,1"), .desktop)
        XCTAssertNil(Machine(productName: "Mac14,3"), "A bare model identifier says nothing of the machine.")
        XCTAssertFalse(SidebarEnvironment.local.label.isEmpty)
    }

    func testIssueBadgeShowsTheNumberOrTheCount() throws {
        XCTAssertNil(SidebarIssueBadge([]))
        let first = try issue(12, "Fix the build")
        let single = try XCTUnwrap(SidebarIssueBadge([first]))
        XCTAssertEqual(single.text, "12")
        XCTAssertEqual(single.label, String(localized: "Issue #\(12): \("Fix the build")"))
        let several = try XCTUnwrap(SidebarIssueBadge([first, try issue(13, "Ship it")]))
        XCTAssertEqual(several.text, "+2")
        XCTAssertEqual(several.label, String(localized: "\(2) linked issues"))
    }

    func testRunningWorkLabelsCountOneOrMany() {
        XCTAssertEqual(SidebarRunningWork.subagentsLabel(1), String(localized: "1 subagent running"))
        XCTAssertEqual(SidebarRunningWork.subagentsLabel(3), String(localized: "\(3) subagents running"))
        XCTAssertEqual(SidebarRunningWork.terminalsLabel(1), String(localized: "1 terminal process running. Open terminal"))
        XCTAssertEqual(SidebarRunningWork.terminalsLabel(2),
                       String(localized: "\(2) terminal processes running. Open terminal"))
    }

    func testPullRequestBadgeOpensItsCurrentPullRequest() throws {
        let merged = try pullRequest(41, "merged", finishedAt: 100)
        let open = try pullRequest(42, "open")
        XCTAssertEqual(SidebarPullRequestBadge([merged])?.reference, merged.reference)
        XCTAssertEqual(SidebarPullRequestBadge([merged, open])?.reference, open.reference)
    }

    func testNoTerminalRunsWithoutASession() {
        XCTAssertEqual(TerminalSessionView.runningJobsByThread(), [:])
        TerminalActivity.shared.refresh()
        XCTAssertEqual(TerminalActivity.shared.runningByThread, [:])
    }

    private func issue(_ number: Int, _ title: String) throws -> ThreadIssueLink {
        ThreadIssueLink(reference: try XCTUnwrap(GitHubIssueReference(url: "https://github.com/fixture/workspace/issues/\(number)")),
                        title: title)
    }

    private func pullRequest(_ number: Int, _ state: String, finishedAt: TimeInterval? = nil) throws -> ThreadPullRequestLink {
        var link = ThreadPullRequestLink(
            reference: try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/workspace/pull/\(number)")),
            title: "Pull request \(number)")
        let terminal = finishedAt.map { ",\"terminalAt\":\($0)" } ?? ""
        link.snapshot = try JSONDecoder().decode(ThreadPullRequestSnapshot.self, from: Data(
            "{\"title\":\"Pull request \(number)\",\"state\":\"\(state)\",\"checks\":\"none\",\"readAt\":0\(terminal)}".utf8
        ))
        link.linkedAt = Date(timeIntervalSinceReferenceDate: 0)
        return link
    }
}
