import Foundation
import XCTest
@testable import tncode

final class GitHubPullRequestChecksTests: XCTestCase {
    func testReadAndRerunUseTheSelectedJobOutsideItsCheckout() async throws {
        let fixture = try Fixture()
        try fixture.mode("check-logs-rerun")
        let details = try await fixture.reader.linkedPullRequestDetails(for: fixture.reference)
        let check = details.checks[1]
        let log = try await fixture.reader.checkLog(for: check, in: details)
        XCTAssertEqual(log.text, "Tests / build\nONLY-TESTS-61002")
        try await fixture.reader.rerunCheck(check, in: details)
        XCTAssertEqual(try fixture.posts(), [fixture.rerunCommand])

        for (mode, expectedError) in [
            ("check-logs-mismatched-head", GitHubCheckLogError.checkChanged),
            ("check-logs-new-head", .checkChanged),
            ("check-logs-replaced", .checkChanged),
            ("check-logs-pending", .pending),
        ] {
            try fixture.mode(mode)
            do {
                try await fixture.reader.rerunCheck(check, in: details)
                XCTFail("\(mode) allowed a rerun")
            } catch let error as GitHubCheckLogError {
                XCTAssertEqual(error, expectedError, mode)
            }
        }
        XCTAssertEqual(try fixture.posts(), [fixture.rerunCommand])

        try fixture.mode("check-logs-rerun-denied")
        do {
            try await fixture.reader.rerunCheck(check, in: details)
            XCTFail("The rerun must surface the GitHub permission error")
        } catch GitHubReader.ReadError.accessDenied {
            XCTAssertEqual(try fixture.posts(), [fixture.rerunCommand, fixture.rerunCommand])
        }
    }

    func testWorkflowRunsIncludeLinkedQueuedAndApprovalGatedRunsBeforeTheyHaveJobs() async throws {
        let fixture = try Fixture()
        try fixture.mode("check-logs-workflows")
        let details = try await fixture.reader.linkedPullRequestDetails(for: fixture.reference)
        let page = try await fixture.reader.workflowRuns(in: details)
        XCTAssertEqual(page.runs.map(\.id), [58008, 58009, 58010])
        XCTAssertEqual(page.runs.map(\.phase), [.failed, .pending, .actionRequired])
        XCTAssertEqual(page.runs.last?.url.absoluteString, "https://github.com/fixture/workspace/actions/runs/58010")
        XCTAssertTrue(page.isPartial)
    }

    private final class Fixture {
        let root: URL
        let reader: GitHubReader
        let reference = GitHubPullRequestReference(url: "https://github.com/fixture/workspace/pull/42")!
        let rerunCommand = "api repos/fixture/workspace/actions/jobs/61002/rerun --hostname github.com --method POST"

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("check-logs-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let cli = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("scripts/fixtures/github-read")
            reader = GitHubReader(directory: root.path, environment: [
                "PATH": cli.path + ":/usr/bin:/bin",
                "PI_GH_FIXTURE_STATE": root.appendingPathComponent("state").path,
                "PI_GH_FIXTURE_LOG": root.appendingPathComponent("commands").path,
            ])
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func mode(_ value: String) throws {
            try Data(value.utf8).write(to: root.appendingPathComponent("state"), options: .atomic)
        }

        func posts() throws -> [String] {
            let commands = try String(contentsOf: root.appendingPathComponent("commands"), encoding: .utf8)
            return commands.split(separator: "\n").filter { $0.hasSuffix("--method POST") }.map { line in
                String(line.split(separator: "|", maxSplits: 1)[1])
            }
        }
    }
}
