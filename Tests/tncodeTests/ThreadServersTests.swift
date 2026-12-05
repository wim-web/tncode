import Darwin
import XCTest
@testable import tncode

/// Thread details' Servers: finding the dev servers a thread started, and stopping them.
@MainActor
final class ThreadServersTests: XCTestCase {
    private typealias Discovery = ThreadServerDiscovery
    private typealias Row = ThreadServerDiscovery.ProcessRow

    func testLsofOutputListsLocalListenersByProcess() {
        let output = """
        p501
        cnode
        f21
        n127.0.0.1:5173
        f22
        n[::1]:5173
        p502
        cbun
        f9
        n*:3000
        f10
        n192.168.1.20:4000
        f11
        n[::]:8080
        p0
        cbroken
        f3
        nlocalhost:9000

        """
        XCTAssertEqual(Discovery.listeners(inLsofOutput: output), [
            .init(pid: 501, processName: "node", port: 5173),
            .init(pid: 501, processName: "node", port: 5173),
            .init(pid: 502, processName: "bun", port: 3000),
            .init(pid: 502, processName: "bun", port: 8080),
            .init(pid: nil, processName: "broken", port: 9000),
        ])
    }

    func testLsofNamesNeedALocalHostAndAPort() {
        XCTAssertEqual(Discovery.port(inLsofName: "*:3000"), 3000)
        XCTAssertEqual(Discovery.port(inLsofName: "0.0.0.0:80"), 80)
        XCTAssertEqual(Discovery.port(inLsofName: "[::1]:5173 (LISTEN)"), 5173)
        XCTAssertEqual(Discovery.port(inLsofName: "localhost:65535"), 65535)
        XCTAssertNil(Discovery.port(inLsofName: "10.0.0.2:3000"))
        XCTAssertNil(Discovery.port(inLsofName: "[fe80::1]:3000"))
        XCTAssertNil(Discovery.port(inLsofName: "127.0.0.1:0"))
        XCTAssertNil(Discovery.port(inLsofName: "127.0.0.1:65536"))
        XCTAssertNil(Discovery.port(inLsofName: "127.0.0.1"))
    }

    func testServersAreOwnedOnePerPortInPortOrder() {
        let thread = UUID()
        let other = UUID()
        let owners: [pid_t: Discovery.Ownership] = [
            10: .init(kind: .agent, threadID: thread),
            11: .init(kind: .terminal, threadID: other),
            12: .init(kind: .agent, threadID: thread),
        ]
        let listeners: [Discovery.Listener] = [
            .init(pid: 12, processName: "vite", port: 5173),
            .init(pid: 10, processName: "node", port: 3000),
            .init(pid: 10, processName: "node", port: 3000),
            .init(pid: 11, processName: "bun", port: 4000),
            // A port that someone else's process also listens on is nobody's.
            .init(pid: 12, processName: "vite", port: 8000),
            .init(pid: 99, processName: "nginx", port: 8000),
            .init(pid: 99, processName: "nginx", port: 80),
        ]
        XCTAssertEqual(Discovery.servers(from: listeners, owners: owners), [
            ThreadLocalServer(port: 3000, pid: 10, processName: "node", owner: .agent, threadID: thread),
            ThreadLocalServer(port: 4000, pid: 11, processName: "bun", owner: .terminal, threadID: other),
            ThreadLocalServer(port: 5173, pid: 12, processName: "vite", owner: .agent, threadID: thread),
        ])
    }

    func testTerminalsOwnEverythingUnderTheirShellAndAgentsWhatNamesTheirThread() {
        let app: pid_t = 100
        let terminalThread = UUID()
        let agentThread = UUID()
        let table = Self.table([
            Row(pid: 100, ppid: 1, pgid: 100),
            // A terminal's shell, a job under it, and the job's child.
            Row(pid: 200, ppid: 100, pgid: 200),
            Row(pid: 201, ppid: 200, pgid: 201),
            Row(pid: 202, ppid: 201, pgid: 201),
            // An agent helper, the agent program it starts, the agent's shell and the server it runs.
            Row(pid: 300, ppid: 100, pgid: 300),
            Row(pid: 301, ppid: 300, pgid: 301),
            Row(pid: 302, ppid: 301, pgid: 302),
            Row(pid: 303, ppid: 302, pgid: 302),
            // A server that outlived its shell, a browser serving DevTools, a value that is not a thread, and a
            // process that names nothing.
            Row(pid: 400, ppid: 1, pgid: 400),
            Row(pid: 401, ppid: 302, pgid: 401),
            Row(pid: 402, ppid: 302, pgid: 402),
            Row(pid: 403, ppid: 1, pgid: 403),
        ])
        let launches: [pid_t: Discovery.Launch] = [
            200: .init(thread: terminalThread.uuidString),
            202: .init(thread: terminalThread.uuidString),
            300: .init(thread: agentThread.uuidString, agentHelper: true),
            301: .init(thread: agentThread.uuidString),
            302: .init(thread: agentThread.uuidString),
            303: .init(thread: agentThread.uuidString),
            400: .init(thread: agentThread.uuidString.lowercased()),
            401: .init(thread: agentThread.uuidString, devTools: true),
            402: .init(thread: "not-a-thread"),
        ]
        let launchers = Discovery.launchers(appPID: app, table: table) { launches[$0.pid] }
        XCTAssertEqual(launchers, [100, 300])
        let owners = Discovery.owners(table: table, terminals: [.init(threadID: terminalThread, pid: 200)],
                                      launchers: launchers) { launches[$0.pid] }
        XCTAssertEqual(owners, [
            200: .init(kind: .terminal, threadID: terminalThread),
            201: .init(kind: .terminal, threadID: terminalThread),
            202: .init(kind: .terminal, threadID: terminalThread),
            302: .init(kind: .agent, threadID: agentThread),
            303: .init(kind: .agent, threadID: agentThread),
            400: .init(kind: .agent, threadID: agentThread),
        ])
        // A shell that already exited leaves nothing to walk.
        XCTAssertTrue(Discovery.owners(table: table, terminals: [.init(threadID: terminalThread, pid: 999)],
                                       launchers: launchers) { _ in nil }.isEmpty)
    }

    func testOnlyAJobsOwnProcessGroupIsStopped() {
        let app: pid_t = 100
        let table = Self.table([
            Row(pid: 1, ppid: 0, pgid: 1),
            Row(pid: 50, ppid: 1, pgid: 50),
            Row(pid: 100, ppid: 50, pgid: 50),
            Row(pid: 200, ppid: 100, pgid: 200),
            Row(pid: 201, ppid: 200, pgid: 201),
            Row(pid: 202, ppid: 201, pgid: 201),
            Row(pid: 300, ppid: 100, pgid: 300),
            Row(pid: 301, ppid: 300, pgid: 301),
            Row(pid: 302, ppid: 301, pgid: 301),
            Row(pid: 400, ppid: 1, pgid: 50),
            Row(pid: 500, ppid: 1, pgid: 1),
        ])
        let launchers: Set<pid_t> = [100, 300]
        // A terminal job in its own group.
        XCTAssertEqual(Discovery.stoppableGroup(of: 202, table: table, appPID: app, launchers: launchers), 201)
        // The terminal's shell itself, an agent program's group, tncode's own group, and launchd's.
        XCTAssertNil(Discovery.stoppableGroup(of: 200, table: table, appPID: app, launchers: launchers))
        XCTAssertNil(Discovery.stoppableGroup(of: 302, table: table, appPID: app, launchers: launchers))
        XCTAssertNil(Discovery.stoppableGroup(of: 400, table: table, appPID: app, launchers: launchers))
        XCTAssertNil(Discovery.stoppableGroup(of: 500, table: table, appPID: app, launchers: launchers))
        XCTAssertNil(Discovery.stoppableGroup(of: 999, table: table, appPID: app, launchers: launchers))
    }

    func testProcessArgumentsReadTheLaunchEnvironment() throws {
        var bytes = withUnsafeBytes(of: Int32(3).littleEndian) { Array($0) }
        bytes += Array("/usr/local/bin/node\0\0\0\0".utf8)
        bytes += Array("node\0/Applications/tncode.app/Contents/Resources/Sidecar/agent-worker.mjs\0--flag\0".utf8)
        bytes += Array("PATH=/usr/bin\0T3CODE_THREAD_ID= 2A3D \0EMPTY=\0T3CODE_THREAD_ID=second\0=skipped\0\0".utf8)
        bytes += Array("ptr_munge=\0".utf8)
        let parsed = try XCTUnwrap(Discovery.processArguments(bytes[...]))
        XCTAssertEqual(parsed.arguments,
                       ["node", "/Applications/tncode.app/Contents/Resources/Sidecar/agent-worker.mjs", "--flag"])
        XCTAssertEqual(parsed.environment, ["PATH": "/usr/bin", "T3CODE_THREAD_ID": " 2A3D ", "EMPTY": ""])
        XCTAssertEqual(Discovery.Launch(parsed), .init(thread: "2A3D", agentHelper: true))
        XCTAssertNil(Discovery.processArguments([1, 0][...]))

        let browser = Discovery.ProcessArguments(arguments: ["Chromium", "--headless", "--remote-debugging-port=9222"],
                                                 environment: ["T3CODE_THREAD_ID": ""])
        XCTAssertEqual(Discovery.Launch(browser), .init(thread: nil, devTools: true))
        // The helper's script is node's argument; argv[0] is the program itself.
        let other = Discovery.ProcessArguments(arguments: ["/x/agent-worker.mjs"], environment: [:])
        XCTAssertFalse(Discovery.Launch(other).agentHelper)
    }

    func testRowsSayWhoStartedTheServerAndShowFourAtATime() {
        let thread = UUID()
        let agent = ThreadLocalServer(port: 5173, pid: 42, processName: "node", owner: .agent, threadID: thread)
        XCTAssertEqual(agent.id, "42:5173")
        XCTAssertEqual(agent.address, "localhost:5173")
        XCTAssertEqual(agent.url, URL(string: "http://localhost:5173"))
        XCTAssertEqual(agent.detail, "Agent · node")
        XCTAssertEqual(ThreadLocalServer(port: 3000, pid: 7, processName: "bun", owner: .terminal, threadID: thread).detail,
                       "Terminal · bun")
        XCTAssertEqual(ThreadLocalServer(port: 3000, pid: 7, processName: nil, owner: .agent, threadID: thread).detail,
                       "Agent")

        var paging = ThreadServerPaging()
        XCTAssertFalse(paging.showsToggle(for: 4))
        XCTAssertTrue(paging.showsToggle(for: 10))
        XCTAssertEqual(paging.hidden(of: 10), 6)
        paging.toggle(for: 10)
        XCTAssertEqual(paging.limit, 8)
        XCTAssertEqual(paging.hidden(of: 10), 2)
        paging.toggle(for: 10)
        XCTAssertEqual(paging.hidden(of: 10), 0)
        // Show less goes back to the first four.
        paging.toggle(for: 10)
        XCTAssertEqual(paging, ThreadServerPaging())
    }

    func testHelpersCarryTheirThreadAndDropAnInheritedOne() async throws {
        struct Echo: Decodable { let thread: String }
        let script = #"printf '{"thread":"%s"}\n' "$T3CODE_THREAD_ID""#
        func echo(_ thread: UUID?) async throws -> String? {
            let helper = try PiJSONProcess<Echo>(
                config: nil, cwd: NSTemporaryDirectory(), executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script], environment: ["PATH": "/usr/bin:/bin", "T3CODE_THREAD_ID": "inherited"],
                thread: thread
            )
            defer { helper.close() }
            let (events, continuation) = AsyncStream<String>.makeStream()
            helper.onEvent = { continuation.yield($0.thread) }
            helper.onClose = { continuation.finish() }
            for await value in events { return value }
            return nil
        }
        let thread = UUID()
        let tagged = try await echo(thread)
        XCTAssertEqual(tagged, thread.uuidString)
        let untagged = try await echo(nil)
        XCTAssertEqual(untagged, "")
    }

    /// A real listener: a Python HTTP server in its own process group under a shell, carrying a thread.
    func testFindsAndStopsARealServer() async throws {
        let thread = UUID()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("thread-servers-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let ready = folder.appendingPathComponent("ready")
        let code = """
        import http.server, os, sys
        os.setpgrp()
        server = http.server.HTTPServer(("127.0.0.1", 0), http.server.BaseHTTPRequestHandler)
        open(sys.argv[1] + ".tmp", "w").write("%d %d" % (os.getpid(), server.server_port))
        os.rename(sys.argv[1] + ".tmp", sys.argv[1])
        server.serve_forever()
        """
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        // `; exit` keeps the shell as the server's parent instead of exec'ing it.
        shell.arguments = ["-c", #""$0" -c "$1" "$2"; exit 0"#, "/usr/bin/python3", code, ready.path]
        shell.environment = ["PATH": "/usr/bin:/bin", Discovery.threadVariable: thread.uuidString]
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        try shell.run()
        var serverPID: pid_t = 0
        defer {
            if serverPID > 0 { kill(serverPID, SIGKILL) }
            if shell.isRunning { kill(shell.processIdentifier, SIGKILL) }
            try? FileManager.default.removeItem(at: folder)
        }

        var started = ""
        let deadline = Date().addingTimeInterval(20)
        while started.isEmpty, Date() < deadline {
            started = (try? String(contentsOf: ready, encoding: .utf8)) ?? ""
            if started.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        }
        let fields = started.split(separator: " ").compactMap { Int32($0) }
        guard fields.count == 2 else { return XCTFail("The test server did not start: \(started)") }
        serverPID = fields[0]
        let port = Int(fields[1])
        XCTAssertEqual(Discovery.processTable()?[serverPID]?.pgid, serverPID)

        let scanner = ThreadServerScanner()
        let terminalThread = UUID()
        let underTerminal = await scanner.scan(terminals: [.init(threadID: terminalThread, pid: shell.processIdentifier)])
        XCTAssertEqual(underTerminal.first { $0.port == port }?.owner, .terminal)
        XCTAssertEqual(underTerminal.first { $0.port == port }?.threadID, terminalThread)

        let found = await scanner.scan(terminals: [])
        let server = try XCTUnwrap(found.first { $0.port == port })
        XCTAssertEqual(server, ThreadLocalServer(port: port, pid: serverPID, processName: server.processName,
                                                 owner: .agent, threadID: thread))
        XCTAssertNotNil(server.processName)

        // The card's store finds it while a card watches the thread, and stops it.
        let store = ThreadServersStore(scanner: scanner, terminals: { [] }, windowShows: { true })
        let watching = Task { await store.watch(thread) }
        defer { watching.cancel() }
        let shown = Date().addingTimeInterval(10)
        while store.servers[thread] == nil, Date() < shown { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(store.servers[thread], [server])
        try await store.stop(server)
        XCTAssertNil(store.stopping)
        XCTAssertNil(store.servers[thread])
        watching.cancel()
        _ = await watching.value

        let gone = Date().addingTimeInterval(5)
        while kill(serverPID, 0) == 0, Date() < gone { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotEqual(kill(serverPID, 0), 0)
        let after = await scanner.scan(terminals: [])
        XCTAssertNil(after.first { $0.port == port })
        do {
            try await scanner.stop(server, terminals: [])
            XCTFail("A stopped server stopped again.")
        } catch {
            XCTAssertEqual(error as? ThreadServerScanner.StopError, .notFound)
        }
    }

    private static func table(_ rows: [Row]) -> [pid_t: Row] {
        Dictionary(uniqueKeysWithValues: rows.map { ($0.pid, $0) })
    }
}
