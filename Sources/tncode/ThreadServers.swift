import AppKit
import Darwin
import Foundation

// Thread details' Servers, as T3 Code's PortScanner finds them: TCP listeners on loopback or every interface whose
// process runs under one of the thread's terminals, or carries the thread in the environment its agent passed
// down. Stopping one signals its process group: SIGTERM, then SIGKILL if it is still there after 3 seconds.

/// A dev server a thread started (T3 Code's DiscoveredLocalServer).
struct ThreadLocalServer: Identifiable, Equatable, Sendable {
    enum Owner: Equatable, Sendable { case agent, terminal }

    let port: Int
    let pid: pid_t
    let processName: String?
    let owner: Owner
    let threadID: UUID

    /// T3 Code's key for a server, `${pid}:${port}`.
    var id: String { "\(pid):\(port)" }
    var address: String { "localhost:\(port)" }
    var url: URL { URL(string: "http://localhost:\(port)")! }

    /// The row's second line: who started it, then its program.
    var detail: String {
        let starter = owner == .terminal ? String(localized: "Terminal")
            : String(localized: "server.owner.agent", defaultValue: "Agent")
        return ([starter] + [processName].compactMap { $0 }.filter { !$0.isEmpty }).joined(separator: " · ")
    }
}

enum ThreadServerDiscovery {
    /// PortScanner.ts's AGENT_THREAD_ENV. Agents start with it set to their thread and every job they start inherits
    /// it, so a server stays attributed after the shell that launched it exits or the agent settles.
    static let threadVariable = "T3CODE_THREAD_ID"
    static let pollInterval = Duration.seconds(3)
    static let stopGrace = Duration.seconds(3)
    static let stopPollInterval = Duration.milliseconds(250)
    /// The rows shown before Show more, and how many each press adds.
    static let pageSize = 4

    /// LSOF_LOCAL_HOST_TOKENS: loopback and every-interface listeners.
    private static let localHosts: Set<String> = ["localhost", "127.0.0.1", "0.0.0.0", "::1", "*", "[::]", "[::1]"]

    struct Ownership: Equatable, Sendable {
        var kind: ThreadLocalServer.Owner
        var threadID: UUID
    }

    /// A thread terminal's shell: it and everything under it belong to the thread.
    struct TerminalShell: Equatable, Sendable {
        var threadID: UUID
        var pid: pid_t
    }

    struct Listener: Equatable {
        var pid: pid_t?
        var processName: String?
        var port: Int
    }

    // MARK: lsof

    /// `lsof -F pcn`: a `p` line starts each process, `c` names it, and each `n` line is one of its sockets.
    static func listeners(inLsofOutput output: String) -> [Listener] {
        var listeners: [Listener] = []
        var pid: pid_t?
        var processName: String?
        for line in output.split(separator: "\n") {
            let value = line.dropFirst()
            switch line.first {
            case "p":
                pid = pid_t(value).flatMap { $0 > 0 ? $0 : nil }
                processName = nil
            case "c":
                let name = value.trimmingCharacters(in: .whitespaces)
                processName = name.isEmpty ? nil : name
            case "n":
                if let port = port(inLsofName: value) {
                    listeners.append(Listener(pid: pid, processName: processName, port: port))
                }
            default:
                continue
            }
        }
        return listeners
    }

    /// parsePortFromLsofName: the port of a `host:port` name whose host is local.
    static func port(inLsofName name: Substring) -> Int? {
        let address = name.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        guard let colon = address.lastIndex(of: ":"), localHosts.contains(String(address[..<colon])),
              let port = Int(address[address.index(after: colon)...]), (1..<65536).contains(port) else { return nil }
        return port
    }

    /// parseLsofOutput, keeping the owned servers: one per port, in port order. A port that a process outside the
    /// threads also listens on belongs to nobody.
    static func servers(from listeners: [Listener], owners: [pid_t: Ownership]) -> [ThreadLocalServer] {
        var ports: [Int: (listener: Listener, owner: Ownership?)] = [:]
        for listener in listeners {
            let owner = listener.pid.flatMap { owners[$0] }
            if let existing = ports[listener.port] {
                if owner == nil { ports[listener.port] = (existing.listener, nil) }
                continue
            }
            ports[listener.port] = (listener, owner)
        }
        return ports.values.compactMap { entry -> ThreadLocalServer? in
            guard let owner = entry.owner, let pid = entry.listener.pid else { return nil }
            return ThreadLocalServer(port: entry.listener.port, pid: pid, processName: entry.listener.processName,
                                     owner: owner.kind, threadID: owner.threadID)
        }
        .sorted { $0.port < $1.port }
    }

    // MARK: Processes

    struct ProcessRow: Equatable, Sendable {
        var pid: pid_t
        var ppid: pid_t
        var pgid: pid_t
        var uid: uid_t = 0
        /// When it started (µs) and the program it runs, so a reused pid or an exec is read again.
        var started: Int64 = 0
        var name = ""

        struct Key: Hashable, Sendable {
            let pid: pid_t
            let started: Int64
            let name: String
        }

        var key: Key { Key(pid: pid, started: started, name: name) }
    }

    /// The live processes (KERN_PROC_ALL), without zombies; nil when the system won't list them.
    static func processTable() -> [pid_t: ProcessRow]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        let stride = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return nil }
            size += size / 8 + 16 * stride
            var processes = [kinfo_proc](repeating: kinfo_proc(), count: size / stride)
            guard sysctl(&mib, 3, &processes, &size, nil, 0) == 0 else {
                if errno == ENOMEM { continue }
                return nil
            }
            var table: [pid_t: ProcessRow] = [:]
            for info in processes.prefix(size / stride) where info.kp_proc.p_pid > 0 && Int32(info.kp_proc.p_stat) != SZOMB {
                var comm = info.kp_proc.p_comm
                let name = withUnsafeBytes(of: &comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                let start = info.kp_proc.p_un.__p_starttime
                table[info.kp_proc.p_pid] = ProcessRow(
                    pid: info.kp_proc.p_pid, ppid: info.kp_eproc.e_ppid, pgid: info.kp_eproc.e_pgid,
                    uid: info.kp_eproc.e_ucred.cr_uid, started: Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec),
                    name: name
                )
            }
            return table
        }
        return nil
    }

    /// A process's arguments and the environment it was launched with (KERN_PROCARGS2).
    struct ProcessArguments: Equatable {
        var arguments: [String]
        var environment: [String: String]
    }

    /// KERN_PROCARGS2's layout: argc, the executable's path and its NUL padding, argc arguments, then the
    /// environment's entries up to an empty one. The first entry for a name wins, as the program sees it.
    static func processArguments(_ bytes: ArraySlice<UInt8>) -> ProcessArguments? {
        let size = MemoryLayout<Int32>.size
        guard bytes.count >= size else { return nil }
        let argc = Int(bytes.prefix(size).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard argc >= 0 else { return nil }
        var index = bytes.startIndex + size
        func string() -> ArraySlice<UInt8> {
            let start = index
            while index < bytes.endIndex, bytes[index] != 0 { index += 1 }
            defer { index = min(index + 1, bytes.endIndex) }
            return bytes[start..<index]
        }
        _ = string()
        while index < bytes.endIndex, bytes[index] == 0 { index += 1 }
        var arguments: [String] = []
        while arguments.count < argc, index < bytes.endIndex {
            arguments.append(String(decoding: string(), as: UTF8.self))
        }
        var environment: [String: String] = [:]
        while index < bytes.endIndex {
            let entry = string()
            guard !entry.isEmpty else { break }
            guard let equals = entry.firstIndex(of: UInt8(ascii: "=")), equals != entry.startIndex else { continue }
            let name = String(decoding: entry[..<equals], as: UTF8.self)
            if environment[name] == nil {
                environment[name] = String(decoding: entry[(equals + 1)...], as: UTF8.self)
            }
        }
        return ProcessArguments(arguments: arguments, environment: environment)
    }

    /// What attribution needs from a process's launch: the thread its environment names, and whether it is a
    /// browser's DevTools endpoint or tncode's helper for Codex, Claude and GitHub Copilot.
    struct Launch: Equatable, Sendable {
        var thread: String?
        var devTools = false
        var agentHelper = false

        init(thread: String? = nil, devTools: Bool = false, agentHelper: Bool = false) {
            self.thread = thread
            self.devTools = devTools
            self.agentHelper = agentHelper
        }

        init(_ process: ProcessArguments) {
            let value = process.environment[ThreadServerDiscovery.threadVariable]?.trimmingCharacters(in: .whitespaces)
            thread = value?.isEmpty == false ? value : nil
            // DEVTOOLS_PORT_ARGUMENT: a browser an agent's tool drives listens only for DevTools.
            devTools = (" " + process.arguments.joined(separator: " ")).contains(" --remote-debugging-port=")
            agentHelper = process.arguments.dropFirst().contains { $0.hasSuffix("/agent-worker.mjs") }
        }
    }

    /// T3 Code's server and process launcher, whose direct children are agent programs rather than their jobs:
    /// tncode, and its helpers that run Codex, Claude and GitHub Copilot.
    static func launchers(appPID: pid_t, table: [pid_t: ProcessRow], launch: (ProcessRow) -> Launch?) -> Set<pid_t> {
        var launchers: Set<pid_t> = [appPID]
        for row in table.values where row.ppid == appPID && launch(row)?.agentHelper == true {
            launchers.insert(row.pid)
        }
        return launchers
    }

    /// Whose each process is. A terminal's shell and everything under it are the terminal's thread's. Otherwise a
    /// process whose launch environment names a thread is that thread's agent's, unless it serves DevTools or is an
    /// agent program itself (a launcher's direct child).
    static func owners(table: [pid_t: ProcessRow], terminals: [TerminalShell], launchers: Set<pid_t>,
                       launch: (ProcessRow) -> Launch?) -> [pid_t: Ownership] {
        var owners: [pid_t: Ownership] = [:]
        var children: [pid_t: [pid_t]] = [:]
        for row in table.values { children[row.ppid, default: []].append(row.pid) }
        for terminal in terminals where table[terminal.pid] != nil {
            var pending = [terminal.pid]
            while let pid = pending.popLast() {
                guard owners[pid] == nil else { continue }
                owners[pid] = Ownership(kind: .terminal, threadID: terminal.threadID)
                pending += children[pid] ?? []
            }
        }
        for row in table.values where owners[row.pid] == nil && !launchers.contains(row.pid)
            && !launchers.contains(row.ppid) {
            guard let launch = launch(row), !launch.devTools, let value = launch.thread,
                  let thread = UUID(uuidString: value) else { continue }
            owners[row.pid] = Ownership(kind: .agent, threadID: thread)
        }
        return owners
    }

    /// stoppableProcessGroup: the process group stopping `pid` signals. Shells with job control and agents' tool
    /// shells give each job its own group, so the group is the job. Nil when the group also holds tncode, one of its
    /// ancestors, a launcher, or a launcher's direct child (an agent program or a terminal's shell).
    static func stoppableGroup(of pid: pid_t, table: [pid_t: ProcessRow], appPID: pid_t,
                               launchers: Set<pid_t>) -> pid_t? {
        guard let group = table[pid]?.pgid, group > 1 else { return nil }
        var guarded = launchers.union([appPID])
        var parent = table[appPID]?.ppid
        while let ancestor = parent, ancestor > 1, !guarded.contains(ancestor) {
            guarded.insert(ancestor)
            parent = table[ancestor]?.ppid
        }
        let shared = table.values.contains { row in
            row.pgid == group && (guarded.contains(row.pid) || launchers.contains(row.ppid) || row.ppid == appPID)
        }
        return shared ? nil : group
    }
}

/// Finds the threads' servers and stops them, off the main thread. It remembers what it read of each process's launch,
/// which never changes, so each scan reads only processes that are new since the last.
actor ThreadServerScanner {
    enum StopError: LocalizedError, Equatable {
        case notFound, sharedGroup, signalFailed

        var errorDescription: String? {
            switch self {
            case .notFound: String(localized: "This server is no longer running.")
            case .sharedGroup:
                String(localized: "This server shares a process group with tncode, an agent, or a terminal shell, so it can't be stopped on its own.")
            case .signalFailed: String(localized: "The server's processes could not be signaled.")
            }
        }
    }

    typealias Discovery = ThreadServerDiscovery

    private let appPID: pid_t
    private let lsof: URL
    private let uid = getuid()
    private var launches: [Discovery.ProcessRow.Key: Discovery.Launch?] = [:]
    private var buffer: [UInt8] = []

    init(appPID: pid_t = getpid(), lsof: URL = URL(fileURLWithPath: "/usr/sbin/lsof")) {
        self.appPID = appPID
        self.lsof = lsof
    }

    /// The servers of the given threads, or of every thread. lsof looks only at the processes those threads own, so a
    /// scan while none of them has a terminal or an agent job running starts nothing.
    func scan(terminals: [Discovery.TerminalShell], threads: Set<UUID>? = nil) async -> [ThreadLocalServer] {
        guard let table = Discovery.processTable() else { return [] }
        launches = launches.filter { table[$0.key.pid]?.key == $0.key }
        let launchers = Discovery.launchers(appPID: appPID, table: table) { launch(of: $0) }
        let owners = Discovery.owners(table: table, terminals: terminals, launchers: launchers) { launch(of: $0) }
            .filter { threads?.contains($0.value.threadID) ?? true }
        guard !owners.isEmpty, let output = await listeners(of: owners.keys.sorted()) else { return [] }
        return Discovery.servers(from: Discovery.listeners(inLsofOutput: output), owners: owners)
    }

    /// signalUntilStopped: checks the server is still there and still a thread's, then stops its process group.
    func stop(_ server: ThreadLocalServer, terminals: [Discovery.TerminalShell]) async throws {
        launches = launches.filter { $0.key.pid != server.pid }
        let current = await scan(terminals: terminals, threads: [server.threadID])
        guard current.contains(where: { $0.pid == server.pid && $0.port == server.port }) else { throw StopError.notFound }
        guard let table = Discovery.processTable() else { throw StopError.signalFailed }
        guard table[server.pid] != nil else { return }
        let launchers = Discovery.launchers(appPID: appPID, table: table) { launch(of: $0) }
        guard let group = Discovery.stoppableGroup(of: server.pid, table: table, appPID: appPID, launchers: launchers)
        else { throw StopError.sharedGroup }
        guard try Self.signal(group, SIGTERM) else { return }
        let members = table.values.filter { $0.pgid == group }.map(\.pid)
        let deadline = ContinuousClock.now + Discovery.stopGrace
        while ContinuousClock.now < deadline {
            do { try await Task.sleep(for: Discovery.stopPollInterval) } catch { break }
            guard let current = Discovery.processTable() else { return }
            if !members.contains(where: { current[$0]?.pgid == group }) { return }
        }
        _ = try Self.signal(group, SIGKILL)
    }

    /// signalProcessGroup: true once the group got it, false when it is already gone.
    private static func signal(_ group: pid_t, _ signal: Int32) throws -> Bool {
        guard group > 1 else { return false }
        if kill(-group, signal) == 0 { return true }
        if errno == ESRCH { return false }
        throw StopError.signalFailed
    }

    private func launch(of row: Discovery.ProcessRow) -> Discovery.Launch? {
        guard row.uid == uid else { return nil }
        if let known = launches[row.key] { return known }
        let launch = readArguments(row.pid).map(Discovery.Launch.init)
        launches.updateValue(launch, forKey: row.key)
        return launch
    }

    private func readArguments(_ pid: pid_t) -> Discovery.ProcessArguments? {
        if buffer.isEmpty {
            var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
            var argmax: Int32 = 0
            var size = MemoryLayout<Int32>.size
            let read = sysctl(&mib, 2, &argmax, &size, nil, 0) == 0 && argmax > 0
            buffer = [UInt8](repeating: 0, count: read ? Int(argmax) : 1 << 20)
        }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buffer.count
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return Discovery.processArguments(buffer[..<size])
    }

    /// `lsof -iTCP -sTCP:LISTEN -P -n -F pcn`, limited to the given processes.
    private func listeners(of pids: [pid_t]) async -> String? {
        let process = Process()
        process.executableURL = lsof
        process.arguments = ["-a", "-iTCP", "-sTCP:LISTEN", "-P", "-n", "-F", "pcn", "-p",
                             pids.map(String.init).joined(separator: ",")]
        // lsof exits 1 when none of them listens.
        guard let capture = try? await WorkspaceCommand.capture(process, outputLimit: 1 << 20, timeout: .seconds(5))
        else { return nil }
        return String(decoding: capture.output.bytes, as: UTF8.self)
    }
}

/// T3 Code's Servers list: "Show N more" adds four rows at a time; once all show, "Show less" goes back to four.
struct ThreadServerPaging: Equatable {
    var limit = ThreadServerDiscovery.pageSize

    func hidden(of count: Int) -> Int { max(0, count - limit) }
    func showsToggle(for count: Int) -> Bool { count > ThreadServerDiscovery.pageSize }

    mutating func toggle(for count: Int) {
        limit = hidden(of: count) > 0 ? limit + ThreadServerDiscovery.pageSize : ThreadServerDiscovery.pageSize
    }
}

/// The servers of the threads whose details show them. It scans every 3 seconds while at least one card watches a
/// thread and a window shows (T3 Code's foreground policy), and not at all otherwise.
@MainActor
final class ThreadServersStore: ObservableObject {
    @Published private(set) var servers: [UUID: [ThreadLocalServer]] = [:]
    /// The server being stopped (its `id`); one at a time, as T3 Code's card.
    @Published private(set) var stopping: String?
    private var watchers: [UUID: Int] = [:]
    private var polling: Task<Void, Never>?
    private let scanner: ThreadServerScanner
    private let terminals: @MainActor () -> [ThreadServerDiscovery.TerminalShell]
    private let windowShows: @MainActor () -> Bool

    init(scanner: ThreadServerScanner = ThreadServerScanner(),
         terminals: @escaping @MainActor () -> [ThreadServerDiscovery.TerminalShell] = {
             TerminalSessionView.runningShells()
         },
         windowShows: @escaping @MainActor () -> Bool = {
             NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) }
         }) {
        self.scanner = scanner
        self.terminals = terminals
        self.windowShows = windowShows
        countChanges(as: "ThreadServersStore change")
    }

    deinit { polling?.cancel() }

    /// Keeps the thread's servers current until the calling task is cancelled. A thread starts with a scan of its own,
    /// so switching threads does not wait for the next round.
    func watch(_ thread: UUID) async {
        let first = watchers[thread] == nil
        watchers[thread, default: 0] += 1
        if first || polling == nil {
            polling?.cancel()
            polling = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.poll()
                    try? await Task.sleep(for: ThreadServerDiscovery.pollInterval)
                }
            }
        }
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        let remaining = (watchers[thread] ?? 1) - 1
        watchers[thread] = remaining > 0 ? remaining : nil
        if remaining <= 0, servers[thread] != nil { servers[thread] = nil }
        if watchers.isEmpty {
            polling?.cancel()
            polling = nil
        }
    }

    func stop(_ server: ThreadLocalServer) async throws {
        guard stopping == nil else { return }
        stopping = server.id
        defer { stopping = nil }
        try await scanner.stop(server, terminals: terminals())
        if !watchers.isEmpty { await poll() }
    }

    private func poll() async {
        guard windowShows() else { return }
        let found = await scanner.scan(terminals: terminals(), threads: Set(watchers.keys))
        let next = Dictionary(grouping: found, by: \.threadID).filter { watchers[$0.key] != nil }
        if next != servers { servers = next }
    }
}
