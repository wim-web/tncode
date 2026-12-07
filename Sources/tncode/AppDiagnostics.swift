import Darwin
import Foundation
import os

/// Decides, from one reading a second, whether the app is in trouble: the main thread has stopped answering, the
/// main thread has been busy for much of the last half minute, which is when the app feels slow, or the app has
/// kept a processor core busy for a long while on any of its threads.
struct TroubleDetector {
    enum Kind: String, Codable, Equatable {
        case unresponsive, sluggish, busy
    }

    enum Change: Equatable {
        case began(Kind), ended(Kind)
    }

    /// Readings in a row without an answer from the main thread.
    var unresponsiveAfter = 5
    /// Readings in a row with the app on a whole core.
    var busyAfter = 30
    /// The share of one core that counts as busy.
    var busyShare = 0.9
    /// How many of the latest `sluggishWindow` readings have the main thread on `sluggishShare` of a core.
    var sluggishAfter = 10
    var sluggishWindow = 30
    var sluggishShare = 0.5
    private(set) var current: Kind?
    private var unanswered = 0
    private var busy = 0
    /// Whether the main thread was that busy, for each of the latest readings.
    private var heavy: [Bool] = []

    mutating func read(answered: Bool, cpuShare: Double, mainShare: Double = 0) -> [Change] {
        unanswered = answered ? 0 : unanswered + 1
        heavy.append(mainShare >= sluggishShare)
        if heavy.count > sluggishWindow { heavy.removeFirst(heavy.count - sluggishWindow) }
        let heavyReadings = heavy.filter { $0 }.count
        // A main thread that spins is not answering: that is one trouble, not two.
        busy = cpuShare >= busyShare && current != .unresponsive ? busy + 1 : 0
        var changes: [Change] = []
        switch current {
        case .unresponsive:
            if answered {
                changes.append(.ended(.unresponsive))
                current = nil
                // What it spun through while it did not answer is that trouble's, not the start of another.
                heavy.removeAll()
            }
        case .sluggish:
            // It ends well below where it began, so a main thread around the mark is one trouble.
            if unanswered >= unresponsiveAfter || heavyReadings <= sluggishAfter / 5 {
                changes.append(.ended(.sluggish))
                current = nil
            }
        case .busy:
            if unanswered >= unresponsiveAfter || busy == 0 {
                changes.append(.ended(.busy))
                current = nil
            }
        case nil:
            break
        }
        if current == nil {
            if unanswered >= unresponsiveAfter {
                changes.append(.began(.unresponsive))
                current = .unresponsive
                busy = 0
            } else if heavy.filter({ $0 }).count >= sluggishAfter {
                changes.append(.began(.sluggish))
                current = .sluggish
            } else if busy >= busyAfter {
                changes.append(.began(.busy))
                current = .busy
            }
        }
        return changes
    }
}

/// Keeps what is needed to work out trouble after it happened, in the data folder's `diagnostics`:
///
/// - `log.ndjson`: what the app did (DiagnosticLog), written as it happens, so it outlasts a hang and a force quit.
/// - `reports/<time>-<reason>/`: what the app was doing at one moment. `sample.txt` has the call stacks of all its
///   threads, `processes.txt` the agents and commands it started, `report.json` the reason and the log's latest
///   entries. One is saved when the main thread stops answering, when it stays busy, when the app keeps a core
///   busy, and on request from the Help menu.
/// - `running.json`: there while the app runs. One left behind means the last run was killed or crashed.
///
/// The watching runs off the main thread, so a report is saved while the main thread is stuck.
final class AppDiagnostics: @unchecked Sendable {
    enum Reason: String, Codable {
        case unresponsive, sluggish, busy, manual
    }

    /// One process the app started, or one of theirs, `depth` steps under the app.
    struct ProcessRow: Equatable {
        var pid: Int32
        var depth: Int
        /// Percent of one core.
        var cpu: Double
        var memory: String
        var elapsed: String
        var state: String
        var command: String
    }

    struct Report: Codable, Equatable {
        static let fileName = "report.json"
        var reason: Reason
        var at: Date
        var detail: String
        var app: String
        var pid: Int32
        var system: String
        /// Seconds the app had been running.
        var runningFor: Double
        /// Seconds the trouble lasted. Missing while it lasts, and for good when the app was quit before it passed.
        var lasted: Double?
        var recent: [DiagnosticLog.Entry]
    }

    struct Running: Codable, Equatable {
        static let fileName = "running.json"
        var pid: Int32
        var startedAt: Date
        var app: String
    }

    enum Event: Equatable {
        /// The main thread answers again.
        case recovered(seconds: Int, report: URL?)
        case busy(report: URL)
        /// The run before this one stopped answering and was quit before it answered again.
        case previousRunStoppedResponding(report: URL)
    }

    static let folderName = "diagnostics"
    static let sampleFileName = "sample.txt"
    static let processesFileName = "processes.txt"
    /// Seconds before the same trouble gets another report.
    static let reportGap: [TroubleDetector.Kind: Double] = [.unresponsive: 60, .sluggish: 600, .busy: 600]
    /// Seconds the main thread takes to answer before the log says it was slow.
    static let slowAnswer = 0.25
    /// Readings between two looks at what the helpers are doing.
    static let activityEvery = 60
    /// Percent of a core a helper and what it started use together when it counts as working.
    static let workingShare = 5.0

    let directory: URL
    var reports: URL { directory.appendingPathComponent("reports", isDirectory: true) }
    /// Called on the main thread.
    var onEvent: ((Event) -> Void)?

    private let app: String
    private let log: DiagnosticLog
    private let pid: Int32
    private let interval: TimeInterval
    private let sampleSeconds: Int
    private let manualSampleSeconds: Int
    private let keptReports: Int
    private let now: () -> Date
    private let uptime: () -> Double
    private let cpuSeconds: () -> Double
    private let mainCPUSeconds: () -> Double?
    private let ping: (@escaping @Sendable () -> Void) -> Void
    private let sample: (Int32, Int, URL) -> String?
    private let processes: (Int32) -> [ProcessRow]
    private let isRunning: (Int32) -> Bool
    private let crashReports: URL?
    private let crashReportPrefix: String
    private let system = ProcessInfo.processInfo.operatingSystemVersionString
    private let startedUptime: Double
    /// The ping to the main thread: whether one is out, when it left and how long the last one took.
    private struct Ping {
        var waiting = false
        var sentAt = 0.0
        var took: Double?
    }
    private let pinged = OSAllocatedUnfairLock(initialState: Ping())
    private let watchQueue = DispatchQueue(label: "dev.tncode.diagnostics.watch", qos: .userInitiated)
    private let reportQueue = DispatchQueue(label: "dev.tncode.diagnostics.report", qos: .userInitiated)
    // The rest is only touched on `watchQueue`.
    private var detector: TroubleDetector
    private var timer: DispatchSourceTimer?
    private var ownsRun = false
    private var reading: (cpu: Double, main: Double?, time: Double)?
    private var readings = 0
    private var lastAnswered: Double
    private var lastCalm: Double
    private var sluggishSince: Double
    private var lastReportAt: [TroubleDetector.Kind: Double] = [:]
    private var episodeReport: URL?
    // Only touched on `reportQueue`.
    private var workingHelpers: Set<Int32> = []

    init(root: URL, app: String, log: DiagnosticLog = .shared, pid: Int32 = getpid(), interval: TimeInterval = 1,
         detector: TroubleDetector = TroubleDetector(), sampleSeconds: Int = 3, manualSampleSeconds: Int = 5,
         keptReports: Int = 12, now: @escaping () -> Date = Date.init,
         uptime: @escaping () -> Double = AppDiagnostics.systemUptime,
         cpuSeconds: @escaping () -> Double = AppDiagnostics.processCPUSeconds,
         mainCPUSeconds: (() -> Double?)? = nil,
         ping: @escaping (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
         sample: @escaping (Int32, Int, URL) -> String? = AppDiagnostics.takeSample,
         processes: @escaping (Int32) -> [ProcessRow] = AppDiagnostics.listProcesses,
         isRunning: @escaping (Int32) -> Bool = AppDiagnostics.isThisProgram,
         crashReports: URL? = FileManager.default.homeDirectoryForCurrentUser
             .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true),
         crashReportPrefix: String = ProcessInfo.processInfo.processName) {
        directory = root.appendingPathComponent(Self.folderName, isDirectory: true)
        self.app = app
        self.log = log
        self.pid = pid
        self.interval = interval
        self.detector = detector
        self.sampleSeconds = sampleSeconds
        self.manualSampleSeconds = manualSampleSeconds
        self.keptReports = keptReports
        self.now = now
        self.uptime = uptime
        self.cpuSeconds = cpuSeconds
        self.mainCPUSeconds = mainCPUSeconds ?? Self.mainThreadCPUSeconds()
        self.ping = ping
        self.sample = sample
        self.processes = processes
        self.isRunning = isRunning
        self.crashReports = crashReports
        self.crashReportPrefix = crashReportPrefix
        startedUptime = uptime()
        lastAnswered = startedUptime
        lastCalm = startedUptime
        sluggishSince = startedUptime
    }

    /// The build's name for the log and the reports, such as `tncode 2026.12.07-ae834e8 (ae834e8b7164…)`.
    static func describe(_ bundle: Bundle = .main) -> String {
        let info = AboutInfo(bundle: bundle)
        let commit = (bundle.object(forInfoDictionaryKey: "TNCodeCommit") as? String).map { " (\($0))" } ?? ""
        return [info.name, info.version].compactMap { $0 }.joined(separator: " ") + commit
    }

    /// Starts the log's file, says how the last run ended and begins watching.
    func start() {
        log.open(directory)
        watchQueue.async { [self] in
            guard timer == nil else { return }
            claimRun()
            log.note(.app, "Started \(app), pid \(pid), \(system).")
            let timer = DispatchSource.makeTimerSource(queue: watchQueue)
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    /// The app is quitting the normal way.
    func stop() {
        watchQueue.sync {
            timer?.cancel()
            timer = nil
            if ownsRun { try? FileManager.default.removeItem(at: directory.appendingPathComponent(Running.fileName)) }
            ownsRun = false
        }
        log.note(.app, "Quit.")
        log.flush()
    }

    /// Saves a report now, for trouble the app cannot notice itself. `completion` runs on the main thread.
    func saveReport(_ completion: @escaping (Result<URL, Error>) -> Void) {
        let time = now()
        let report = makeReport(.manual, at: time, detail: "Saved on request.")
        reportQueue.async { [self] in
            let result = Result<URL, Error> {
                let folder = try makeReportFolder(.manual, at: time)
                try fill(folder, with: report, seconds: manualSampleSeconds)
                return folder
            }
            if case let .failure(error) = result {
                log.note(.watchdog, "Could not save a diagnostic report: \(error.localizedDescription)")
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// One reading. The timer calls it once every `interval`, on the watching queue.
    func tick() {
        let time = uptime()
        // The main thread answers a ping by taking it back. One still out at the next reading was not answered.
        let (answered, took) = pinged.withLock { ping -> (Bool, Double?) in
            guard !ping.waiting else { return (false, nil) }
            let took = ping.took
            ping = Ping(waiting: true, sentAt: time)
            return (true, took)
        }
        if answered {
            ping { [pinged, uptime] in
                let back = uptime()
                pinged.withLock {
                    $0.waiting = false
                    $0.took = back - $0.sentAt
                }
            }
        }
        let cpu = cpuSeconds()
        let main = mainCPUSeconds()
        func share(_ now: Double?, _ before: Double?) -> Double {
            guard let now, let before, let last = reading?.time, time > last else { return 0 }
            return (now - before) / (time - last)
        }
        let cpuShare = share(cpu, reading?.cpu)
        let mainShare = share(main, reading?.main)
        reading = (cpu, main, time)
        let changes = detector.read(answered: answered, cpuShare: cpuShare, mainShare: mainShare)
        for change in changes {
            switch change {
            case let .began(kind): began(kind, at: time)
            case .ended(.unresponsive): ended(.unresponsive, lasted: time - lastAnswered)
            case .ended(.sluggish): ended(.sluggish, lasted: time - sluggishSince)
            case .ended(.busy): ended(.busy, lasted: time - lastCalm)
            }
        }
        // A wait that was no trouble yet still shows where the app held up: the log keeps it.
        if let took, took >= Self.slowAnswer, !changes.contains(.ended(.unresponsive)) {
            log.note(.watchdog, took >= 1 ? "The main thread took over a second to answer."
                : "The main thread took over a quarter of a second to answer.", repeats: true)
        }
        if answered { lastAnswered = time }
        if cpuShare < detector.busyShare { lastCalm = time }
        readings += 1
        if readings % Self.activityEvery == 0 { reportQueue.async { [self] in noteActivity() } }
    }

    /// Says in the log what each running helper is doing: how much of a core it and what it started use, and on
    /// what. A helper that is silent is then either working, on that, or waiting. On the report queue.
    private func noteActivity() {
        let helpers = log.runningHelpers
        guard !helpers.isEmpty else {
            workingHelpers = []
            return
        }
        let rows = processes(pid)
        for (index, row) in rows.enumerated() {
            guard let helper = helpers[row.pid] else { continue }
            let group = [row] + rows[(index + 1)...].prefix { $0.depth > row.depth }
            let cpu = group.reduce(0) { $0 + $1.cpu }
            if cpu >= Self.workingShare, let busiest = group.max(by: { $0.cpu < $1.cpu }) {
                workingHelpers.insert(row.pid)
                log.note(.helper, "\(helper.source) is working: \(Int(cpu.rounded()))% of a core across \(group.count) "
                    + "processes, most of it in \(busiest.command.prefix(80)) [\(busiest.pid)].", thread: helper.thread)
            } else if workingHelpers.remove(row.pid) != nil {
                log.note(.helper, "\(helper.source) has gone quiet: \(group.count) processes, none of them busy.",
                         thread: helper.thread)
            }
        }
        workingHelpers.formIntersection(helpers.keys)
    }

    /// Waits for the reports under way. For tests.
    func waitForReports() {
        watchQueue.sync {}
        reportQueue.sync {}
    }

    private func began(_ kind: TroubleDetector.Kind, at time: Double) {
        let reason: Reason
        let detail: String
        switch kind {
        case .unresponsive:
            reason = .unresponsive
            detail = "The main thread has not answered for \(seconds(detector.unresponsiveAfter)) seconds."
        case .sluggish:
            reason = .sluggish
            detail = "The main thread has been busy for \(seconds(detector.sluggishAfter)) of the last "
                + "\(seconds(detector.sluggishWindow)) seconds."
            sluggishSince = time
        case .busy:
            reason = .busy
            detail = "The app has kept a processor core busy for \(seconds(detector.busyAfter)) seconds."
        }
        log.note(.watchdog, detail)
        episodeReport = nil
        if let last = lastReportAt[kind], time - last < Self.reportGap[kind] ?? 0 {
            log.note(.watchdog, "No report this time: the last one for the same trouble is recent.")
            return
        }
        do {
            let stamp = now()
            let folder = try makeReportFolder(reason, at: stamp)
            let report = makeReport(reason, at: stamp, detail: detail)
            lastReportAt[kind] = time
            episodeReport = folder
            reportQueue.async { [self] in
                do { try fill(folder, with: report, seconds: sampleSeconds) }
                catch { log.note(.watchdog, "Could not save a diagnostic report: \(error.localizedDescription)") }
            }
            if kind == .busy { send(.busy(report: folder)) }
        } catch {
            log.note(.watchdog, "Could not save a diagnostic report: \(error.localizedDescription)")
        }
    }

    private func ended(_ kind: TroubleDetector.Kind, lasted: Double) {
        let whole = Int(lasted.rounded())
        switch kind {
        case .unresponsive: log.note(.watchdog, "The main thread answers again, after \(whole) seconds.")
        case .sluggish: log.note(.watchdog, "The main thread is no longer busy, after \(whole) seconds.")
        case .busy: log.note(.watchdog, "The app no longer keeps a core busy, after \(whole) seconds.")
        }
        let folder = episodeReport
        episodeReport = nil
        if let folder {
            reportQueue.async { [self] in
                guard var report = read(folder) else { return }
                report.lasted = lasted
                try? save(report, in: folder)
            }
        }
        if kind == .unresponsive { send(.recovered(seconds: whole, report: folder)) }
    }

    private func seconds(_ readings: Int) -> Int {
        Int((Double(readings) * interval).rounded())
    }

    private func send(_ event: Event) {
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }

    // MARK: The run

    /// Notes a run that left its `running.json` behind, and leaves this run's.
    private func claimRun() {
        let marker = directory.appendingPathComponent(Running.fileName)
        if let data = try? Data(contentsOf: marker),
           let previous = try? DiagnosticLog.makeDecoder().decode(Running.self, from: data) {
            if previous.pid != pid, isRunning(previous.pid) {
                log.note(.app, "\(previous.app), pid \(previous.pid), is already using this folder.")
                return
            }
            var message = "The run before this one (\(previous.app), pid \(previous.pid)) did not quit normally."
            if let crash = crashReport(since: previous.startedAt) {
                message += " macOS has a crash report: \(crash.path)"
            }
            log.note(.app, message)
            if let folder = reportFolders().first(where: { folder in
                read(folder).map { $0.pid == previous.pid && $0.reason == .unresponsive && $0.lasted == nil } == true
            }) {
                send(.previousRunStoppedResponding(report: folder))
            }
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let running = Running(pid: pid, startedAt: now(), app: app)
        try? DiagnosticLog.makeEncoder(pretty: true).encode(running).write(to: marker, options: .atomic)
        ownsRun = true
    }

    private func crashReport(since start: Date) -> URL? {
        guard let crashReports,
              let files = try? FileManager.default.contentsOfDirectory(
                at: crashReports, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
        return files
            .filter { ["ips", "crash"].contains($0.pathExtension) && $0.lastPathComponent.hasPrefix(crashReportPrefix) }
            .compactMap { file -> (URL, Date)? in
                guard let changed = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate, changed >= start else { return nil }
                return (file, changed)
            }
            .max { $0.1 < $1.1 }?.0
    }

    // MARK: Reports

    private func makeReport(_ reason: Reason, at time: Date, detail: String) -> Report {
        Report(reason: reason, at: time, detail: detail, app: app, pid: pid, system: system,
               runningFor: uptime() - startedUptime, lasted: nil, recent: log.recent)
    }

    /// A new folder named for the time and the reason. Its name sorts by time.
    private func makeReportFolder(_ reason: Reason, at time: Date) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        let name = "\(formatter.string(from: time))-\(reason.rawValue)"
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        for attempt in 1...50 {
            let folder = reports.appendingPathComponent(attempt == 1 ? name : "\(name)-\(attempt)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                return folder
            } catch CocoaError.fileWriteFileExists {
                continue
            }
        }
        throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: reports.path])
    }

    /// Writes the report, then the processes and the call stacks, which take the longest. On the report queue.
    private func fill(_ folder: URL, with report: Report, seconds: Int) throws {
        try save(report, in: folder)
        try? Data(Self.format(processes(pid)).utf8).write(to: folder.appendingPathComponent(Self.processesFileName))
        if let failure = sample(pid, seconds, folder.appendingPathComponent(Self.sampleFileName)) {
            log.note(.watchdog, "Could not sample the app: \(failure)")
        }
        for old in reportFolders().dropFirst(keptReports) { try? FileManager.default.removeItem(at: old) }
        log.note(.watchdog, "Saved a diagnostic report: \(folder.path)")
    }

    private func save(_ report: Report, in folder: URL) throws {
        try DiagnosticLog.makeEncoder(pretty: true).encode(report)
            .write(to: folder.appendingPathComponent(Report.fileName), options: .atomic)
    }

    private func read(_ folder: URL) -> Report? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(Report.fileName)) else { return nil }
        return try? DiagnosticLog.makeDecoder().decode(Report.self, from: data)
    }

    /// The report folders, newest first.
    private func reportFolders() -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: nil)) ?? []
        return folders.filter(\.hasDirectoryPath).sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    // MARK: What it reads from the system

    /// Seconds the machine has been awake. It does not move while the machine sleeps.
    static func systemUptime() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }

    /// Processor seconds all the app's threads have used.
    static func processCPUSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
    }

    /// Whether `pid` runs this same program.
    static func isThisProgram(_ pid: Int32) -> Bool {
        func path(_ pid: Int32) -> String? {
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
        }
        guard let other = path(pid), let own = path(getpid()) else { return false }
        return other == own
    }

    /// Has macOS's `sample` write the call stacks of all the process's threads, taken over `seconds`, to `file`.
    /// Returns why it could not.
    static func takeSample(_ pid: Int32, seconds: Int, to file: URL) -> String? {
        let result = run("/usr/bin/sample", ["\(pid)", "\(seconds)", "-file", file.path],
                         timeout: Double(seconds) + 60, withErrors: true)
        if let failure = result.failure { return failure }
        return FileManager.default.fileExists(atPath: file.path) ? nil : "sample wrote no file. \(result.output)"
    }

    /// The process and everything it started, each after what started it: for the app, its agents, their tools
    /// and the commands those run. Empty when the processes could not be listed.
    static func listProcesses(under root: Int32) -> [ProcessRow] {
        let result = run("/bin/ps", ["-axo", "pid=,ppid=,pcpu=,pmem=,etime=,state=,command="], timeout: 20,
                         withErrors: false)
        guard result.failure == nil else { return [] }
        var fields: [Int32: [Substring]] = [:]
        var children: [Int32: [Int32]] = [:]
        for line in result.output.split(separator: "\n") {
            let row = line.split(separator: " ", maxSplits: 6, omittingEmptySubsequences: true)
            guard row.count == 7, let pid = Int32(row[0]), let parent = Int32(row[1]) else { continue }
            fields[pid] = row
            children[parent, default: []].append(pid)
        }
        var rows: [ProcessRow] = []
        func add(_ pid: Int32, depth: Int) {
            guard let row = fields[pid], depth < 32 else { return }
            rows.append(ProcessRow(pid: pid, depth: depth, cpu: Double(row[2]) ?? 0, memory: String(row[3]),
                                   elapsed: String(row[4]), state: String(row[5]),
                                   command: row[6].trimmingCharacters(in: .whitespaces)))
            for child in (children[pid] ?? []).sorted() { add(child, depth: depth + 1) }
        }
        add(root, depth: 0)
        return rows
    }

    /// The rows as `processes.txt` has them. A command line is cut short: its end is where a token would be.
    static func format(_ rows: [ProcessRow]) -> String {
        guard !rows.isEmpty else { return "Could not list the processes.\n" }
        func pad(_ text: String, _ width: Int) -> String {
            String(repeating: " ", count: max(0, width - text.count)) + text
        }
        let header = "\(pad("PID", 7)) \(pad("%CPU", 6)) \(pad("%MEM", 5)) \(pad("ELAPSED", 12)) \(pad("STATE", 5))  COMMAND"
        return ([header] + rows.map { row in
            "\(pad("\(row.pid)", 7)) \(pad(String(format: "%.1f", row.cpu), 6)) \(pad(row.memory, 5)) "
                + "\(pad(row.elapsed, 12)) \(pad(row.state, 5))  "
                + String(repeating: "  ", count: row.depth) + row.command.prefix(200)
        }).joined(separator: "\n") + "\n"
    }

    /// Reads the processor seconds the main thread has used, from any thread. Made on the main thread; made
    /// anywhere else, it reads nothing.
    static func mainThreadCPUSeconds() -> () -> Double? {
        guard pthread_main_np() != 0 else { return { nil } }
        let thread = pthread_mach_thread_np(pthread_self())
        return {
            var info = thread_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { return nil }
            return Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
                + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
        }
    }

    private static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval,
                            withErrors: Bool) -> (output: String, failure: String?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = withErrors ? pipe : FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return ("", error.localizedDescription) }
        let output = OSAllocatedUnfairLock(initialState: Data())
        let read = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            output.withLock { $0 = data }
            read.signal()
        }
        var failure: String?
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            failure = "\(executable) did not finish in \(Int(timeout)) seconds."
            _ = exited.wait(timeout: .now() + 5)
        }
        _ = read.wait(timeout: .now() + 5)
        let text = String(decoding: output.withLock { $0 }, as: UTF8.self)
        if failure == nil, !process.isRunning, process.terminationStatus != 0 {
            failure = "\(executable) ended with status \(process.terminationStatus). \(text.suffix(400))"
        }
        return (text, failure)
    }
}
