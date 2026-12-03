import AppKit
import SwiftUI
import XCTest
@testable import tncode

@MainActor
final class PullRequestFilesTests: XCTestCase {
    func testCodeFilesAndSelectedPatchStayWithTheSelectedPullRequest() async throws {
        try requireTestDesktop()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pi-pr-files-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        for args in [
            ["init", "-q", "-b", "main"],
            ["remote", "add", "origin", "https://github.com/fixture/workspace.git"],
        ] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.currentDirectoryURL = root
            git.arguments = args
            git.environment = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
            try git.run()
            git.waitUntilExit()
            XCTAssertEqual(git.terminationStatus, 0)
        }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/fixtures/github-read")
        let state = root.appendingPathComponent("state")
        let gate = root.appendingPathComponent("gate")
        func mode(_ value: String) throws { try Data(value.utf8).write(to: state, options: .atomic) }
        try mode("files-denied")
        let reader = GitHubReader(directory: root.path, environment: [
            "PATH": fixture.path + ":/usr/bin:/bin",
            "PI_GH_FIXTURE_STATE": state.path,
            "PI_GH_FIXTURE_GATE": gate.path,
        ])
        let repository = try await reader.repository()
        let selection = Selection()
        let defaultsName = "PullRequestFilesTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        app.setActivationPolicy(.prohibited)
        defer { app.setActivationPolicy(policy) }
        app.finishLaunching()
        let origin = CGPoint(x: (NSScreen.screens.map(\.frame.minX).min() ?? 0) - 2200, y: 0)
        let window = OffscreenPanel(contentRect: NSRect(origin: origin, size: CGSize(width: 520, height: 1750)),
                                    styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Details(reader: reader, repository: repository, selection: selection)
            .defaultAppStorage(defaults))
        host.sizingOptions = []
        window.contentView = host
        window.setFrameOrigin(origin)
        XCTAssertTrue(NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) })
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        func element(_ id: String) -> AnyObject? {
            host.layoutSubtreeIfNeeded()
            var visited = Set<ObjectIdentifier>()
            func find(_ node: AnyObject) -> AnyObject? {
                guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
                if node.accessibilityIdentifier?() == id { return node }
                for child in node.accessibilityChildren?() ?? [] {
                    if let match = find(child as AnyObject) { return match }
                }
                return nil
            }
            return find(host)
        }
        func text(_ node: AnyObject) -> String? {
            let value = (node as? NSObject)?.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue()
            return (value as? String) ?? node.accessibilityLabel?()
        }
        func waitFor(_ id: String, containing expected: String? = nil) async throws -> AnyObject {
            for _ in 0..<150 {
                if let node = element(id) {
                    guard let expected else { return node }
                    if text(node)?.contains(expected) == true { return node }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw WorkspaceError("Missing AX element \(id) with text \(expected ?? "(any)")")
        }
        func press(_ id: String) async throws {
            let button = try await waitFor(id)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, id)
        }
        func toggleFile(_ path: String) async throws { try await press("pr-file-section-\(path)") }

        try await press("pr-tab-code")
        _ = try await waitFor("pr-files-error", containing: "denied access")
        try mode("files-page-error")
        try await press("pr-files-retry")
        _ = try await waitFor("pr-files-count", containing: "30 of 31 files")
        XCTAssertNil(element("pr-file-diff-line-1"))
        XCTAssertNil(element("pr-files-list"))
        try await toggleFile("src/checkout.swift")
        _ = try await waitFor("pr-file-diff-line-2", containing: "+ FORGE-CHECKOUT")
        _ = try await waitFor("pr-files-error", containing: "Couldn’t reach GitHub")
        _ = try await waitFor("pr-file-diff-line-2", containing: "+ FORGE-CHECKOUT")
        try mode("files-many")
        try await press("pr-files-retry")
        _ = try await waitFor("pr-files-count", containing: "31 files")
        _ = try await waitFor("pr-file-section-page-two.swift")
        try await toggleFile("src/checkout.swift")

        try mode("files-selection-error")
        try await press("pr-code-file-tree")
        try await press("pr-file-row-1")
        _ = try await waitFor("pr-file-diff-previous-path", containing: "docs/old guide.md")
        _ = try await waitFor("pr-file-diff-line-2", containing: "+ FORGE-GUIDE")
        try await toggleFile("docs/new guide.md")
        try await press("pr-code-file-tree")
        try await toggleFile("assets/fixture.bin")
        _ = try await waitFor("pr-file-diff-unavailable")
        XCTAssertNil(element("pr-file-diff-line-1"))
        try await toggleFile("assets/fixture.bin")
        try await toggleFile("src/added.swift")
        _ = try await waitFor("pr-file-diff-line-1", containing: "+ FORGE-ADD")
        try await toggleFile("src/added.swift")
        try await toggleFile("src/deleted.swift")
        _ = try await waitFor("pr-file-diff-line-1", containing: "- FORGE-DELETE")
        try await toggleFile("src/deleted.swift")
        try await toggleFile("large.txt")
        _ = try await waitFor("pr-file-diff-too-large")
        try await toggleFile("large.txt")
        try await toggleFile("partial.txt")
        _ = try await waitFor("pr-file-diff-partial")

        try await press("pr-file-load-patch")
        _ = try await waitFor("pr-file-diff-error", containing: "Couldn’t reach GitHub")
        try mode("files-stale")
        try await press("pr-file-load-patch")
        _ = try await waitFor("pr-files-stale", containing: "pull request changed")
        XCTAssertNil(element("pr-file-diff-line-1"))
        XCTAssertNil(element("pr-file-section-src/checkout.swift"))
        try await press("pr-files-refresh")
        _ = try await waitFor("pr-files-count", containing: "7 files")
        XCTAssertNil(element("pr-file-diff-line-1"))

        try await press("pr-tab-summary")
        let title = try await waitFor("pr-detail-title", containing: "Update checkout")
        XCTAssertEqual(text(title), "Update checkout")
        try mode("initial")
        selection.number = 43
        _ = try await waitFor("pr-detail-title", containing: "No checks yet")
        try await press("pr-tab-code")
        _ = try await waitFor("pr-files-empty")
        XCTAssertNil(element("pr-file-diff-line-1"))

        selection.number = 42
        try mode("files-held")
        _ = try await waitFor("pr-detail-title", containing: "Update checkout")
        try await press("pr-tab-code")
        _ = try await waitFor("pr-files-loading")
        let started = gate.appendingPathExtension("started")
        for _ in 0..<150 {
            if FileManager.default.fileExists(atPath: started.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path))
        selection.number = 43
        _ = try await waitFor("pr-detail-title", containing: "No checks yet")
        try Data().write(to: gate.appendingPathExtension("release"))
        try await press("pr-tab-code")
        _ = try await waitFor("pr-files-empty")
        XCTAssertNil(element("pr-file-section-src/checkout.swift"))
    }

    private final class Selection: ObservableObject {
        @Published var number = 42
    }

    private struct Details: View {
        let reader: GitHubReader
        let repository: GitHubRepository
        @ObservedObject var selection: Selection

        var body: some View {
            PullRequestDetailsView(reader: reader, repository: repository, number: selection.number)
                .id(selection.number)
        }
    }

    private final class OffscreenPanel: NSPanel {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
}
