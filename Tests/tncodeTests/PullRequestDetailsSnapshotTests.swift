import AppKit
import SwiftUI
import Vision
import XCTest
@testable import tncode

/// Set TNCODE_DESIGN_SNAPSHOTS to a temporary directory to capture the native panel without a window.
@MainActor
final class PullRequestDetailsSnapshotTests: XCTestCase {
    func testRenderPullRequestDetails() async throws {
        let snapshots = try DesignSnapshotSession.open()
        let fixture = try PullRequestLifecycleTests.Fixture(self)
        try fixture.configure("detailsPanel", [
            "title": "Keep checkout retries bounded",
            "author": ["login": "fixture-author"],
            "body": """
            ## Checkout behavior

            Use **bounded retries** with a *short delay*. See the [retry guide](https://example.invalid/retries).

            - Retry on timeouts
            - Stop after five attempts

            ```swift
            let retryLimit = 5
            ```

            | Condition | Result |
            | --- | --- |
            | Timeout | Retry |
            """,
        ])

        let anchor = try XCTUnwrap(URL(string: fixture.reference.url.absoluteString + "#issuecomment-42"))
        let discussion = try XCTUnwrap(PullRequestPanelLink(anchor))
        for width in [320, 480, 900] {
            for scheme in [ColorScheme.light, .dark] {
                let panel = PullRequestPanelSession(draft: .init())
                let host = try makeHost(fixture, panel: panel, width: width, scheme: scheme, navigation: true)
                let size = "\(width)-\(scheme == .dark ? "dark" : "light")"
                let summary = try await capture(host, in: snapshots, name: "pr-summary-\(size)", expecting: [
                    "Summary", "Timeline", "Code", "Checkout behavior", "bounded retries", "short delay",
                    "retry guide", "Retry on timeouts", "Stop after five attempts", "retryLimit", "Condition",
                ] + (width >= 480 ? ["Merge", "All checks passed"] : []))
                XCTAssertFalse(summary.contains("## Checkout behavior"), summary)
                XCTAssertFalse(summary.contains("**bounded retries**"), summary)

                panel.tab = .timeline
                let timeline = try await capture(host, in: snapshots, name: "pr-timeline-\(size)", expecting: [
                    "Newest first", "1 comment", "Pull request opened",
                ])
                XCTAssertFalse(timeline.contains("Check timeout logs"), timeline)
                panel.open(discussion)
                try await capture(host, in: snapshots, name: "pr-timeline-expanded-\(size)",
                                  expecting: ["Reviewer notes", "retry budget", "Check timeout logs"])

                panel.tab = .code
                let files = try await capture(host, in: snapshots, name: "pr-code-\(size)",
                                              expecting: ["All commits", "1 file", "Sources/Checkout"])
                XCTAssertFalse(files.contains("Select a changed file"), files)
                XCTAssertFalse(files.contains("retryLimit = 5"), files)
                panel.openFile("Sources/Checkout.swift", line: 1, side: .right)
                try await capture(host, in: snapshots, name: "pr-code-expanded-\(size)",
                                  expecting: ["Sources/Checkout", "retryLimit = 2", "retryLimit = 5"])
            }
        }

        try fixture.repository("viewerPermission", "READ")
        for permission in ["viewerCanClose", "viewerCanReopen", "viewerCanUpdate", "viewerCanUpdateBranch"] {
            try fixture.pullRequest(permission, false)
        }
        try fixture.pullRequest("headRepository", [
            "id": "R_work", "nameWithOwner": "fixture/work", "viewerPermission": "READ",
            "defaultBranchRef": ["name": "main"],
        ])
        let readOnly = try makeHost(fixture, panel: PullRequestPanelSession(draft: .init()), width: 900)
        let summary = try await capture(readOnly, in: snapshots, name: "pr-read-only-900", expecting: [
            "All checks passed", "1 file", "Checkout behavior",
        ])
        XCTAssertFalse(summary.localizedCaseInsensitiveContains("Merge"), summary)
    }

    func makeHost(
        _ fixture: PullRequestLifecycleTests.Fixture, panel: PullRequestPanelSession, width: Int,
        scheme: ColorScheme = .light, navigation: Bool = false, workspace: WorkspaceModel? = nil,
        context: PullRequestDetailsView.Context = .thread
    ) throws -> NSView {
        let size = NSSize(width: width, height: 720)
        let suite = "PullRequestDetailsSnapshotTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let host = NSHostingView(rootView: PullRequestDetailsView(
            reader: fixture.reader, reference: fixture.reference, context: context, panel: panel,
            onBack: navigation ? {} : nil, onClose: navigation ? {} : nil
        )
            .environment(\.pullRequestWorkspace, workspace)
            .defaultAppStorage(defaults)
            .environment(\.colorScheme, scheme)
            .frame(width: size.width, height: size.height)
            .background(scheme == .dark ? Color.black : .white))
        host.appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        return host
    }

    @discardableResult
    func capture(
        _ host: NSView, in snapshots: DesignSnapshotSession, name: String, expecting expected: [String]
    ) async throws -> String {
        let size = host.bounds.size
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = size
        let request = VNRecognizeTextRequest()
        let deadline = ContinuousClock.now + .seconds(8)
        var renderedText = ""
        var missing = expected
        repeat {
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            host.effectiveAppearance.performAsCurrentDrawingAppearance {
                host.cacheDisplay(in: host.bounds, to: bitmap)
            }
            try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
            renderedText = request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ") ?? ""
            let words = renderedText.lowercased().filter { !$0.isWhitespace && $0 != "_" }
            missing = expected.filter { !words.contains($0.lowercased().filter { !$0.isWhitespace }) }
        } while !missing.isEmpty && ContinuousClock.now < deadline
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: snapshots.directory.appending(path: "\(name).png"))
        XCTAssertTrue(missing.isEmpty, "\(name) missing \(missing) in rendered text: \(renderedText)")
        return renderedText
    }
}
