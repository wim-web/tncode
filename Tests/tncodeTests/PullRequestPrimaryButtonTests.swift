import AppKit
import SwiftUI
import XCTest
@testable import tncode

extension PullRequestDetailsSnapshotTests {
    func testRenderMergeButtonStates() async throws {
        let snapshots = try DesignSnapshotSession.open()
        let threads = try ThreadGitHubFixture()
        try threads.setRemote("https://github.com/fixture/work.git")
        let workspace = threads.open()
        defer { workspace.terminate() }
        let fixture = try PullRequestLifecycleTests.Fixture(self)
        try fixture.configure("detailsPanel", ["title": "Keep checkout retries bounded"])

        for scheme in [ColorScheme.light, .dark] {
            let mode = scheme == .dark ? "dark" : "light"
            for width in [320, 480, 900] {
                for context in [PullRequestDetailsView.Context.thread, .page] {
                    let host = try makeHost(fixture, panel: .init(draft: .init()), width: width, scheme: scheme,
                                            navigation: true, workspace: workspace, context: context)
                    let name = "header-\(context)-\(width)-\(mode)"
                    let color = scheme == .dark ? [52, 107, 241] : [27, 78, 216]
                    let deadline = ContinuousClock.now + .seconds(6)
                    var rightEdge: CGFloat?
                    repeat {
                        try await Task.sleep(for: .milliseconds(60))
                        let image = try render(host)
                        rightEdge = primaryRightEdge(in: image, color: color)
                        if rightEdge != nil {
                            try save(image, name: name, in: snapshots)
                            break
                        }
                    } while ContinuousClock.now < deadline
                    let right = try XCTUnwrap(rightEdge, name)
                    if context == .thread { XCTAssertEqual(right, CGFloat(width - 72), accuracy: 1, name) }
                    else { XCTAssertLessThan(right, CGFloat(width - 110), name) }
                }
            }

            let samples: [(String, PullRequestPrimaryControl, Bool, GitHubPullRequestAction?, String?, CGFloat)] = [
                ("idle", .action(.merge(.merge)), false, nil, nil, 69),
                ("armed", .action(.merge(.merge)), true, nil, nil, 125),
                ("pending", .action(.merge(.merge)), false, .merge(.merge), nil, 91),
                ("blocked", .action(.merge(.merge)), false, nil, "Checking stack membership…", 69),
                ("squash", .action(.merge(.squash)), false, nil, nil, 140),
                ("auto", .action(.enableAutoMerge(.merge)), false, nil, nil, 151),
            ]
            for compact in [true, false] {
                for (name, control, armed, writing, reason, width) in samples {
                    let host = NSHostingView(rootView: PullRequestPrimaryActionButton(
                        control: control, compact: compact, armed: armed, writing: writing, blockedReason: reason, activate: {}
                    ).padding(3).fixedSize().background(T3Palette(scheme).canvas)
                        .environment(\.colorScheme, scheme).environment(\.displayScale, 2))
                    host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                    let size = host.fittingSize
                    XCTAssertEqual(size.height - 6, 24, accuracy: 0.5, name)
                    XCTAssertEqual(size.width - 6, compact ? 26 : width, accuracy: 1, name)
                    host.frame.size = size
                    let image = try render(host)
                    if reason == nil && writing == nil {
                        let pixel = try XCTUnwrap(image.bitmapData) + 30 * image.bytesPerRow + 12 * 4
                        let expected = scheme == .dark ? [52, 107, 241, 255] : [27, 78, 216, 255]
                        XCTAssertEqual((0..<4).map { Int(pixel[$0]) }, expected, name)
                    }
                    try save(image, name: "button-\(compact ? "compact" : "wide")-\(mode)-\(name)", in: snapshots)
                }
            }
        }
    }

    private func render(_ host: NSView) throws -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        let size = host.bounds.size
        let image = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        image.size = size
        host.effectiveAppearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: image) }
        return image
    }

    private func primaryRightEdge(in image: NSBitmapImageRep, color: [Int]) -> CGFloat? {
        guard let pixels = image.bitmapData else { return nil }
        let row = 28 * image.bytesPerRow
        for x in stride(from: image.pixelsWide - 1, through: image.pixelsWide / 2, by: -1) {
            let offset = row + x * 4
            if (0..<3).allSatisfy({ abs(Int(pixels[offset + $0]) - color[$0]) <= 1 }) {
                return CGFloat(x + 1) / 2
            }
        }
        return nil
    }

    private func save(_ image: NSBitmapImageRep, name: String, in session: DesignSnapshotSession) throws {
        try XCTUnwrap(image.representation(using: .png, properties: [:]))
            .write(to: session.directory.appending(path: "\(name).png"))
    }
}
