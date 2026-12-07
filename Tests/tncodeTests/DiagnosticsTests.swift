import XCTest
@testable import tncode

@MainActor
final class DiagnosticsTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        // The real path, as a folder's listing gives it: /private/var, where the temporary folder's own is /var.
        let real = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(real) }
        folder = URL(fileURLWithPath: String(cString: real), isDirectory: true)
            .appendingPathComponent("diagnostics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: The log

    private final class Clock: @unchecked Sendable {
        var time = Date(timeIntervalSince1970: 1_796_600_000)
        func advance(_ seconds: TimeInterval) { time += seconds }
    }

    private func lines(_ name: String = DiagnosticLog.fileName, in directory: URL? = nil) throws -> [DiagnosticLog.Entry] {
        let data = try Data(contentsOf: (directory ?? folder).appendingPathComponent(name))
        let decoder = DiagnosticLog.makeDecoder()
        return try data.split(separator: 10).map { try decoder.decode(DiagnosticLog.Entry.self, from: $0) }
    }

    func testLogKeepsTheLatestEntriesAndWritesEveryOneToItsFile() throws {
        let clock = Clock()
        let log = DiagnosticLog(capacity: 3, now: { clock.time })
        log.open(folder)
        let thread = UUID()
        for index in 1...5 {
            log.note(.thread, "Step \(index)", thread: index == 5 ? thread : nil)
            clock.advance(1)
        }
        log.flush()

        XCTAssertEqual(log.recent.map(\.message), ["Step 3", "Step 4", "Step 5"])
        let written = try lines()
        XCTAssertEqual(written.map(\.message), (1...5).map { "Step \($0)" })
        XCTAssertEqual(written.last?.thread, thread)
        XCTAssertEqual(written.last?.category, .thread)
        XCTAssertEqual(written.first?.at.timeIntervalSince1970 ?? 0, 1_796_600_000, accuracy: 0.001)
        // The time is readable as written, with the local offset.
        let text = try String(contentsOf: folder.appendingPathComponent(DiagnosticLog.fileName), encoding: .utf8)
        XCTAssertNotNil(text.range(of: #""at":"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}[+-]\d\d:\d\d""#, options: .regularExpression))
    }

    func testWhatHappensManyTimesASecondBecomesOneEntryThatCounts() throws {
        let clock = Clock()
        let log = DiagnosticLog(now: { clock.time })
        log.open(folder)
        let thread = UUID()
        let start = clock.time
        for _ in 0..<32 {
            log.note(.helper, "sent partial", thread: thread, repeats: true)
            clock.advance(0.125)
        }
        // The same message for another thread is its own run, and so is one that does not repeat.
        log.note(.helper, "sent partial", thread: nil, repeats: true)
        log.note(.helper, "sent partial", thread: thread)

        XCTAssertEqual(log.recent.count, 3)
        XCTAssertEqual(log.recent[0].count, 32)
        XCTAssertEqual(log.recent[0].at, start)
        XCTAssertEqual(log.recent[0].until, start + 3.875)
        XCTAssertEqual(log.recent[1].count, 1)
        XCTAssertNil(log.recent[2].count)

        // A run that goes on is written again every few seconds, so the file shows it was still going.
        for _ in 0..<32 {
            clock.advance(0.125)
            log.note(.helper, "sent partial", thread: thread, repeats: true)
        }
        log.flush()
        var counts = try lines().filter { $0.thread == thread && $0.count != nil }.map(\.count)
        XCTAssertEqual(counts, [1, 40, 64])

        // After a pause the same thing starts a new entry.
        clock.advance(DiagnosticLog.runGap)
        log.note(.helper, "sent partial", thread: thread, repeats: true)
        log.flush()
        XCTAssertEqual(log.recent.count, 4)
        XCTAssertEqual(log.recent[0].count, 64)
        XCTAssertEqual(log.recent[3].count, 1)
        counts = try lines().filter { $0.thread == thread && $0.count != nil }.map(\.count)
        XCTAssertEqual(counts, [1, 40, 64, 1])
    }

    func testWhatWasAddedBeforeTheFileWasNamedIsWrittenOnceItIs() throws {
        let log = DiagnosticLog()
        log.note(.app, "Before the folder was known")
        log.note(.helper, "sent activity", repeats: true)
        log.note(.helper, "sent activity", repeats: true)
        log.open(folder)
        log.open(folder)
        log.note(.helper, "sent activity", repeats: true)
        log.note(.app, "After")
        log.flush()

        let written = try lines()
        XCTAssertEqual(written.map(\.message), ["Before the folder was known", "sent activity", "After", "sent activity"])
        XCTAssertEqual(written.map(\.count), [nil, 2, nil, 3])
    }

    func testARunKeepsCountingAfterItsEntryLeftMemory() throws {
        let clock = Clock()
        let log = DiagnosticLog(capacity: 2, now: { clock.time })
        log.open(folder)
        log.note(.helper, "sent activity", repeats: true)
        log.note(.app, "One")
        log.note(.app, "Two")
        log.note(.app, "Three")
        log.note(.helper, "sent activity", repeats: true)
        log.note(.helper, "sent activity", repeats: true)
        log.flush()

        XCTAssertEqual(log.recent.map(\.message), ["Two", "Three"])
        XCTAssertEqual(try lines().last?.count, 3)
    }

    func testLogStartsANewFileWhenItsFileIsFull() throws {
        let log = DiagnosticLog(maximumFileSize: 600)
        log.open(folder)
        for index in 0..<20 { log.note(.app, "Entry number \(index) with enough text to fill the file soon") }
        log.flush()

        let current = try lines()
        let previous = try lines(DiagnosticLog.previousFileName)
        XCTAssertFalse(previous.isEmpty)
        XCTAssertEqual(current.last?.message.hasPrefix("Entry number 19"), true)
        XCTAssertEqual(previous.last.map { $0.at <= current[0].at }, true)
        let size = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(DiagnosticLog.fileName).path)[.size] as? Int
        XCTAssertLessThanOrEqual(size ?? .max, 600)
    }

    func testLogTakesEntriesFromManyThreadsAtOnce() throws {
        let log = DiagnosticLog(capacity: 100)
        log.open(folder)
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for index in 0..<200 {
                log.note(.helper, "worker \(worker) entry \(index)")
                log.note(.helper, "worker \(worker) streams", repeats: true)
            }
        }
        log.flush()

        XCTAssertEqual(log.recent.count, 100)
        let written = try lines()
        XCTAssertEqual(written.filter { $0.count == nil }.count, 1600)
        for worker in 0..<8 {
            XCTAssertEqual(written.last { $0.message == "worker \(worker) streams" }?.count, 200)
        }
    }

    func testAHelpersErrorOutputIsKeptALineAtATimeAndOnlySoMuchOfIt() {
        let clock = Clock()
        let log = DiagnosticLog(now: { clock.time })
        let thread = UUID()
        let output = DiagnosticErrorOutput(source: "worker.mjs [7]", thread: thread, log: log, now: { clock.time })
        output.append(Data("first line\nsecond ".utf8))
        output.append(Data("half\n\n   \n".utf8))
        XCTAssertEqual(log.recent.map(\.message), ["worker.mjs [7] stderr: first line", "worker.mjs [7] stderr: second half"])
        XCTAssertEqual(log.recent.map(\.thread), [thread, thread])

        output.append(Data((0..<100).map { "noise \($0)\n" }.joined().utf8))
        XCTAssertEqual(log.recent.count, DiagnosticErrorOutput.linesPerWindow)
        clock.advance(DiagnosticErrorOutput.window)
        output.append(Data((String(repeating: "x", count: 2_000) + "\nlast words").utf8))
        output.finish()

        let tail = log.recent.suffix(3).map(\.message)
        XCTAssertEqual(tail[0], "worker.mjs [7] stderr: 62 more lines not kept")
        XCTAssertEqual(tail[1].count, "worker.mjs [7] stderr: ".count + DiagnosticErrorOutput.lineLimit)
        XCTAssertEqual(tail[2], "worker.mjs [7] stderr: last words")
    }

    // MARK: The detector

    func testAMainThreadThatStopsAnsweringIsTroubleUntilItAnswers() {
        var detector = TroubleDetector()
        XCTAssertEqual(detector.read(answered: true, cpuShare: 0.1), [])
        for _ in 0..<4 { XCTAssertEqual(detector.read(answered: false, cpuShare: 1), []) }
        XCTAssertEqual(detector.read(answered: false, cpuShare: 1), [.began(.unresponsive)])
        // It spins for a long time: still the one trouble.
        for _ in 0..<100 { XCTAssertEqual(detector.read(answered: false, cpuShare: 1), []) }
        XCTAssertEqual(detector.read(answered: true, cpuShare: 1), [.ended(.unresponsive)])
        XCTAssertNil(detector.current)
        // The time it spun does not count toward being busy afterwards.
        for _ in 0..<28 { XCTAssertEqual(detector.read(answered: true, cpuShare: 1), []) }
    }

    func testAnAppThatKeepsACoreBusyIsTroubleUntilItCalmsDown() {
        var detector = TroubleDetector()
        for _ in 0..<29 { XCTAssertEqual(detector.read(answered: true, cpuShare: 0.95), []) }
        XCTAssertEqual(detector.read(answered: true, cpuShare: 1.8), [.began(.busy)])
        XCTAssertEqual(detector.read(answered: true, cpuShare: 0.95), [])
        XCTAssertEqual(detector.read(answered: true, cpuShare: 0.3), [.ended(.busy)])
        // A short burst is none.
        for _ in 0..<29 { XCTAssertEqual(detector.read(answered: true, cpuShare: 1), []) }
        XCTAssertEqual(detector.read(answered: true, cpuShare: 0.2), [])
        XCTAssertEqual(detector.read(answered: true, cpuShare: 1), [])
    }

    func testAMainThreadThatIsBusyMuchOfTheTimeIsTroubleUntilItRests() {
        var detector = TroubleDetector()
        // Busy every third second: nine of the last thirty is not yet enough, ten is.
        for second in 0..<27 { XCTAssertEqual(detector.read(answered: true, cpuShare: 0.4, mainShare: second % 3 == 0 ? 0.7 : 0.1), []) }
        XCTAssertEqual(detector.read(answered: true, cpuShare: 0.4, mainShare: 0.5), [.began(.sluggish)])
        // Still the one trouble while it goes on, also when the whole app is busy with it.
        for _ in 0..<40 { XCTAssertEqual(detector.read(answered: true, cpuShare: 1, mainShare: 1), []) }
        // It rests: over once only a couple of the last thirty readings were busy.
        for _ in 0..<27 { XCTAssertEqual(detector.read(answered: true, cpuShare: 0.1, mainShare: 0.1), []) }
        XCTAssertEqual(detector.read(answered: true, cpuShare: 0.1, mainShare: 0.1), [.ended(.sluggish)])

        // One that stops answering while it is busy is unresponsive, and what it spun through then starts nothing.
        for _ in 0..<10 { _ = detector.read(answered: true, cpuShare: 1, mainShare: 1) }
        XCTAssertEqual(detector.current, .sluggish)
        for _ in 0..<4 { XCTAssertEqual(detector.read(answered: false, cpuShare: 1, mainShare: 1), []) }
        XCTAssertEqual(detector.read(answered: false, cpuShare: 1, mainShare: 1), [.ended(.sluggish), .began(.unresponsive)])
        for _ in 0..<20 { XCTAssertEqual(detector.read(answered: false, cpuShare: 1, mainShare: 1), []) }
        XCTAssertEqual(detector.read(answered: true, cpuShare: 1, mainShare: 1), [.ended(.unresponsive)])
        for _ in 0..<9 { XCTAssertEqual(detector.read(answered: true, cpuShare: 0.2, mainShare: 1), []) }
        XCTAssertEqual(detector.read(answered: true, cpuShare: 0.2, mainShare: 1), [.began(.sluggish)])
    }

    func testABusyAppThatStopsAnsweringBecomesUnresponsive() {
        var detector = TroubleDetector()
        for _ in 0..<29 { _ = detector.read(answered: true, cpuShare: 1) }
        XCTAssertEqual(detector.read(answered: true, cpuShare: 1), [.began(.busy)])
        for _ in 0..<4 { XCTAssertEqual(detector.read(answered: false, cpuShare: 1), []) }
        XCTAssertEqual(detector.read(answered: false, cpuShare: 1), [.ended(.busy), .began(.unresponsive)])
        XCTAssertEqual(detector.read(answered: true, cpuShare: 1), [.ended(.unresponsive)])
    }

    // MARK: Reports

    /// The system as the watcher sees it, set by the test.
    private final class System: @unchecked Sendable {
        var answers = true
        var held: [@Sendable () -> Void] = []
        var time = 100.0
        var cpu = 0.0
        var mainCPU = 0.0
        var rows: [AppDiagnostics.ProcessRow] = []
        var date = Date(timeIntervalSince1970: 1_796_600_000)
        var running: Set<Int32> = []
        var samples: [(pid: Int32, seconds: Int)] = []
        var sampleFailure: String?
    }

    /// The tests take the readings themselves with `tick`. One that calls `start` passes `starting`, which keeps
    /// the timer from taking any of its own.
    private func makeDiagnostics(_ system: System, log: DiagnosticLog, pid: Int32 = 4242, kept: Int = 12,
                                 detector: TroubleDetector = TroubleDetector(), starting: Bool = false) -> AppDiagnostics {
        AppDiagnostics(
            root: folder, app: "tncode 2026.12.07-test", log: log, pid: pid, interval: starting ? 3600 : 1,
            detector: detector,
            keptReports: kept, now: { system.date }, uptime: { system.time }, cpuSeconds: { system.cpu },
            mainCPUSeconds: { system.mainCPU },
            ping: { answer in
                if system.answers { answer() } else { system.held.append(answer) }
            },
            sample: { pid, seconds, file in
                system.samples.append((pid, seconds))
                if let failure = system.sampleFailure { return failure }
                try? Data("Call graph:\n".utf8).write(to: file)
                return nil
            },
            processes: { pid in
                system.rows.isEmpty ? [.init(pid: pid, depth: 0, cpu: 3, memory: "1.0", elapsed: "10:00", state: "S",
                                             command: "/Applications/tncode.app/Contents/MacOS/tncode")] : system.rows
            },
            isRunning: { system.running.contains($0) },
            crashReports: folder.appendingPathComponent("crashes", isDirectory: true), crashReportPrefix: "tncode")
    }

    /// One reading a second, with the app using `cpu` of a core and its main thread `main` of one.
    private func tick(_ diagnostics: AppDiagnostics, _ system: System, times: Int = 1, cpu: Double = 0.05,
                      main: Double = 0.02) {
        for _ in 0..<times {
            system.time += 1
            system.cpu += cpu
            system.mainCPU += main
            system.date += 1
            diagnostics.tick()
        }
        diagnostics.waitForReports()
    }

    private func reportFolders(_ diagnostics: AppDiagnostics) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: diagnostics.reports, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func report(in folder: URL) throws -> AppDiagnostics.Report {
        try DiagnosticLog.makeDecoder().decode(
            AppDiagnostics.Report.self, from: Data(contentsOf: folder.appendingPathComponent(AppDiagnostics.Report.fileName)))
    }

    /// Runs the main run loop until the diagnostics have sent `count` events.
    private func events(_ diagnostics: AppDiagnostics, count: Int, _ body: () -> Void) -> [AppDiagnostics.Event] {
        var received: [AppDiagnostics.Event] = []
        let done = expectation(description: "Diagnostic events")
        done.expectedFulfillmentCount = count
        diagnostics.onEvent = {
            received.append($0)
            done.fulfill()
        }
        body()
        wait(for: [done], timeout: 5)
        diagnostics.onEvent = nil
        return received
    }

    func testAMainThreadThatStopsAnsweringGetsAReportWhileItIsStuck() throws {
        let system = System()
        let log = DiagnosticLog()
        let diagnostics = makeDiagnostics(system, log: log)
        log.note(.thread, "Opened the thread.")
        tick(diagnostics, system, times: 3)
        XCTAssertTrue(reportFolders(diagnostics).isEmpty)

        // The main thread takes one more ping and never answers it.
        system.answers = false
        tick(diagnostics, system, times: 5, cpu: 1)
        XCTAssertTrue(reportFolders(diagnostics).isEmpty)
        tick(diagnostics, system, cpu: 1)

        let folders = reportFolders(diagnostics)
        guard folders.count == 1 else { return XCTFail("Expected one report, found \(folders.count).") }
        XCTAssertTrue(folders[0].lastPathComponent.hasSuffix("-unresponsive"), folders[0].lastPathComponent)
        var saved = try report(in: folders[0])
        XCTAssertEqual(saved.reason, .unresponsive)
        XCTAssertEqual(saved.detail, "The main thread has not answered for 5 seconds.")
        XCTAssertEqual(saved.app, "tncode 2026.12.07-test")
        XCTAssertEqual(saved.pid, 4242)
        XCTAssertEqual(saved.runningFor, 9, accuracy: 0.001)
        XCTAssertNil(saved.lasted)
        XCTAssertEqual(saved.recent.map(\.message), ["Opened the thread.", "The main thread has not answered for 5 seconds."])
        XCTAssertEqual(try String(contentsOf: folders[0].appendingPathComponent(AppDiagnostics.sampleFileName), encoding: .utf8),
                       "Call graph:\n")
        XCTAssertEqual(try String(contentsOf: folders[0].appendingPathComponent(AppDiagnostics.processesFileName), encoding: .utf8),
                       """
                           PID   %CPU  %MEM      ELAPSED STATE  COMMAND
                          4242    3.0   1.0        10:00     S  /Applications/tncode.app/Contents/MacOS/tncode

                       """)
        XCTAssertEqual(system.samples.map(\.pid), [4242])
        XCTAssertEqual(system.samples.map(\.seconds), [3])

        // It stays stuck: no second report. Then it answers.
        tick(diagnostics, system, times: 20, cpu: 1)
        XCTAssertEqual(reportFolders(diagnostics).count, 1)
        let received = events(diagnostics, count: 1) {
            system.answers = true
            system.held.forEach { $0() }
            system.held = []
            tick(diagnostics, system)
        }
        // Counted from its last answer, which came a second after the test stopped it answering.
        XCTAssertEqual(received, [.recovered(seconds: 26, report: folders[0])])
        saved = try report(in: folders[0])
        XCTAssertEqual(saved.lasted ?? 0, 26, accuracy: 0.001)
        XCTAssertEqual(log.recent.last?.message, "The main thread answers again, after 26 seconds.")
    }

    func testAnAppThatKeepsACoreBusyGetsAReport() throws {
        let system = System()
        let log = DiagnosticLog()
        var detector = TroubleDetector()
        detector.busyAfter = 4
        let diagnostics = makeDiagnostics(system, log: log, detector: detector)
        tick(diagnostics, system, times: 2)
        var folder: URL?
        let received = events(diagnostics, count: 1) {
            // Busy on a thread that is not the main one: the main thread keeps answering.
            tick(diagnostics, system, times: 4, cpu: 1.2)
            folder = reportFolders(diagnostics).first
        }
        let saved = try report(in: try XCTUnwrap(folder))
        XCTAssertEqual(received, [.busy(report: try XCTUnwrap(folder))])
        XCTAssertEqual(saved.reason, .busy)
        XCTAssertEqual(saved.detail, "The app has kept a processor core busy for 4 seconds.")

        tick(diagnostics, system, times: 3, cpu: 1)
        tick(diagnostics, system)
        XCTAssertEqual(try report(in: try XCTUnwrap(folder)).lasted ?? 0, 8, accuracy: 0.001)
        XCTAssertEqual(log.recent.last?.message, "The app no longer keeps a core busy, after 8 seconds.")
    }

    func testAMainThreadThatStaysBusyGetsAReportWithoutBeingAsked() throws {
        let system = System()
        let log = DiagnosticLog()
        let diagnostics = makeDiagnostics(system, log: log)
        tick(diagnostics, system, times: 5)
        // Typing that lags: the main thread works most of every second and still answers.
        tick(diagnostics, system, times: 9, cpu: 0.8, main: 0.7)
        XCTAssertTrue(reportFolders(diagnostics).isEmpty)
        tick(diagnostics, system, cpu: 0.8, main: 0.7)

        let folder = try XCTUnwrap(reportFolders(diagnostics).first)
        XCTAssertTrue(folder.lastPathComponent.hasSuffix("-sluggish"), folder.lastPathComponent)
        let saved = try report(in: folder)
        XCTAssertEqual(saved.reason, .sluggish)
        XCTAssertEqual(saved.detail, "The main thread has been busy for 10 of the last 30 seconds.")
        XCTAssertEqual(system.samples.map(\.seconds), [3])
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(AppDiagnostics.sampleFileName).path))

        // It goes on for a minute and then rests: the one report, and how long it went on.
        tick(diagnostics, system, times: 60, cpu: 0.8, main: 0.7)
        XCTAssertEqual(reportFolders(diagnostics).count, 1)
        tick(diagnostics, system, times: 28)
        XCTAssertEqual(try report(in: folder).lasted ?? 0, 88, accuracy: 0.001)
        XCTAssertEqual(log.recent.last?.message, "The main thread is no longer busy, after 88 seconds.")
    }

    func testAMainThreadThatAnswersLateIsNotedInTheLog() {
        let system = System()
        let log = DiagnosticLog()
        let diagnostics = makeDiagnostics(system, log: log)
        tick(diagnostics, system, times: 2)
        XCTAssertTrue(log.recent.isEmpty)

        /// The main thread takes `seconds` to answer the ping the next reading sends.
        func answerLate(_ seconds: Double) {
            system.answers = false
            tick(diagnostics, system)
            system.time += seconds
            system.held.forEach { $0() }
            system.held = []
            system.answers = true
            system.time -= seconds
            tick(diagnostics, system)
        }
        answerLate(0.2)
        XCTAssertTrue(log.recent.isEmpty)
        answerLate(0.4)
        answerLate(0.3)
        answerLate(2.5)
        XCTAssertEqual(log.recent.map(\.message), ["The main thread took over a quarter of a second to answer.",
                                                    "The main thread took over a second to answer."])
        XCTAssertEqual(log.recent.map(\.count), [2, 1])
        XCTAssertTrue(reportFolders(diagnostics).isEmpty)
    }

    func testTheLogSaysWhatEachRunningHelperIsDoing() {
        let system = System()
        let log = DiagnosticLog()
        let diagnostics = makeDiagnostics(system, log: log)
        let thread = UUID()
        func row(_ pid: Int32, _ depth: Int, _ cpu: Double, _ command: String) -> AppDiagnostics.ProcessRow {
            .init(pid: pid, depth: depth, cpu: cpu, memory: "0.1", elapsed: "01:00", state: "S", command: command)
        }
        func rows(build: Double) -> [AppDiagnostics.ProcessRow] {
            [row(4242, 0, 2, "tncode"),
             row(500, 1, 0.5, "node agent-worker.mjs"), row(501, 2, 1.5, "claude --model opus"),
             row(502, 3, build, "swift-build -c release"), row(503, 3, 0, "mcp-server"),
             row(600, 1, 0.2, "node agent-worker.mjs"), row(601, 2, 0.1, "codex"),
             row(700, 1, 80, "git status")]
        }
        // Without a helper running there is nothing to say.
        system.rows = rows(build: 97)
        tick(diagnostics, system, times: AppDiagnostics.activityEvery)
        XCTAssertTrue(log.recent.isEmpty)

        log.setHelper(.init(source: "agent-worker.mjs [500]", thread: thread), pid: 500)
        log.setHelper(.init(source: "agent-worker.mjs [600]", thread: nil), pid: 600)
        tick(diagnostics, system, times: AppDiagnostics.activityEvery - 1)
        XCTAssertTrue(log.recent.isEmpty)
        tick(diagnostics, system)
        // The helper that works says on what. The one that waits says nothing, and nor does what is no helper.
        XCTAssertEqual(log.recent.map(\.message), ["agent-worker.mjs [500] is working: 99% of a core across 4 processes, "
                                                        + "most of it in swift-build -c release [502]."])
        XCTAssertEqual(log.recent.map(\.thread), [thread])

        tick(diagnostics, system, times: AppDiagnostics.activityEvery)
        XCTAssertEqual(log.recent.count, 2)
        // Its command ends and it waits: said once.
        system.rows = rows(build: 0)
        tick(diagnostics, system, times: AppDiagnostics.activityEvery * 2)
        XCTAssertEqual(log.recent.count, 3)
        XCTAssertEqual(log.recent.last?.message, "agent-worker.mjs [500] has gone quiet: 4 processes, none of them busy.")
        XCTAssertEqual(log.recent.last?.thread, thread)

        // A helper that ended is forgotten: the next one with its work is said to be working again.
        log.setHelper(nil, pid: 500)
        system.rows = rows(build: 50)
        tick(diagnostics, system, times: AppDiagnostics.activityEvery)
        XCTAssertEqual(log.recent.count, 3)
    }

    func testTheSameTroubleSoonAfterGetsNoSecondReport() throws {
        let system = System()
        let log = DiagnosticLog()
        let diagnostics = makeDiagnostics(system, log: log)
        func stall() -> [AppDiagnostics.Event] {
            system.answers = false
            tick(diagnostics, system, times: 6)
            return events(diagnostics, count: 1) {
                system.answers = true
                system.held.forEach { $0() }
                system.held = []
                tick(diagnostics, system)
            }
        }
        tick(diagnostics, system)
        let first = stall()
        XCTAssertEqual(reportFolders(diagnostics).count, 1)
        XCTAssertEqual(first, [.recovered(seconds: 6, report: reportFolders(diagnostics).first)])

        XCTAssertEqual(stall(), [.recovered(seconds: 6, report: nil)])
        XCTAssertEqual(reportFolders(diagnostics).count, 1)
        XCTAssertTrue(log.recent.contains { $0.message == "No report this time: the last one for the same trouble is recent." })

        tick(diagnostics, system, times: 60)
        _ = stall()
        XCTAssertEqual(reportFolders(diagnostics).count, 2)
    }

    func testSavingOnRequestWritesAReportAndOldReportsAreRemoved() throws {
        let system = System()
        let log = DiagnosticLog()
        let diagnostics = makeDiagnostics(system, log: log, kept: 2)
        var saved: [URL] = []
        for _ in 0..<3 {
            let done = expectation(description: "Report saved")
            diagnostics.saveReport { result in
                if case let .success(folder) = result { saved.append(folder) }
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
            system.date += 60
        }
        // Two in the same second get folders of their own.
        system.date -= 60
        let done = expectation(description: "Report saved")
        diagnostics.saveReport { result in
            if case let .success(folder) = result { saved.append(folder) }
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        guard saved.count == 4 else { return XCTFail("Expected four reports, saved \(saved.count).") }
        XCTAssertEqual(saved[3].lastPathComponent, saved[2].lastPathComponent + "-2")
        XCTAssertEqual(reportFolders(diagnostics), [saved[2], saved[3]])
        XCTAssertEqual(try report(in: saved[3]).reason, .manual)
        XCTAssertEqual(system.samples.map(\.seconds), [5, 5, 5, 5])
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved[3].appendingPathComponent(AppDiagnostics.sampleFileName).path))
    }

    func testAReportIsKeptWhenTheCallStacksCouldNotBeTaken() throws {
        let system = System()
        system.sampleFailure = "sample cannot examine this process."
        let log = DiagnosticLog()
        let diagnostics = makeDiagnostics(system, log: log)
        let done = expectation(description: "Report saved")
        var folder: URL?
        diagnostics.saveReport { result in
            folder = try? result.get()
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(try report(in: try XCTUnwrap(folder)).reason, .manual)
        XCTAssertTrue(log.recent.contains { $0.message == "Could not sample the app: sample cannot examine this process." })
    }

    func testARunThatDidNotQuitNormallyIsNotedAtTheNextStart() throws {
        let system = System()
        let firstLog = DiagnosticLog()
        let first = makeDiagnostics(system, log: firstLog, pid: 100, starting: true)
        first.start()
        first.waitForReports()
        let marker = folder.appendingPathComponent("diagnostics/\(AppDiagnostics.Running.fileName)")
        let running = try DiagnosticLog.makeDecoder().decode(AppDiagnostics.Running.self, from: Data(contentsOf: marker))
        XCTAssertEqual(running.pid, 100)
        XCTAssertEqual(running.app, "tncode 2026.12.07-test")
        XCTAssertEqual(firstLog.recent.count, 1)
        XCTAssertEqual(firstLog.recent.first?.message.hasPrefix("Started tncode 2026.12.07-test, pid 100, "), true)

        // It stops answering and is killed: nothing takes its marker away.
        tick(first, system)
        system.answers = false
        tick(first, system, times: 6)
        let stuck = try XCTUnwrap(reportFolders(first).first)
        let crashes = folder.appendingPathComponent("crashes", isDirectory: true)
        try FileManager.default.createDirectory(at: crashes, withIntermediateDirectories: true)
        try Data().write(to: crashes.appendingPathComponent("other-2026-12-07.ips"))
        let crash = crashes.appendingPathComponent("tncode-2026-12-07-141320.ips")
        try Data().write(to: crash)

        system.answers = true
        let secondLog = DiagnosticLog()
        let second = makeDiagnostics(system, log: secondLog, pid: 200, starting: true)
        let received = events(second, count: 1) {
            second.start()
            second.waitForReports()
        }
        XCTAssertEqual(received, [.previousRunStoppedResponding(report: stuck)])
        XCTAssertEqual(secondLog.recent.first?.message,
                       "The run before this one (tncode 2026.12.07-test, pid 100) did not quit normally. "
                           + "macOS has a crash report: \(crash.path)")
        XCTAssertEqual(try DiagnosticLog.makeDecoder().decode(AppDiagnostics.Running.self, from: Data(contentsOf: marker)).pid, 200)

        // A run that quits the normal way leaves nothing to note.
        second.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(secondLog.recent.last?.message, "Quit.")
        let thirdLog = DiagnosticLog()
        let third = makeDiagnostics(system, log: thirdLog, pid: 300, starting: true)
        third.start()
        third.waitForReports()
        XCTAssertEqual(thirdLog.recent.count, 1)
        third.stop()
        // The file has all three runs, since it is one log for the folder.
        let written = try lines(in: folder.appendingPathComponent("diagnostics", isDirectory: true)).map(\.message)
        XCTAssertEqual(written.filter { $0.hasPrefix("Started ") }.count, 3)
        XCTAssertEqual(written.filter { $0 == "Quit." }.count, 2)
    }

    func testACopyThatIsStillRunningKeepsItsMarker() throws {
        let system = System()
        system.running = [100]
        let first = makeDiagnostics(system, log: DiagnosticLog(), pid: 100, starting: true)
        first.start()
        first.waitForReports()
        let log = DiagnosticLog()
        let second = makeDiagnostics(system, log: log, pid: 200, starting: true)
        second.start()
        second.waitForReports()
        second.stop()

        let marker = folder.appendingPathComponent("diagnostics/\(AppDiagnostics.Running.fileName)")
        XCTAssertEqual(try DiagnosticLog.makeDecoder().decode(AppDiagnostics.Running.self, from: Data(contentsOf: marker)).pid, 100)
        XCTAssertEqual(log.recent.first?.message, "tncode 2026.12.07-test, pid 100, is already using this folder.")
        first.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    // MARK: The real system

    func testSampleWritesTheCallStacksOfEveryThreadOfThisProcess() throws {
        let file = folder.appendingPathComponent("sample.txt")
        XCTAssertNil(AppDiagnostics.takeSample(getpid(), seconds: 1, to: file))
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("Call graph:"), String(text.prefix(400)))
        XCTAssertTrue(text.contains("com.apple.main-thread"))
        XCTAssertGreaterThan(text.components(separatedBy: " Thread_").count, 2)

        XCTAssertNotNil(AppDiagnostics.takeSample(0, seconds: 1, to: folder.appendingPathComponent("none.txt")))
    }

    func testProcessListShowsWhatThisProcessStartedUnderIt() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "/bin/sleep 41 & wait"]
        try child.run()
        defer { child.terminate() }
        var listed: [AppDiagnostics.ProcessRow] = []
        // The shell needs a moment to start its own child.
        for _ in 0..<50 where !listed.contains(where: { $0.command == "/bin/sleep 41" }) {
            Thread.sleep(forTimeInterval: 0.05)
            listed = AppDiagnostics.listProcesses(under: getpid())
        }
        XCTAssertEqual(listed.first?.pid, getpid())
        XCTAssertEqual(listed.first?.depth, 0)
        let shellRow = try XCTUnwrap(listed.first { $0.pid == child.processIdentifier })
        XCTAssertEqual(shellRow.depth, 1)
        XCTAssertEqual(listed.first { $0.command == "/bin/sleep 41" }?.depth, 2)
        XCTAssertEqual(AppDiagnostics.format([]), "Could not list the processes.\n")
        let rows = AppDiagnostics.format(listed).split(separator: "\n").map(String.init)
        XCTAssertEqual(rows.first?.hasSuffix("COMMAND"), true)
        XCTAssertEqual(rows.dropFirst().first?.trimmingCharacters(in: .whitespaces).hasPrefix("\(getpid()) "), true)
        let shell = try XCTUnwrap(rows.first { $0.contains("/bin/sh -c /bin/sleep 41") })
        let sleep = try XCTUnwrap(rows.first { $0.hasSuffix("/bin/sleep 41") })
        XCTAssertTrue(shell.contains("    /bin/sh"), shell)
        XCTAssertTrue(sleep.contains("      /bin/sleep"), sleep)
        XCTAssertTrue(shell.trimmingCharacters(in: .whitespaces).hasPrefix("\(child.processIdentifier) "))
    }

    func testTheMainThreadsProcessorTimeIsReadFromAnotherThread() throws {
        let read = AppDiagnostics.mainThreadCPUSeconds()
        let before = try XCTUnwrap(read())
        // The main thread works for a fifth of a second, while another thread does nothing of the kind.
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        var sum = 0.0
        while clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start < 200_000_000 { sum += sin(sum + 1) }
        var fromAnotherThread: Double?
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            fromAnotherThread = read()
            XCTAssertNil(AppDiagnostics.mainThreadCPUSeconds()())
            done.signal()
        }
        done.wait()
        XCTAssertEqual(try XCTUnwrap(fromAnotherThread) - before, 0.2, accuracy: 0.05)
    }

    func testAStuckMainThreadIsNoticedWhileItIsStuck() throws {
        let log = DiagnosticLog()
        var detector = TroubleDetector()
        detector.unresponsiveAfter = 4
        let sampled = expectation(description: "Sampled while stuck")
        let diagnostics = AppDiagnostics(root: folder, app: "tncode test", log: log, interval: 0.05, detector: detector,
                                         sample: { _, _, file in
                                             try? Data("Call graph:\n".utf8).write(to: file)
                                             sampled.fulfill()
                                             return nil
                                         },
                                         processes: { _ in [] }, crashReports: nil)
        diagnostics.start()
        defer { diagnostics.stop() }
        // Answering as it should, it is left alone.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        XCTAssertTrue(reportFolders(diagnostics).isEmpty)

        // The main thread does nothing but this for a second and a half: no run loop, no answers.
        Thread.sleep(forTimeInterval: 1.5)
        diagnostics.waitForReports()
        let folders = reportFolders(diagnostics)
        XCTAssertEqual(folders.count, 1)
        XCTAssertEqual(try report(in: try XCTUnwrap(folders.first)).reason, .unresponsive)
        wait(for: [sampled], timeout: 1)

        let received = events(diagnostics, count: 1) {}
        guard case let .recovered(_, folder) = try XCTUnwrap(received.first) else { return XCTFail("\(received)") }
        XCTAssertEqual(folder, folders.first)
        diagnostics.waitForReports()
        XCTAssertNotNil(try report(in: try XCTUnwrap(folders.first)).lasted)
    }

    // MARK: What feeds the log

    private func entries(about source: String) -> [String] {
        DiagnosticLog.shared.recent.map(\.message).filter { $0.hasPrefix(source) }
    }

    func testAHelpersStartOutputAndExitReachTheLog() async throws {
        let script = folder.appendingPathComponent("helper-\(UUID().uuidString.prefix(8)).sh")
        try Data("""
        echo '{"type":"activity","text":"working"}'
        echo '{"type":"activity","text":"working"}'
        echo '{"type":"somethingNew","text":"later"}'
        echo 'not json'
        echo 'TypeError: boom' >&2
        printf 'last words' >&2
        exit 3

        """.utf8).write(to: script)
        let thread = UUID()
        let worker = try PiProcess(config: nil, cwd: folder.path, executable: URL(fileURLWithPath: "/bin/sh"),
                                   arguments: [script.path], thread: thread)
        let closed = expectation(description: "Helper closed")
        worker.onClose = { closed.fulfill() }
        await fulfillment(of: [closed], timeout: 10)
        let name = script.lastPathComponent
        // The exit and the last of stderr arrive on their own queues.
        for _ in 0..<100 where !(entries(about: name).contains { $0.contains("exited") }
                                 && entries(about: name).contains { $0.contains("last words") }) {
            try await Task.sleep(for: .milliseconds(20))
        }

        let noted = entries(about: name)
        let source = try XCTUnwrap(noted.first).components(separatedBy: " started").first ?? ""
        XCTAssertNotNil(source.range(of: #"^helper-.{8}\.sh \[\d+\]$"#, options: .regularExpression), source)
        XCTAssertEqual(noted.first, "\(source) started in \(folder.path).")
        XCTAssertTrue(noted.contains("\(source) sent activity."))
        XCTAssertTrue(noted.contains("\(source) wrote a line the app does not read: somethingNew."))
        XCTAssertTrue(noted.contains("\(source) wrote a line the app does not read."))
        XCTAssertTrue(noted.contains("\(source) stderr: TypeError: boom"))
        // Written without a newline: kept once the helper's stderr closes.
        XCTAssertTrue(noted.contains("\(source) stderr: last words"), "\(noted)")
        XCTAssertTrue(noted.contains("\(source) closed its output."))
        XCTAssertTrue(noted.contains("\(source) exited with status 3 on its own."))
        // It is off the list of running helpers once it has ended.
        XCTAssertFalse(DiagnosticLog.shared.runningHelpers.values.contains { $0.source == source })
        let events = DiagnosticLog.shared.recent.first { $0.message == "\(source) sent activity." }
        XCTAssertEqual(events?.count, 2)
        XCTAssertEqual(events?.thread, thread)
    }

    func testWhatTheAppSendsAHelperIsNotedByItsTypeOnly() async throws {
        struct Secret: Encodable {
            let type = "credential"
            let key = "sk-not-for-the-log"
        }
        let script = folder.appendingPathComponent("reader-\(UUID().uuidString.prefix(8)).sh")
        try Data("read line\n".utf8).write(to: script)
        let readerThread = UUID()
        let worker = try PiProcess(config: nil, cwd: folder.path, executable: URL(fileURLWithPath: "/bin/sh"),
                                   arguments: [script.path], thread: readerThread)
        let closed = expectation(description: "Helper closed")
        worker.onClose = { closed.fulfill() }
        // While it runs it is on the list, with its thread, for the lines that say what it is doing.
        XCTAssertTrue(DiagnosticLog.shared.runningHelpers.values.contains {
            $0.source.hasPrefix(script.lastPathComponent) && $0.thread == readerThread
        })
        try worker.send(Secret())
        await fulfillment(of: [closed], timeout: 10)
        worker.close()
        let name = script.lastPathComponent
        for _ in 0..<100 where !entries(about: name).contains(where: { $0.contains("exited") }) {
            try await Task.sleep(for: .milliseconds(20))
        }

        let noted = entries(about: name)
        XCTAssertTrue(noted.contains { $0.hasSuffix("was sent Secret.") }, "\(noted)")
        XCTAssertFalse(DiagnosticLog.shared.recent.contains { $0.message.contains("sk-not-for-the-log") })
        XCTAssertTrue(noted.contains { $0.hasSuffix("exited with status 0 on its own.") }, "\(noted)")
    }

    func testAHelperThatCannotStartIsNoted() {
        let missing = folder.appendingPathComponent("missing-\(UUID().uuidString.prefix(8))")
        XCTAssertThrowsError(try PiProcess(config: nil, cwd: folder.path, executable: missing, arguments: []))
        XCTAssertTrue(entries(about: missing.lastPathComponent).contains { $0.contains("could not start") })
    }

    func testErrorsTheAppShowsReachTheLog() throws {
        let title = "Could not do \(UUID().uuidString)"
        let thread = UUID()
        let toasts = ToastCenter(schedulesWakeups: false)
        toasts.add(.error, title: title, description: "The disk is full.", threadID: thread)
        toasts.add(.success, title: title + " after all")
        let noted = DiagnosticLog.shared.recent.filter { $0.message.contains(title) }
        XCTAssertEqual(noted.map(\.message), ["Toast: \(title) — The disk is full."])
        XCTAssertEqual(noted.first?.category, .error)
        XCTAssertEqual(noted.first?.thread, thread)

        let conversation = Conversation(id: UUID(), title: "Errors")
        let project = Project(id: UUID(), path: folder.path, title: "Errors", conversations: [conversation],
                              selectedConversation: conversation.id)
        try WorkspaceStore(root: folder).save(Workspace(projects: [project], selectedProject: project.id, welcomeCompleted: true))
        let model = WorkspaceModel(root: folder, keychainService: UUID().uuidString, readCredential: { _ in nil }) { _, _ in
            throw WorkspaceError("No Pi process in this test.")
        }
        defer { model.terminate() }
        let message = "Something failed \(UUID().uuidString)"
        model.error = message
        let shown = DiagnosticLog.shared.recent.last { $0.message.contains(message) }
        XCTAssertEqual(shown?.message, "Error shown: \(message)")
        XCTAssertEqual(shown?.thread, conversation.id)
    }

    func testTheAppSaysWhereAReportWasSaved() throws {
        let conversation = Conversation(id: UUID(), title: "Reports")
        let project = Project(id: UUID(), path: folder.path, title: "Reports", conversations: [conversation],
                              selectedConversation: conversation.id)
        try WorkspaceStore(root: folder).save(Workspace(projects: [project], selectedProject: project.id, welcomeCompleted: true))
        let model = WorkspaceModel(root: folder, keychainService: UUID().uuidString, readCredential: { _ in nil }) { _, _ in
            throw WorkspaceError("No Pi process in this test.")
        }
        defer { model.terminate() }
        // Without diagnostics, as in the other tests, the menu item does nothing.
        model.saveDiagnosticReport()
        XCTAssertTrue(model.toasts.toasts.isEmpty)

        let system = System()
        let diagnostics = makeDiagnostics(system, log: DiagnosticLog())
        model.diagnostics = diagnostics
        model.saveDiagnosticReport()
        XCTAssertEqual(model.toasts.toasts.map(\.kind), [.loading])
        let saved = expectation(description: "Report saved")
        diagnostics.saveReport { _ in saved.fulfill() }
        wait(for: [saved], timeout: 5)
        let folders = reportFolders(diagnostics)
        guard folders.count == 2 else { return XCTFail("Expected two reports, found \(folders.count).") }
        XCTAssertEqual(model.toasts.toasts.map(\.kind), [.success])
        XCTAssertEqual(model.toasts.toasts.first?.title, String(localized: "Diagnostic report saved"))
        XCTAssertEqual(model.toasts.toasts.first?.link?.url, folders[0])
        XCTAssertEqual(model.toasts.toasts.first?.description, folders[0].path)

        // The trouble the app notices itself: one toast for each kind.
        diagnostics.onEvent?(.recovered(seconds: 12, report: folders[1]))
        diagnostics.onEvent?(.busy(report: folders[0]))
        diagnostics.onEvent?(.previousRunStoppedResponding(report: folders[0]))
        diagnostics.onEvent?(.recovered(seconds: 7, report: nil))
        let warnings = model.toasts.toasts.filter { $0.kind == .warning }
        XCTAssertEqual(warnings.map(\.title), [String(localized: "tncode is keeping the processor busy"),
                                                String(localized: "tncode stopped responding for \(7) seconds")])
        XCTAssertEqual(warnings.map(\.link?.url), [folders[0], nil])
        XCTAssertEqual(warnings.map(\.timeout), [10, 0])
        XCTAssertNil(warnings[1].description)
        XCTAssertEqual(warnings[0].description, String(localized: "A diagnostic report was saved."))
    }
}
