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

        for width in [320, 900] {
            let panel = PullRequestPanelSession(draft: .init())
            let host = try makeHost(fixture, panel: panel, width: width)
            let wide = width == 900
            let summary = try await capture(host, in: snapshots, name: "pr-summary-\(width)", expecting: [
                "Ready to merge", "Merge pull request", "Review", "Files changed (1)",
                "Summary", "Timeline", "Code", "Checkout behavior", "bounded retries", "short delay",
                "retry guide", "Retry on timeouts", "Stop after five attempts", "let retryLimit", "Condition",
            ] + (wide ? ["Checks", "1 completed"] : []))
            XCTAssertFalse(summary.contains("## Checkout behavior"), summary)
            XCTAssertFalse(summary.contains("**bounded retries**"), summary)

            panel.tab = .timeline
            let timeline = try await capture(host, in: snapshots, name: "pr-timeline-\(width)", expecting: [
                "Oldest first", "Reviewer notes", "retry budget", "Check timeout logs", "Close with comment", "Review changes",
            ])
            XCTAssertFalse(timeline.contains("## Reviewer notes"), timeline)

            panel.tab = .code
            let files = try await capture(host, in: snapshots, name: "pr-code-\(width)", expecting: [
                "All commits", "Changed files", "Filter files", "Sources",
            ] + (wide ? ["Select a changed file"] : []))
            XCTAssertNotNil(files.range(of: #"Checkout[. ]+swift"#, options: [.regularExpression, .caseInsensitive]), files)
            panel.openFile("Sources/Checkout.swift", line: 1, side: .right)
            try await capture(host, in: snapshots, name: "pr-code-diff-\(width)",
                              expecting: ["Changed files", "retryLimit = 2", "retryLimit = 5"])
        }

        try fixture.repository("viewerPermission", "READ")
        for permission in ["viewerCanClose", "viewerCanReopen", "viewerCanUpdate", "viewerCanUpdateBranch"] {
            try fixture.pullRequest(permission, false)
        }
        try fixture.pullRequest("headRepository", [
            "id": "R_work", "nameWithOwner": "fixture/work", "viewerPermission": "READ",
            "defaultBranchRef": ["name": "main"],
        ])
        let readOnly = try makeHost(fixture, panel: PullRequestPanelSession(draft: .init()), width: 320)
        let summary = try await capture(readOnly, in: snapshots, name: "pr-read-only-320", expecting: [
            "lacks permission to merge", "Files changed (1)", "Checkout behavior",
        ])
        for action in ["Merge pull", "Squash and", "Rebase and", "Ready to merge"] {
            XCTAssertFalse(summary.contains(action), summary)
        }
    }

    private func makeHost(
        _ fixture: PullRequestLifecycleTests.Fixture, panel: PullRequestPanelSession, width: Int
    ) throws -> NSView {
        let size = NSSize(width: width, height: 720)
        let suite = "PullRequestDetailsSnapshotTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let host = NSHostingView(rootView: PullRequestDetailsView(
            reader: fixture.reader, reference: fixture.reference, panel: panel
        )
            .defaultAppStorage(defaults)
            .environment(\.colorScheme, .light)
            .frame(width: size.width, height: size.height)
            .background(Color.white))
        host.appearance = try XCTUnwrap(NSAppearance(named: .aqua))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        return host
    }

    @discardableResult
    private func capture(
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
            missing = expected.filter { !renderedText.localizedCaseInsensitiveContains($0) }
        } while !missing.isEmpty && ContinuousClock.now < deadline
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: snapshots.directory.appending(path: "\(name).png"))
        XCTAssertTrue(missing.isEmpty, "\(name) missing \(missing) in rendered text: \(renderedText)")
        return renderedText
    }
}
