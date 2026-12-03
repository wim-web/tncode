import AppKit
import Vision
import XCTest
@testable import tncode

extension PullRequestDetailsSnapshotTests {
    func testOpeningTabsWhileOlderHistoryIsPending() async throws {
        let output = try DesignSnapshotSession.open()
        let fixture = try PullRequestLifecycleTests.Fixture(self)
        try fixture.configure("detailsPanel", ["title": "First frame fixture", "body": "Loading fixture body."])
        try fixture.configure("tabReadDelayMs", 180)
        try fixture.configure("holdOlderTimeline", true)
        let panel = PullRequestPanelSession(draft: .init())
        let host = try makeHost(fixture, panel: panel, width: 600)
        let release = fixture.file.appendingPathExtension("older-release")
        defer { try? Data().write(to: release) }
        try await capture(host, in: output, name: "cold-summary", expecting: ["First frame fixture"])
        panel.tab = .code
        try await capture(host, in: output, name: "first-code-click", expecting: ["Sources/Checkout", "All commits"])
        panel.tab = .timeline
        try await capture(host, in: output, name: "first-timeline-click", expecting: ["1 comment", "Pull request opened"])
        let gate = fixture.file.appendingPathExtension("older-started")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: gate.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: gate.path))
        XCTAssertTrue(panel.activity.reading)
        try Data().write(to: release)
        let details = try await panel.read(fixture.reference, in: fixture.reader)
        await panel.activity.prefetch(reader: fixture.reader, details: details)
        XCTAssertNil(panel.activity.readError)
        XCTAssertFalse(panel.activity.reading)
    }

    func testMeasureTabContent() async throws {
        let output = try DesignSnapshotSession.open()
        let fixture = try PullRequestLifecycleTests.Fixture(self)
        try fixture.configure("detailsPanel", [
            "title": "Keep checkout retries bounded",
            "author": ["login": "fixture-author"],
            "body": "## Checkout behavior\n\nUse a bounded retry budget.",
        ])
        try fixture.configure("tabReadDelayMs", 180)
        let panel = PullRequestPanelSession(draft: .init())
        let host = try makeHost(fixture, panel: panel, width: 600)
        let url = try XCTUnwrap(URL(string: fixture.reference.url.absoluteString + "#issuecomment-42"))
        let discussion = try XCTUnwrap(PullRequestPanelLink(url))
        let clock = ContinuousClock()
        let size = host.bounds.size
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = size
        let recognition = VNRecognizeTextRequest()
        var measurements: [String: TabMeasurement] = [:]
        func reads() -> [String] {
            let log = (try? String(contentsOf: fixture.file.appendingPathExtension("reads"), encoding: .utf8)) ?? ""
            return log.split(separator: "\n").map(String.init)
        }
        func measure(_ name: String, markers: [String], open: () -> Void) async throws {
            let previous = reads().count
            let start = clock.now
            open()
            let deadline = start + .seconds(12)
            var text = ""
            repeat {
                try await Task.sleep(for: .milliseconds(12))
                host.layoutSubtreeIfNeeded()
                host.effectiveAppearance.performAsCurrentDrawingAppearance {
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                }
                let frame = clock.now
                try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([recognition])
                text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                    .joined(separator: " ").lowercased().replacingOccurrences(of: " ", with: "")
                if markers.allSatisfy(text.contains) {
                    let duration = start.duration(to: frame).components
                    // Include reads scheduled by the first useful frame in the request count.
                    try await Task.sleep(for: .milliseconds(300))
                    measurements[name] = TabMeasurement(
                        milliseconds: Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15,
                        reads: Array(reads().dropFirst(previous))
                    )
                    return
                }
            } while clock.now < deadline
            XCTFail("\(name) did not render \(markers) in \(text)")
        }
        try await measure("summary", markers: ["checkoutbehavior"]) {}
        try await Task.sleep(for: .seconds(1))
        for visit in 1...2 {
            try await measure("code-\(visit)", markers: ["retrylimit=2", "retrylimit=5"]) {
                panel.openFile("Sources/Checkout.swift", line: 1, side: .right)
            }
            try await measure("timeline-\(visit)", markers: ["reviewernotes", "checktimeoutlogs"]) {
                panel.open(discussion)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file.appendingPathExtension("errors").path))
        let json = JSONEncoder()
        json.outputFormatting = [.sortedKeys, .prettyPrinted]
        try json.encode(measurements).write(to: output.directory.appending(path: "pr-tab-latency.json"), options: .atomic)
    }
}

private struct TabMeasurement: Encodable {
    let milliseconds: Double
    let reads: [String]
}
