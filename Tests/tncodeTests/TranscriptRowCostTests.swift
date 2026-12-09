import AppKit
import SwiftUI
import XCTest
@testable import tncode

/// Measures what one assistant reply costs the main thread as a transcript row: `ChatMarkdownView` in a hosting view,
/// as the transcript's rows hold it.
///
/// Each scenario's action ends with the row in the offscreen window, at its height for the lane width, with its text
/// laid out. Drawing is not part of it: the window is never shown.
/// - `fresh`: a new row for a reply nothing has shown before, as when a row scrolls into view.
/// - `remove`: taking that row out again.
/// - `reused`: a row that shows another reply of the same shape takes this one.
/// - `stream`: a row that shows the first half of the reply takes twelve more characters of it, as a streamed
///   chunk does. Twenty chunks follow each other in a round.
/// - `idle`: nothing happens, which is what the measuring itself costs.
///
/// The row here is the reply's text alone. The transcript's own row adds the hover actions under it, so this
/// measures less than the app's row costs.
///
/// Run it on a release build, with TNCODE_DESIGN_SNAPSHOTS set to a folder for the report:
///
///     swift build --build-tests -c release -Xswiftc -enable-testing --scratch-path .build/performance
///     TNCODE_DESIGN_SNAPSHOTS=<folder> swift test -c release -Xswiftc -enable-testing \
///         --scratch-path .build/performance --skip-build --filter TranscriptRowCostTests
///
/// TNCODE_ROW_COST_ROUNDS sets how many times each scenario runs per reply (30 by default). TNCODE_ROW_COST_PROFILE
/// names a reply (`short`, `medium`, `long` or `report`) to make fresh rows of for a quarter minute and measures
/// nothing, long enough to sample with a profiler.
@MainActor
final class TranscriptRowCostTests: XCTestCase {
    private struct Scenario: Encodable {
        let name: String
        var samples: [Double] = []
        /// The most run loop passes one action took to settle. 400 means it never did.
        var passes = 0

        var median: Double {
            let sorted = samples.sorted()
            guard !sorted.isEmpty else { return 0 }
            return sorted.count % 2 == 1 ? sorted[sorted.count / 2]
                : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        }

        var p95: Double {
            let sorted = samples.sorted()
            guard !sorted.isEmpty else { return 0 }
            return sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
        }

        enum CodingKeys: String, CodingKey { case name, median, p95, passes, actions, samples }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(median, forKey: .median)
            try container.encode(p95, forKey: .p95)
            try container.encode(passes, forKey: .passes)
            try container.encode(samples.count, forKey: .actions)
            try container.encode(samples, forKey: .samples)
        }
    }

    private struct ReplyReport: Encodable {
        let reply: String
        let characters: Int
        /// Text views the row made for the reply.
        let textViews: Int
        let height: Double
        let scenarios: [Scenario]
    }

    private struct Report: Encodable {
        let configuration: String
        let unit = "main-thread CPU ms per action, from the action until the window is quiet again"
        let laneWidth: Double
        let rounds: Int
        let replies: [ReplyReport]
    }

    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    func testMeasureRowCosts() throws {
        let session = try DesignSnapshotSession.open()
        let environment = ProcessInfo.processInfo.environment
        let rounds = max(1, Int(environment["TNCODE_ROW_COST_ROUNDS"] ?? "") ?? 30)
        let lane: CGFloat = 736
        let appearance = NSAppearance(named: .aqua)
        let size = NSSize(width: 1080, height: 720)
        let window = session.makeOffscreenWindow(size: size, appearance: appearance)
        let container = FlippedView(frame: NSRect(origin: .zero, size: size))
        container.appearance = appearance
        window.contentView = container
        window.setFrame(NSRect(origin: .init(x: -10000, y: -10000), size: size), display: false)
        defer { window.close() }

        let typography = T3Typography()
        let selection = TranscriptSelectionController()
        func row(_ text: String) -> ReplyRow { ReplyRow(text: text, selection: selection, typography: typography) }
        func place(_ cell: NSHostingController<ReplyRow>) -> CGFloat {
            let height = ceil(cell.sizeThatFits(in: CGSize(width: lane, height: .greatestFiniteMagnitude)).height)
            cell.view.frame = NSRect(x: 0, y: 0, width: lane, height: height)
            return height
        }
        func hosting(_ text: String) -> NSHostingController<ReplyRow> {
            let cell = NSHostingController(rootView: row(text))
            cell.sizingOptions = []
            cell.view.autoresizingMask = []
            container.addSubview(cell.view)
            return cell
        }
        var scenarios: [String: Scenario] = [:]
        func measure(_ name: String, _ action: () -> Void) {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            action()
            let passes = Self.settle(container)
            let ended = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            scenarios[name, default: Scenario(name: name)].samples.append(Double(ended - started) / 1_000_000)
            scenarios[name, default: Scenario(name: name)].passes = max(scenarios[name]?.passes ?? 0, passes)
        }

        var reports: [ReplyReport] = []
        for kind in ReplyFixture.Kind.allCases {
            // Two replies of one shape: `shown` is the one each action puts up, `other` the one a reused row held.
            let shown = ReplyFixture.text(kind, variant: 0)
            let other = ReplyFixture.text(kind, variant: 3)
            var textViews = 0
            var height: CGFloat = 0
            func fresh() {
                var cell: NSHostingController<ReplyRow>?
                measure("fresh") {
                    let made = hosting(shown)
                    height = place(made)
                    cell = made
                }
                textViews = cell.map { Self.count(TranscriptRunView.self, in: $0.view) } ?? 0
                measure("remove") {
                    cell?.view.removeFromSuperview()
                    cell = nil
                }
            }
            if let profile = environment["TNCODE_ROW_COST_PROFILE"] {
                guard kind.rawValue == profile else { continue }
                let end = Date(timeIntervalSinceNow: 15)
                var made = 0
                while Date() < end {
                    fresh()
                    made += 1
                }
                print("Profiled \(made) fresh rows of the \(kind.rawValue) reply.")
                continue
            }

            let reused = hosting(other)
            _ = place(reused)
            let streamed = hosting(String(shown.prefix(shown.count / 2)))
            _ = place(streamed)
            Self.settle(container)
            let steps: [() -> Void] = [
                fresh,
                {
                    measure("reused") {
                        reused.rootView = row(shown)
                        _ = place(reused)
                    }
                    reused.rootView = row(other)
                    _ = place(reused)
                    Self.settle(container)
                },
                {
                    for chunk in 1...20 {
                        measure("stream") {
                            streamed.rootView = row(String(shown.prefix(shown.count / 2 + chunk * 12)))
                            _ = place(streamed)
                        }
                    }
                    streamed.rootView = row(String(shown.prefix(shown.count / 2)))
                    _ = place(streamed)
                    Self.settle(container)
                },
                { measure("idle") {} },
            ]
            // Three rounds warm up the fonts, the text system and SwiftUI's caches; alternate rounds run backwards.
            for round in -3..<rounds {
                if round == 0 { scenarios.removeAll() }
                for step in round % 2 == 0 ? steps : steps.reversed() { step() }
            }
            reused.view.removeFromSuperview()
            streamed.view.removeFromSuperview()
            Self.settle(container)

            XCTAssertGreaterThan(textViews, 0, "The row made no text views for the \(kind.rawValue) reply.")
            reports.append(ReplyReport(reply: kind.rawValue, characters: shown.count, textViews: textViews, height: height,
                                       scenarios: ["fresh", "reused", "stream", "remove", "idle"].map {
                                           scenarios[$0] ?? Scenario(name: $0)
                                       }))
        }
        guard environment["TNCODE_ROW_COST_PROFILE"] == nil else { return }

        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        let report = Report(configuration: configuration, laneWidth: lane, rounds: rounds, replies: reports)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: session.directory.appendingPathComponent("transcript-row-cost.json"))
        print("Transcript row cost (\(configuration), \(rounds) rounds, main-thread CPU ms per action)")
        for reply in reports {
            print("\(reply.reply): \(reply.characters) characters, \(reply.textViews) text views, height \(Int(reply.height))")
            for scenario in reply.scenarios {
                print("  \(scenario.name.padding(toLength: 8, withPad: " ", startingAt: 0))"
                      + " median \(String(format: "%7.3f", scenario.median))   p95 \(String(format: "%7.3f", scenario.p95))"
                      + "   passes \(scenario.passes)")
            }
        }
    }

    private static func count<V: NSView>(_ type: V.Type, in view: NSView) -> Int {
        (view is V ? 1 : 0) + view.subviews.reduce(0) { $0 + count(type, in: $1) }
    }

    /// Runs the main run loop until the window stops working, so an action's deferred updates count toward it.
    @discardableResult
    private static func settle(_ host: NSView) -> Int {
        var quiet = 0
        var passes = 0
        while quiet < 3 && passes < 400 {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            host.layoutSubtreeIfNeeded()
            CATransaction.flush()
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.004))
            quiet = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started < 150_000 ? quiet + 1 : 0
            passes += 1
        }
        return passes
    }
}

/// An assistant reply as the transcript's row shows its text.
private struct ReplyRow: View {
    let text: String
    let selection: TranscriptSelectionController
    let typography: T3Typography

    var body: some View {
        ChatMarkdownView(text: TranscriptText.displaySource(text, role: .assistant, format: .markdownBlocks))
            .environment(\.transcriptSelectionRow, .init(owner: selection, index: 0))
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.colorScheme, .light)
            .t3Typography(typography)
    }
}

/// Replies shaped like the saved ones: by length, the short reply is the median assistant message, `medium` the
/// 75th percentile, `long` the 90th and `report` a final report with a table and a code block.
private enum ReplyFixture {
    enum Kind: String, CaseIterable {
        case short, medium, long, report
    }

    private static let sentences = [
        "原因は会話欄のレイアウト計算が終わらなくなったことです。",
        "メインスレッドは入力の処理に戻らず、同じ更新を繰り返していました。",
        "`LazyVStack` は、まだ作っていない行の高さを見積もりで置きます。",
        "**確認したこと**は、ビルドとヘッドレスのテストが通ることです。",
        "実機ではまだ確かめていないので、[PR #65](https://github.com/example/app/pull/65) の説明にも書いてあります。",
        "スレッドを開いたときに全部の行を一度に作るので、見積もりの高さを使わなくなります。",
        "この変更で `swift build` と `node scripts/verify-headless.mjs` は通りました。",
        "行の高さが見積もりと違うと、見える範囲がずれて別の行を作り直します。",
        "返答が流れている間、画面が一番下についていくかは*まだ*見ていません。",
        "The worker reported `ready` at 03:20:05, right before the window stopped responding.",
        "いちばん長いスレッドでも38件なので、開く速さは問題にならないはずです。",
    ]

    private static func sentence(_ index: Int) -> String { sentences[index % sentences.count] }

    private static func paragraph(_ start: Int, _ count: Int) -> String {
        (0..<count).map { sentence(start + $0) }.joined()
    }

    private static func bullets(_ start: Int, _ count: Int, sentences each: Int) -> String {
        (0..<count).map { "- " + paragraph(start + $0 * each, each) }.joined(separator: "\n")
    }

    private static func numbered(_ start: Int, _ count: Int) -> String {
        (0..<count).map { "\($0 + 1). " + sentence(start + $0) }.joined(separator: "\n")
    }

    private static func table(_ start: Int, rows: Int) -> String {
        let body = (0..<rows).map { row in
            "| 操作 \(start + row) | \(3 + row * 7).\(row) ms | " + sentence(start + row) + " |"
        }
        return (["| 操作 | 中央値 | 補足 |", "| --- | --- | --- |"] + body).joined(separator: "\n")
    }

    private static func code(_ variant: Int) -> String {
        let lines = (0..<6).flatMap { index in [
            "    func measure\(variant + index)(_ action: () -> Void) -> Double {",
            "        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) // start \(index)",
            "        action()",
            "        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000",
            "    }",
        ] }
        return (["```swift", "struct Harness\(variant) {"] + lines + ["}", "```"]).joined(separator: "\n")
    }

    static func text(_ kind: Kind, variant: Int) -> String {
        let v = variant
        let blocks: [String]
        switch kind {
        case .short:
            blocks = [paragraph(v, 3), paragraph(v + 3, 3)]
        case .medium:
            blocks = [paragraph(v, 3), bullets(v + 1, 5, sentences: 2), paragraph(v + 5, 3)]
        case .long:
            blocks = ["## 原因 \(v)", paragraph(v, 4), bullets(v + 2, 8, sentences: 2), "## 変更", paragraph(v + 4, 3),
                      numbered(v + 1, 4), paragraph(v + 6, 4), paragraph(v + 8, 3)]
        case .report:
            blocks = ["## 結論 \(v)", paragraph(v, 4), paragraph(v + 4, 4), "## 計測", table(v, rows: 6), paragraph(v + 2, 4),
                      "## 変更", bullets(v + 3, 10, sentences: 2), code(v), paragraph(v + 5, 4), "## 残っていること",
                      numbered(v + 2, 5), paragraph(v + 7, 4), paragraph(v + 9, 4)]
        }
        return blocks.joined(separator: "\n\n")
    }
}
