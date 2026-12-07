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
        // The time is readable as written, with the local offset, which is `Z` where the local time is UTC.
        let text = try String(contentsOf: folder.appendingPathComponent(DiagnosticLog.fileName), encoding: .utf8)
        XCTAssertNotNil(text.range(of: #""at":"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}([+-]\d\d:\d\d|Z)""#, options: .regularExpression),
                        String(text.prefix(200)))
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
                                 detector: TroubleDetector = TroubleDetector(), starting: Bool = false,
                                 activity: DiagnosticActivity? = nil) -> AppDiagnostics {
        AppDiagnostics(
            root: folder, app: "tncode 2026.12.07-test", log: log,
            activity: activity ?? DiagnosticActivity(log: log, uptime: { system.time }, later: { _, _ in }),
            pid: pid, interval: starting ? 3600 : 1,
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

    // MARK: What the app's own code ran

    /// The time the activity goes by, moved by the test, and how many summaries it asked to be woken for.
    private final class Uptime: @unchecked Sendable {
        var time = 1_000.0
        var due = 0
    }

    private func makeActivity(_ uptime: Uptime, log: DiagnosticLog) -> DiagnosticActivity {
        DiagnosticActivity(log: log, uptime: { uptime.time }, later: { _, _ in uptime.due += 1 })
    }

    func testWorkThatRepeatsWithoutEndShowsInTheLogByItsCount() {
        let uptime = Uptime()
        let log = DiagnosticLog()
        let activity = makeActivity(uptime, log: log)
        // What the hangs of 2026-12-07 did: the main thread wakes to lay out the transcript and every pass makes
        // the next one due, so the rows are updated over and over and it never gets back to waiting.
        activity.stretchBegan()
        XCTAssertEqual(uptime.due, 1)
        for pass in 1...50_000 {
            uptime.time += 1.0 / 4096
            activity.count("SelectableTranscriptText.updateNSView")
            if pass % 4 == 0 { activity.count("WorkspaceView.transcript row") }
        }
        // Written from inside the loop, ten seconds in, without the main thread ever being free.
        XCTAssertEqual(log.recent.map(\.message), [
            "In 10.0 seconds the main thread was busy for 10.0, and it is still in a stretch that began 10.0 seconds "
                + "ago. Ran: SelectableTranscriptText.updateNSView 40955 times, WorkspaceView.transcript row 10238 times.",
        ])
        XCTAssertEqual(log.recent.map(\.category), [.activity])
        XCTAssertEqual(uptime.due, 2)

        // It goes on: the next ten seconds say so again, and how long the stretch has lasted by now.
        for _ in 1...40_000 {
            uptime.time += 1.0 / 4096
            activity.count("SelectableTranscriptText.updateNSView")
        }
        XCTAssertEqual(log.recent.count, 2)
        XCTAssertTrue(log.recent[1].message.hasPrefix(
            "In 10.0 seconds the main thread was busy for 10.0, and it is still in a stretch that began 20.0 seconds ago."),
            log.recent[1].message)
    }

    func testAMainThreadStuckWhereNothingIsCountedStillGetsItsLines() {
        let uptime = Uptime()
        let log = DiagnosticLog()
        let activity = makeActivity(uptime, log: log)
        // It waits on something and never comes back: none of the app's counted code runs, so nothing on the
        // main thread can write. The summary is written off the main thread, when it falls due.
        activity.stretchBegan()
        uptime.time += 10
        activity.windowIsDue()
        uptime.time += 10
        activity.windowIsDue()
        XCTAssertEqual(log.recent.map(\.message), [
            "In 10.0 seconds the main thread was busy for 10.0, and it is still in a stretch that began 10.0 seconds "
                + "ago. Nothing the app counts ran.",
            "In 10.0 seconds the main thread was busy for 10.0, and it is still in a stretch that began 20.0 seconds "
                + "ago. Nothing the app counts ran.",
        ])
        XCTAssertEqual(uptime.due, 3)

        // It comes back and waits: the last window closes and no other opens until there is work again.
        uptime.time += 2
        activity.stretchEnded()
        uptime.time += 10
        activity.windowIsDue()
        XCTAssertEqual(log.recent.count, 4)
        XCTAssertEqual(log.recent[2].message, "The main thread worked for 22.0 seconds without a break. Nothing the app counts ran.")
        XCTAssertEqual(log.recent[3].message, "In 12.0 seconds the main thread was busy for 2.0, 22.0 at the longest. "
            + "Nothing the app counts ran.")
        XCTAssertEqual(uptime.due, 3)
        uptime.time += 60
        activity.windowIsDue()
        XCTAssertEqual(log.recent.count, 4)
    }

    func testOrdinaryWorkGetsNoLine() {
        let uptime = Uptime()
        let log = DiagnosticLog()
        let activity = makeActivity(uptime, log: log)
        // A reply streams in: a few updates a second, each a short stretch of the main thread.
        for _ in 0..<40 {
            activity.stretchBegan()
            activity.count("WorkspaceModel change")
            activity.measure("agent event partial") { uptime.time += 0.004 }
            activity.count("SelectableTranscriptText.updateNSView")
            uptime.time += 0.004
            activity.stretchEnded()
            uptime.time += 0.242
        }
        uptime.time += 1
        activity.windowIsDue()
        XCTAssertTrue(log.recent.isEmpty, "\(log.recent.map(\.message))")
        // Nothing is under way, so nothing is due again until there is work.
        XCTAssertEqual(uptime.due, 1)
        activity.count("WorkspaceModel change")
        XCTAssertEqual(uptime.due, 2)
    }

    func testALongStretchOfTheMainThreadSaysWhatRanInIt() {
        let uptime = Uptime()
        let log = DiagnosticLog()
        let activity = makeActivity(uptime, log: log)
        // An earlier, short stretch: what ran in it is not the long one's.
        activity.stretchBegan()
        activity.count("ComposerTextField.updateNSView")
        uptime.time += 0.125
        activity.stretchEnded()
        XCTAssertTrue(log.recent.isEmpty)

        activity.stretchBegan()
        XCTAssertEqual(activity.measure("agent event finished") { () -> Int in
            uptime.time += 0.5
            return 7
        }, 7)
        for _ in 0..<40 { activity.count("SelectableTranscriptText.updateNSView") }
        uptime.time += 0.375
        activity.stretchEnded()
        XCTAssertEqual(log.recent.map(\.message), [
            "The main thread worked for 0.9 seconds without a break. Ran: SelectableTranscriptText.updateNSView 40 times, "
                + "agent event finished 1 time (0.5 s).",
        ])

        // Many long stretches in one window: a line each for the first five, and the summary counts them all.
        for _ in 0..<6 {
            uptime.time += 0.125
            activity.stretchBegan()
            uptime.time += 0.5
            activity.stretchEnded()
        }
        XCTAssertEqual(log.recent.count, 5)
        uptime.time += 10
        activity.windowIsDue()
        XCTAssertEqual(log.recent.last?.message, "In 14.8 seconds the main thread was busy for 4.0, with 7 long stretches, "
            + "0.9 at the longest. Ran: SelectableTranscriptText.updateNSView 40 times, ComposerTextField.updateNSView 1 time, "
            + "agent event finished 1 time (0.5 s).")
    }

    func testAStuckMainThreadsLineNamesTheWorkItIsInside() throws {
        let system = System()
        let log = DiagnosticLog()
        let activity = DiagnosticActivity(log: log, uptime: { system.time }, later: { _, _ in })
        let diagnostics = makeDiagnostics(system, log: log, activity: activity)
        tick(diagnostics, system, times: 3)
        XCTAssertNil(activity.current())

        // The main thread takes an event from the agent and does not come back from it.
        activity.stretchBegan()
        let span = activity.begin("agent event finished")
        // Work begun on another thread is not what the main thread is inside.
        let elsewhere = expectation(description: "Began elsewhere")
        DispatchQueue.global().async {
            _ = activity.begin("reading a file")
            elsewhere.fulfill()
        }
        wait(for: [elsewhere], timeout: 5)
        for _ in 0..<3 { activity.count("SelectableTranscriptText.updateNSView") }
        system.answers = false
        tick(diagnostics, system, times: 6, cpu: 1)

        let folder = try XCTUnwrap(reportFolders(diagnostics).first)
        let detail = "The main thread has not answered for 5 seconds. It has worked for 6.0 seconds without a break, "
            + "inside agent event finished (6.0 s). Ran: SelectableTranscriptText.updateNSView 3 times."
        XCTAssertEqual(try report(in: folder).detail, detail)
        XCTAssertTrue(log.recent.contains { $0.message == detail && $0.category == .watchdog })
        activity.end(span)
    }

    func testTheMainThreadIsFollowedThroughItsRunLoop() {
        let log = DiagnosticLog()
        let activity = DiagnosticActivity(log: log)
        activity.watchMainThread()
        let worked = expectation(description: "Worked")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            activity.count("a redraw")
            Thread.sleep(forTimeInterval: 0.4)
            worked.fulfill()
        }
        wait(for: [worked], timeout: 5)
        // The stretch ends when the main thread has nothing left and waits.
        let rested = expectation(description: "Rested")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { rested.fulfill() }
        wait(for: [rested], timeout: 5)
        let lines = log.recent.map(\.message)
        XCTAssertTrue(lines.contains { $0.hasPrefix("The main thread worked for 0.") && $0.contains("a redraw 1 time") },
                      "\(lines)")
    }

    func testCountingCostsLittle() {
        let activity = DiagnosticActivity(log: DiagnosticLog(), later: { _, _ in })
        let times = 200_000
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<times { activity.count("SelectableTranscriptText.updateNSView") }
        let each = Double(DispatchTime.now().uptimeNanoseconds - start) / Double(times)
        print("DiagnosticActivity.count: \(Int(each)) ns a call")
        // A view's update takes tens of microseconds at the least. Counting it must not show next to that.
        XCTAssertLessThan(each, 5_000)
    }

    func testTheModelCountsItsOwnChanges() throws {
        let model = WorkspaceModel(root: folder, keychainService: UUID().uuidString, readCredential: { _ in nil }) { _, _ in
            throw WorkspaceError("No Pi process in this test.")
        }
        defer { model.terminate() }
        // The app's own counter, shared with whatever ran before: its window starts over here.
        DiagnosticActivity.shared.flush()
        let since = Date()
        // A change of the model is counted where it is announced. Enough of them in ten seconds are a summary.
        for _ in 0..<DiagnosticActivity.countWorthNoting { model.objectWillChange.send() }
        DiagnosticActivity.shared.flush()
        let lines = DiagnosticLog.shared.recent.filter { $0.category == .activity && $0.at >= since }.map(\.message)
        XCTAssertTrue(lines.contains { $0.contains("WorkspaceModel change \(DiagnosticActivity.countWorthNoting) times") },
                      "\(lines)")
    }

    // MARK: The call stacks in the log

    /// From the sample taken of the hang of 2026-12-07 03:21: its main thread's heaviest calls and the app's own.
    private static let hangSample = """
Analysis of sampling tncode (pid 30774) every 1 millisecond
Process:         tncode [30774]
Path:            /Applications/tncode.app/Contents/MacOS/tncode
Analysis Tool:   /usr/bin/sample
----

Call graph:
    3877 Thread_74927439   DispatchQueue_1: com.apple.main-thread  (serial)
    + 3877 start  (in dyld) + 7184
    +   3877 main  (in tncode) + 64
    +     3877 static App.main()  (in SwiftUI) + 224
    +       3877 runApp<A>(_:)  (in SwiftUI) + 112
    +         3877 specialized runApp(_:)  (in SwiftUI) + 168
    +           3877 NSApplicationMain  (in AppKit) + 880
    +             3877 -[NSApplication run]  (in AppKit) + 368
    +               3877 -[NSApplication(NSEventRouting) nextEventMatchingMask:untilDate:inMode:dequeue:]  (in AppKit) + 72
    +                 3877 -[NSApplication(NSEventRouting) _nextEventMatchingEventMask:untilDate:inMode:dequeue:]  (in AppKit) + 688
    +                   3877 _DPSNextEvent  (in AppKit) + 588
    +                     3877 _DPSBlockUntilNextEventMatchingListInMode  (in AppKit) + 236
    +                       3877 _BlockUntilNextEventMatchingListInMode  (in HIToolbox) + 48
    +                         3877 ReceiveNextEventCommon  (in HIToolbox) + 488
    +                           3877 RunCurrentEventLoopInMode  (in HIToolbox) + 316
    +                             3877 _CFRunLoopRunSpecificWithOptions  (in CoreFoundation) + 588
    +                               3877 __CFRunLoopDoObservers  (in CoreFoundation) + 648
    +                                 3877 __CFRUNLOOP_IS_CALLING_OUT_TO_AN_OBSERVER_CALLBACK_FUNCTION__  (in CoreFoundation) + 36
    +                                   3877 @objc closure #1 in static NSRunLoop.addObserver(_:)  (in SwiftUICore) + 28
    +                                     3845 specialized static NSRunLoop.flushObservers()  (in SwiftUICore) + 364
    +                                     ! 3845 <deduplicated_symbol>  (in SwiftUICore) + 28
    +                                     !   3845 partial apply for closure #1 in closure #1 in NSHostingView.beginTransaction()  (in SwiftUI) + 80
    +                                     !     3845 static Update.ensure<A>(_:)  (in SwiftUICore) + 100
    +                                     !       3845 closure #1 in static Update.ensure<A>(_:)  (in SwiftUICore) + 56
    +                                     !         3845 partial apply for closure #1 in closure #1 in closure #1 in NSHostingView.beginTransaction()  (in SwiftUI) + 24
    +                                     !           3845 closure #1 in closure #1 in closure #1 in NSHostingView.beginTransaction()  (in SwiftUI) + 172
    +                                     !             3845 ViewGraphRootValueUpdater.updateGraph<A>(body:)  (in SwiftUICore) + 180
    +                                     !               3844 ViewGraphRootValueUpdater._updateViewGraph<A>(body:)  (in SwiftUICore) + 232
    +                                     !               : 3844 partial apply for closure #1 in ViewGraphRootValueUpdater.updateGraph<A>(body:)  (in SwiftUICore) + 28
    +                                     !               :   3844 closure #1 in closure #1 in closure #1 in closure #1 in NSHostingView.beginTransaction()  (in SwiftUI) + 24
    +                                     !               :     3838 GraphHost.flushTransactions()  (in SwiftUICore) + 184
    +                                     !               :     | 3598 specialized GraphHost.runTransaction(_:do:id:)  (in SwiftUICore) + 388
    +                                     !               :     | + 3311 AG::Subgraph::update(unsigned int)  (in AttributeGraph) + 960
    +                                     !               :     | + ! 3058 AG::Graph::UpdateStack::update()  (in AttributeGraph) + 500
    +                                     !               :     | + ! : 1461 partial apply for implicit closure #1 in closure #1 in closure #1 in Attribute.init<A>(_:)  (in SwiftUICore) + 32
    +                                     !               :     | + ! : | 518 closure #1 in PlatformViewChild.updateValue()  (in SwiftUICore) + 5364
    +                                     !               :     | + ! : | + 501 closure #1 in closure #7 in closure #1 in PlatformViewChild.updateValue()  (in SwiftUICore) + 764
    +                                     !               :     | + ! : | + ! : | + 89 SelectableTranscriptText.updateNSView(_:context:)  (in tncode) + 1992
    +                                     !               :     | + ! : | + ! : | + ! 80 specialized static SelectableTranscriptText.RenderInput.__derived_struct_equals(_:_:)  (in tncode) + 100
    +                                     !               :     | + ! : | + ! : | + 82 SelectableTranscriptText.updateNSView(_:context:)  (in tncode) + 740
    +                                     !               :     | + ! : | + ! : | + 20 SelectableTranscriptText.updateNSView(_:context:)  (in tncode) + 704
    +                                     !               :     | + ! : | + ! : | + 20 SelectableTranscriptText.updateNSView(_:context:)  (in tncode) + 2440
    +                                     !               :     | + ! : | + ! : | + 16 SelectableTranscriptText.updateNSView(_:context:)  (in tncode) + 656
    +                                     !               :     | + ! : | + ! : | + ! 16 specialized Collection.subscript.getter  (in tncode) + 556
    +                                     !               :     | + ! : | + ! : | + 9 SelectableTranscriptText.updateNSView(_:context:)  (in tncode) + 2424
    +                                     !               :     | + ! : | + ! : | + 8 SelectableTranscriptText.updateNSView(_:context:)  (in tncode) + 2416
    +                                     !               :     | + ! : 534 specialized implicit closure #1 in closure #1 in closure #1 in Attribute.init<A>(_:)  (in SwiftUICore) + 24
    +                                     !               :     | + ! : | 352 specialized LazySubviewPlacements.updateValue()  (in SwiftUICore) + 2616
    +                                     !               :     | + ! : | + 334 specialized LazySubviewPlacements.placeSubviews(placementContext:in:nearestVisibleRect:containingVisibleRect:)  (in SwiftUICore) + 620
    +                                     !               :     | + ! : | + ! :     331 partial apply for specialized closure #1 in LazySubviewPlacements.placeSubviews(placementContext:in:nearestVisibleRect:containingVisibleRect:)  (in SwiftUICore) + 52
    +                                     !               :     | + ! : | + ! :       328 specialized closure #1 in LazySubviewPlacements.placeSubviews(placementContext:in:nearestVisibleRect:containingVisibleRect:)  (in SwiftUICore) + 224
    3877 Thread_74927528: com.apple.NSEventThread
    + 3877 thread_start  (in libsystem_pthread.dylib) + 8
    +   3877 _pthread_start  (in libsystem_pthread.dylib) + 136
    +     3877 _NSEventThread  (in AppKit) + 184

Total number in stack (recursive counted multiple, when >=5):

"""

    func testAHangsCallStacksAreSummedUpForTheLog() throws {
        let summary = try XCTUnwrap(SampleSummary(sample: Self.hangSample))
        XCTAssertEqual(summary.samples, 3877)
        // The loop: SwiftUI flushing transactions without end, laying the lazy stack out again each time.
        XCTAssertEqual(summary.under.suffix(4), [
            "GraphHost.flushTransactions()", "specialized GraphHost.runTransaction(_:do:id:)",
            "AG::Subgraph::update(unsigned int)", "AG::Graph::UpdateStack::update()",
        ])
        XCTAssertEqual(summary.below.first?.name, "specialized LazySubviewPlacements.updateValue()")
        // And where it ran through the app's own code.
        XCTAssertEqual(summary.own.first, .init(name: "SelectableTranscriptText.updateNSView(_:context:)", samples: 244))
        XCTAssertFalse(summary.own.contains { $0.name == "main" })
        XCTAssertTrue(summary.line.hasPrefix("The main thread's call stacks, from 3877 samples: mostly under "), summary.line)
        XCTAssertTrue(summary.line.contains("The app's own functions in them: SelectableTranscriptText.updateNSView(_:context:) in 244"),
                      summary.line)

        XCTAssertNil(SampleSummary(sample: "Call graph:\n"))
        XCTAssertNil(SampleSummary(sample: ""))
    }

    func testAReportPutsWhereTheMainThreadWasInTheLog() throws {
        let system = System()
        let log = DiagnosticLog()
        let diagnostics = AppDiagnostics(
            root: folder, app: "tncode 2026.12.07-test", log: log,
            activity: DiagnosticActivity(log: log, uptime: { system.time }, later: { _, _ in }),
            pid: 4242, now: { system.date }, uptime: { system.time }, cpuSeconds: { system.cpu },
            mainCPUSeconds: { system.mainCPU }, ping: { _ in },
            sample: { _, _, file in
                try? Data(Self.hangSample.utf8).write(to: file)
                return nil
            },
            processes: { _ in [] }, isRunning: { _ in false }, crashReports: nil)
        // Nothing the app counts ran, so the counts name nothing. The stacks do.
        tick(diagnostics, system, times: 6, cpu: 1)
        let lines = log.recent.map(\.message)
        XCTAssertTrue(lines.contains { $0.hasPrefix("The main thread has not answered for 5 seconds.") }, "\(lines)")
        XCTAssertTrue(lines.contains {
            $0.hasPrefix("The main thread's call stacks, from 3877 samples: mostly under ")
                && $0.contains("GraphHost.flushTransactions()")
                && $0.contains("SelectableTranscriptText.updateNSView(_:context:) in 244")
        }, "\(lines)")
    }

    // MARK: The real system

    func testSampleWritesTheCallStacksOfEveryThreadOfThisProcess() throws {
        let file = folder.appendingPathComponent("sample.txt")
        XCTAssertNil(AppDiagnostics.takeSample(getpid(), seconds: 1, to: file))
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("Call graph:"), String(text.prefix(400)))
        XCTAssertTrue(text.contains("com.apple.main-thread"))
        XCTAssertGreaterThan(text.components(separatedBy: " Thread_").count, 2)
        // What `sample` writes today is what the summary for the log reads: this thread, waiting for `sample`.
        let summary = try XCTUnwrap(SampleSummary(sample: text))
        XCTAssertGreaterThan(summary.samples, 100)
        XCTAssertFalse(summary.under.isEmpty)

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
        echo '{"type":"partial","text":"Let me"}'
        echo '{"type":"partial","text":"Let me look"}'
        echo '{"type":"activity","text":"Bash: swift build -c release"}'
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
        XCTAssertTrue(noted.contains("\(source) sent partial."))
        // What the agent says it is doing is kept as it came: a turn that then goes silent is known to be on that.
        XCTAssertTrue(noted.contains("\(source) sent activity: Bash: swift build -c release."), "\(noted)")
        XCTAssertTrue(noted.contains("\(source) wrote a line the app does not read: somethingNew."))
        XCTAssertTrue(noted.contains("\(source) wrote a line the app does not read."))
        XCTAssertTrue(noted.contains("\(source) stderr: TypeError: boom"))
        // Written without a newline: kept once the helper's stderr closes.
        XCTAssertTrue(noted.contains("\(source) stderr: last words"), "\(noted)")
        XCTAssertTrue(noted.contains("\(source) closed its output."))
        XCTAssertTrue(noted.contains("\(source) exited with status 3 on its own."))
        let events = DiagnosticLog.shared.recent.first { $0.message == "\(source) sent partial." }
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
        let worker = try PiProcess(config: nil, cwd: folder.path, executable: URL(fileURLWithPath: "/bin/sh"),
                                   arguments: [script.path], thread: UUID())
        let closed = expectation(description: "Helper closed")
        worker.onClose = { closed.fulfill() }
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
