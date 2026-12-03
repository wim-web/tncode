import Darwin
import Foundation
import XCTest
@testable import tncode

final class AppEditionTests: XCTestCase {
    func testReleaseInfoKeepsTheHomeDataFolderAndScheme() {
        let edition = AppEdition(info: [
            "CFBundleIdentifier": "dev.tncode.app",
            "CFBundleURLTypes": [["CFBundleURLSchemes": ["tncode"]]]
        ])

        XCTAssertEqual(edition.dataFolder, ".tncode")
        XCTAssertEqual(edition.linkScheme, "tncode")
        XCTAssertNil(edition.seed)
        XCTAssertEqual(AppEdition(info: [:]), edition)
    }

    func testDevInfoNamesItsOwnFolderSchemeAndSeed() {
        let edition = AppEdition(info: devInfo(build: "build-1"))

        XCTAssertEqual(edition.dataFolder, ".tncode-dev")
        XCTAssertEqual(edition.linkScheme, "tncode-dev")
        XCTAssertEqual(edition.seed, .init(dataFolder: ".tncode", bundleIdentifier: "dev.tncode.app", buildID: "build-1"))
    }

    func testFolderNamesThatLeaveTheHomeFolderAreIgnored() {
        for name in ["", ".", "..", "../.tncode", "a/b"] {
            var info = devInfo(build: "b")
            info["TNCodeDataFolder"] = name
            XCTAssertEqual(AppEdition(info: info).dataFolder, ".tncode", name)
        }
        var seedless = devInfo(build: "b")
        seedless["TNCodeSeed"] = ["DataFolder": ".tncode-dev", "BundleIdentifier": "dev.tncode.app", "BuildID": "b"]
        XCTAssertNil(AppEdition(info: seedless).seed, "A seed from its own folder would delete the data it copies.")
    }

    func testEachBuildCopiesTheReleaseDataOnce() throws {
        let fixture = try Fixture()
        let release = fixture.home.appendingPathComponent(".tncode", isDirectory: true)
        let dev = fixture.home.appendingPathComponent(".tncode-dev", isDirectory: true)
        let scratchID = UUID()
        let projectID = UUID()
        try fixture.write("note", to: release, "scratch/\(scratchID)/notes.txt")
        try fixture.write(index(scratch: release, scratchID: scratchID, projectID: projectID), to: release, "workspace.json")
        try fixture.write("{}", to: release, "sessions/\(projectID)/thread/session.jsonl")
        try fixture.write("{}", to: release, "pending-issue-comments.json")
        try fixture.write("x", to: release, "worktrees/repo/file")
        fixture.releaseDefaults.set("dark", forKey: "colorScheme")

        XCTAssertTrue(try fixture.refresh(dev, from: release, build: "build-1"))

        let workspace = try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: dev.appendingPathComponent("workspace.json")))
        let devScratch = dev.resolvingSymlinksInPath().appendingPathComponent("scratch/\(scratchID)").path
        XCTAssertEqual(workspace.projects.first { $0.isScratch }?.path, devScratch)
        XCTAssertEqual(workspace.projects.first { !$0.isScratch }?.path, "/repo")
        XCTAssertEqual(try String(contentsOfFile: devScratch + "/notes.txt", encoding: .utf8), "note")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dev.appendingPathComponent("sessions/\(projectID)/thread/session.jsonl").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dev.appendingPathComponent("pending-issue-comments.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dev.appendingPathComponent("worktrees").path))
        XCTAssertEqual(fixture.devDefaults["colorScheme"] as? String, "dark")

        // The Dev build's own changes last until the next build.
        try fixture.write("{\"projects\":[]}", to: dev, "workspace.json")
        try fixture.write("dev", to: dev, "sessions/dev-only")
        XCTAssertFalse(try fixture.refresh(dev, from: release, build: "build-1"))
        XCTAssertEqual(try String(contentsOf: dev.appendingPathComponent("workspace.json"), encoding: .utf8), "{\"projects\":[]}")

        XCTAssertTrue(try fixture.refresh(dev, from: release, build: "build-2"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dev.appendingPathComponent("sessions/dev-only").path))
        let refreshed = try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: dev.appendingPathComponent("workspace.json")))
        XCTAssertEqual(refreshed.projects.count, 2)
    }

    func testCopiedConversationsLeaveWatchDeliveriesWithTheirOwner() throws {
        let fixture = try Fixture()
        let release = fixture.home.appendingPathComponent(".tncode")
        let dev = fixture.home.appendingPathComponent(".tncode-dev")
        let input = index(scratch: release, scratchID: UUID(), projectID: UUID())
        var workspace = try JSONDecoder().decode(Workspace.self, from: Data(input.utf8))
        workspace.projects.removeLast()
        let reference = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/example/repo/pull/42"))
        let wake = PullRequestWatchWake(reference: reference, changes: ["Approval required"])
        var conversation = Conversation(id: UUID(), title: "Review")
        conversation.pullRequestWakes = [wake]
        let schedule = AutomationTask(projectID: workspace.projects[0].id, prompt: "Check CI", trigger: .interval(seconds: 600))
        conversation.automationRun = AutomationRun(id: conversation.id, task: schedule)
        workspace.automationTasks = [schedule]
        workspace.projects[0].conversations = [conversation]
        let files = [WorkspaceStore.indexName, WorkspaceStore.previousIndexName]
        for name in files {
            try fixture.write(String(decoding: JSONEncoder().encode(workspace), as: UTF8.self), to: release, name)
        }

        XCTAssertTrue(try fixture.refresh(dev, from: release, build: "build-1"))
        for name in files {
            let decoder = JSONDecoder()
            let copy = try decoder.decode(Workspace.self, from: Data(contentsOf: dev.appendingPathComponent(name)))
            XCTAssertEqual(copy.projects[0].conversations.first?.id, conversation.id)
            XCTAssertNil(copy.projects[0].conversations.first?.pullRequestWakes)
            XCTAssertNil(copy.automationTasks)
            XCTAssertEqual(copy.projects[0].conversations.first?.automationRun?.stage, .failed)
            let original = try decoder.decode(Workspace.self, from: Data(contentsOf: release.appendingPathComponent(name)))
            XCTAssertEqual(original.projects[0].conversations.first?.pullRequestWakes, [wake])
            XCTAssertEqual(original.automationTasks?.first?.id, schedule.id)
            XCTAssertEqual(original.projects[0].conversations.first?.automationRun?.stage, .queued)
        }
    }

    func testARunningDevAppKeepsItsData() throws {
        let fixture = try Fixture()
        let release = fixture.home.appendingPathComponent(".tncode", isDirectory: true)
        let dev = fixture.home.appendingPathComponent(".tncode-dev", isDirectory: true)
        try fixture.write("{\"projects\":[]}", to: release, "workspace.json")
        try fixture.write("dev", to: dev, "workspace.json")
        var store: WorkspaceStore? = try WorkspaceStore(root: dev)

        XCTAssertNotNil(store)
        XCTAssertFalse(try fixture.refresh(dev, from: release, build: "build-1"))
        XCTAssertEqual(try String(contentsOf: dev.appendingPathComponent("workspace.json"), encoding: .utf8), "dev")
        store = nil

        XCTAssertTrue(try fixture.refresh(dev, from: release, build: "build-1"))
        XCTAssertEqual(try String(contentsOf: dev.appendingPathComponent("workspace.json"), encoding: .utf8), "{\"projects\":[]}")
    }

    func testAnEmptyReleaseLeavesTheDevBuildEmpty() throws {
        let fixture = try Fixture()
        let release = fixture.home.appendingPathComponent(".tncode", isDirectory: true)
        let dev = fixture.home.appendingPathComponent(".tncode-dev", isDirectory: true)
        try fixture.write("dev", to: dev, "workspace.json")

        XCTAssertTrue(try fixture.refresh(dev, from: release, build: "build-1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dev.appendingPathComponent("workspace.json").path))
        XCTAssertNil(fixture.devDefaults["colorScheme"])
    }

    private func devInfo(build: String) -> [String: Any] {
        [
            "CFBundleIdentifier": "dev.tncode.app.dev",
            "CFBundleURLTypes": [["CFBundleURLSchemes": ["tncode-dev"]]],
            "TNCodeDataFolder": ".tncode-dev",
            "TNCodeSeed": ["DataFolder": ".tncode", "BundleIdentifier": "dev.tncode.app", "BuildID": build]
        ]
    }

    private func index(scratch release: URL, scratchID: UUID, projectID: UUID) -> String {
        let scratch = release.resolvingSymlinksInPath().appendingPathComponent("scratch/\(scratchID)").path
        return """
            {
              "projects": [
                {"id": "\(projectID)", "path": "/repo", "title": "Repo", "allowEdits": false, "conversations": []},
                {"id": "\(scratchID)", "path": "\(scratch)", "title": "No project", "kind": "scratch", "allowEdits": false, "conversations": []}
              ],
              "model": {"provider":"openai","model":"gpt-5-mini","endpoint":"","contextWindow":8192}
            }
            """
    }

    private final class Fixture {
        let home: URL
        let releaseDomain = "dev.tncode.test.release.\(UUID().uuidString)"
        let devDomain = "dev.tncode.test.dev.\(UUID().uuidString)"
        let defaults = UserDefaults.standard

        init() throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent("edition-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        }

        deinit {
            defaults.removePersistentDomain(forName: releaseDomain)
            defaults.removePersistentDomain(forName: devDomain)
            try? FileManager.default.removeItem(at: home)
        }

        var releaseDefaults: UserDefaults { UserDefaults(suiteName: releaseDomain)! }
        var devDefaults: [String: Any] { defaults.persistentDomain(forName: devDomain) ?? [:] }

        func write(_ text: String, to root: URL, _ path: String) throws {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }

        func refresh(_ dev: URL, from release: URL, build: String) throws -> Bool {
            releaseDefaults.synchronize()
            let seed = AppEdition.Seed(dataFolder: ".tncode", bundleIdentifier: releaseDomain, buildID: build)
            return try AppEditionSeed.refresh(root: dev, from: release, seed: seed, defaults: defaults,
                                              bundleIdentifier: devDomain)
        }
    }
}
