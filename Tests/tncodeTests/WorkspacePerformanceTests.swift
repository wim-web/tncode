import AppKit
import SwiftUI
import XCTest
@testable import tncode

/// Measures what one action costs the workspace view on the main thread: a typed key, a streamed chunk of a reply,
/// a thread switch, a scroll step and a resize step. The window is offscreen and never shown.
///
/// Typing has four scenarios. `typing` is a key in the middle of a message. `firstKey` is the key that starts a
/// message and the one that empties it, which turn Send on and off. `typingRunning` is a key typed while a turn runs
/// under a streamed reply. `draftSave` is the half second after a key in which the draft is saved, and `pause` the
/// same half second with nothing to save, so the save costs their difference. While a turn runs, SwiftUI draws the
/// offscreen window on every pass for a quarter second ahead of each tick of the working time, which shows as a
/// few slow actions in `typingRunning` and `streaming`: read their medians.
///
/// Run it with `node scripts/measure-workspace-performance.mjs`, which builds for release and passes the folder
/// for the report in TNCODE_DESIGN_SNAPSHOTS. TNCODE_PERF_WORKLOAD picks `small`, `typical` (the default: five
/// projects, fifteen threads and an eighteen message thread) or `large`. TNCODE_PERF_PROFILE names one scenario
/// to run alone and many times over, long enough to sample with a profiler.
@MainActor
final class WorkspacePerformanceTests: XCTestCase {
    private struct Workload {
        let name: String
        let projects: Int
        let threadsPerProject: Int
        let messages: Int

        static let all = [Workload(name: "small", projects: 1, threadsPerProject: 2, messages: 2),
                          Workload(name: "typical", projects: 5, threadsPerProject: 3, messages: 18),
                          Workload(name: "large", projects: 8, threadsPerProject: 8, messages: 120)]
    }

    private struct Scenario: Encodable {
        let name: String
        /// Main-thread CPU milliseconds per action, from the action until the view is quiet again.
        var samples: [Double] = []
        /// Actions whose result did not reach the model or the view.
        var errors = 0
        var skipped: String?

        var median: Double? {
            guard !samples.isEmpty else { return nil }
            let sorted = samples.sorted()
            return sorted.count % 2 == 1 ? sorted[sorted.count / 2]
                : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        }

        /// The cost nineteen actions in twenty stay under: what a hitch costs, where the median hides it.
        var p95: Double? {
            guard !samples.isEmpty else { return nil }
            let sorted = samples.sorted()
            return sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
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
        let workload: String
        let configuration: String
        let unit = "main-thread CPU ms per action"
        let scenarios: [Scenario]
    }

    func testMeasureWorkspaceUpdates() throws {
        let session = try DesignSnapshotSession.open()
        let environment = ProcessInfo.processInfo.environment
        let name = environment["TNCODE_PERF_WORKLOAD"] ?? "typical"
        let workload = try XCTUnwrap(Workload.all.first { $0.name == name }, "Unknown TNCODE_PERF_WORKLOAD \(name)")
        let profiled = environment["TNCODE_PERF_PROFILE"]
        func rounds(_ scenario: String) -> Int { profiled == nil ? 1 : profiled == scenario ? 25 : 0 }
        let root = FileManager.default.temporaryDirectory.appending(path: "performance-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date()
        var histories: [String: [ChatMessage]] = [:]
        var projects: [Project] = []
        for projectIndex in 0..<workload.projects {
            let folder = root.appending(path: "projects/project-\(projectIndex)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let threads = (0..<workload.threadsPerProject).map { threadIndex in
                Conversation(id: UUID(), title: PerformanceFixture.title(projectIndex * 31 + threadIndex),
                             lastActiveAt: now.addingTimeInterval(-Double(projectIndex * 5400 + threadIndex * 660 + 120)),
                             shelf: projectIndex == 1 && threadIndex == 0 ? .pinned : nil, isDraft: false)
            }
            for (threadIndex, thread) in threads.enumerated() {
                let count = projectIndex == 0 && threadIndex == 0 ? workload.messages
                    : projectIndex == 0 && threadIndex == 1 ? max(2, workload.messages / 2) : 2
                histories[thread.id.uuidString] = PerformanceFixture.history(count: count, seed: projectIndex * 97 + threadIndex)
            }
            projects.append(Project(id: UUID(), path: folder.path, title: "project-\(projectIndex)", conversations: threads,
                                    selectedConversation: threads[0].id,
                                    createdAt: now.addingTimeInterval(-86400 * Double(projectIndex + 3))))
        }
        let project = projects[0]
        let open = project.conversations[0]
        let other = project.conversations[1]
        do {
            // The store holds the workspace's lock until it goes away, and the model opens its own.
            let store = try WorkspaceStore(root: root)
            try store.save(Workspace(projects: projects, selectedProject: project.id,
                                     model: ModelSettings(model: "claude-opus-4-5", thinkingLevel: .low),
                                     welcomeCompleted: true))
            // A worker creates a thread's history folder when it first opens the thread, and the app keeps what the
            // thread last showed there.
            for thread in projects.flatMap({ project in project.conversations.map { (project.id, $0.id) } }) {
                try FileManager.default.createDirectory(at: store.history(project: thread.0, conversation: thread.1),
                                                        withIntermediateDirectories: true)
            }
        }

        var connections: [PerformanceConnection] = []
        let model = WorkspaceModel(root: root, keychainService: "performance-\(UUID().uuidString)",
                                   credentialExists: { _ in true }, readCredential: { _ in "fixture" },
                                   makeProcess: { _, _ in
            let connection = PerformanceConnection(histories: histories)
            connections.append(connection)
            return connection
        }, makeGhq: { nil })
        defer { model.terminate() }
        model.start()
        XCTAssertNil(model.startupFailure)

        let suite = "WorkspacePerformance.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let pasteboard = NSPasteboard(name: .init("dev.tncode.performance.\(UUID().uuidString)"))
        let settings = AppearanceSettings(defaults: defaults)
        // The app's own window content, as TncodeApp builds it.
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
        for _ in 0..<12 {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
        }
        // The app opens on a new draft. The measurements run in a thread with a history, opened from the window
        // as a click on its row does.
        model.selectConversation(open.id, in: project.id)
        Self.settle(host)
        guard model.conversation?.id == open.id, model.messages.count == workload.messages else {
            return XCTFail("The thread to measure did not open.")
        }

        func measure(_ action: () -> Void) -> Double {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            action()
            Self.settle(host)
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000
        }

        /// Main-thread CPU milliseconds over `seconds` in which the action's deferred work runs, such as the save
        /// a pause in typing starts.
        func measure(over seconds: Double, _ action: () -> Void) -> Double {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            action()
            let end = Date(timeIntervalSinceNow: seconds)
            while Date() < end { Self.pass(host) }
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000
        }

        // Nothing happens: what the measuring itself costs.
        var idle = Scenario(name: "idle")
        for _ in 0..<12 * rounds("idle") { idle.samples.append(measure {}) }

        let text = "Rename the helper and update its three callers."
        func insert(_ string: String, into editor: NSTextView) {
            editor.insertText(string, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        func clear(_ editor: NSTextView) {
            editor.selectAll(nil)
            editor.insertText("", replacementRange: editor.selectedRange())
        }
        /// Types `text` a key at a time, then empties the field.
        func type(into editor: NSTextView, _ scenario: inout Scenario) {
            for character in text {
                scenario.samples.append(measure { insert(String(character), into: editor) })
            }
            if model.draft != text { scenario.errors += 1 }
            clear(editor)
            Self.settle(host)
            if !model.draft.isEmpty { scenario.errors += 1 }
        }

        var typing = Scenario(name: "typing")
        var firstKey = Scenario(name: "firstKey")
        var draftSave = Scenario(name: "draftSave")
        var pause = Scenario(name: "pause")
        if let field = Self.composerField(in: host), window.makeFirstResponder(field),
           let editor = field.currentEditor() as? NSTextView {
            for _ in 0..<rounds("typing") { type(into: editor, &typing) }
            // The key that starts a message turns Send on, and the one that empties it turns Send off.
            for _ in 0..<12 * rounds("firstKey") {
                firstKey.samples.append(measure { insert("R", into: editor) })
                if model.draft != "R" { firstKey.errors += 1 }
                firstKey.samples.append(measure { clear(editor) })
                if !model.draft.isEmpty { firstKey.errors += 1 }
            }
            // A pause in typing saves the draft. The half second with nothing to save says what the waiting costs.
            let index = root.appending(path: "workspace.json")
            for round in 0..<4 * max(rounds("draftSave"), rounds("pause")) {
                insert("Rename", into: editor)
                Self.settle(host)
                let typed = "typed-\(round)-\(UUID().uuidString)"
                draftSave.samples.append(measure(over: 0.5) { insert(typed, into: editor) })
                if (try? String(contentsOf: index, encoding: .utf8))?.contains(typed) != true { draftSave.errors += 1 }
                pause.samples.append(measure(over: 0.5) {})
                clear(editor)
                _ = measure(over: 0.5) {}
            }
        } else {
            typing.skipped = "The composer field did not take focus."
            firstKey.skipped = typing.skipped
            draftSave.skipped = typing.skipped
            pause.skipped = typing.skipped
        }

        var scrolling = Scenario(name: "scroll")
        if let scroll = Self.transcriptScrollView(in: host), let document = scroll.documentView,
           document.frame.height > scroll.contentView.bounds.height + 1 {
            let clip = scroll.contentView
            // An opened thread shows its end, not its start. Offscreen the list stops short of the last row.
            if clip.bounds.maxY < document.frame.height * 0.6 { scrolling.errors += 1 }
            // Ten steps of 240 points up and ten back down, as a wheel does.
            for _ in 0..<rounds("scroll") {
                let start = clip.bounds.origin.y
                let below = document.frame.height - clip.bounds.maxY
                var top = start
                for direction in Array(repeating: CGFloat(-240), count: 10) + Array(repeating: 240, count: 10) {
                    let end = max(0, document.frame.height - clip.bounds.height)
                    let y = min(end, max(0, clip.bounds.origin.y + direction))
                    scrolling.samples.append(measure {
                        clip.scroll(to: NSPoint(x: 0, y: y))
                        scroll.reflectScrolledClipView(clip)
                        // Moving the clip directly skips AppKit's user-scroll notification.
                        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
                    })
                    top = min(top, clip.bounds.origin.y)
                }
                // The list grows under the wheel as its rows are measured, so the steps only have to go up most of
                // the way asked and come back to where they started, counted from the end.
                if start - top < min(start, 2400) / 2 ||
                    abs(document.frame.height - clip.bounds.maxY - below) > clip.bounds.height {
                    scrolling.errors += 1
                }
            }
        } else {
            scrolling.skipped = "The transcript fits its viewport."
        }

        var resizing = Scenario(name: "resize")
        for step in Array(repeating: Array(1...10), count: rounds("resize")).joined() {
            let next = NSSize(width: size.width + CGFloat(step) * 12, height: size.height)
            resizing.samples.append(measure { window.setContentSize(next) })
            if abs(host.frame.width - next.width) > 1 { resizing.errors += 1 }
        }
        window.setContentSize(size)
        Self.settle(host)

        var switching = Scenario(name: "threadSwitch")
        for round in 0..<10 * rounds("threadSwitch") {
            let target = round % 2 == 0 ? other : open
            switching.samples.append(measure { model.selectConversation(target.id, in: project.id) })
            if model.conversation?.id != target.id || model.messages.count != histories[target.id.uuidString]?.count {
                switching.errors += 1
            }
        }

        // A reply arrives as Pi sends it: the whole text so far, a few characters longer each time.
        var streaming = Scenario(name: "streaming")
        var typingRunning = Scenario(name: "typingRunning")
        guard model.conversation?.id == open.id else { return XCTFail("The measured thread is no longer open.") }
        var history = histories[open.id.uuidString] ?? []
        let turns = profiled == nil ? 1 : profiled == "streaming" ? 25 : profiled == "typingRunning" ? 1 : 0
        for turn in 0..<turns {
            model.draft = "Summarize what changed and why."
            model.send()
            let connection = try XCTUnwrap(connections.last)
            guard let prompt = connection.prompts.last, connection.prompts.count == turn + 1 else {
                streaming.skipped = "The prompt did not reach the worker."
                break
            }
            history.append(ChatMessage(id: prompt.turnID.uuidString, role: .user, text: prompt.text))
            connection.emit(.history(history))
            Self.settle(host)
            let reply = PerformanceFixture.reply
            let characters = Array(reply)
            let partials = stride(from: 12, to: characters.count + 12, by: 12).map {
                String(characters[..<min($0, characters.count)])
            }
            let before = Self.pixels(of: host)
            for partial in partials {
                streaming.samples.append(measure { connection.emit(.partial(partial)) })
                if model.partial != partial { streaming.errors += 1 }
            }
            // The streamed text reached the screen, not only the model.
            if Self.pixels(of: host) == before { streaming.errors += 1 }
            if rounds("typingRunning") > 0 {
                if let field = Self.composerField(in: host), window.makeFirstResponder(field),
                   let editor = field.currentEditor() as? NSTextView {
                    for _ in 0..<rounds("typingRunning") { type(into: editor, &typingRunning) }
                    // The emptied draft is saved before the turn ends.
                    _ = measure(over: 0.5) {}
                } else {
                    typingRunning.skipped = "The composer field did not take focus."
                }
                if model.partial != partials.last { typingRunning.errors += 1 }
            }
            history.append(ChatMessage(id: "reply-\(turn)", role: .assistant, text: reply, canFork: true))
            connection.emit(.finished(turnID: prompt.turnID, history, error: nil))
            Self.settle(host)
            if model.messages.last?.text != reply || !model.partial.isEmpty { streaming.errors += 1 }
        }

        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        let report = Report(workload: workload.name, configuration: configuration,
                            scenarios: [idle, typing, firstKey, typingRunning, draftSave, pause, scrolling, resizing,
                                        switching, streaming])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: session.directory.appending(path: "workspace-performance.json"))
        for scenario in report.scenarios {
            let median = scenario.median.map { String(format: "%.2f", $0) } ?? "-"
            let p95 = scenario.p95.map { String(format: "%.2f", $0) } ?? "-"
            print("performance \(workload.name) \(scenario.name): median \(median) ms, p95 \(p95) ms over " +
                  "\(scenario.samples.count) actions, \(scenario.errors) errors\(scenario.skipped.map { ", skipped: \($0)" } ?? "")")
        }
        XCTAssertEqual(report.scenarios.map(\.errors).reduce(0, +), 0, "An action did not take effect.")
    }

    /// Runs the main run loop until the view stops working, so an action's deferred updates count toward it.
    private static func settle(_ host: NSView) {
        var quiet = 0
        var passes = 0
        while quiet < 3 && passes < 400 {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            pass(host)
            quiet = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started < 150_000 ? quiet + 1 : 0
            passes += 1
        }
    }

    /// One turn of what the window does between events: lay out, commit and run what waits on the run loop.
    private static func pass(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        CATransaction.flush()
        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.004))
    }

    private static func composerField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable, field.accessibilityIdentifier() == "composer" { return field }
        return view.subviews.lazy.compactMap(composerField).first
    }

    /// The transcript's scroll view takes more than half the window; the sidebar's and a table's are narrower.
    private static func transcriptScrollView(in view: NSView) -> NSScrollView? {
        var found: [NSScrollView] = []
        func visit(_ child: NSView) {
            if let scroll = child as? NSScrollView, scroll.frame.width > view.bounds.width / 2 { found.append(scroll) }
            child.subviews.forEach(visit)
        }
        visit(view)
        return found.max { $0.frame.height < $1.frame.height }
    }

    private static func pixels(of view: NSView) -> Data? {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap.bitmapData.map { Data(bytes: $0, count: bitmap.bytesPerRow * bitmap.pixelsHigh) }
    }
}

@MainActor private final class PerformanceConnection: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private let histories: [String: [ChatMessage]]
    private(set) var prompts: [SendPrompt] = []

    init(histories: [String: [ChatMessage]]) { self.histories = histories }

    func send(_ command: any Encodable) throws {
        if let open = command as? OpenConversation {
            let history = histories[open.threadID] ?? []
            // A worker answers after the app has drawn the thread it is opening.
            DispatchQueue.main.async { [weak self] in self?.onEvent?(.ready(history, supportsImages: false)) }
        }
        if let prompt = command as? SendPrompt { prompts.append(prompt) }
    }

    func close() {
        onEvent = nil
        onClose = nil
    }

    func emit(_ event: PiEvent) { onEvent?(event) }
}

/// Threads shaped like the ones people keep: short questions, replies of a few hundred to fifteen hundred
/// characters with lists, inline code, a code block and now and then a table.
private enum PerformanceFixture {
    static func title(_ index: Int) -> String {
        let titles = ["サイドバーの行の高さを合わせる", "Fix worktree retry after relaunch", "使用量の表示がずれる",
                      "Investigate flaky terminal test", "モデルの切り替えを速くする", "Review the PR panel layout",
                      "設定の検索を直す", "Add keyboard shortcuts doc", "添付ファイルの保存先を選ぶ"]
        return titles[index % titles.count]
    }

    static func history(count: Int, seed: Int) -> [ChatMessage] {
        (0..<count).map { index in
            index % 2 == 0
                ? ChatMessage(id: "u\(seed)-\(index)", role: .user, text: question(seed + index))
                : ChatMessage(id: "a\(seed)-\(index)", role: .assistant, text: answer(seed + index), canFork: true)
        }
    }

    static func question(_ index: Int) -> String {
        let questions = ["サイドバーの行が T3 Code と違って見えます。余白とフォントを比べてもらえますか？",
                         "Why does the worktree launch retry twice after a relaunch?",
                         "この関数の呼び出し元を全部洗い出して、影響範囲を教えてください。",
                         "Apply it, then run the tests that cover the picker."]
        return questions[index % questions.count]
    }

    static func answer(_ index: Int) -> String {
        index % 3 == 0 ? long : short
    }

    static let short = """
    2 か所を比べました。T3 Code はスレッドのタイトルに **13px** を使い、行の内側の余白は `0.625rem` です。

    1. スレッドの行の高さは 28px です。
    2. プロジェクトの見出しはフォルダのアイコンを使います。
    3. 選択中の行は `accent` を薄く敷いた背景になります。

    The selected row keeps its background while the pointer is over another row, and the hover color comes from `palette.sidebarAccent`.
    """

    static let long = """
    ## 原因

    `connect()` が毎回 `resetConnection()` を呼び、そのたびに **履歴を読み直して** います。読み直しそのものは速いのですが、補助プロセスの起動を待つので表示が遅れます。

    - 起動は 1 回あたり約 0.5 秒かかります。
    - 履歴の読み込みは数ミリ秒です。
    - `ready` が届くまで一覧は空のままです。

    ## 変更

    ```swift
    func connect() {
        resetConnection()
        guard let store, let project, let conversation else { return }
        let command = try openCommand(project: project, thread: conversation, store: store)
        let worker = try conversationWorker(store, command: command)
        attach(worker, config: command.config)
        try worker.send(command)
    }
    ```

    | 操作 | 変更前 | 変更後 |
    | --- | --- | --- |
    | スレッドを開く | 1.2 s | 0.1 s |
    | 送信できるまで | 1.2 s | 1.2 s |

    The change keeps the worker's history as the source of truth. When `ready` arrives with a different history, the view replaces what it showed. Nothing else reads the saved copy, so a stale one corrects itself on the next open.

    > 既存のスレッドは、最初に開いたときだけ今までどおり待ちます。
    """

    static let reply = long + "\n\n" + short
}
