import AppKit
import SwiftUI
import XCTest
@testable import tncode

/// Measures what one scroll step costs across Settings pages on the main thread, both layout/settle alone
/// (`*-scroll`) and layout/settle plus full offscreen frame rendering (`*-frame`), in an offscreen window that
/// is never shown.
///
/// Run it with `node scripts/measure-settings-performance.mjs`, which builds for release and passes the folder
/// for the report in TNCODE_DESIGN_SNAPSHOTS. TNCODE_PERF_PROFILE names one scenario to run alone and many
/// times over, long enough to sample with a profiler.
@MainActor
final class SettingsPerformanceTests: XCTestCase {
    private struct Diagnostics: Encodable {
        var page: String
        var viewportWidth: Double
        var viewportHeight: Double
        var documentHeightBefore: Double
        var documentHeightAfter: Double
        var maxReachedY: Double
        var maxSettlePasses: Int
        var nsViewCount: Int
        var trackingAreaCount: Int
        var scrollLayerCount: Int
        var scrollShadowLayerCount: Int
        var scrollUnpathedShadowLayerCount: Int
        var scrollFilteredLayerCount: Int
        var hostLayerCount: Int
        var hostShadowLayerCount: Int
        var hostUnpathedShadowLayerCount: Int
        var hostFilteredLayerCount: Int
        var pixelsChanged: Bool
    }

    private struct Scenario: Encodable {
        let name: String
        /// Main-thread CPU milliseconds per scroll step.
        var samples: [Double] = []
        /// Steps or checks that did not take effect.
        var errors = 0
        var skipped: String?

        var median: Double? {
            guard !samples.isEmpty else { return nil }
            let sorted = samples.sorted()
            return sorted.count % 2 == 1 ? sorted[sorted.count / 2]
                : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        }

        var p95: Double? {
            guard !samples.isEmpty else { return nil }
            let sorted = samples.sorted()
            let index = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))
            return sorted[index]
        }

        enum CodingKeys: String, CodingKey { case name, samples, errors, skipped, median, p95, actions }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(samples, forKey: .samples)
            try container.encode(errors, forKey: .errors)
            try container.encodeIfPresent(skipped, forKey: .skipped)
            try container.encodeIfPresent(median, forKey: .median)
            try container.encodeIfPresent(p95, forKey: .p95)
            try container.encode(samples.count, forKey: .actions)
        }
    }

    private struct Report: Encodable {
        let configuration: String
        let unit = "main-thread CPU ms per scroll step"
        let scenarios: [Scenario]
        let diagnostics: [Diagnostics]
    }

    func testMeasureSettingsScroll() throws {
        let session = try DesignSnapshotSession.open()
        let environment = ProcessInfo.processInfo.environment
        let profiled = environment["TNCODE_PERF_PROFILE"]
        let profileRounds = environment["TNCODE_PERF_PROFILE_ROUNDS"].flatMap(Int.init) ?? 20
        func rounds(_ scenario: String) -> Int { profiled == nil ? 1 : profiled == scenario ? profileRounds : 0 }

        let root = FileManager.default.temporaryDirectory.appending(path: "settings-perf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date()
        var histories: [String: [ChatMessage]] = [:]
        var projects: [Project] = []
        for projectIndex in 0..<5 {
            let folder = root.appending(path: "projects/project-\(projectIndex)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let threads = (0..<3).map { threadIndex in
                Conversation(id: UUID(), title: "Thread \(projectIndex)-\(threadIndex)",
                             lastActiveAt: now.addingTimeInterval(-Double(projectIndex * 5400 + threadIndex * 660 + 120)),
                             shelf: projectIndex == 1 && threadIndex == 0 ? .pinned : nil, isDraft: false)
            }
            for (threadIndex, thread) in threads.enumerated() {
                let count = projectIndex == 0 && threadIndex == 0 ? 18 : 2
                histories[thread.id.uuidString] = (0..<count).map { index in
                    index % 2 == 0
                        ? ChatMessage(id: "u\(projectIndex)-\(threadIndex)-\(index)", role: .user,
                                      text: "Check the scroll behavior on Settings pages.")
                        : ChatMessage(id: "a\(projectIndex)-\(threadIndex)-\(index)", role: .assistant,
                                      text: "## Summary\n\nChecked layout and scrolling.\n\n```swift\nlet ok = true\n```",
                                      canFork: true)
                }
            }
            projects.append(Project(id: UUID(), path: folder.path, title: "project-\(projectIndex)",
                                    conversations: threads, selectedConversation: threads[0].id,
                                    createdAt: now.addingTimeInterval(-86400 * Double(projectIndex + 3))))
        }
        let project = projects[0]
        let openThread = project.conversations[0]
        do {
            let store = try WorkspaceStore(root: root)
            try store.save(Workspace(projects: projects, selectedProject: project.id,
                                     model: ModelSettings(model: "claude-opus-4-5", thinkingLevel: .low),
                                     welcomeCompleted: true))
            for thread in projects.flatMap({ p in p.conversations.map { (p.id, $0.id) } }) {
                try FileManager.default.createDirectory(at: store.history(project: thread.0, conversation: thread.1),
                                                        withIntermediateDirectories: true)
            }
        }

        let model = WorkspaceModel(root: root, keychainService: "settings-perf-\(UUID().uuidString)",
                                   credentialExists: { _ in true }, readCredential: { _ in "fixture" },
                                   makeProcess: { _, _ in SettingsPerfConnection(histories: histories) },
                                   makeGhq: { nil })
        defer { model.terminate() }
        model.start()
        XCTAssertNil(model.startupFailure)

        let suite = "SettingsPerformance.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let pasteboard = NSPasteboard(name: .init("dev.tncode.settings-perf.\(UUID().uuidString)"))
        let settings = AppearanceSettings(defaults: defaults)

        let product = WorkspaceView(model: model, chatWidthMode: .comfortable, browserDefaults: defaults,
                                    workspacePasteboard: pasteboard)
            .background(WindowChrome().frame(width: 0, height: 0))
            .modifier(SettingsPresentation(model: model, appearance: settings, browserDefaults: defaults,
                                           pasteboard: pasteboard, openWelcome: {}))
            .defaultAppStorage(defaults)
            .frame(minWidth: 800, minHeight: 540)
            .environment(\.colorScheme, .dark)
            .environment(\.t3Themes, settings.themes)
            .t3Typography(settings.typography)
            .ignoresSafeArea()
        let size = NSSize(width: 1080, height: 720)
        let host = NSHostingView(rootView: product)
        host.sizingOptions = []
        host.appearance = appearance
        let window = session.makeOffscreenWindow(size: size, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                                 appearance: appearance)
        window.contentView = host
        window.styleMask.insert(.fullSizeContentView)
        window.setFrame(NSRect(origin: .init(x: -10000, y: -10000), size: size), display: false)
        defer { window.close() }

        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        model.selectConversation(openThread.id, in: project.id)
        Self.settle(host)

        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width) * 2,
            pixelsHigh: Int(size.height) * 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = size

        func drawHost() {
            host.effectiveAppearance.performAsCurrentDrawingAppearance {
                host.cacheDisplay(in: host.bounds, to: bitmap)
            }
        }

        func bitmapHash() -> Int {
            drawHost()
            guard let ptr = bitmap.bitmapData else { return 0 }
            let count = bitmap.bytesPerRow * bitmap.pixelsHigh
            var hasher = Hasher()
            hasher.combine(bytes: UnsafeRawBufferPointer(start: ptr, count: count))
            return hasher.finalize()
        }

        func measure(_ action: () -> Void) -> (ms: Double, passes: Int) {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            action()
            let passes = Self.settle(host)
            return (Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000, passes)
        }

        func measureWithDraw(_ action: () -> Void) -> (ms: Double, passes: Int) {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            action()
            let passes = Self.settle(host)
            drawHost()
            return (Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000, passes)
        }

        var scenarios: [Scenario] = []
        var diagnostics: [Diagnostics] = []

        var idle = Scenario(name: "idle")
        for _ in 0..<12 * rounds("idle") { idle.samples.append(measure {}.ms) }
        scenarios.append(idle)

        let modalFrame = T3RouteModalLayout.frame(in: size)
        let dumpLayers = environment["TNCODE_PERF_DUMP_LAYERS"] == "1"

        model.openSettings(.general)
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.04))
        }
        Self.settle(host)

        func navigate(_ page: SettingsPage, anchor: SettingsAnchor? = nil) {
            model.settingsRequest?.navigate(to: page, anchor: anchor, projectID: nil)
        }

        if rounds("keybindings-open") > 0 {
            var openScenario = Scenario(name: "keybindings-open")
            for _ in 0..<(3 * rounds("keybindings-open")) {
                navigate(.general)
                Self.settle(host)
                let result = measure { navigate(.keybindings) }
                openScenario.samples.append(result.ms)
                let scroll = Self.settingsDetailScrollView(in: host, modalFrame: modalFrame)
                if scroll == nil || (scroll?.documentView?.frame.height ?? 0) < 1000 {
                    openScenario.errors += 1
                }
            }
            scenarios.append(openScenario)
        }

        let pages: [(name: String, page: SettingsPage, anchor: SettingsAnchor?)] = [
            ("keybindings", .keybindings, nil),
            ("appearance", .appearance, nil),
            ("providers", .model, nil),
            ("threads", .threads, nil),
        ]

        for entry in pages {
            let scrollName = "\(entry.name)-scroll"
            let scrollFrameName = "\(entry.name)-scroll-frame"
            let frameName = "\(entry.name)-frame"
            let wantScroll = rounds(scrollName)
            let wantScrollFrame = rounds(scrollFrameName)
            let wantFrame = rounds(frameName)
            if wantScroll == 0 && wantScrollFrame == 0 && wantFrame == 0 { continue }

            navigate(entry.page, anchor: entry.anchor)
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.03))
            }
            Self.settle(host)
            // Warm initial display once before timing scroll steps.
            let initialHash = bitmapHash()

            guard let scroll = Self.settingsDetailScrollView(in: host, modalFrame: modalFrame),
                  let document = scroll.documentView,
                  document.frame.height > scroll.contentView.bounds.height + 20 else {
                var s = Scenario(name: scrollName)
                s.skipped = "Detail scroll view missing or fits viewport."
                scenarios.append(s)
                var f = Scenario(name: frameName)
                f.skipped = "Detail scroll view missing or fits viewport."
                scenarios.append(f)
                continue
            }

            let clip = scroll.contentView
            let docHeightBefore = Double(document.frame.height)
            let viewportHeight = Double(clip.bounds.height)
            let viewportWidth = Double(clip.bounds.width)
            let scrollBitmap = try XCTUnwrap(scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds))

            func measureWithScrollDraw(_ action: () -> Void) -> (ms: Double, passes: Int) {
                let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                action()
                let passes = Self.settle(host)
                host.effectiveAppearance.performAsCurrentDrawingAppearance {
                    scroll.cacheDisplay(in: scroll.bounds, to: scrollBitmap)
                }
                return (Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000, passes)
            }

            // Reset to top before measuring.
            clip.scroll(to: .zero)
            scroll.reflectScrolledClipView(clip)
            Self.settle(host)

            enum DrawMode { case none, scrollView, fullHost }

            func runScrollSweep(into scenario: inout Scenario, draw: DrawMode, stepsEachWay: Int, repeatCount: Int) -> (maxY: Double, midHash: Int, maxPasses: Int) {
                var maxReached: CGFloat = 0
                var midHash = initialHash
                var maxPasses = 0
                for round in 0..<repeatCount {
                    clip.scroll(to: .zero)
                    scroll.reflectScrolledClipView(clip)
                    Self.settle(host)

                    let initialMaxY = max(0, document.frame.height - clip.bounds.height)
                    let stepSize = max(120, ceil(initialMaxY / CGFloat(stepsEachWay)))

                    var y: CGFloat = 0
                    var steps = 0
                    while steps < stepsEachWay + 6 {
                        let maxY = max(0, document.frame.height - clip.bounds.height)
                        if y >= maxY - 1 { break }
                        y = min(maxY, y + stepSize)
                        let target = y
                        let stepAction = {
                            clip.scroll(to: NSPoint(x: 0, y: target))
                            scroll.reflectScrolledClipView(clip)
                        }
                        let measured: (ms: Double, passes: Int) = switch draw {
                        case .none: measure(stepAction)
                        case .scrollView: measureWithScrollDraw(stepAction)
                        case .fullHost: measureWithDraw(stepAction)
                        }
                        scenario.samples.append(measured.ms)
                        maxPasses = max(maxPasses, measured.passes)
                        maxReached = max(maxReached, clip.bounds.origin.y)
                        if round == 0 && steps == 2 {
                            midHash = bitmapHash()
                        }
                        steps += 1
                    }
                    // Scroll back up to top.
                    var upSteps = 0
                    while upSteps < stepsEachWay + 6 {
                        if clip.bounds.origin.y <= 1 { break }
                        let target = max(0, clip.bounds.origin.y - stepSize)
                        let stepAction = {
                            clip.scroll(to: NSPoint(x: 0, y: target))
                            scroll.reflectScrolledClipView(clip)
                        }
                        let measured: (ms: Double, passes: Int) = switch draw {
                        case .none: measure(stepAction)
                        case .scrollView: measureWithScrollDraw(stepAction)
                        case .fullHost: measureWithDraw(stepAction)
                        }
                        scenario.samples.append(measured.ms)
                        maxPasses = max(maxPasses, measured.passes)
                        upSteps += 1
                    }
                    let expectedMax = max(0, document.frame.height - clip.bounds.height)
                    if maxReached < min(expectedMax, 200) * 0.5 || clip.bounds.origin.y > 4 {
                        scenario.errors += 1
                    }
                }
                return (Double(maxReached), midHash, maxPasses)
            }

            var maxReachedY = 0.0
            var midHash = initialHash
            var maxSettlePasses = 0

            if wantScroll > 0 {
                var scrollScenario = Scenario(name: scrollName)
                let result = runScrollSweep(into: &scrollScenario, draw: .none, stepsEachWay: 20, repeatCount: wantScroll)
                maxReachedY = max(maxReachedY, result.maxY)
                midHash = result.midHash
                maxSettlePasses = max(maxSettlePasses, result.maxPasses)
                if midHash == initialHash { scrollScenario.errors += 1 }
                scenarios.append(scrollScenario)
            }

            if wantScrollFrame > 0 {
                var scrollFrameScenario = Scenario(name: scrollFrameName)
                let result = runScrollSweep(into: &scrollFrameScenario, draw: .scrollView, stepsEachWay: 8, repeatCount: wantScrollFrame)
                maxReachedY = max(maxReachedY, result.maxY)
                midHash = result.midHash
                maxSettlePasses = max(maxSettlePasses, result.maxPasses)
                if midHash == initialHash { scrollFrameScenario.errors += 1 }
                scenarios.append(scrollFrameScenario)
            }

            if wantFrame > 0 {
                var frameScenario = Scenario(name: frameName)
                let result = runScrollSweep(into: &frameScenario, draw: .fullHost, stepsEachWay: 6, repeatCount: wantFrame)
                maxReachedY = max(maxReachedY, result.maxY)
                midHash = result.midHash
                maxSettlePasses = max(maxSettlePasses, result.maxPasses)
                if midHash == initialHash { frameScenario.errors += 1 }
                scenarios.append(frameScenario)
            }

            let stats = Self.inspectTree(host: host, scroll: scroll, dump: dumpLayers ? entry.name : nil)
            diagnostics.append(Diagnostics(
                page: entry.name,
                viewportWidth: viewportWidth,
                viewportHeight: viewportHeight,
                documentHeightBefore: docHeightBefore,
                documentHeightAfter: Double(document.frame.height),
                maxReachedY: maxReachedY,
                maxSettlePasses: maxSettlePasses,
                nsViewCount: stats.nsViews,
                trackingAreaCount: stats.trackingAreas,
                scrollLayerCount: stats.scrollLayers,
                scrollShadowLayerCount: stats.scrollShadowLayers,
                scrollUnpathedShadowLayerCount: stats.scrollUnpathedShadowLayers,
                scrollFilteredLayerCount: stats.scrollFilteredLayers,
                hostLayerCount: stats.hostLayers,
                hostShadowLayerCount: stats.hostShadowLayers,
                hostUnpathedShadowLayerCount: stats.hostUnpathedShadowLayers,
                hostFilteredLayerCount: stats.hostFilteredLayers,
                pixelsChanged: midHash != initialHash
            ))
        }

        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        let report = Report(configuration: configuration, scenarios: scenarios, diagnostics: diagnostics)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: session.directory.appending(path: "settings-performance.json"))
        for scenario in report.scenarios {
            let median = scenario.median.map { String(format: "%.2f", $0) } ?? "-"
            let p95 = scenario.p95.map { String(format: "%.2f", $0) } ?? "-"
            print("settings-perf \(scenario.name): median \(median) ms (p95 \(p95) ms) over \(scenario.samples.count) steps, " +
                  "\(scenario.errors) errors\(scenario.skipped.map { ", skipped: \($0)" } ?? "")")
        }
        for diag in report.diagnostics {
            print("settings-diag \(diag.page): doc \(Int(diag.documentHeightBefore))->\(Int(diag.documentHeightAfter))pt " +
                  "maxY=\(Int(diag.maxReachedY)) settleMax=\(diag.maxSettlePasses) " +
                  "views=\(diag.nsViewCount) tracking=\(diag.trackingAreaCount) " +
                  "scrollLayers=\(diag.scrollLayerCount)(sh=\(diag.scrollShadowLayerCount)/unp=\(diag.scrollUnpathedShadowLayerCount),flt=\(diag.scrollFilteredLayerCount)) " +
                  "hostLayers=\(diag.hostLayerCount)(sh=\(diag.hostShadowLayerCount)/unp=\(diag.hostUnpathedShadowLayerCount),flt=\(diag.hostFilteredLayerCount)) " +
                  "pixelsChanged=\(diag.pixelsChanged)")
        }
        XCTAssertEqual(report.scenarios.map(\.errors).reduce(0, +), 0, "A scroll scenario did not take effect.")
    }

    private struct TreeStats {
        var nsViews = 0
        var trackingAreas = 0
        var scrollLayers = 0
        var scrollShadowLayers = 0
        var scrollUnpathedShadowLayers = 0
        var scrollFilteredLayers = 0
        var hostLayers = 0
        var hostShadowLayers = 0
        var hostUnpathedShadowLayers = 0
        var hostFilteredLayers = 0
    }

    private static func inspectTree(host: NSView, scroll: NSScrollView, dump: String?) -> TreeStats {
        var stats = TreeStats()
        func visitView(_ view: NSView) {
            stats.nsViews += 1
            stats.trackingAreas += view.trackingAreas.count
            for sub in view.subviews { visitView(sub) }
        }
        visitView(scroll)

        var shadowBuckets: [String: Int] = [:]
        var filterBuckets: [String: Int] = [:]
        var groupBuckets: [String: Int] = [:]

        func visitLayer(_ layer: CALayer, inScroll: Bool) {
            let nowInScroll = inScroll || layer === scroll.layer
            stats.hostLayers += 1
            if nowInScroll {
                stats.scrollLayers += 1
                if dump != nil {
                    let hasMask = layer.mask != nil
                    let alpha = layer.opacity
                    let groupOp = layer.allowsGroupOpacity && alpha < 1
                    let comp = layer.compositingFilter != nil
                    let bigClip = layer.masksToBounds && layer.cornerRadius > 0 && (layer.bounds.height > 200 || layer.bounds.width > 200)
                    let bigLayer = layer.bounds.height > 1000 && (alpha < 1 || hasMask || layer.masksToBounds)
                    if hasMask || groupOp || comp || layer.shouldRasterize || bigClip || bigLayer {
                        let key = "mask=\(hasMask) op=\(String(format: "%.2f", alpha)) grp=\(layer.allowsGroupOpacity) clip=\(layer.masksToBounds) r=\(Int(layer.cornerRadius)) \(Int(layer.bounds.width))x\(Int(layer.bounds.height)) \(type(of: layer)) subs=\(layer.sublayers?.count ?? 0)"
                        groupBuckets[key, default: 0] += 1
                    }
                }
            }
            if layer.shadowOpacity > 0 {
                stats.hostShadowLayers += 1
                if nowInScroll { stats.scrollShadowLayers += 1 }
                let unpathed = layer.shadowPath == nil
                if unpathed {
                    stats.hostUnpathedShadowLayers += 1
                    if nowInScroll { stats.scrollUnpathedShadowLayers += 1 }
                }
                if dump != nil {
                    let scope = nowInScroll ? "scroll" : "outer"
                    let key = "\(scope) r=\(String(format: "%.1f", layer.shadowRadius)) op=\(String(format: "%.2f", layer.shadowOpacity)) path=\(!unpathed) \(Int(layer.bounds.width))x\(Int(layer.bounds.height)) \(type(of: layer))"
                    shadowBuckets[key, default: 0] += 1
                }
            }
            let filterCount = (layer.filters?.count ?? 0) + (layer.backgroundFilters?.count ?? 0)
            if filterCount > 0 {
                stats.hostFilteredLayers += 1
                if nowInScroll { stats.scrollFilteredLayers += 1 }
                if dump != nil {
                    let scope = nowInScroll ? "scroll" : "outer"
                    let names = ((layer.filters ?? []) + (layer.backgroundFilters ?? [])).map { String(describing: $0) }.joined(separator: ",")
                    let key = "\(scope) \(Int(layer.bounds.width))x\(Int(layer.bounds.height)) \(names)"
                    filterBuckets[key, default: 0] += 1
                }
            }
            for sub in layer.sublayers ?? [] { visitLayer(sub, inScroll: nowInScroll) }
        }
        if let rootLayer = host.layer { visitLayer(rootLayer, inScroll: false) }
        if let dump {
            print("settings-layers \(dump) shadows:")
            for (k, v) in shadowBuckets.sorted(by: { $0.value > $1.value }).prefix(15) {
                print("  \(v)x \(k)")
            }
            print("settings-layers \(dump) filters:")
            for (k, v) in filterBuckets.sorted(by: { $0.value > $1.value }).prefix(15) {
                print("  \(v)x \(k)")
            }
            print("settings-layers \(dump) groups:")
            for (k, v) in groupBuckets.sorted(by: { $0.value > $1.value }).prefix(20) {
                print("  \(v)x \(k)")
            }
        }
        return stats
    }

    @discardableResult
    private static func settle(_ host: NSView) -> Int {
        var quiet = 0
        var passes = 0
        while quiet < 3 && passes < 400 {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            host.layoutSubtreeIfNeeded()
            CATransaction.flush()
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.001))
            quiet = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started < 150_000 ? quiet + 1 : 0
            passes += 1
        }
        return passes
    }

    /// Finds the frontmost detail `NSScrollView` belonging to the Settings modal (excluding the Workspace
    /// transcript behind it and the 240pt Settings navigation sidebar on the left).
    private static func settingsDetailScrollView(in host: NSView, modalFrame: T3RouteModalLayout.Frame) -> NSScrollView? {
        var matches: [NSScrollView] = []
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView {
                let rect = scroll.convert(scroll.bounds, to: host)
                // Modal detail sits to the right of the 240pt Settings nav sidebar and inside the modal bounds.
                let insideModal = rect.minX >= modalFrame.minX + 200 && rect.maxX <= modalFrame.minX + modalFrame.width + 4
                let tallEnough = rect.height > 300 && rect.width > 400
                if insideModal && tallEnough {
                    matches.append(scroll)
                }
            }
            for sub in view.subviews { visit(sub) }
        }
        visit(host)
        // Frontmost (last in subview order) belongs to the Settings overlay rather than WorkspaceView behind it.
        return matches.last
    }
}

@MainActor private final class SettingsPerfConnection: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private let histories: [String: [ChatMessage]]

    init(histories: [String: [ChatMessage]]) { self.histories = histories }

    func send(_ command: any Encodable) throws {
        if let open = command as? OpenConversation {
            let history = histories[open.threadID] ?? []
            DispatchQueue.main.async { [weak self] in self?.onEvent?(.ready(history, supportsImages: false)) }
        }
    }

    func close() {
        onEvent = nil
        onClose = nil
    }
}
