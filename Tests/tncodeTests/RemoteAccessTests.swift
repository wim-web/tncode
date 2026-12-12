import UniformTypeIdentifiers
import XCTest
@testable import tncode

@MainActor
final class RemoteAccessTests: XCTestCase {
    private var root: URL!
    /// The sidebar's layout settings as the tests found them.
    private var layout: [String: Any?] = [:]

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-access-\(UUID())", isDirectory: true)
        // A device is shown the sidebar as this Mac lays it out. The tests read it grouped in folders, on one line.
        for key in [SidebarPreference.groupByProject, SidebarPreference.folderRowsMultiline] {
            layout[key] = UserDefaults.standard.object(forKey: key)
        }
        UserDefaults.standard.set(true, forKey: SidebarPreference.groupByProject)
        UserDefaults.standard.set(false, forKey: SidebarPreference.folderRowsMultiline)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        for (key, value) in layout { UserDefaults.standard.set(value, forKey: key) }
    }

    // MARK: Settings file

    func testSettingsAreSavedForTheUserOnlyAndReadBackLeniently() throws {
        let store = RemoteAccessStore(root: root)
        XCTAssertEqual(store.load(), RemoteAccessSettings())

        var settings = RemoteAccessSettings()
        settings.enabled = true
        settings.port = 31_000
        settings.served = .init(httpsPort: 443, localPort: 31_000)
        settings.devices = [RemoteDevice(id: "a", name: "iPhone", tokenHash: "hash", login: "me@example.com",
                                         pairedAt: Date(timeIntervalSince1970: 1_700_000_000), lastSeenAt: nil)]
        try store.save(settings)
        XCTAssertEqual(store.load(), settings)
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o600)

        settings.devices = []
        try store.save(settings)
        XCTAssertEqual(store.load(), settings)
        // Nothing is left beside the file it replaced.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [RemoteAccessStore.fileName])

        try Data(#"{"enabled":true}"#.utf8).write(to: store.file)
        XCTAssertTrue(store.load().enabled)
        XCTAssertNil(store.load().port)
        XCTAssertEqual(store.load().devices, [])
        try Data("not json".utf8).write(to: store.file)
        XCTAssertEqual(store.load(), RemoteAccessSettings())
    }

    // MARK: Tailscale

    func testStatusReadsTheNameAndWhetherTheTailnetIssuesItsCertificate() throws {
        let running = try XCTUnwrap(TailscaleStatus(json: Data(FakeTailscale.running.utf8)))
        XCTAssertEqual(running, TailscaleStatus(isRunning: true, dnsName: "mac.tail1234.ts.net", hasCertificate: true))
        let plain = try XCTUnwrap(TailscaleStatus(json: Data(FakeTailscale.withoutCertificates.utf8)))
        XCTAssertEqual(plain, TailscaleStatus(isRunning: true, dnsName: "mac.tail1234.ts.net", hasCertificate: false))
        let stopped = try XCTUnwrap(TailscaleStatus(json: Data(FakeTailscale.stopped.utf8)))
        XCTAssertEqual(stopped, TailscaleStatus())
        XCTAssertNil(TailscaleStatus(json: Data("Tailscale is stopped.".utf8)))
    }

    func testServeConfigTellsAPlainProxyFromEverythingElse() throws {
        XCTAssertEqual(TailscaleServeConfig(json: Data("{}".utf8)), TailscaleServeConfig())
        XCTAssertEqual(TailscaleServeConfig(json: Data("null".utf8)), TailscaleServeConfig())
        XCTAssertNil(TailscaleServeConfig(json: Data("[]".utf8)))
        XCTAssertNil(TailscaleServeConfig(json: Data("No serve config".utf8)))

        let json = """
        {"TCP": {"443": {"HTTPS": true}, "8443": {"HTTPS": true}, "10000": {"HTTPS": true},
                 "5432": {"TCPForward": "127.0.0.1:5432"}},
         "Web": {"mac.tail1234.ts.net:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:31000"}}},
                 "mac.tail1234.ts.net:8443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3000"},
                                                           "/docs": {"Path": "/tmp/docs"}}},
                 "mac.tail1234.ts.net:10000": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:8080"}}}},
         "AllowFunnel": {"mac.tail1234.ts.net:10000": true},
         "Foreground": {"session": {"TCP": {"8080": {"HTTP": true}},
                                    "Web": {"mac.tail1234.ts.net:8080": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:9000"}}}}}}}
        """
        let config = try XCTUnwrap(TailscaleServeConfig(json: Data(json.utf8)))
        XCTAssertEqual(config.usedPorts, [443, 8443, 10000, 5432, 8080])
        // Not the port with a second path, the one Funnel opens to the internet, or the one a terminal holds.
        XCTAssertEqual(config.proxies, [443: "http://127.0.0.1:31000"])
        XCTAssertEqual(config.port(for: "http://127.0.0.1:31000"), 443)
        XCTAssertNil(config.port(for: "http://127.0.0.1:31001"))

        let mine = "http://127.0.0.1:31000"
        XCTAssertEqual(TailscaleServeConfig().port(for: mine), 443)
        XCTAssertEqual(TailscaleServeConfig(usedPorts: [443]).port(for: mine), 8443)
        XCTAssertEqual(TailscaleServeConfig(usedPorts: [443, 8443]).port(for: mine), 10000)
        XCTAssertEqual(TailscaleServeConfig(usedPorts: [10000], proxies: [10000: mine]).port(for: mine), 10000)
    }

    func testCommandsServeInTheBackgroundAndReportTheFirstLineOfAFailure() async throws {
        let tailscale = FakeTailscale()
        let cli = tailscale.cli
        let status = try await cli.status()
        XCTAssertTrue(status.hasCertificate)
        try await cli.serve(httpsPort: 8443, localPort: 31_000)
        let config = try await cli.serveConfig()
        XCTAssertEqual(config.proxies, [8443: "http://127.0.0.1:31000"])
        try await cli.stopServing(httpsPort: 8443)
        XCTAssertEqual(tailscale.calls, [
            ["status", "--json"],
            ["serve", "--bg", "--yes", "--https=8443", "http://127.0.0.1:31000"],
            ["serve", "status", "--json"],
            ["serve", "--yes", "--https=8443", "off"]
        ])

        tailscale.failure = (1, "Serve is not enabled on your tailnet.\nTo enable, visit:\n")
        do {
            try await cli.serve(httpsPort: 443, localPort: 31_000)
            XCTFail("The failure was not reported.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Serve is not enabled on your tailnet.")
        }
        tailscale.failure = (3, "")
        do {
            _ = try await cli.status()
            XCTFail("The failure was not reported.")
        } catch {
            XCTAssertEqual(error.localizedDescription, String(localized: "tailscale \("status") failed with status \(3)."))
        }
    }

    func testInstalledCommandIsFoundOnThePathAndRun() async throws {
        let folder = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("tailscale")
        try Data("#!/bin/sh\nif [ \"$1\" = status ]; then echo '\(FakeTailscale.running)'; else echo oops >&2; exit 4; fi\n".utf8)
            .write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let cli = try XCTUnwrap(TailscaleCLI(searchPath: "relative:\(folder.path)"))
        let status = try await cli.status()
        XCTAssertEqual(status.dnsName, "mac.tail1234.ts.net")
        do {
            _ = try await cli.serveConfig()
            XCTFail("The failure was not reported.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "oops")
        }
    }

    // MARK: Turning on and off

    func testTurningOnServesTheServerOnTheTailnetAndTurningOffTakesItAway() async throws {
        let harness = Harness(root: root)
        let access = harness.access
        XCTAssertFalse(access.isEnabled)
        XCTAssertEqual(access.state, .off)
        access.start()
        XCTAssertTrue(harness.servers.isEmpty)

        access.setEnabled(true)
        XCTAssertEqual(access.state, .starting)
        let port = try XCTUnwrap(access.settings.port)
        XCTAssertTrue((20_000..<45_000).contains(port))
        let first = try XCTUnwrap(harness.server.configures.first)
        XCTAssertEqual(first.port, port)
        XCTAssertEqual(first.origins, [])
        XCTAssertEqual(first.hosts, [])
        XCTAssertEqual(first.devices?.count, 0)
        XCTAssertEqual(first.appName, "tncode")
        // Tailscale is asked for nothing until there is a server to lead to.
        XCTAssertEqual(harness.tailscale.calls, [])
        access.startPairing()
        XCTAssertNil(access.pairing)

        harness.server.emit(try event(#"{"type":"listening","port":\#(port)}"#))
        try await until { access.state != .starting }
        XCTAssertEqual(access.state, .ready(try XCTUnwrap(URL(string: "https://mac.tail1234.ts.net"))))
        XCTAssertEqual(harness.tailscale.calls, [
            ["status", "--json"], ["serve", "status", "--json"],
            ["serve", "--bg", "--yes", "--https=443", "http://127.0.0.1:\(port)"]
        ])
        let second = try XCTUnwrap(harness.server.configures.last)
        XCTAssertEqual(harness.server.configures.count, 2)
        XCTAssertEqual(second.origins, ["https://mac.tail1234.ts.net"])
        XCTAssertEqual(second.hosts, ["mac.tail1234.ts.net", "mac.tail1234.ts.net:443"])
        XCTAssertNil(second.devices)
        XCTAssertEqual(access.settings.served, .init(httpsPort: 443, localPort: port))
        XCTAssertEqual(RemoteAccessStore(root: root).load(), access.settings)

        let server = harness.server
        access.startPairing()
        XCTAssertNotNil(access.pairing)
        access.setEnabled(false)
        XCTAssertTrue(server.closed)
        XCTAssertEqual(access.state, .off)
        XCTAssertNil(access.pairing)
        XCTAssertNil(access.settings.served)
        XCTAssertFalse(RemoteAccessStore(root: root).load().enabled)
        try await until { harness.tailscale.proxies.isEmpty }
        XCTAssertEqual(harness.tailscale.calls.last, ["serve", "--yes", "--https=443", "off"])
    }

    func testNextLaunchKeepsItsPortItsDevicesAndItsServeEntry() async throws {
        var saved = RemoteAccessSettings()
        saved.enabled = true
        saved.port = 31_000
        saved.served = .init(httpsPort: 443, localPort: 31_000)
        saved.devices = [RemoteDevice(id: "a", name: "iPhone", tokenHash: "hash", login: "me@example.com",
                                      pairedAt: Date(timeIntervalSince1970: 1_700_000_000), lastSeenAt: nil)]
        try RemoteAccessStore(root: root).save(saved)
        let harness = Harness(root: root)
        harness.tailscale.proxies = [443: "http://127.0.0.1:31000"]

        harness.access.start()
        let configure = try XCTUnwrap(harness.server.configures.first)
        XCTAssertEqual(configure.port, 31_000)
        XCTAssertEqual(configure.devices?.map(\.id), ["a"])
        XCTAssertEqual(configure.devices?.first?.tokenHash, "hash")
        XCTAssertEqual(configure.devices?.first?.login, "me@example.com")
        harness.server.emit(.listening(port: 31_000))
        try await until { harness.access.state != .starting }
        XCTAssertEqual(harness.access.state, .ready(try XCTUnwrap(URL(string: "https://mac.tail1234.ts.net"))))
        XCTAssertFalse(harness.tailscale.calls.contains { $0.contains("--bg") || $0.contains("off") })
        // A second call changes nothing.
        harness.access.start()
        XCTAssertEqual(harness.servers.count, 1)
    }

    func testServeConfigurationOfSomethingElseIsLeftAlone() async throws {
        let harness = Harness(root: root)
        harness.tailscale.proxies = [443: "http://127.0.0.1:3000"]
        harness.tailscale.other = [10000]
        try await harness.turnOn()
        let port = try XCTUnwrap(harness.access.settings.port)
        XCTAssertEqual(harness.access.state, .ready(try XCTUnwrap(URL(string: "https://mac.tail1234.ts.net:8443"))))
        XCTAssertEqual(harness.server.configures.last?.origins, ["https://mac.tail1234.ts.net:8443"])
        XCTAssertEqual(harness.server.configures.last?.hosts, ["mac.tail1234.ts.net:8443"])
        XCTAssertEqual(harness.tailscale.proxies, [443: "http://127.0.0.1:3000", 8443: "http://127.0.0.1:\(port)"])

        // Someone replaced the entry since: quitting does not remove theirs.
        harness.tailscale.proxies[8443] = "http://127.0.0.1:4000"
        harness.access.terminate()
        XCTAssertFalse(harness.tailscale.calls.contains { $0.contains("off") })
        XCTAssertEqual(harness.tailscale.proxies[8443], "http://127.0.0.1:4000")
    }

    func testProblemsNameWhatToFixAndTryAgainChecksOnceMore() async throws {
        let harness = Harness(root: root)
        let access = harness.access
        harness.hasTailscale = false
        access.setEnabled(true)
        harness.server.emit(.listening(port: try XCTUnwrap(access.settings.port)))
        XCTAssertEqual(access.state, .problem(.tailscaleMissing))

        harness.hasTailscale = true
        harness.tailscale.status = FakeTailscale.stopped
        access.retry()
        try await until { access.state != .starting }
        XCTAssertEqual(access.state, .problem(.tailscaleStopped))

        harness.tailscale.status = FakeTailscale.withoutCertificates
        access.retry()
        try await until { access.state != .starting }
        XCTAssertEqual(access.state, .problem(.httpsDisabled))
        XCTAssertFalse(harness.tailscale.calls.contains { $0.contains("--bg") })

        harness.tailscale.status = FakeTailscale.running
        harness.tailscale.other = [443, 8443, 10000]
        access.retry()
        try await until { access.state != .starting }
        XCTAssertEqual(access.state, .problem(.portsTaken))
        XCTAssertFalse(harness.tailscale.calls.contains { $0.contains("--bg") })

        harness.tailscale.other = []
        harness.tailscale.failure = (1, "failed to connect to local Tailscale service\n")
        access.retry()
        try await until { access.state != .starting }
        XCTAssertEqual(access.state, .problem(.tailscaleFailed("failed to connect to local Tailscale service")))
        for problem in [RemoteAccessProblem.tailscaleMissing, .tailscaleStopped, .httpsDisabled, .portsTaken,
                        .tailscaleFailed("x"), .serverFailed("x")] {
            XCTAssertFalse(problem.message.isEmpty)
        }

        harness.tailscale.failure = nil
        access.retry()
        try await until { access.state != .starting }
        XCTAssertEqual(access.state, .ready(try XCTUnwrap(URL(string: "https://mac.tail1234.ts.net"))))
        // The same server all along.
        XCTAssertEqual(harness.servers.count, 1)
    }

    func testPortSomethingElseTookIsReplacedAFewTimesThenReported() async throws {
        var saved = RemoteAccessSettings()
        saved.enabled = true
        saved.port = 31_000
        saved.served = .init(httpsPort: 443, localPort: 31_000)
        try RemoteAccessStore(root: root).save(saved)
        let harness = Harness(root: root)
        harness.tailscale.proxies = [443: "http://127.0.0.1:31000"]
        let access = harness.access
        access.start()

        let first = harness.server
        first.emit(try event(#"{"type":"failed","code":"portInUse","message":"listen EADDRINUSE"}"#))
        XCTAssertTrue(first.closed)
        XCTAssertEqual(harness.servers.count, 2)
        let port = try XCTUnwrap(access.settings.port)
        XCTAssertEqual(harness.server.configures.first?.port, port)
        XCTAssertEqual(access.state, .starting)

        // The entry for the port it left would lead to whatever holds that port now: it goes first.
        harness.server.emit(.listening(port: port))
        try await until { access.state != .starting }
        if port != 31_000 {
            XCTAssertEqual(harness.tailscale.calls.filter { $0.contains("off") || $0.contains("--bg") }, [
                ["serve", "--yes", "--https=443", "off"],
                ["serve", "--bg", "--yes", "--https=443", "http://127.0.0.1:\(port)"]
            ])
        }
        XCTAssertEqual(harness.tailscale.proxies, [443: "http://127.0.0.1:\(port)"])
        XCTAssertEqual(access.settings.served, .init(httpsPort: 443, localPort: port))

        access.setEnabled(false)
        access.setEnabled(true)
        for _ in 0..<3 { harness.server.emit(.failed(code: "portInUse", message: "listen EADDRINUSE")) }
        XCTAssertEqual(harness.servers.count, 6)
        XCTAssertEqual(access.state, .starting)
        harness.server.emit(.failed(code: "portInUse", message: "listen EADDRINUSE"))
        XCTAssertEqual(harness.servers.count, 6)
        XCTAssertEqual(access.state, .problem(.serverFailed("listen EADDRINUSE")))
        XCTAssertTrue(harness.servers.allSatisfy(\.closed))

        access.retry()
        XCTAssertEqual(harness.servers.count, 7)
        harness.server.emit(try event(#"{"type":"failed","code":"error","message":"boom"}"#))
        XCTAssertEqual(harness.servers.count, 7)
        XCTAssertEqual(access.state, .problem(.serverFailed("boom")))
    }

    func testServerThatStopsIsReportedAndItsServeEntryTakenAway() async throws {
        let harness = Harness(root: root)
        try await harness.turnOn()
        harness.server.onClose?()
        XCTAssertEqual(harness.access.state, .problem(.serverFailed(String(localized: "It stopped unexpectedly."))))
        XCTAssertTrue(harness.access.isEnabled)
        try await until { harness.tailscale.proxies.isEmpty }

        harness.access.retry()
        XCTAssertEqual(harness.servers.count, 2)
        harness.server.emit(.listening(port: try XCTUnwrap(harness.access.settings.port)))
        try await until { harness.access.state != .starting }
        XCTAssertEqual(harness.access.state, .ready(try XCTUnwrap(URL(string: "https://mac.tail1234.ts.net"))))
    }

    func testServerThatEndsAfterRunningIsStartedAgainWhereItWas() async throws {
        let harness = Harness(root: root)
        try await harness.turnOn()
        let access = harness.access
        let port = try XCTUnwrap(access.settings.port)
        let address = RemoteAccessState.ready(try XCTUnwrap(URL(string: "https://mac.tail1234.ts.net")))
        harness.server.emit(try event(
            #"{"type":"paired","device":{"id":"device-1","tokenHash":"abc","login":"me@example.com","name":"iPhone"}}"#))

        for round in 1...RemoteAccess.maxRestarts {
            harness.clock.now += 60
            let ended = harness.server
            ended.onClose?()
            XCTAssertTrue(ended.closed)
            XCTAssertEqual(harness.servers.count, round + 1)
            XCTAssertEqual(access.state, .starting)
            // The same port and the same devices, so a page that reconnects finds what it left.
            XCTAssertEqual(harness.server.configures.first?.port, port)
            XCTAssertEqual(harness.server.configures.first?.devices?.map(\.id), ["device-1"])
            harness.server.emit(.listening(port: port))
            try await until { access.state != .starting }
            XCTAssertEqual(access.state, address)
        }
        // The entry made at first served every one of them.
        XCTAssertEqual(harness.tailscale.calls.filter { $0.contains("--bg") || $0.contains("off") }.count, 1)

        // One that keeps ending is reported instead.
        harness.clock.now += 60
        harness.server.onClose?()
        XCTAssertEqual(harness.servers.count, RemoteAccess.maxRestarts + 1)
        XCTAssertEqual(access.state, .problem(.serverFailed(String(localized: "It stopped unexpectedly."))))
        try await until { harness.tailscale.proxies.isEmpty }
    }

    func testTurningOffWhileTailscaleIsBeingSetUpTakesTheNewEntryAway() async throws {
        let harness = Harness(root: root)
        harness.tailscale.holdsServe = true
        let access = harness.access
        access.setEnabled(true)
        harness.server.emit(.listening(port: try XCTUnwrap(access.settings.port)))
        try await until { harness.tailscale.calls.contains { $0.contains("--bg") } }
        XCTAssertEqual(access.state, .starting)

        access.setEnabled(false)
        XCTAssertNil(access.settings.served)
        XCTAssertFalse(harness.tailscale.calls.contains { $0.contains("off") })
        harness.tailscale.holdsServe = false
        try await until { harness.tailscale.calls.contains { $0.contains("off") } }
        try await until { harness.tailscale.proxies.isEmpty }
        XCTAssertEqual(access.state, .off)
        XCTAssertNil(access.settings.served)
        XCTAssertNil(RemoteAccessStore(root: root).load().served)
    }

    func testTurningOnAgainWhileTailscaleIsBeingSetUpKeepsTheEntry() async throws {
        let harness = Harness(root: root)
        harness.tailscale.holdsServe = true
        let access = harness.access
        access.setEnabled(true)
        let port = try XCTUnwrap(access.settings.port)
        harness.server.emit(.listening(port: port))
        try await until { harness.tailscale.calls.contains { $0.contains("--bg") } }
        access.setEnabled(false)
        access.setEnabled(true)
        XCTAssertEqual(access.settings.port, port)

        // The first setup lands while the new server is still starting: its entry is kept and remembered.
        harness.tailscale.holdsServe = false
        try await until { access.settings.served != nil }
        XCTAssertEqual(access.settings.served, .init(httpsPort: 443, localPort: port))
        XCTAssertFalse(harness.tailscale.calls.contains { $0.contains("off") })
        harness.server.emit(.listening(port: port))
        try await until { access.state != .starting }
        XCTAssertEqual(access.state, .ready(try XCTUnwrap(URL(string: "https://mac.tail1234.ts.net"))))
        XCTAssertEqual(harness.tailscale.calls.filter { $0.contains("--bg") }.count, 1)
    }

    func testQuittingWhileTailscaleIsBeingSetUpWaitsForTheEntryAndTakesItAway() async throws {
        let harness = Harness(root: root)
        let tailscale = harness.tailscale
        tailscale.holdsServe = true
        harness.access.setEnabled(true)
        harness.server.emit(.listening(port: try XCTUnwrap(harness.access.settings.port)))
        try await until { tailscale.calls.contains { $0.contains("--bg") } }

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { tailscale.holdsServe = false }
        harness.access.terminate()
        XCTAssertEqual(tailscale.proxies, [:])
        XCTAssertEqual(tailscale.calls.last, ["serve", "--yes", "--https=443", "off"])
        XCTAssertNil(harness.access.settings.served)
    }

    func testServerThatCannotBeStartedIsReported() {
        let access = RemoteAccess(root: root, model: nil, appName: "tncode", isDev: false,
                                  makeServer: { throw WorkspaceError("No server here.") }, findTailscale: { nil })
        access.setEnabled(true)
        XCTAssertEqual(access.state, .problem(.serverFailed("No server here.")))
    }

    func testQuittingTakesTheServeEntryAwayBeforeItReturnsAndStaysOnForTheNextLaunch() async throws {
        let harness = Harness(root: root)
        try await harness.turnOn()
        let server = harness.server
        harness.access.terminate()
        XCTAssertEqual(harness.tailscale.calls.last, ["serve", "--yes", "--https=443", "off"])
        XCTAssertEqual(harness.tailscale.proxies, [:])
        XCTAssertTrue(server.closed)
        XCTAssertNil(harness.access.settings.served)
        XCTAssertTrue(RemoteAccessStore(root: root).load().enabled)
    }

    // MARK: Devices

    func testPairingCodeLastsFiveMinutesAndPairedDevicesAreKept() async throws {
        let harness = Harness(root: root)
        try await harness.turnOn()
        let access = harness.access

        access.startPairing()
        let pairing = try XCTUnwrap(access.pairing)
        XCTAssertEqual(pairing.code.count, 8)
        XCTAssertTrue(pairing.code.allSatisfy { ("0"..."9").contains($0) })
        XCTAssertEqual(pairing.display, "\(pairing.code.prefix(4)) \(pairing.code.suffix(4))")
        XCTAssertEqual(pairing.expiresAt, harness.clock.now.addingTimeInterval(300))
        let command = try XCTUnwrap(harness.server.commands.last as? RemotePairingCommand)
        XCTAssertEqual(command.code, pairing.code)
        XCTAssertEqual(command.expiresAt, (harness.clock.now.timeIntervalSince1970 + 300) * 1000)

        harness.server.emit(try event(
            #"{"type":"paired","device":{"id":"device-1","tokenHash":"abc","login":"me@example.com","name":"iPhone"}}"#))
        harness.server.emit(try event(#"{"type":"pairingEnded","reason":"used"}"#))
        XCTAssertNil(access.pairing)
        XCTAssertNil(access.pairingNotice)
        let device = try XCTUnwrap(access.settings.devices.first)
        XCTAssertEqual(access.settings.devices.count, 1)
        XCTAssertEqual(device, RemoteDevice(id: "device-1", name: "iPhone", tokenHash: "abc", login: "me@example.com",
                                            pairedAt: harness.clock.now, lastSeenAt: harness.clock.now))
        XCTAssertEqual(RemoteAccessStore(root: root).load().devices, [device])

        let paired = harness.clock.now
        harness.clock.now = paired.addingTimeInterval(3_600)
        harness.server.emit(try event(#"{"type":"seen","id":"someone-else"}"#))
        XCTAssertEqual(access.settings.devices, [device])
        harness.server.emit(try event(#"{"type":"seen","id":"device-1"}"#))
        XCTAssertEqual(access.settings.devices.first?.pairedAt, paired)
        XCTAssertEqual(access.settings.devices.first?.lastSeenAt, harness.clock.now)

        // Too many wrong codes close the code and say why.
        access.startPairing()
        harness.server.emit(try event(#"{"type":"pairingEnded","reason":"attempts"}"#))
        XCTAssertNil(access.pairing)
        XCTAssertEqual(access.pairingNotice,
                       String(localized: "That code was entered wrong too many times. Create a new one."))
        access.startPairing()
        XCTAssertNil(access.pairingNotice)
        XCTAssertNotEqual(access.pairing, nil)
        access.cancelPairing()
        XCTAssertNil(access.pairing)
        let cancel = try XCTUnwrap(harness.server.commands.last as? RemotePairingCommand)
        XCTAssertNil(cancel.code)

        access.remove(try XCTUnwrap(access.settings.devices.first))
        XCTAssertEqual(access.settings.devices, [])
        XCTAssertEqual((harness.server.commands.last as? RemoteRevoke)?.id, "device-1")
        XCTAssertEqual(RemoteAccessStore(root: root).load().devices, [])

        // The device signed itself out.
        harness.server.emit(try event(
            #"{"type":"paired","device":{"id":"device-2","tokenHash":"def","login":"me@example.com","name":"iPad"}}"#))
        XCTAssertEqual(access.settings.devices.map(\.name), ["iPad"])
        harness.server.emit(try event(#"{"type":"unpaired","id":"device-2"}"#))
        XCTAssertEqual(access.settings.devices, [])
    }

    func testCommandsGoToTheServerInTheShapeItReads() throws {
        let configure = try wire(RemoteConfigure(port: 31_000, origins: ["https://mac.tail1234.ts.net"],
                                                 hosts: ["mac.tail1234.ts.net"],
                                                 devices: [.init(id: "a", tokenHash: "hash", login: "me@example.com", name: "iPhone")],
                                                 appName: "tncode Dev", dev: true))
        XCTAssertEqual(configure["type"] as? String, "configure")
        XCTAssertEqual(configure["port"] as? Int, 31_000)
        XCTAssertEqual(configure["origins"] as? [String], ["https://mac.tail1234.ts.net"])
        XCTAssertEqual(configure["hosts"] as? [String], ["mac.tail1234.ts.net"])
        XCTAssertEqual((configure["devices"] as? [[String: String]])?.first,
                       ["id": "a", "tokenHash": "hash", "login": "me@example.com", "name": "iPhone"])
        XCTAssertEqual(configure["appName"] as? String, "tncode Dev")
        XCTAssertEqual(configure["dev"] as? Bool, true)
        // Absent, so the server keeps the devices it has.
        XCTAssertNil(try wire(RemoteConfigure(port: 1, origins: [], hosts: [], devices: nil, appName: "", dev: false))["devices"])

        let pairing = try wire(RemotePairingCommand(code: "12345678", expiresAt: 1_800_000_000_000))
        XCTAssertEqual(pairing["type"] as? String, "pairing")
        XCTAssertEqual(pairing["code"] as? String, "12345678")
        XCTAssertEqual(pairing["expiresAt"] as? Double, 1_800_000_000_000)
        XCTAssertEqual(try wire(RemoteRevoke(id: "a")) as? [String: String], ["type": "revoke", "id": "a"])

        let thread = UUID()
        var update = RemoteThreadUpdate(threadID: thread)
        update.from = 2
        update.messages = [try XCTUnwrap(RemoteMessage(.init(id: "m", role: .assistant, text: "Hi", isProgress: true)))]
        update.partialFrom = 5
        update.partial = " base"
        update.phase = "running"
        update.approval = .init(id: "request", title: "Allow bash?", directory: "/tmp/project", details: "ls")
        update.title = "Thread"
        update.project = "Project"
        update.monogram = "PT"
        update.workingSince = 1_800_000_000_000
        update.queued = [.init(id: thread, text: "Next")]
        update.model = .init(provider: "claude", name: "Fable 5.2", effort: "High")
        let sent = try wire(update)
        XCTAssertEqual(sent["type"] as? String, "thread")
        XCTAssertEqual(sent["threadID"] as? String, thread.uuidString)
        XCTAssertEqual(sent["from"] as? Int, 2)
        XCTAssertEqual(sent["partialFrom"] as? Int, 5)
        XCTAssertEqual(sent["partial"] as? String, " base")
        XCTAssertEqual(sent["phase"] as? String, "running")
        XCTAssertEqual(sent["approval"] as? [String: String],
                       ["id": "request", "title": "Allow bash?", "directory": "/tmp/project", "details": "ls"])
        XCTAssertEqual(sent["title"] as? String, "Thread")
        XCTAssertEqual(sent["project"] as? String, "Project")
        XCTAssertEqual(sent["monogram"] as? String, "PT")
        XCTAssertEqual(sent["workingSince"] as? Double, 1_800_000_000_000)
        XCTAssertEqual(sent["queued"] as? [[String: String]], [["id": thread.uuidString, "text": "Next"]])
        XCTAssertEqual(sent["model"] as? [String: String], ["provider": "claude", "name": "Fable 5.2", "effort": "High"])
        XCTAssertNil(sent["readOnly"])
        let message = try XCTUnwrap((sent["messages"] as? [[String: Any]])?.first)
        XCTAssertEqual(message["id"] as? String, "m")
        XCTAssertEqual(message["role"] as? String, "assistant")
        XCTAssertEqual(message["text"] as? String, "Hi")
        XCTAssertEqual(message["progress"] as? Bool, true)
        XCTAssertNil(sent["missing"])

        var pinnedRow = RemoteThread(id: thread, title: "Pinned", status: nil, updatedAt: nil, receded: nil, workingSince: nil,
                                     project: "Project", projectID: thread, monogram: "PT")
        pinnedRow.pinned = true
        pinnedRow.unsent = true
        pinnedRow.terminals = 1
        pinnedRow.subagents = 2
        pinnedRow.issues = .init(text: "+2", label: "2 linked issues")
        pinnedRow.provider = "claude"
        pinnedRow.canSnooze = true
        let list = try wire(RemoteThreadList(
            grouped: true, multiline: true, machine: RemoteMachine(SidebarEnvironment(label: "MacBook Pro", machine: .macStudio)),
            pinned: [pinnedRow], active: [],
            projects: [.init(id: thread, title: "Project", monogram: "PT", threads: [
                .init(id: thread, title: "Thread", status: "working", updatedAt: 1_800_000_000_000, receded: true,
                      workingSince: 1_800_000_000_500)
            ])], snoozed: [.init(id: thread, title: "Later", status: nil, updatedAt: nil, receded: nil, workingSince: nil,
                                 project: "Project", wakesAt: 1_800_000_100_000)], settled: []))
        XCTAssertEqual(list["type"] as? String, "threads")
        XCTAssertEqual(list["grouped"] as? Bool, true)
        XCTAssertEqual(list["multiline"] as? Bool, true)
        XCTAssertEqual(list["machine"] as? [String: String], ["kind": "macStudio", "label": "MacBook Pro"])
        XCTAssertEqual((list["active"] as? [Any])?.count, 0)
        let card = try XCTUnwrap((list["pinned"] as? [[String: Any]])?.first)
        XCTAssertEqual(card["pinned"] as? Bool, true)
        XCTAssertEqual(card["unsent"] as? Bool, true)
        XCTAssertEqual(card["terminals"] as? Int, 1)
        XCTAssertEqual(card["subagents"] as? Int, 2)
        XCTAssertEqual(card["issues"] as? [String: String], ["text": "+2", "label": "2 linked issues"])
        XCTAssertEqual(card["provider"] as? String, "claude")
        XCTAssertEqual(card["canSnooze"] as? Bool, true)
        XCTAssertEqual(card["monogram"] as? String, "PT")
        XCTAssertEqual(card["projectID"] as? String, thread.uuidString)
        XCTAssertNil(card["pullRequest"])
        let folder = try XCTUnwrap((list["projects"] as? [[String: Any]])?.first)
        XCTAssertEqual(folder["monogram"] as? String, "PT")
        let row = try XCTUnwrap((folder["threads"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["id"] as? String, thread.uuidString)
        XCTAssertEqual(row["status"] as? String, "working")
        XCTAssertEqual(row["updatedAt"] as? Double, 1_800_000_000_000)
        XCTAssertEqual(row["receded"] as? Bool, true)
        XCTAssertEqual(row["workingSince"] as? Double, 1_800_000_000_500)
        XCTAssertNil(row["project"])
        XCTAssertNil(row["pinned"])
        XCTAssertNil(row["canSnooze"])
        let snoozed = try XCTUnwrap((list["snoozed"] as? [[String: Any]])?.first)
        XCTAssertEqual(snoozed["project"] as? String, "Project")
        XCTAssertEqual(snoozed["wakesAt"] as? Double, 1_800_000_100_000)
        XCTAssertEqual((list["settled"] as? [Any])?.count, 0)

        // What a device asks for names its request, and the answer names it back.
        let id = thread.uuidString.lowercased()
        XCTAssertEqual(try event(#"{"type":"send","id":"r1","device":"d","threadID":"\#(id)","text":"Hi"}"#),
                       .send(id: "r1", threadID: thread, text: "Hi", attachments: []))
        let file = UUID().uuidString.lowercased()
        let files = #"[{"id":"\#(file)","name":"notes.txt"}]"#
        XCTAssertEqual(try event(#"{"type":"send","id":"r4","device":"d","threadID":"\#(id)","text":"","attachments":\#(files)}"#),
                       .send(id: "r4", threadID: thread, text: "", attachments: [RemoteUpload(id: file, name: "notes.txt")]))
        XCTAssertEqual(try event(#"{"type":"create","id":"r5","device":"d","projectID":"\#(id)","text":"Hi","attachments":\#(files)}"#),
                       .create(id: "r5", projectID: thread, text: "Hi", attachments: [RemoteUpload(id: file, name: "notes.txt")]))
        XCTAssertEqual(try event(#"{"type":"create","id":"r6","device":"d","projectID":null,"text":"Hi"}"#),
                       .create(id: "r6", projectID: nil, text: "Hi", attachments: []))
        XCTAssertEqual(try event(#"{"type":"refreshLimits","id":"r7","device":"d"}"#), .refreshLimits(id: "r7"))
        XCTAssertThrowsError(try event(#"{"type":"create","id":"r8","device":"d","projectID":"nowhere","text":"Hi"}"#))
        XCTAssertEqual(try event(#"{"type":"stop","id":"r2","device":"d","threadID":"\#(id)"}"#), .stop(id: "r2", threadID: thread))
        XCTAssertEqual(try event(#"{"type":"approval","id":"r3","device":"d","threadID":"\#(id)","approvalID":"a","approve":false}"#),
                       .approval(id: "r3", threadID: thread, approvalID: "a", approve: false))
        XCTAssertEqual(try event(#"{"type":"row","id":"r5","device":"d","threadID":"\#(id)","action":"settle"}"#),
                       .row(id: "r5", threadID: thread, action: .settle))
        XCTAssertEqual(try event(#"{"type":"row","id":"r6","device":"d","threadID":"\#(id)","action":"dismissWoke"}"#),
                       .row(id: "r6", threadID: thread, action: .dismissWoke))
        XCTAssertThrowsError(try event(#"{"type":"row","id":"r7","device":"d","threadID":"\#(id)","action":"archive"}"#))
        XCTAssertEqual(try event(#"{"type":"snoozeOptions","id":"r8","device":"d","threadID":"\#(id)"}"#),
                       .snoozeOptions(id: "r8", threadID: thread))
        XCTAssertEqual(try event(#"{"type":"snooze","id":"r9","device":"d","threadID":"\#(id)","preset":"one-hour"}"#),
                       .snooze(id: "r9", threadID: thread, preset: "one-hour"))
        var menu = RemoteResult(id: "r8", error: nil)
        menu.snoozes = [.init(id: "one-hour", label: "1 hour", detail: "6:00 PM")]
        XCTAssertEqual(try wire(menu)["snoozes"] as? [[String: String]], [["id": "one-hour", "label": "1 hour", "detail": "6:00 PM"]])
        XCTAssertEqual(try wire(RemoteResult(id: "r1", error: nil)) as? [String: String], ["type": "result", "id": "r1"])
        XCTAssertEqual(try wire(RemoteResult(id: "r2", error: "No")) as? [String: String], ["type": "result", "id": "r2", "error": "No"])

        XCTAssertEqual(try event(#"{"type":"clients","count":2}"#), .clients(2))
        XCTAssertEqual(try event(#"{"type":"watch","threadID":"\#(thread.uuidString.lowercased())"}"#), .watch(thread))
        XCTAssertEqual(try event(#"{"type":"unwatch","threadID":"\#(thread.uuidString)"}"#), .unwatch(thread))
        XCTAssertThrowsError(try event(#"{"type":"something"}"#))
    }

    // MARK: Threads

    func testMessagesKeepWhatAPageShows() throws {
        let plain = try XCTUnwrap(RemoteMessage(.init(id: "a", role: .user, text: "Hello")))
        XCTAssertEqual(plain.role, "user")
        XCTAssertNil(plain.progress)
        XCTAssertNil(plain.incomplete)
        XCTAssertNil(plain.attachments)
        let file = SentAttachment(id: UUID(), name: "notes.txt", mimeType: "text/plain", hasImage: nil)
        XCTAssertEqual(RemoteMessage(.init(id: "b", role: .user, text: "", attachments: [file]))?.attachments, ["notes.txt"])
        XCTAssertEqual(RemoteMessage(.init(id: "c", role: .assistant, text: "Cut", incompleteReply: .interrupted))?.incomplete,
                       "interrupted")
        XCTAssertNil(RemoteMessage(.init(id: "d", role: .assistant, text: "")))
        XCTAssertNil(RemoteMessage(.init(id: "e", role: .user, text: "/compact", idleCompaction: .onReturn)))
    }

    func testFeedSendsTheListWhileAPageIsOpenAndAThreadAsWhatChanged() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let sent = Sent()
        let feed = RemoteThreadFeed(model: model, schedulesFlushes: false) { sent.commands.append($0) }
        defer { feed.stop() }

        // No page is open: the list is not worked out.
        feed.modelChanged()
        feed.flush()
        XCTAssertTrue(sent.commands.isEmpty)
        feed.setListening(true)
        feed.flush()
        let list = try XCTUnwrap(sent.commands.last as? RemoteThreadList)
        XCTAssertEqual(sent.commands.count, 1)
        XCTAssertEqual(list.projects.map(\.title), ["Project"])
        XCTAssertEqual(list.projects.first?.id, fixture.projectID)
        XCTAssertEqual(Set(list.projects.first?.threads.map(\.id) ?? []), [fixture.parentID, fixture.childID])
        XCTAssertEqual(Set(list.projects.first?.threads.map(\.title) ?? []), ["Parent", "Read source"])
        XCTAssertEqual(list.projects.first?.threads.compactMap(\.status), [])
        XCTAssertEqual(list.projects.first?.monogram, "PT")
        XCTAssertEqual(list.snoozed, [])
        XCTAssertEqual(list.settled, [])
        feed.modelChanged()
        feed.flush()
        XCTAssertEqual(sent.commands.count, 1)

        feed.watch(fixture.childID)
        var update = try XCTUnwrap(sent.commands.last as? RemoteThreadUpdate)
        XCTAssertEqual(update.threadID, fixture.childID)
        XCTAssertEqual(update.from, 0)
        XCTAssertEqual(update.messages.map(\.text), ["Read the file", "It says base."])
        XCTAssertEqual(update.messages.map(\.role), ["user", "assistant"])
        XCTAssertEqual(update.phase, "ready")
        XCTAssertEqual(update.partial, "")
        XCTAssertNil(update.missing)
        XCTAssertEqual(update.title, "Read source")
        XCTAssertEqual(update.project, "Project")
        XCTAssertEqual(update.monogram, "PT")
        XCTAssertEqual(update.model?.provider, "openai")
        XCTAssertEqual(update.model?.name, "test-child")
        XCTAssertNil(update.workingSince)
        XCTAssertNil(update.queued)
        XCTAssertNil(update.readOnly)
        XCTAssertNil(model.remoteOpenThread)

        // A turn in the background, started from the Mac.
        model.loadThreadPanel(fixture.childID)
        model.editThreadPanelDraft("Check again", in: fixture.childID)
        model.sendThreadPanel(fixture.childID)
        sent.commands.removeAll()
        try await until {
            feed.flush()
            return (sent.commands.last as? RemoteThreadUpdate)?.phase == "connecting"
        }
        // The transcript stays while the agent opens, so none of it is sent again.
        XCTAssertEqual(sent.commands.compactMap { ($0 as? RemoteThreadUpdate)?.from }, [2])
        XCTAssertEqual((sent.commands.last as? RemoteThreadUpdate)?.messages, [])
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.history = try XCTUnwrap(model.threadPanelSession(fixture.childID)).messages
        XCTAssertEqual(worker.history.count, 2)
        worker.emit(.ready(worker.history))
        let prompt = try XCTUnwrap(worker.prompts.last)
        worker.emit(.partial("Still"))
        sent.commands.removeAll()
        try await until {
            feed.flush()
            return (sent.commands.last as? RemoteThreadUpdate)?.partial == "Still"
        }
        update = try XCTUnwrap(sent.commands.last as? RemoteThreadUpdate)
        XCTAssertEqual(update.phase, "running")
        XCTAssertEqual(update.partialFrom, 0)
        XCTAssertGreaterThanOrEqual(update.from, 2)

        // Only the reply's new end travels.
        worker.emit(.partial("Still base"))
        sent.commands.removeAll()
        try await until {
            feed.flush()
            return !sent.commands.isEmpty
        }
        update = try XCTUnwrap(sent.commands.last as? RemoteThreadUpdate)
        XCTAssertEqual(update.partialFrom, 5)
        XCTAssertEqual(update.partial, " base")
        XCTAssertEqual(update.messages, [])

        let approval = ToolApproval(requestID: "approval", threadID: fixture.childID, turnID: prompt.turnID,
                                    tool: "bash", details: "ls")
        worker.emit(.toolApproval(approval))
        sent.commands.removeAll()
        try await until {
            feed.flush()
            return (sent.commands.last as? RemoteThreadUpdate)?.approval != nil
        }
        update = try XCTUnwrap(sent.commands.last as? RemoteThreadUpdate)
        XCTAssertEqual(update.approval?.id, "approval")
        XCTAssertEqual(update.approval?.title, approval.heading)
        XCTAssertEqual(update.approval?.details, "ls")
        XCTAssertEqual(update.approval?.directory.hasSuffix("/project"), true)
        XCTAssertNotNil(update.workingSince)
        XCTAssertEqual(update.partial, "")
        XCTAssertEqual(update.partialFrom, 10)
        model.respondThreadPanel(approval, decision: .approve)

        worker.finish(prompt, reply: "Still base.")
        sent.commands.removeAll()
        try await until {
            feed.flush()
            return (sent.commands.last as? RemoteThreadUpdate)?.phase == "ready"
        }
        update = try XCTUnwrap(sent.commands.last as? RemoteThreadUpdate)
        XCTAssertEqual(update.messages.last?.text, "Still base.")
        XCTAssertEqual(update.from, 2)
        XCTAssertEqual(update.messages.map(\.text), ["Check again", "Still base."])
        XCTAssertEqual(update.partial, "")
        XCTAssertEqual(update.partialFrom, 0)
        XCTAssertNil(update.approval)

        // Nothing new is not sent again.
        sent.commands.removeAll()
        feed.modelChanged()
        feed.flush()
        XCTAssertTrue(sent.commands.isEmpty)

        // The server lost its copy and asks again: the whole thread.
        feed.watch(fixture.childID)
        update = try XCTUnwrap(sent.commands.last as? RemoteThreadUpdate)
        XCTAssertEqual(update.from, 0)
        XCTAssertEqual(update.messages.count, 4)

        let gone = UUID()
        feed.watch(gone)
        update = try XCTUnwrap(sent.commands.last as? RemoteThreadUpdate)
        XCTAssertEqual(update.threadID, gone)
        XCTAssertEqual(update.missing, true)
        XCTAssertEqual(update.messages, [])
        feed.unwatch(gone)
        feed.unwatch(fixture.childID)
    }

    func testFeedFollowsTheReplyInTheThreadTheMainViewShows() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        model.selectConversation(fixture.childID, in: fixture.projectID)
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))
        let sent = Sent()
        let feed = RemoteThreadFeed(model: model, schedulesFlushes: false) { sent.commands.append($0) }
        defer { feed.stop() }

        feed.watch(fixture.childID)
        XCTAssertEqual(model.remoteOpenThread, fixture.childID)
        model.draft = "Keep going"
        model.send()
        let prompt = try XCTUnwrap(worker.prompts.last)
        try await until {
            feed.flush()
            return (sent.commands.last as? RemoteThreadUpdate)?.phase == "running"
        }

        worker.emit(.partial("Going"))
        try await until {
            feed.flush()
            return (sent.commands.last as? RemoteThreadUpdate)?.partial == "Going"
        }
        worker.emit(.partial("Going on"))
        try await until {
            feed.flush()
            return (sent.commands.last as? RemoteThreadUpdate)?.partial == " on"
        }
        XCTAssertEqual((sent.commands.last as? RemoteThreadUpdate)?.partialFrom, 5)

        worker.finish(prompt, reply: "Done.")
        try await until {
            feed.flush()
            return (sent.commands.last as? RemoteThreadUpdate)?.messages.last?.text == "Done."
        }
        XCTAssertEqual((sent.commands.last as? RemoteThreadUpdate)?.phase, "ready")

        feed.unwatch(fixture.childID)
        XCTAssertNil(model.remoteOpenThread)
    }

    func testOpenPagesGetTheListAndTheThreadTheyShow() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let harness = Harness(root: root, model: model)
        try await harness.turnOn()
        let server = harness.server

        server.emit(try event(#"{"type":"clients","count":1}"#))
        XCTAssertEqual(harness.access.openPages, 1)
        try await until { server.commands.contains { $0 is RemoteThreadList } }
        server.emit(try event(#"{"type":"watch","threadID":"\#(fixture.childID.uuidString)"}"#))
        let update = try XCTUnwrap(server.commands.last as? RemoteThreadUpdate)
        XCTAssertEqual(update.threadID, fixture.childID)
        XCTAssertEqual(update.messages.count, 2)

        server.emit(try event(#"{"type":"unwatch","threadID":"\#(fixture.childID.uuidString)"}"#))
        server.emit(try event(#"{"type":"clients","count":0}"#))
        XCTAssertEqual(harness.access.openPages, 0)
        harness.access.setEnabled(false)
        XCTAssertEqual(harness.access.openPages, 0)
    }

    // MARK: A device's requests

    func testADeviceSendsToABackgroundThreadAndItsNextMessageWaitsForTheTurn() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let saved = [ChatMessage(id: "user", role: .user, text: "Read the file"),
                     ChatMessage(id: "reply", role: .assistant, text: "It says base.")]
        XCTAssertNotNil(model.watchRemoteThread(fixture.childID))
        let opened = fixture.workers.count

        XCTAssertNil(model.sendRemoteMessage("  Check again \n", to: fixture.childID))
        XCTAssertEqual(fixture.workers.count, opened + 1)
        let worker = try XCTUnwrap(fixture.workers.last)
        // Until the agent has opened, the message waits where the Mac shows it waiting.
        XCTAssertEqual(model.remoteQueuedMessages(fixture.childID).map(\.text), ["Check again"])
        worker.history = saved
        worker.emit(.ready(saved))
        let prompt = try XCTUnwrap(worker.prompts.last)
        XCTAssertEqual(prompt.text, "Check again")
        XCTAssertNotNil(prompt.queuedID)
        XCTAssertEqual(model.remoteQueuedMessages(fixture.childID).map(\.text), [])
        XCTAssertNotNil(model.workingSince(fixture.childID))

        // While the turn runs, the next message waits in the thread's queue.
        XCTAssertNil(model.sendRemoteMessage("And the tests", to: fixture.childID))
        XCTAssertEqual(model.remoteQueuedMessages(fixture.childID).map(\.text), ["And the tests"])
        XCTAssertEqual(worker.prompts.count, 1)

        // It goes out by itself once the turn ends.
        worker.finish(prompt, reply: "Still base.")
        try await until { fixture.workers.last !== worker }
        let next = try XCTUnwrap(fixture.workers.last)
        next.history = worker.history
        next.emit(.ready(next.history))
        XCTAssertEqual(next.prompts.last?.text, "And the tests")
        XCTAssertEqual(model.remoteQueuedMessages(fixture.childID).map(\.text), [])
        next.finish(try XCTUnwrap(next.prompts.last), reply: "Tests pass.")
        try await until { model.workingSince(fixture.childID) == nil }
        XCTAssertNil(try fixture.saved().activeProject?.conversations.first { $0.id == fixture.childID }?.queuedMessages)

        XCTAssertNotNil(model.sendRemoteMessage("   ", to: fixture.childID))
        XCTAssertNotNil(model.sendRemoteMessage("Anyone?", to: UUID()))
    }

    func testADeviceSendsToTheThreadTheMainViewShowsWithoutTouchingWhatIsTypedThere() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        model.connect()
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))
        model.draft = "Half a thought"

        XCTAssertNil(model.sendRemoteMessage("From the phone", to: fixture.parentID))
        let prompt = try XCTUnwrap(worker.prompts.last)
        XCTAssertEqual(prompt.text, "From the phone")
        XCTAssertEqual(model.draft, "Half a thought")
        XCTAssertEqual(model.phase, .running)

        // The next one waits for the turn, in the queue the Mac shows.
        XCTAssertNil(model.sendRemoteMessage("One more", to: fixture.parentID))
        XCTAssertEqual(model.queuedMessages.map(\.text), ["One more"])
        XCTAssertEqual(model.remoteQueuedMessages(fixture.parentID).map(\.text), ["One more"])
        XCTAssertEqual(worker.prompts.count, 1)
        worker.finish(prompt, reply: "Heard.")
        try await until { worker.prompts.count == 2 }
        XCTAssertEqual(worker.prompts.last?.text, "One more")
        XCTAssertEqual(model.draft, "Half a thought")
    }

    func testADeviceStopsATurnAndAnswersItsApproval() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        XCTAssertNotNil(model.stopRemoteThread(fixture.childID), "Nothing runs yet.")
        XCTAssertNotNil(model.answerRemoteApproval("approval", in: fixture.childID, decision: .approve))

        XCTAssertNil(model.sendRemoteMessage("List the files", to: fixture.childID))
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))
        let prompt = try XCTUnwrap(worker.prompts.last)
        let approval = ToolApproval(requestID: "approval", threadID: fixture.childID, turnID: prompt.turnID,
                                    tool: "bash", details: "ls")
        worker.emit(.toolApproval(approval))
        XCTAssertEqual(model.sidebarTurnStatus(of: fixture.childID), .pendingApproval)

        // Only the request on screen can be answered.
        XCTAssertNotNil(model.answerRemoteApproval("another", in: fixture.childID, decision: .approve))
        XCTAssertEqual(model.sidebarTurnStatus(of: fixture.childID), .pendingApproval)
        XCTAssertNil(model.answerRemoteApproval("approval", in: fixture.childID, decision: .decline))
        XCTAssertEqual(model.sidebarTurnStatus(of: fixture.childID), .working)
        XCTAssertNotNil(model.answerRemoteApproval("approval", in: fixture.childID, decision: .approve), "Answered once.")

        XCTAssertNil(model.stopRemoteThread(fixture.childID))
        XCTAssertEqual(worker.cancels.map(\.turnID), [prompt.turnID])
    }

    func testTheServersRequestsReachTheModelAndGetAnAnswer() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let harness = Harness(root: root, model: model)
        try await harness.turnOn()
        let server = harness.server
        let child = fixture.childID.uuidString
        func result(_ id: String) -> RemoteResult? { server.commands.compactMap { $0 as? RemoteResult }.last { $0.id == id } }

        server.emit(try event(#"{"type":"stop","id":"r1","device":"d","threadID":"\#(child)"}"#))
        XCTAssertNotNil(result("r1")?.error, "Nothing runs: the device hears why.")

        server.emit(try event(#"{"type":"send","id":"r2","device":"d","threadID":"\#(child)","text":"Check again"}"#))
        XCTAssertNil(try XCTUnwrap(result("r2")).error)
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))
        XCTAssertEqual(worker.prompts.last?.text, "Check again")

        let prompt = try XCTUnwrap(worker.prompts.last)
        worker.emit(.toolApproval(ToolApproval(requestID: "approval", threadID: fixture.childID, turnID: prompt.turnID,
                                               tool: "bash", details: "ls")))
        server.emit(try event(#"{"type":"approval","id":"r3","device":"d","threadID":"\#(child)","approvalID":"approval","approve":true}"#))
        XCTAssertNil(try XCTUnwrap(result("r3")).error)
        XCTAssertEqual(model.sidebarTurnStatus(of: fixture.childID), .working)

        server.emit(try event(#"{"type":"stop","id":"r4","device":"d","threadID":"\#(child)"}"#))
        XCTAssertNil(try XCTUnwrap(result("r4")).error)
        XCTAssertEqual(worker.cancels.count, 1)
        harness.access.setEnabled(false)
    }

    func testADeviceReceivesImagesReferencedByTheWatchedThread() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let harness = Harness(root: root, model: model)
        try await harness.turnOn()
        defer { harness.access.setEnabled(false) }

        let project = try XCTUnwrap(model.panelThread(fixture.childID)?.project)
        let checkout = URL(fileURLWithPath: project.path)
        let image = checkout.appendingPathComponent("a photo.png")
        let outside = fixture.root.appendingPathComponent("outside.png")
        let alias = checkout.appendingPathComponent("alias.png")
        let png = try makeAttachmentImage(width: 640, height: 320, type: .png)
        try png.write(to: image)
        try png.write(to: outside)
        try png.write(to: checkout.appendingPathComponent("example.png"))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)

        let server = harness.server
        let device = UUID().uuidString
        server.emit(.paired(.init(id: device, tokenHash: "hash", login: "me@example.com", name: "Phone")))
        let uploads = URL(fileURLWithPath: try XCTUnwrap(server.configures.last?.uploads))
        let folder = try XCTUnwrap(model.historyDirectory(project: fixture.projectID, thread: fixture.childID))
        let photo = SentAttachment(id: UUID(), name: "photo.png", mimeType: "image/png", hasImage: true)
        let note = SentAttachment(id: UUID(), name: "note.txt", mimeType: "text/plain", hasImage: nil)
        let absolute = try XCTUnwrap(image.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed))
        let markdown = """
        | Image |
        | --- |
        | [Relative](./a%20photo.png?key=value#fragment) |
        | ![Absolute](\(absolute)) |
        | ![File URL](\(image.absoluteString)) |
        | ![Outside](\(outside.absoluteString)) |
        | ![Symlink](./alias.png) |

        ```md
        ![Example](./example.png)
        ```
        """
        TranscriptSnapshot.save([.init(id: "user", role: .user, text: "![Example](./example.png)",
                                       attachments: [note, photo]),
                                 .init(id: "answer", role: .assistant, text: markdown)],
                                threadID: fixture.childID, in: folder)
        let record: [String: Any] = ["id": "user", "role": "user", "text": "Photo", "attachments": [
            ["id": photo.id.uuidString, "name": photo.name, "mimeType": photo.mimeType, "imageData": png.base64EncodedString()],
        ]]
        var history = try JSONSerialization.data(withJSONObject: record)
        history.append(0x0A)
        try history.write(to: folder.appendingPathComponent("messages.ndjson"))

        func request(_ source: [String: String], messageID: String = "answer", size: String = "thumb",
                     reserve: Bool = true) async throws -> (RemoteResult, Data?) {
            let id = UUID().uuidString.lowercased()
            let file = uploads.appendingPathComponent("image-\(id).png")
            if reserve { try Data().write(to: file) }
            let fields = ["id": id, "type": "image", "device": device, "threadID": fixture.childID.uuidString,
                          "messageID": messageID, "size": size].merging(source) { _, value in value }
            let bytes = try JSONSerialization.data(withJSONObject: fields)
            server.emit(try JSONDecoder().decode(RemoteServerEvent.self, from: bytes))
            var reply: RemoteResult?
            try await until {
                reply = server.commands.compactMap { $0 as? RemoteResult }.last { $0.id == id }
                return reply != nil
            }
            return (try XCTUnwrap(reply), try? Data(contentsOf: file))
        }

        var (reply, bytes) = try await request(["path": "./a photo.png"])
        XCTAssertNotNil(reply.error)
        XCTAssertEqual(bytes, Data())

        server.emit(.watch(fixture.childID))
        let transcript = try XCTUnwrap(server.commands.compactMap { $0 as? RemoteThreadUpdate }.last)
        XCTAssertEqual(transcript.messages.first?.attachments, [note.name, photo.name])
        XCTAssertEqual(transcript.messages.first?.imageAttachments, [.init(index: 1, id: photo.id)])

        for path in ["./a photo.png", image.path] {
            (reply, bytes) = try await request(["path": path])
            XCTAssertNil(reply.error, path)
            let bitmap = try WorkspaceMediaFormat.image.imageBitmap(XCTUnwrap(bytes), maximumEdge: 4096)
            XCTAssertEqual(bitmap.width, 480)
            XCTAssertEqual(bitmap.height, 240)
        }
        (reply, bytes) = try await request(["attachmentID": photo.id.uuidString], messageID: "user", size: "full")
        XCTAssertNil(reply.error)
        let bitmap = try WorkspaceMediaFormat.image.imageBitmap(XCTUnwrap(bytes), maximumEdge: 4096)
        XCTAssertEqual(bitmap.width, 640)
        XCTAssertEqual(bitmap.height, 320)

        for path in ["a photo.png", outside.path, "./alias.png", "./example.png"] {
            (reply, bytes) = try await request(["path": path])
            XCTAssertNotNil(reply.error, path)
            XCTAssertEqual(bytes, Data())
        }
        (reply, bytes) = try await request(["path": "./example.png"], messageID: "user")
        XCTAssertNotNil(reply.error)
        XCTAssertEqual(bytes, Data())
        (reply, bytes) = try await request(["attachmentID": note.id.uuidString], messageID: "user")
        XCTAssertNotNil(reply.error)
        XCTAssertEqual(bytes, Data())
        (reply, bytes) = try await request(["path": image.path], reserve: false)
        XCTAssertNotNil(reply.error)
        XCTAssertNil(bytes)

        try model.archiveConversation(fixture.childID, in: fixture.projectID, archived: true)
        (reply, bytes) = try await request(["path": image.path])
        XCTAssertNotNil(reply.error)
        XCTAssertEqual(bytes, Data())
    }

    func testADeviceReceivesHTMLPreviewsFromTheWatchedThread() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let harness = Harness(root: root, model: model)
        try await harness.turnOn()
        defer { harness.access.setEnabled(false) }

        let checkout = URL(fileURLWithPath: try XCTUnwrap(model.panelThread(fixture.childID)?.project.path))
        let history = try XCTUnwrap(model.historyDirectory(project: fixture.projectID, thread: fixture.childID))
        let widget = ChatWidget(id: UUID(), title: "Status")
        let folder = history.appendingPathComponent(ChatWidget.folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let widgetHTML = "<button>状態</button>\n<script>document.title = 'Status'</script>"
        try Data(widgetHTML.utf8).write(to: folder.appendingPathComponent("\(widget.id.uuidString).html"))
        let legacyHTML = "<section>作業</section>"
        try Data(legacyHTML.utf8).write(to: checkout.appendingPathComponent("report.html"))
        let outside = fixture.root.appendingPathComponent("outside.html")
        try Data(legacyHTML.utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: checkout.appendingPathComponent("alias.html"), withDestinationURL: outside)

        func directive(_ path: String, _ title: String) -> String {
            #"visualize{"path":"\#(path)","title":"\#(title)"}"#
        }
        let markdown = ["Results", "", directive("report.html", "Flow"), "", "```md", directive("report.html", "Example"), "```", "",
                        directive("../outside.html", "Outside"), "", directive("alias.html", "Alias")].joined(separator: "\r\n")
        TranscriptSnapshot.save([
            .init(id: "user", role: .user, text: directive("report.html", "User example")),
            .init(id: "widget", role: .assistant, text: widget.title, widget: widget),
            .init(id: "answer", role: .assistant, text: markdown),
            .init(id: "missing", role: .assistant, text: "Missing", widget: .init(id: UUID(), title: "Missing")),
        ], threadID: fixture.childID, in: history)

        let server = harness.server
        let device = UUID().uuidString
        server.emit(.paired(.init(id: device, tokenHash: "hash", login: "me@example.com", name: "Phone")))
        let uploads = URL(fileURLWithPath: try XCTUnwrap(server.configures.last?.uploads))
        func request(_ kind: String, messageID: String, line: Int? = nil, deviceID: String? = nil,
                     reserve: Bool = true) async throws -> (RemoteResult, Data?) {
            let id = UUID().uuidString.lowercased()
            let file = uploads.appendingPathComponent("preview-\(id).html")
            if reserve { try Data().write(to: file) }
            var fields: [String: Any] = ["id": id, "type": "preview", "device": deviceID ?? device,
                                         "threadID": fixture.childID.uuidString, "messageID": messageID, "kind": kind]
            fields["line"] = line
            let data = try JSONSerialization.data(withJSONObject: fields)
            server.emit(try JSONDecoder().decode(RemoteServerEvent.self, from: data))
            var reply: RemoteResult?
            try await until {
                reply = server.commands.compactMap { $0 as? RemoteResult }.last { $0.id == id }
                return reply != nil
            }
            return (try XCTUnwrap(reply), try? Data(contentsOf: file))
        }

        var (result, bytes) = try await request("widget", messageID: "widget")
        XCTAssertEqual(result.error, "preview")
        XCTAssertEqual(bytes, Data())

        server.emit(.watch(fixture.childID))
        let transcript = try XCTUnwrap(server.commands.compactMap { $0 as? RemoteThreadUpdate }.last)
        XCTAssertNil(transcript.messages.first?.visualizations)
        XCTAssertEqual(transcript.messages[1].widget, true)
        XCTAssertEqual(transcript.messages[1].text, widget.title)
        XCTAssertEqual(transcript.messages[2].visualizations, [
            .init(line: 2, title: "Flow"), .init(line: 8, title: "Outside"), .init(line: 10, title: "Alias"),
        ])
        XCTAssertNil(transcript.messages[2].widget)

        (result, bytes) = try await request("widget", messageID: "widget")
        XCTAssertNil(result.error)
        XCTAssertEqual(bytes, Data(widgetHTML.utf8))
        (result, bytes) = try await request("visualization", messageID: "answer", line: 2)
        XCTAssertNil(result.error)
        XCTAssertEqual(bytes, Data(legacyHTML.utf8))

        for line in [0, 5, 8, 10, 99] {
            (result, bytes) = try await request("visualization", messageID: "answer", line: line)
            XCTAssertEqual(result.error, "preview", "Line \(line)")
            XCTAssertEqual(bytes, Data())
        }
        (result, bytes) = try await request("visualization", messageID: "user", line: 0)
        XCTAssertEqual(result.error, "preview")
        XCTAssertEqual(bytes, Data())
        (result, bytes) = try await request("widget", messageID: "missing")
        XCTAssertEqual(result.error, "preview")
        XCTAssertEqual(bytes, Data())
        (result, bytes) = try await request("widget", messageID: "widget", deviceID: "unpaired")
        XCTAssertEqual(result.error, "preview")
        XCTAssertEqual(bytes, Data())
        (result, bytes) = try await request("widget", messageID: "widget", reserve: false)
        XCTAssertEqual(result.error, "preview")
        XCTAssertNil(bytes)

        try model.archiveConversation(fixture.childID, in: fixture.projectID, archived: true)
        (result, bytes) = try await request("widget", messageID: "widget")
        XCTAssertEqual(result.error, "preview")
        XCTAssertEqual(bytes, Data())
    }

    func testADeviceStartsAThreadWithItsFirstMessageWhileTheMacKeepsItsOwn() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let opened = fixture.workers.count

        let threadID = try await model.startRemoteThread("  Fix the build\nand the tests ", in: fixture.projectID).get()
        // The Mac still shows the thread it showed.
        XCTAssertEqual(model.conversation?.id, fixture.parentID)
        var saved = try XCTUnwrap(fixture.saved().projects.first { $0.id == fixture.projectID }?.conversations.first { $0.id == threadID })
        XCTAssertEqual(saved.isDraft, false)
        XCTAssertEqual(saved.title, "Fix the build")
        XCTAssertEqual(saved.workingLocation, .project)
        XCTAssertNotNil(saved.lastActiveAt)
        XCTAssertTrue(model.remoteThreadList.projects.first?.threads.contains { $0.id == threadID && $0.title == "Fix the build" } == true)

        // Its message goes out in the background, as a scheduled task's does, on the model a new thread starts on.
        XCTAssertEqual(fixture.workers.count, opened + 1)
        let worker = try XCTUnwrap(fixture.workers.last)
        XCTAssertEqual(model.remoteQueuedMessages(threadID).map(\.text), ["Fix the build\nand the tests"])
        worker.emit(.ready([]))
        let prompt = try XCTUnwrap(worker.prompts.last)
        XCTAssertEqual(prompt.text, "Fix the build\nand the tests")
        XCTAssertNotNil(model.workingSince(threadID))
        worker.finish(prompt, reply: "Fixed.")
        try await until { model.workingSince(threadID) == nil }
        saved = try XCTUnwrap(fixture.saved().projects.first { $0.id == fixture.projectID }?.conversations.first { $0.id == threadID })
        XCTAssertNil(saved.queuedMessages)

        // Without a project it gets a folder of its own, as on the Mac.
        let loose = try await model.startRemoteThread("A quick question", in: nil).get()
        let scratch = try XCTUnwrap(fixture.saved().projects.first { $0.conversations.contains { $0.id == loose } })
        XCTAssertTrue(scratch.isScratch)
        XCTAssertTrue(FileManager.default.fileExists(atPath: scratch.path))
        XCTAssertEqual(model.project?.id, fixture.projectID)
        XCTAssertEqual(fixture.workers.count, opened + 2)
        XCTAssertEqual(model.remoteThreadList.projects.first { $0.scratch == true }?.threads.map(\.id), [loose])

        // What cannot start leaves nothing behind.
        let projects = try fixture.saved().projects.count
        guard case .failure = await model.startRemoteThread("   ", in: fixture.projectID) else { return XCTFail("Nothing was typed.") }
        guard case .failure = await model.startRemoteThread("Hello", in: UUID()) else { return XCTFail("No such project.") }
        guard case .failure = await model.startRemoteThread("Hello", in: scratch.id) else { return XCTFail("Not a project.") }
        XCTAssertEqual(try fixture.saved().projects.count, projects)
        XCTAssertEqual(fixture.workers.count, opened + 2)
    }

    func testAThreadStartedInAProjectOfWorktreesGetsItsWorktreeFirst() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let checkout = fixture.root.appendingPathComponent("project", isDirectory: true)
        let git = GitWorkspace(path: checkout.path)
        _ = try await git.run(["init", "-qb", "main"])
        try "base\n".write(to: checkout.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await git.run(["add", "README.md"])
        _ = try await git.run(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "commit", "-qm", "Base"])
        var state = try fixture.saved()
        state.defaultThreadEnvMode = .worktree
        state.newWorktreesStartFromRemote = false
        state.worktreesDirectory = fixture.root.appendingPathComponent("worktrees").path
        try WorkspaceStore(root: fixture.root).save(state)
        let model = fixture.open()
        // The device is told where New thread starts here, among the places the Mac's Workspace menu offers.
        let offered = try await model.remoteWorkspacePicker(in: fixture.projectID).get()
        XCTAssertEqual(offered.choices.map(\.id), [.local, .worktree])
        XCTAssertEqual(offered.selected, .worktree)

        let threadID = try await model.startRemoteThread("Try it apart", in: fixture.projectID).get()
        let saved = try XCTUnwrap(fixture.saved().projects.first?.conversations.first { $0.id == threadID })
        guard case let .worktree(path, base) = saved.workingLocation else { return XCTFail("Started in \(saved.workingLocation).") }
        XCTAssertNotEqual(URL(fileURLWithPath: path).resolvingSymlinksInPath().path, checkout.resolvingSymlinksInPath().path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: URL(fileURLWithPath: path).appendingPathComponent("README.md").path))
        XCTAssertEqual(base, "refs/heads/main")
        // The agent opens in the worktree, never in the project's own folder.
        let worker = try XCTUnwrap(fixture.workers.last)
        XCTAssertEqual(worker.open?.cwd, path)

        // A thread that cannot be saved leaves no worktree and no branch behind: here the workspace's folder
        // stops taking writes while Git works.
        let worktrees = { try FileManager.default.contentsOfDirectory(atPath: fixture.root.appendingPathComponent("worktrees").path) }
        let branches = { try await git.branchRefs().map(\.id).sorted() }
        let kept = try (worktrees(), await branches())
        let index = fixture.root.appending(path: WorkspaceStore.indexName)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.root.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: index.path)
        let refused = await model.startRemoteThread("Try it apart again", in: fixture.projectID)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.root.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: index.path)
        guard case .failure = refused else { return XCTFail("The workspace could not be saved.") }
        XCTAssertEqual(try worktrees(), kept.0)
        let after = try await branches()
        XCTAssertEqual(after, kept.1)
        XCTAssertEqual(try fixture.saved().projects.first?.conversations.count, 3)
    }

    func testAThreadStartedFromADeviceRunsOnTheModelItWasShown() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        var state = try fixture.saved()
        // The model last picked in a composer is what a new draft starts on, ahead of the workspace's own.
        state.lastPickedModel = ModelSettings(provider: .openai, model: "test-picked")
        try WorkspaceStore(root: fixture.root).save(state)
        let model = fixture.open()
        XCTAssertEqual(model.remoteThreadList.projects.first?.model?.name, "test-picked")

        let threadID = try await model.startRemoteThread("Which model is this?", in: fixture.projectID).get()
        let saved = try XCTUnwrap(fixture.saved().projects.first?.conversations.first { $0.id == threadID })
        XCTAssertEqual(saved.modelSelection?.model, "test-picked")
        XCTAssertEqual(try XCTUnwrap(fixture.workers.last).open?.config?.model, "test-picked")

        // Started on the workspace's own model, it keeps following that, as a thread made on the Mac does.
        let plain = try ThreadPanelTests.Fixture(status: .completed)
        defer { plain.close() }
        let following = try await plain.open().startRemoteThread("And this?", in: plain.projectID).get()
        XCTAssertNil(try plain.saved().projects.first?.conversations.first { $0.id == following }?.modelSelection)
        XCTAssertEqual(try XCTUnwrap(plain.workers.last).open?.config?.model, "test-parent")
    }

    func testADevicesFilesAreReadAsTheComposerAttachesThem() async throws {
        let folder = root.appendingPathComponent("uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let notes = UUID(), picture = UUID(), binary = UUID()
        try Data("remember this\n".utf8).write(to: folder.appendingPathComponent(notes.uuidString.lowercased()))
        let image = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        let png = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent(picture.uuidString.lowercased()))
        try Data([0, 1, 2, 3]).write(to: folder.appendingPathComponent(binary.uuidString.lowercased()))

        let read = try await RemoteUpload.attachments(
            [.init(id: notes.uuidString.lowercased(), name: "../../notes.txt"), .init(id: picture.uuidString, name: "shot.png")],
            in: folder).get()
        XCTAssertEqual(read.map(\.name), ["notes.txt", "shot.png"])
        XCTAssertEqual(read.first?.payload?.text, "remember this\n")
        XCTAssertEqual(read.last?.payload?.mimeType, "image/png")

        // The Mac says why a file cannot be attached, by its own name; a name the server did not make up is not looked for.
        guard case .failure(let refused) = await RemoteUpload.attachments([.init(id: binary.uuidString, name: "data.bin")], in: folder) else {
            return XCTFail("Not text.")
        }
        XCTAssertTrue(refused.message.hasPrefix("data.bin: "))
        guard case .failure = await RemoteUpload.attachments([.init(id: "../" + notes.uuidString, name: "x")], in: folder) else {
            return XCTFail("Not a name the server makes.")
        }
        guard case .failure = await RemoteUpload.attachments([.init(id: UUID().uuidString, name: "gone.txt")], in: folder) else {
            return XCTFail("No such file.")
        }
        guard case .failure = await RemoteUpload.attachments([.init(id: notes.uuidString, name: "notes.txt")], in: nil) else {
            return XCTFail("No folder.")
        }
        let none = try await RemoteUpload.attachments([], in: nil).get()
        XCTAssertEqual(none, [])
        XCTAssertEqual(RemoteUpload.displayName("C:\\photos\\cat.png"), "cat.png")
        XCTAssertEqual(RemoteUpload.displayName(" \n "), "Attachment")
        XCTAssertEqual(RemoteUpload.displayName(String(repeating: "a", count: 300)).count, 120)
    }

    func testADevicesMessageCarriesItsFilesToTheThread() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let notes = ComposerAttachment(name: "notes.txt", payload: try ComposerAttachment.payload(for: Data("remember this".utf8)))

        // The files alone make a message.
        XCTAssertNil(model.sendRemoteMessage("", attachments: [notes], to: fixture.childID))
        XCTAssertEqual(model.remoteQueuedMessages(fixture.childID).map { $0.attachments?.map(\.name) }, [["notes.txt"]])
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))
        XCTAssertEqual(worker.prompts.last?.attachments?.map(\.name), ["notes.txt"])

        // More than a message holds, or a file that holds the account's key, is refused before anything is queued.
        let large = ComposerAttachment(name: "big.png", payload: .init(mimeType: "image/png", data: Data(count: ComposerAttachment.maxTotalBytes)))
        XCTAssertNotNil(model.sendRemoteMessage("Too much", attachments: [large, notes], to: fixture.parentID))
        let secret = ComposerAttachment(name: "env.txt", payload: try ComposerAttachment.payload(for: Data("KEY=fixture-key".utf8)))
        XCTAssertNotNil(model.sendRemoteMessage("My key", attachments: [secret], to: fixture.parentID))
        XCTAssertNil(try fixture.saved().activeProject?.conversations.first { $0.id == fixture.parentID }?.queuedMessages)

        let threadID = try await model.startRemoteThread("", attachments: [notes], in: fixture.projectID).get()
        XCTAssertEqual(model.remoteQueuedMessages(threadID).first?.attachments?.map(\.name), ["notes.txt"])
    }

    func testTheListTellsADeviceWhereANewThreadStartsAndWhichProjectsMakeAGroup() throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        var state = try fixture.saved()
        let groupID = UUID()
        state.projectGroups = [ProjectGroup(id: groupID, name: "Work", projectIDs: [fixture.projectID, UUID()]),
                               ProjectGroup(id: UUID(), name: "Empty", projectIDs: [UUID()])]
        state.projects[0].conversations[1].shelf = .settled
        try WorkspaceStore(root: fixture.root).save(state)
        let model = fixture.open()

        let list = model.remoteThreadList
        let project = try XCTUnwrap(list.projects.first)
        XCTAssertEqual(project.model?.provider, "openai")
        XCTAssertEqual(project.model?.name, "test-parent")
        XCTAssertNil(project.scratch)
        XCTAssertEqual(list.scratchModel?.name, "test-parent")
        // A group names the projects of it that are listed; one with none of them is left out.
        XCTAssertEqual(list.groups, [RemoteProjectGroup(id: groupID, name: "Work", projects: [fixture.projectID])])
        // A thread on a shelf says which folder it belongs to, for the device's own filter.
        XCTAssertEqual(list.settled.map(\.projectID), [fixture.projectID])
        XCTAssertNil(project.threads.first?.projectID)
        let sent = try wire(list)
        XCTAssertEqual((sent["groups"] as? [[String: Any]])?.first?["name"] as? String, "Work")
        XCTAssertEqual(((sent["projects"] as? [[String: Any]])?.first?["model"] as? [String: Any])?["name"] as? String, "test-parent")
    }

    func testLimitsReachADeviceAsTheSidebarsRingsShowThem() throws {
        let resets = Date(timeIntervalSince1970: 1_800_000_000)
        let reading = ProviderLimits(provider: .claude, plan: "max", windows: [
            ProviderLimitWindow(id: "five_hour", kind: .session, usedPercent: 28, resetsAt: resets, windowMinutes: 300),
            ProviderLimitWindow(id: "seven_day", kind: .weekly, usedPercent: 59.4),
            ProviderLimitWindow(id: "seven_day_opus", kind: .weekly, usedPercent: 42, model: "Opus"),
        ], failure: nil, checkedAt: resets)
        let limits = RemoteLimits(reading)
        XCTAssertEqual(limits.id, "claude")
        XCTAssertEqual(limits.title, reading.title)
        XCTAssertEqual(limits.color, "#d97757")
        XCTAssertEqual(limits.logo, "claude")
        XCTAssertNil(limits.failure)
        XCTAssertEqual(limits.windows.map(\.remaining), [72, 41, 58])
        XCTAssertEqual(limits.windows.map(\.label), reading.windows.map(\.shortTitle))
        XCTAssertEqual(limits.windows.first?.resetsAt, 1_800_000_000_000)
        XCTAssertNil(limits.windows.last?.resetsAt)
        XCTAssertEqual(limits.outer, "five_hour")
        XCTAssertEqual(limits.inner, "seven_day")
        let codex = RemoteLimits(ProviderLimits(provider: .codex, plan: nil, windows: [], failure: .unavailable, checkedAt: resets))
        XCTAssertNil(codex.color)
        XCTAssertEqual(codex.logo, "openai")
        XCTAssertEqual(RemoteLimits(ProviderLimits(provider: .piCopilot, plan: nil, windows: [], failure: nil, checkedAt: resets)).logo, "github")
        XCTAssertNotNil(codex.failure)
        XCTAssertNil(codex.outer)

        let sent = try wire(RemoteLimitsList(accounts: [limits]))
        XCTAssertEqual(sent["type"] as? String, "limits")
        let account = try XCTUnwrap((sent["accounts"] as? [[String: Any]])?.first)
        XCTAssertEqual(account["title"] as? String, reading.title)
        XCTAssertEqual((account["windows"] as? [[String: Any]])?.first?["remaining"] as? Int, 72)
    }

    func testFeedSendsTheLimitsWhileAPageIsOpenAndWhenTheyChange() async throws {
        let defaults = UserDefaults.standard
        let chosen = defaults.string(forKey: SidebarLimitsSelection.storageKey)
        defaults.removeObject(forKey: SidebarLimitsSelection.storageKey)
        defer { defaults.set(chosen, forKey: SidebarLimitsSelection.storageKey) }
        var state = Workspace()
        state.welcomeCompleted = true
        try WorkspaceStore(root: root).save(state)
        let reading = #"{"type":"limits","provider":"anthropic","windows":[{"id":"five_hour","kind":"session","usedPercent":10}]}"#
        let store = ProviderLimitsStore(loginDirectory: root, makeHelper: { directory in
            try ProviderLimitsStore.Helper(config: directory, cwd: directory.path, executable: URL(filePath: "/bin/sh"),
                                           arguments: ["-c", #"read -r request; printf '%s\n' "$1""#, "limits-helper",
                                                       reading + "\n" + #"{"type":"done"}"#],
                                           loginDirectory: directory)
        })
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.remote-limits.fixture",
                                   credentialExists: { _ in false }, readCredential: { _ in nil },
                                   makeProcess: { _, _ in throw WorkspaceError("No Pi helper in this test.") },
                                   makeAgentProcess: { _, _ in throw WorkspaceError("No agents in this test.") },
                                   providerLimits: store)
        defer { _ = model.terminate() }
        let sent = Sent()
        let feed = RemoteThreadFeed(model: model, schedulesFlushes: false) { sent.commands.append($0) }
        defer { feed.stop() }
        var lists: [RemoteLimitsList] { sent.commands.compactMap { $0 as? RemoteLimitsList } }

        // Nothing is read yet, and the server starts with nothing: there is nothing to say.
        feed.setListening(true)
        feed.flush()
        XCTAssertTrue(lists.isEmpty)
        store.refresh([.piAnthropic], automatic: false)
        try await until { !store.refreshing }
        try await until { feed.flush(); return lists.count == 1 }
        XCTAssertEqual(lists.last, model.remoteLimits)
        XCTAssertEqual(lists.last?.accounts.map(\.id), [Provider.piAnthropic.rawValue])
        XCTAssertEqual(lists.last?.accounts.first?.windows.map(\.remaining), [90])
        XCTAssertEqual(lists.last?.accounts.first?.outer, "five_hour")
        // Unchanged, they are not sent again.
        feed.limitsChanged()
        feed.flush()
        XCTAssertEqual(lists.count, 1)
        // An account the sidebar stops showing leaves the device's rings too.
        defaults.set("-", forKey: SidebarLimitsSelection.storageKey)
        try await until { feed.flush(); return lists.count == 2 }
        XCTAssertEqual(lists.last?.accounts, [])
        // No page is open: nothing is worked out.
        feed.setListening(false)
        defaults.removeObject(forKey: SidebarLimitsSelection.storageKey)
        feed.limitsChanged()
        feed.flush()
        XCTAssertEqual(lists.count, 2)
    }

    func testTheServersNewRequestsReachTheModelAndGetAnAnswer() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let harness = Harness(root: root, model: model)
        try await harness.turnOn()
        let server = harness.server
        func result(_ id: String) -> RemoteResult? { server.commands.compactMap { $0 as? RemoteResult }.last { $0.id == id } }

        // The server is told where to keep a device's files: a folder only this user reads.
        let uploads = try XCTUnwrap(server.commands.compactMap { ($0 as? RemoteConfigure)?.uploads }.first)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: uploads, isDirectory: &isDirectory) && isDirectory.boolValue)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: uploads)[.posixPermissions] as? Int, 0o700)

        server.emit(try event(#"{"type":"create","id":"c1","device":"d","projectID":"\#(fixture.projectID.uuidString)","text":"Fix the build"}"#))
        try await until { result("c1") != nil }
        let created = try XCTUnwrap(result("c1"))
        XCTAssertNil(created.error)
        let threadID = try XCTUnwrap(created.threadID)
        XCTAssertEqual(model.panelThread(threadID)?.thread.title, "Fix the build")
        XCTAssertEqual(try wire(created)["threadID"] as? String, threadID.uuidString)

        server.emit(try event(#"{"type":"create","id":"c2","device":"d","projectID":null,"text":" "}"#))
        try await until { result("c2") != nil }
        XCTAssertNotNil(result("c2")?.error)
        XCTAssertNil(result("c2")?.threadID)

        // A message's file is read from the folder under the name the server gave it.
        let file = UUID().uuidString.lowercased()
        try Data("remember this".utf8).write(to: URL(fileURLWithPath: uploads).appendingPathComponent(file))
        let send = #"{"type":"send","id":"s1","device":"d","threadID":"\#(fixture.childID.uuidString)","text":"See this","attachments":[{"id":"\#(file)","name":"notes.txt"}]}"#
        server.emit(try event(send))
        try await until { result("s1") != nil }
        XCTAssertNil(result("s1")?.error)
        XCTAssertEqual(model.remoteQueuedMessages(fixture.childID).first?.attachments?.map(\.name), ["notes.txt"])
        let missing = #"{"type":"send","id":"s2","device":"d","threadID":"\#(fixture.childID.uuidString)","text":"And this","attachments":[{"id":"\#(UUID().uuidString)","name":"gone.txt"}]}"#
        server.emit(try event(missing))
        try await until { result("s2") != nil }
        XCTAssertEqual(result("s2")?.error?.hasPrefix("gone.txt: "), true)

        server.emit(try event(#"{"type":"refreshLimits","id":"l1","device":"d"}"#))
        XCTAssertNil(try XCTUnwrap(result("l1")).error)

        // The folder goes when the server does.
        harness.access.setEnabled(false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: uploads))
    }

    // MARK: Where a thread starts, and its permissions

    func testADeviceChoosesWhereAThreadStartsAmongThePlacesTheMacsWorkspaceMenuOffers() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let checkout = fixture.root.appendingPathComponent("project", isDirectory: true)
        let git = GitWorkspace(path: checkout.path)
        var state = try fixture.saved()
        state.worktreesDirectory = fixture.root.appendingPathComponent("worktrees").path
        state.newWorktreesStartFromRemote = false
        try WorkspaceStore(root: fixture.root).save(state)
        let model = fixture.open()
        func saved(_ id: UUID) throws -> Conversation {
            try XCTUnwrap(fixture.saved().projects.first?.conversations.first { $0.id == id })
        }

        // A folder without a repository has one place, and a worktree asked for there is refused with nothing left.
        let folder = try await model.remoteWorkspacePicker(in: fixture.projectID).get()
        XCTAssertEqual(folder.choices.map(\.id), [.local])
        XCTAssertEqual(folder.selected, .local)
        let refused = await model.startRemoteThread("Apart", in: fixture.projectID, workspace: .worktree)
        guard case .failure = refused else { return XCTFail("A folder without a repository has no worktrees.") }
        XCTAssertEqual(try fixture.saved().projects.first?.conversations.count, 2)

        _ = try await git.run(["init", "-qb", "main"])
        try "base\n".write(to: checkout.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await git.run(["add", "README.md"])
        _ = try await git.run(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "commit", "-qm", "Base"])
        let menu = try await model.remoteWorkspacePicker(in: fixture.projectID).get()
        XCTAssertEqual(menu.choices.map(\.id), [.local, .worktree])
        XCTAssertEqual(menu.choices.map(\.label), [String(localized: "Current checkout"), String(localized: "New worktree")])
        // New thread starts in the checkout here, and the device can still ask for a worktree.
        XCTAssertEqual(menu.selected, .local)

        let apart = try await model.startRemoteThread("Try it apart", in: fixture.projectID, workspace: .worktree).get()
        guard case let .worktree(path, _) = try saved(apart).workingLocation else { return XCTFail("Started in the checkout.") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: URL(fileURLWithPath: path).appendingPathComponent("README.md").path))
        XCTAssertEqual(fixture.workers.last?.open?.cwd, path)

        // The worktree that thread runs in is now the Previous worktree, named by its branch.
        let after = try await model.remoteWorkspacePicker(in: fixture.projectID).get()
        XCTAssertEqual(after.choices.map(\.id), [.local, .worktree, .previous])
        XCTAssertEqual(after.choices.last?.label, String(localized: "Previous worktree"))
        XCTAssertNotNil(after.choices.last?.detail)
        let again = try await model.startRemoteThread("Carry on there", in: fixture.projectID, workspace: .previous).get()
        guard case let .worktree(shared, _) = try saved(again).workingLocation else { return XCTFail("Started in the checkout.") }
        XCTAssertEqual(shared, path)

        // Where the project's threads start in a worktree, the device can keep one in the checkout.
        try model.updateDefaultThreadEnvMode(.worktree)
        let worktrees = try await model.remoteWorkspacePicker(in: fixture.projectID).get()
        XCTAssertEqual(worktrees.selected, .worktree)
        let here = try await model.startRemoteThread("Stay here", in: fixture.projectID, workspace: .local).get()
        XCTAssertEqual(try saved(here).workingLocation, .project)
        XCTAssertEqual(URL(fileURLWithPath: try XCTUnwrap(fixture.workers.last?.open?.cwd)).resolvingSymlinksInPath().path,
                       checkout.resolvingSymlinksInPath().path)

        let gone = await model.remoteWorkspacePicker(in: UUID())
        guard case .failure = gone else { return XCTFail("No such project.") }
    }

    func testADeviceIsShownTheModeAThreadsToolsRunInAndChangesTheSettingItComesFrom() throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let provider = Provider.openai
        let (project, parent) = try XCTUnwrap(model.panelThread(fixture.parentID))
        try model.updateToolPermission(nil, for: provider, inProject: fixture.projectID)

        // A thread in a project follows the provider's setting until the project picks a mode of its own.
        var picker = try model.remotePermissionPicker(for: fixture.parentID).get()
        XCTAssertEqual(picker.scope, .project)
        XCTAssertEqual(picker.project, "Project")
        XCTAssertEqual(picker.provider, model.providerTitle(provider))
        XCTAssertEqual(picker.modes.map(\.id), ToolPermission.offered(by: provider).map(\.rawValue))
        XCTAssertEqual(picker.modes.first?.title, ToolPermission.supervised.title)
        XCTAssertEqual(picker.modes.first?.summary, ToolPermission.supervised.summary)
        XCTAssertNil(picker.selected)
        XCTAssertEqual(picker.base, model.workspace.basePermission(for: provider).title)
        XCTAssertEqual(picker.chip.mode, model.workspace.basePermission(for: provider).rawValue)
        XCTAssertEqual(picker.chip.label, "\(model.workspace.basePermission(for: provider).title) · \(String(localized: "Provider settings"))")
        XCTAssertNil(picker.disabled)
        XCTAssertEqual(model.remotePermission(for: parent, in: project), picker.chip)

        picker = try model.remotePermissionPicker(for: fixture.parentID, applying: .init(mode: "fullAccess")).get()
        XCTAssertEqual(picker.selected, "fullAccess")
        XCTAssertEqual(picker.chip.label, "\(ToolPermission.fullAccess.title) · \(String(localized: "Project settings"))")
        XCTAssertEqual(try fixture.saved().projects.first?.permissionOverride(for: provider), .fullAccess)
        // A delegated thread has a mode of its own, within its project's setting and what it was granted.
        var delegated = try model.remotePermissionPicker(for: fixture.childID).get()
        XCTAssertEqual(delegated.scope, .thread)
        XCTAssertEqual(delegated.selected, "fullAccess")
        XCTAssertEqual(delegated.modes.map(\.id), ToolPermission.offered(by: provider).map(\.rawValue))
        XCTAssertNil(delegated.project)
        delegated = try model.remotePermissionPicker(for: fixture.childID, applying: .init(mode: "supervised")).get()
        XCTAssertEqual(delegated.selected, "supervised")
        XCTAssertEqual(delegated.chip.label, "\(ToolPermission.supervised.title) · \(String(localized: "Delegated thread"))")
        XCTAssertEqual(try fixture.saved().projects.first?.conversations.first { $0.id == fixture.childID }?.delegatedPermission, .supervised)
        XCTAssertEqual(delegated.modes.map(\.id), ["supervised"], "It is offered no more than it runs in now.")
        XCTAssertEqual(try fixture.saved().projects.first?.permissionOverride(for: provider), .fullAccess)
        guard case .failure = model.remotePermissionPicker(for: fixture.childID, applying: .init(mode: nil)) else {
            return XCTFail("A delegated thread has no setting to follow.")
        }

        // No mode sets the project back to the provider's setting.
        picker = try model.remotePermissionPicker(for: fixture.parentID, applying: .init(mode: nil)).get()
        XCTAssertNil(picker.selected)
        XCTAssertNil(try fixture.saved().projects.first?.permissionOverride(for: provider))

        // Only a mode the provider offers is taken.
        for unknown in ["auto", "everything"] {
            guard case .failure = model.remotePermissionPicker(for: fixture.parentID, applying: .init(mode: unknown)) else {
                return XCTFail("\(unknown) is not a mode this provider offers.")
            }
        }
        XCTAssertNil(try fixture.saved().projects.first?.permissionOverride(for: provider))

        // A thread about to start is shown the same, for the project it starts in: a pick there is the project's.
        var draft = try model.remoteDraftPermissionPicker(in: fixture.projectID, choice: nil).get()
        XCTAssertEqual(draft.scope, .project)
        XCTAssertNil(draft.selected)
        draft = try model.remoteDraftPermissionPicker(in: fixture.projectID, choice: nil, applying: .init(mode: "autoAcceptEdits")).get()
        XCTAssertEqual(draft.selected, "autoAcceptEdits")
        XCTAssertEqual(try fixture.saved().projects.first?.permissionOverride(for: provider), .autoAcceptEdits)
        // Without a project it runs by the provider's own setting, which a pick then changes.
        var scratch = try model.remoteDraftPermissionPicker(in: nil, choice: nil).get()
        XCTAssertEqual(scratch.scope, .provider)
        XCTAssertNil(scratch.project)
        XCTAssertEqual(scratch.selected, model.workspace.basePermission(for: provider).rawValue)
        scratch = try model.remoteDraftPermissionPicker(in: nil, choice: nil, applying: .init(mode: "fullAccess")).get()
        XCTAssertEqual(scratch.selected, "fullAccess")
        XCTAssertEqual(try fixture.saved().basePermission(for: provider), .fullAccess)
        guard case .failure = model.remoteDraftPermissionPicker(in: nil, choice: nil, applying: .init(mode: nil)) else {
            return XCTFail("The provider's setting has nothing to follow.")
        }
        guard case .failure = model.remoteDraftPermissionPicker(in: UUID(), choice: nil) else { return XCTFail("No such project.") }
        guard case .failure = model.remotePermissionPicker(for: UUID()) else { return XCTFail("No such thread.") }
    }

    func testAThreadsNewsNamesItsPermissionsAndFollowsAPick() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        try model.updateToolPermission(nil, for: .openai, inProject: fixture.projectID)
        let sent = Sent()
        let feed = RemoteThreadFeed(model: model, schedulesFlushes: false) { sent.commands.append($0) }
        defer { feed.stop() }
        feed.watch(fixture.parentID)
        let first = try XCTUnwrap(sent.commands.last as? RemoteThreadUpdate)
        XCTAssertEqual(first.permission?.mode, model.workspace.basePermission(for: .openai).rawValue)
        XCTAssertEqual(try wire(first)["permission"] as? [String: String],
                       ["mode": try XCTUnwrap(first.permission?.mode), "label": try XCTUnwrap(first.permission?.label)])

        _ = try model.remotePermissionPicker(for: fixture.parentID, applying: .init(mode: "fullAccess")).get()
        sent.commands.removeAll()
        try await until {
            feed.modelChanged()
            feed.flush()
            return (sent.commands.last as? RemoteThreadUpdate)?.permission?.mode == "fullAccess"
        }
    }

    func testTheServersWorkspaceAndPermissionRequestsReachTheModel() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        try model.updateToolPermission(nil, for: .openai, inProject: fixture.projectID)
        let harness = Harness(root: root, model: model)
        try await harness.turnOn()
        let server = harness.server
        let project = fixture.projectID.uuidString.lowercased()
        func result(_ id: String) -> RemoteResult? { server.commands.compactMap { $0 as? RemoteResult }.last { $0.id == id } }

        server.emit(try event(#"{"type":"draftWorkspace","id":"w1","device":"d","projectID":"\#(project)"}"#))
        try await until { result("w1") != nil }
        let places = try XCTUnwrap(result("w1"))
        XCTAssertNil(places.error)
        XCTAssertEqual(places.workspace?.selected, .local)
        let sentPlaces = try XCTUnwrap(try wire(places)["workspace"] as? [String: Any])
        XCTAssertEqual(sentPlaces["selected"] as? String, "local")
        XCTAssertEqual((sentPlaces["choices"] as? [[String: String]])?.first?["id"], "local")
        server.emit(try event(#"{"type":"draftWorkspace","id":"w2","device":"d","projectID":"\#(UUID().uuidString)"}"#))
        try await until { result("w2") != nil }
        XCTAssertNotNil(result("w2")?.error)
        XCTAssertNil(result("w2")?.workspace)

        server.emit(try event(#"{"type":"permission","id":"p1","device":"d","threadID":"\#(fixture.parentID.uuidString)"}"#))
        let shown = try XCTUnwrap(result("p1"))
        XCTAssertNil(shown.error)
        XCTAssertNil(shown.permission?.selected)
        let wired = try XCTUnwrap(try wire(shown)["permission"] as? [String: Any])
        XCTAssertEqual(wired["scope"] as? String, "project")
        XCTAssertEqual((wired["chip"] as? [String: String])?["mode"], shown.permission?.chip.mode)
        XCTAssertEqual((wired["modes"] as? [[String: String]])?.map { $0["id"] }, ["supervised", "autoAcceptEdits", "fullAccess"])

        server.emit(try event(#"{"type":"permission","id":"p2","device":"d","threadID":"\#(fixture.parentID.uuidString)","change":{"mode":"fullAccess"}}"#))
        XCTAssertEqual(result("p2")?.permission?.selected, "fullAccess")
        server.emit(try event(#"{"type":"permission","id":"p3","device":"d","threadID":"\#(fixture.parentID.uuidString)","change":{"mode":null}}"#))
        XCTAssertNil(try XCTUnwrap(result("p3")).error)
        XCTAssertNil(result("p3")?.permission?.selected)
        server.emit(try event(#"{"type":"permission","id":"p4","device":"d","threadID":"\#(fixture.parentID.uuidString)","change":{"mode":"everything"}}"#))
        XCTAssertNotNil(result("p4")?.error)
        XCTAssertNil(result("p4")?.permission)

        server.emit(try event(#"{"type":"draftPermission","id":"p5","device":"d","projectID":null,"change":{"mode":"autoAcceptEdits"}}"#))
        XCTAssertEqual(result("p5")?.permission?.scope, .provider)
        XCTAssertEqual(result("p5")?.permission?.selected, "autoAcceptEdits")

        // A thread starts where the device chose.
        server.emit(try event(#"{"type":"create","id":"c1","device":"d","projectID":"\#(project)","text":"Here","workspace":"local"}"#))
        try await until { result("c1") != nil }
        XCTAssertNil(try XCTUnwrap(result("c1")).error)
        server.emit(try event(#"{"type":"create","id":"c2","device":"d","projectID":"\#(project)","text":"Apart","workspace":"worktree"}"#))
        try await until { result("c2") != nil }
        XCTAssertNotNil(result("c2")?.error, "The fixture's project has no repository.")
        XCTAssertThrowsError(try event(#"{"type":"create","id":"c3","device":"d","projectID":null,"text":"x","workspace":"elsewhere"}"#))
        harness.access.setEnabled(false)
    }

    // MARK: The sidebar's layout and a row's actions

    func testTheListIsLaidOutAsTheMacsSidebarIs() throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        var state = try fixture.saved()
        state.projects[0].conversations[0].shelf = .pinned
        state.projects[0].conversations[0].composerText = "Not sent yet"
        state.projects[0].conversations[1].linkedIssues = [
            ThreadIssueLink(reference: try XCTUnwrap(GitHubIssueReference(url: "https://github.com/fixture/workspace/issues/88")),
                            title: "Rows on two lines")
        ]
        try WorkspaceStore(root: fixture.root).save(state)
        let model = fixture.open()
        // The Mac shows another thread, so the pinned one's unsent message marks its row.
        model.selectConversation(fixture.childID, in: fixture.projectID)
        let defaults = UserDefaults.standard

        // Grouped: the pinned thread is a card above the folders, which hold the rest.
        defaults.set(true, forKey: SidebarPreference.folderRowsMultiline)
        var list = model.remoteThreadList
        XCTAssertTrue(list.grouped)
        XCTAssertTrue(list.multiline)
        XCTAssertEqual(list.machine, RemoteMachine(.local))
        XCTAssertEqual(list.active, [])
        let card = try XCTUnwrap(list.pinned.first)
        XCTAssertEqual(list.pinned.count, 1)
        XCTAssertEqual(card.id, fixture.parentID)
        XCTAssertEqual(card.pinned, true)
        XCTAssertEqual(card.unsent, true)
        XCTAssertEqual(card.project, "Project")
        XCTAssertEqual(card.projectID, fixture.projectID)
        XCTAssertEqual(card.monogram, "PT")
        XCTAssertEqual(card.provider, "openai")
        XCTAssertEqual(card.canSnooze, true)
        let row = try XCTUnwrap(list.projects.first?.threads.first)
        XCTAssertEqual(list.projects.first?.threads.count, 1)
        XCTAssertEqual(row.id, fixture.childID)
        XCTAssertNil(row.pinned)
        XCTAssertNil(row.project)
        XCTAssertNil(row.monogram)
        XCTAssertEqual(row.issues, .init(text: "88", label: String(localized: "Issue #\(88): \("Rows on two lines")")))
        XCTAssertNil(row.pullRequest)
        XCTAssertNil(row.terminals)
        XCTAssertNil(row.subagents)
        // The thread the Mac shows has its message in the composer, where its row leaves the pen out.
        XCTAssertNil(row.unsent)

        // Not grouped: every other thread is a card, in the sidebar's own order, and the folders hold none.
        defaults.set(false, forKey: SidebarPreference.groupByProject)
        defaults.set(false, forKey: SidebarPreference.folderRowsMultiline)
        list = model.remoteThreadList
        XCTAssertFalse(list.grouped)
        XCTAssertFalse(list.multiline)
        XCTAssertEqual(list.pinned.map(\.id), [fixture.parentID])
        XCTAssertEqual(list.active.map(\.id), [fixture.childID])
        XCTAssertEqual(list.active.first?.project, "Project")
        XCTAssertEqual(list.active.first?.monogram, "PT")
        XCTAssertEqual(list.projects.map(\.title), ["Project"])
        XCTAssertEqual(list.projects.first?.threads, [])
    }

    func testAChangeOfTheSidebarsLayoutReachesAnOpenPage() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let sent = Sent()
        let feed = RemoteThreadFeed(model: model, schedulesFlushes: false) { sent.commands.append($0) }
        defer { feed.stop() }
        feed.setListening(true)
        feed.flush()
        XCTAssertEqual((sent.commands.last as? RemoteThreadList)?.multiline, false)

        sent.commands.removeAll()
        UserDefaults.standard.set(true, forKey: SidebarPreference.folderRowsMultiline)
        try await until {
            feed.flush()
            return (sent.commands.last as? RemoteThreadList)?.multiline == true
        }
    }

    func testADeviceSettlesPinsAndWakesAThreadFromItsRow() throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        func shelf() throws -> ThreadShelf {
            try XCTUnwrap(fixture.saved().projects.first?.conversations.first { $0.id == fixture.childID }).threadShelf
        }

        XCTAssertNil(model.performRemoteRowAction(.settle, on: fixture.childID))
        XCTAssertEqual(try shelf(), .settled)
        XCTAssertEqual(model.remoteThreadList.settled.map(\.id), [fixture.childID])
        XCTAssertEqual(model.remoteThreadList.projects.first?.threads.map(\.id), [fixture.parentID])
        // What already holds is done; undoing what does not hold changes nothing.
        XCTAssertNil(model.performRemoteRowAction(.settle, on: fixture.childID))
        XCTAssertNil(model.performRemoteRowAction(.unpin, on: fixture.childID))
        XCTAssertEqual(try shelf(), .settled)
        XCTAssertNil(model.performRemoteRowAction(.unsettle, on: fixture.childID))
        XCTAssertEqual(try shelf(), .active)

        XCTAssertNil(model.performRemoteRowAction(.pin, on: fixture.childID))
        XCTAssertEqual(try shelf(), .pinned)
        XCTAssertEqual(model.remoteThreadList.pinned.map(\.id), [fixture.childID])
        XCTAssertNil(model.performRemoteRowAction(.unsettle, on: fixture.childID))
        XCTAssertEqual(try shelf(), .pinned)
        XCTAssertNil(model.performRemoteRowAction(.unpin, on: fixture.childID))
        XCTAssertEqual(try shelf(), .active)

        XCTAssertNotNil(model.performRemoteRowAction(.settle, on: UUID()))
    }

    func testADeviceSnoozesAThreadWithTheMacsPresetsAndWakesIt() throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        func snoozedUntil() throws -> Date? {
            try XCTUnwrap(fixture.saved().projects.first?.conversations.first { $0.id == fixture.childID }).snoozedUntil
        }

        let menu = try model.remoteSnoozeOptions(for: fixture.childID).get()
        XCTAssertEqual(menu.map(\.id), model.snoozePresets.map(\.id))
        XCTAssertEqual(menu.map(\.label), model.snoozePresets.map(\.label))
        XCTAssertFalse(menu.isEmpty)
        XCTAssertTrue(menu.allSatisfy { !$0.detail.isEmpty })

        XCTAssertNotNil(model.snoozeRemoteThread(fixture.childID, preset: "never"))
        XCTAssertNil(try snoozedUntil())
        let preset = try XCTUnwrap(menu.first)
        XCTAssertNil(model.snoozeRemoteThread(fixture.childID, preset: preset.id))
        XCTAssertNotNil(try snoozedUntil())
        // It waits on the Snoozed shelf with the time it wakes, and takes no second snooze.
        let list = model.remoteThreadList
        XCTAssertEqual(list.snoozed.map(\.id), [fixture.childID])
        XCTAssertNotNil(list.snoozed.first?.wakesAt)
        XCTAssertEqual(list.snoozed.first?.project, "Project")
        XCTAssertNil(list.snoozed.first?.canSnooze)
        XCTAssertEqual(list.projects.first?.threads.map(\.id), [fixture.parentID])
        guard case .failure = model.remoteSnoozeOptions(for: fixture.childID) else { return XCTFail("It is snoozed already.") }
        XCTAssertNotNil(model.snoozeRemoteThread(fixture.childID, preset: preset.id))

        XCTAssertNil(model.performRemoteRowAction(.wake, on: fixture.childID))
        XCTAssertNil(try snoozedUntil())
        XCTAssertEqual(model.remoteThreadList.snoozed, [])
        guard case .failure = model.remoteSnoozeOptions(for: UUID()) else { return XCTFail("No such thread.") }
    }

    func testTheServersRowRequestsReachTheModel() async throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let harness = Harness(root: root, model: model)
        try await harness.turnOn()
        let server = harness.server
        let child = fixture.childID.uuidString
        func result(_ id: String) -> RemoteResult? { server.commands.compactMap { $0 as? RemoteResult }.last { $0.id == id } }

        server.emit(try event(#"{"type":"row","id":"a1","device":"d","threadID":"\#(child)","action":"pin"}"#))
        XCTAssertNil(try XCTUnwrap(result("a1")).error)
        XCTAssertEqual(model.panelThread(fixture.childID)?.thread.threadShelf, .pinned)
        server.emit(try event(#"{"type":"row","id":"a2","device":"d","threadID":"\#(UUID().uuidString)","action":"settle"}"#))
        XCTAssertNotNil(result("a2")?.error)

        server.emit(try event(#"{"type":"snoozeOptions","id":"a3","device":"d","threadID":"\#(child)"}"#))
        let menu = try XCTUnwrap(result("a3")?.snoozes)
        XCTAssertEqual(menu.map(\.id), model.snoozePresets.map(\.id))
        server.emit(try event(#"{"type":"snooze","id":"a4","device":"d","threadID":"\#(child)","preset":"\#(try XCTUnwrap(menu.first).id)"}"#))
        XCTAssertNil(try XCTUnwrap(result("a4")).error)
        XCTAssertNotNil(model.panelThread(fixture.childID)?.thread.snoozedUntil)
        server.emit(try event(#"{"type":"snooze","id":"a5","device":"d","threadID":"\#(child)","preset":"never"}"#))
        XCTAssertNotNil(result("a5")?.error)
        server.emit(try event(#"{"type":"row","id":"a6","device":"d","threadID":"\#(child)","action":"wake"}"#))
        XCTAssertNil(try XCTUnwrap(result("a6")).error)
        XCTAssertNil(model.panelThread(fixture.childID)?.thread.snoozedUntil)
        harness.access.setEnabled(false)
    }

    // MARK: The model picker

    func testADeviceIsShownTheMacsModelPickerForAThread() throws {
        let fixture = try PickerFixture()
        defer { fixture.close() }
        let model = try fixture.open()
        var picker = try model.remoteModelPicker(for: fixture.otherID).get()

        // The accounts as the rail lists them, agents marked as such, each with the models the Mac's picker lists.
        XCTAssertEqual(picker.providers.map(\.id), [fixture.codex, fixture.claude, fixture.copilot])
        let codex = try XCTUnwrap(picker.providers.first)
        XCTAssertEqual(codex.title, model.providerTitle(.codex))
        XCTAssertEqual(codex.logo, "openai")
        XCTAssertEqual(codex.family, "codex")
        XCTAssertEqual(codex.familyTitle, Provider.codex.label)
        XCTAssertEqual(codex.agent, true)
        XCTAssertNil(codex.initial)
        XCTAssertNil(codex.setup)
        XCTAssertEqual(codex.models, [.init(id: "gpt-6-luna", name: "GPT-6 Luna"), .init(id: "gpt-6.2-sol", name: "GPT-6.2 Sol")])
        XCTAssertEqual(picker.providers[1].logo, "claude")
        XCTAssertEqual(Set(picker.providers[1].models.map(\.id)), ["claude-opus-4-6", "claude-opus-5-5", "claude-haiku-4-5"])
        // An agent that is not signed in says so, and none of its models can be picked.
        let copilot = picker.providers[2]
        XCTAssertEqual(copilot.setup, model.agentUnavailableReason(.copilot))
        XCTAssertNotNil(copilot.setup)
        XCTAssertNil(copilot.family)
        XCTAssertEqual(copilot.models.map(\.unavailable), [copilot.setup])

        // The model the thread runs on, and what it offers: Codex's levels, its speeds and its other options.
        XCTAssertEqual(picker.choice, RemoteModelChoice(account: fixture.codex, model: "gpt-6.2-sol"))
        XCTAssertEqual(picker.name, "GPT-6.2 Sol")
        let (project, thread) = try XCTUnwrap(model.panelThread(fixture.otherID))
        XCTAssertEqual(picker.chip, model.remoteModel(for: thread, in: project))
        XCTAssertEqual(picker.effort?.levels.map(\.id), ["low", "high", "ultra"])
        XCTAssertEqual(picker.effort?.selected, "high")
        XCTAssertEqual(picker.effort?.defaultLevel, "high")
        XCTAssertEqual(picker.speed?.option, "serviceTier")
        XCTAssertEqual(picker.speed?.tiers.map(\.id), ["default", "priority", "ultrafast"])
        XCTAssertEqual(picker.speed?.tiers.map(\.mark), [nil, "fast", "ultrafast"])
        XCTAssertEqual(picker.speed?.tiers.map(\.value), [.choice("default"), .choice("priority"), .choice("ultrafast")])
        XCTAssertEqual(picker.speed?.selected, "default")
        XCTAssertEqual(picker.options?.map(\.id), ["cyberAccessProgram"])
        XCTAssertEqual(picker.options?.first?.value, .choice("standard"))
        XCTAssertEqual(picker.options?.first?.choices?.map(\.id), ["standard", "daybreakBlue"])
        XCTAssertEqual(picker.options?.first?.choices?.map(\.isDefault), [true, nil])
        XCTAssertNil(picker.thinking)
        XCTAssertNil(picker.ultracode)
        XCTAssertNil(picker.disabled)

        // The page reads it in these words: a switch's value as true or false, a select's as its choice.
        let sent = try XCTUnwrap(wire(RemoteResult(id: "r", error: nil, picker: picker))["picker"] as? [String: Any])
        XCTAssertEqual(Set(sent.keys), ["providers", "choice", "name", "chip", "effort", "options", "speed"])
        XCTAssertEqual(sent["choice"] as? [String: String], ["account": fixture.codex, "model": "gpt-6.2-sol"])
        XCTAssertEqual((sent["effort"] as? [String: Any])?["defaultLevel"] as? String, "high")
        let tiers = try XCTUnwrap((sent["speed"] as? [String: Any])?["tiers"] as? [[String: Any]])
        XCTAssertEqual(tiers.map { $0["value"] as? String }, ["default", "priority", "ultrafast"])
        XCTAssertEqual(tiers.map { $0["mark"] as? String }, [nil, "fast", "ultrafast"])
        let first = try XCTUnwrap((sent["providers"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(first.keys), ["id", "title", "logo", "family", "familyTitle", "agent", "models"])
        XCTAssertEqual((first["models"] as? [[String: String]])?.first, ["id": "gpt-6-luna", "name": "GPT-6 Luna"])

        // Claude: Fast Mode is two speeds, the context window an option under the levels, Ultracode a switch, and
        // Thinking stands where a model has no levels.
        picker = try model.remoteModelPicker(for: fixture.otherID, applying: .model(account: fixture.claude, model: "claude-opus-4-6")).get()
        XCTAssertEqual(picker.effort?.levels.map(\.id), ["low", "high"])
        XCTAssertEqual(picker.speed?.option, "fastMode")
        XCTAssertEqual(picker.speed?.tiers.map(\.value), [.flag(false), .flag(true)])
        XCTAssertEqual(picker.options?.map(\.id), ["contextWindow"])
        XCTAssertEqual(picker.options?.first?.valueLabel, "1M")
        XCTAssertEqual(picker.chip.context, "1M")
        let flags = try XCTUnwrap((wire(RemoteResult(id: "r", error: nil, picker: picker))["picker"] as? [String: Any])?["speed"] as? [String: Any])
        XCTAssertEqual((flags["tiers"] as? [[String: Any]])?.map { $0["value"] as? Bool }, [false, true])
        picker = try model.remoteModelPicker(for: fixture.otherID, applying: .model(account: fixture.claude, model: "claude-opus-5-5")).get()
        XCTAssertEqual(picker.ultracode?.id, "ultracode")
        XCTAssertEqual(picker.ultracode?.value, .flag(false))
        XCTAssertNil(picker.ultracode?.choices)
        XCTAssertNil(picker.speed)
        picker = try model.remoteModelPicker(for: fixture.otherID, applying: .model(account: fixture.claude, model: "claude-haiku-4-5")).get()
        XCTAssertNil(picker.effort)
        XCTAssertEqual(picker.thinking?.id, "thinking")
        XCTAssertEqual(picker.thinking?.value, .flag(true))
        XCTAssertNil(picker.options)

        // There is no picker for a thread that is gone.
        guard case .failure = model.remoteModelPicker(for: UUID()) else { return XCTFail("No such thread.") }
    }

    func testADevicesPickIsSavedForItsThreadAsAPickOnTheMacIs() throws {
        let fixture = try PickerFixture()
        defer { fixture.close() }
        let model = try fixture.open()
        let index = fixture.root.appending(path: WorkspaceStore.indexName)
        func saved() throws -> ModelSettings? {
            try fixture.saved().projects.first?.conversations.first { $0.id == fixture.otherID }?.modelSelection
        }
        func pick(_ change: RemoteModelChange) -> Result<RemoteModelPicker, WorkspaceError> {
            model.remoteModelPicker(for: fixture.otherID, applying: change)
        }
        XCTAssertNil(try saved())

        // Another model: the thread keeps it, new threads start on it, and the Mac goes on showing its own thread.
        var picker = try pick(.model(account: fixture.claude, model: "claude-opus-4-6")).get()
        XCTAssertEqual(picker.choice, RemoteModelChoice(account: fixture.claude, model: "claude-opus-4-6"))
        XCTAssertEqual(picker.name, "Claude Opus 4.6")
        XCTAssertEqual(try saved()?.provider, .claude)
        XCTAssertEqual(try saved()?.model, "claude-opus-4-6")
        XCTAssertEqual(try fixture.saved().lastPickedModel, try saved())
        XCTAssertEqual(model.conversation?.id, fixture.openID)
        XCTAssertNil(model.conversation?.modelSelection)
        let (project, thread) = try XCTUnwrap(model.panelThread(fixture.otherID))
        XCTAssertEqual(model.remoteModel(for: thread, in: project), picker.chip)

        // Its level, a speed and an option, each on top of the last.
        picker = try pick(.level("low")).get()
        XCTAssertEqual(picker.choice.level, "low")
        XCTAssertEqual(picker.effort?.selected, "low")
        XCTAssertEqual(try saved()?.thinkingLevel, .low)
        picker = try pick(.option(id: "fastMode", value: .flag(true))).get()
        XCTAssertEqual(picker.speed?.tiers.first { $0.id == picker.speed?.selected }?.value, .flag(true))
        XCTAssertEqual(picker.chip.speed, "fast")
        picker = try pick(.option(id: "contextWindow", value: .choice("200k"))).get()
        XCTAssertEqual(picker.choice, RemoteModelChoice(account: fixture.claude, model: "claude-opus-4-6", level: "low",
                                                        options: ["fastMode": .flag(true), "contextWindow": .choice("200k")]))
        XCTAssertEqual(try saved()?.options, ["fastMode": .flag(true), "contextWindow": .choice("200k")])
        XCTAssertEqual(try saved()?.thinkingLevel, .low)
        XCTAssertEqual(picker.chip.context, "200k")

        // What the model runs at already saves nothing.
        let kept = try Data(contentsOf: index)
        for change: RemoteModelChange in [.level("low"), .model(account: fixture.claude, model: "claude-opus-4-6"),
                                          .option(id: "fastMode", value: .flag(true))] {
            XCTAssertEqual(try pick(change).get(), picker)
        }
        XCTAssertEqual(try Data(contentsOf: index), kept)

        // What the Mac's picker does not offer for the model is refused, with nothing saved: a level or an option
        // of another model, a value an option does not take, a model that is not listed or cannot run.
        let refused: [RemoteModelChange] = [
            .level("ultra"), .level("loud"), .option(id: "fastMode", value: .choice("on")),
            .option(id: "contextWindow", value: .choice("2m")), .option(id: "serviceTier", value: .choice("priority")),
            .model(account: fixture.claude, model: "claude-opus-9"), .model(account: "nobody", model: "claude-opus-4-6"),
            .model(account: fixture.copilot, model: "auto"), .favorite(account: fixture.codex, model: "gpt-9"),
        ]
        for change in refused {
            guard case .failure = pick(change) else { return XCTFail("\(change) is not offered.") }
        }
        XCTAssertEqual(try Data(contentsOf: index), kept)

        // A star is the Mac's own: its picker lists the model first from then on, and the thread stays as it was.
        XCTAssertEqual(picker.providers.first?.models.map(\.id), ["gpt-6-luna", "gpt-6.2-sol"])
        picker = try pick(.favorite(account: fixture.codex, model: "gpt-6.2-sol")).get()
        XCTAssertEqual(model.favoriteModels, [.init(account: fixture.codex, model: "gpt-6.2-sol")])
        XCTAssertEqual(picker.providers.first?.models, [.init(id: "gpt-6.2-sol", name: "GPT-6.2 Sol", favorite: true),
                                                         .init(id: "gpt-6-luna", name: "GPT-6 Luna")])
        XCTAssertEqual(try saved()?.model, "claude-opus-4-6")
        picker = try pick(.favorite(account: fixture.codex, model: "gpt-6.2-sol")).get()
        XCTAssertTrue(model.favoriteModels.isEmpty)
        XCTAssertEqual(picker.providers.first?.models, [.init(id: "gpt-6-luna", name: "GPT-6 Luna"), .init(id: "gpt-6.2-sol", name: "GPT-6.2 Sol")])
    }

    func testAPickWaitsWhileAnAgentOpensAndTheNextMessageRunsOnIt() async throws {
        let fixture = try PickerFixture()
        defer { fixture.close() }
        let model = try fixture.open()

        XCTAssertNil(model.sendRemoteMessage("Start", to: fixture.otherID))
        let first = try XCTUnwrap(fixture.workers.last)
        XCTAssertEqual(first.open?.config?.model, "gpt-6.2-sol")
        // The agent that opens for the message was opened for the model the thread had: nothing is picked now.
        var picker = try model.remoteModelPicker(for: fixture.otherID).get()
        let locked = try XCTUnwrap(picker.disabled)
        guard case .failure(let refusal) = model.remoteModelPicker(for: fixture.otherID, applying: .level("low")) else {
            return XCTFail("The agent is still opening.")
        }
        XCTAssertEqual(refusal.localizedDescription, locked)
        XCTAssertNil(try fixture.saved().projects.first?.conversations.first { $0.id == fixture.otherID }?.modelSelection)

        // A turn that runs does not stand in the way: the pick is for the message after it.
        first.emit(.ready([]))
        let prompt = try XCTUnwrap(first.prompts.last)
        picker = try model.remoteModelPicker(for: fixture.otherID, applying: .level("low")).get()
        XCTAssertNil(picker.disabled)
        XCTAssertEqual(picker.choice.level, "low")
        XCTAssertNil(model.sendRemoteMessage("And then", to: fixture.otherID))
        first.finish(prompt, reply: "Started.")
        try await until { fixture.workers.last !== first }
        let second = try XCTUnwrap(fixture.workers.last)
        XCTAssertEqual(second.open?.config?.model, "gpt-6.2-sol")
        XCTAssertEqual(second.open?.config?.thinkingLevel, .low)
    }

    func testAPickInTheThreadTheMacShowsGoesThroughItsOwnPicker() throws {
        let fixture = try PickerFixture()
        defer { fixture.close() }
        let model = try fixture.open()
        model.connect()
        let worker = try XCTUnwrap(fixture.workers.last)
        // While the thread opens, the Mac's own picker takes no pick, and neither does a device's.
        XCTAssertFalse(model.canChooseComposerModel)
        XCTAssertNotNil(try model.remoteModelPicker(for: fixture.openID).get().disabled)
        guard case .failure = model.remoteModelPicker(for: fixture.openID, applying: .level("low")) else {
            return XCTFail("The thread is still opening.")
        }

        let session = try XCTUnwrap(model.watchRemoteThread(fixture.openID))
        XCTAssertEqual(session.phase, .connecting)
        worker.emit(.ready([]))
        let picker = try model.remoteModelPicker(for: fixture.openID, applying: .option(id: "serviceTier", value: .choice("priority"))).get()
        XCTAssertNil(picker.disabled)
        XCTAssertEqual(picker.speed?.selected, "priority")
        // The composer on the Mac shows the pick, and the thread opens again on it, as after a pick made there.
        XCTAssertEqual(model.conversation?.modelSelection?.options, ["serviceTier": .choice("priority")])
        XCTAssertEqual(model.effectiveModel.options, ["serviceTier": .choice("priority")])
        XCTAssertEqual(try fixture.saved().lastPickedModel?.options, ["serviceTier": .choice("priority")])
        let reopened = try XCTUnwrap(fixture.workers.last)
        XCTAssertEqual(reopened.open?.config?.options?["serviceTier"], .choice("priority"))

        // While it opens again the thread keeps its controls, on the Mac and on the device, and a message the
        // device sends meanwhile goes out once the thread is open, on what was picked.
        XCTAssertTrue(model.isReopeningForSettings)
        model.syncRemoteOpenThread()
        XCTAssertEqual(session.phase, .ready)
        XCTAssertNil(try model.remoteModelPicker(for: fixture.openID).get().disabled)
        XCTAssertNil(model.sendRemoteMessage("Now faster", to: fixture.openID))
        XCTAssertTrue(reopened.prompts.isEmpty)
        XCTAssertEqual(model.remoteQueuedMessages(fixture.openID).map(\.text), ["Now faster"])
        reopened.emit(.ready([]))
        XCTAssertEqual(reopened.prompts.map(\.text), ["Now faster"])
        XCTAssertNil(model.error)
    }

    func testAPickElsewhereReopensTheUnsentDraftTheMacShowsOnTheModelNewThreadsNowStartOn() async throws {
        let fixture = try PickerFixture(openIsDraft: true)
        defer { fixture.close() }
        let model = try fixture.open()
        model.connect()
        let first = try XCTUnwrap(fixture.workers.last)
        first.emit(.ready([]))
        XCTAssertEqual(model.conversation?.awaitsFirstSend, true)
        XCTAssertEqual(first.open?.config?.model, "gpt-6.2-sol")

        // A pick in another thread is what new threads start on from now, the unsent draft among them. Its agent
        // opens again on that model: left on the old one, the draft could not be sent.
        _ = try model.remoteModelPicker(for: fixture.otherID, applying: .model(account: fixture.claude, model: "claude-opus-4-6")).get()
        XCTAssertEqual(model.effectiveModel.model, "claude-opus-4-6")
        let second = try XCTUnwrap(fixture.workers.last)
        XCTAssertFalse(second === first)
        XCTAssertEqual(second.open?.threadID, fixture.openID.uuidString)
        XCTAssertEqual(second.open?.config?.model, "claude-opus-4-6")
        second.emit(.ready([]))
        model.draft = "Hello from the Mac"
        model.send()
        XCTAssertEqual(second.prompts.map(\.text), ["Hello from the Mac"])
        XCTAssertNil(model.error)

        // So does a thread a device starts on a model it picked.
        let other = try PickerFixture(openIsDraft: true)
        defer { other.close() }
        let mac = try other.open()
        mac.connect()
        let opened = try XCTUnwrap(other.workers.last)
        opened.emit(.ready([]))
        _ = try await mac.startRemoteThread("Go", in: other.projectID,
                                            model: RemoteModelChoice(account: other.claude, model: "claude-haiku-4-5")).get()
        XCTAssertEqual(mac.effectiveModel.model, "claude-haiku-4-5")
        let draft = try XCTUnwrap(other.workers.last { $0.open?.threadID == other.openID.uuidString })
        XCTAssertFalse(draft === opened)
        XCTAssertEqual(draft.open?.config?.model, "claude-haiku-4-5")
    }

    func testANewThreadsPickerKeepsOnlyAStarAndTheThreadStartsOnWhatWasPicked() async throws {
        let fixture = try PickerFixture()
        defer { fixture.close() }
        let model = try fixture.open()
        let index = fixture.root.appending(path: WorkspaceStore.indexName)
        let kept = try Data(contentsOf: index)

        // It opens on the model New thread would start on there, and a pick comes back as the choice to go on from.
        var picker = try model.remoteDraftModelPicker(in: fixture.projectID, choice: nil).get()
        XCTAssertEqual(picker.choice, RemoteModelChoice(account: fixture.codex, model: "gpt-6.2-sol"))
        XCTAssertNil(picker.disabled)
        XCTAssertEqual(try model.remoteDraftModelPicker(in: nil, choice: nil).get().choice, picker.choice)
        picker = try model.remoteDraftModelPicker(in: fixture.projectID, choice: picker.choice,
                                                  applying: .model(account: fixture.claude, model: "claude-opus-4-6")).get()
        XCTAssertEqual(picker.choice, RemoteModelChoice(account: fixture.claude, model: "claude-opus-4-6"))
        picker = try model.remoteDraftModelPicker(in: fixture.projectID, choice: picker.choice, applying: .level("low")).get()
        picker = try model.remoteDraftModelPicker(in: fixture.projectID, choice: picker.choice,
                                                  applying: .option(id: "fastMode", value: .flag(true))).get()
        let choice = RemoteModelChoice(account: fixture.claude, model: "claude-opus-4-6", level: "low", options: ["fastMode": .flag(true)])
        XCTAssertEqual(picker.choice, choice)
        XCTAssertEqual(picker.chip.speed, "fast")
        XCTAssertEqual(picker.effort?.selected, "low")
        // Nothing of it is saved: there is no thread yet.
        XCTAssertEqual(try Data(contentsOf: index), kept)

        // Only what the Mac offers is read from a choice: an option or a value the agent does not list is left out,
        // and a model that is not listed, a level that is none, or a project that is gone has no picker.
        let padded = RemoteModelChoice(account: fixture.claude, model: "claude-opus-4-6",
                                       options: ["fastMode": .choice("yes"), "shell": .flag(true), "contextWindow": .choice("200k")])
        XCTAssertEqual(try model.remoteDraftModelPicker(in: nil, choice: padded).get().choice.options, ["contextWindow": .choice("200k")])
        for (project, wrong) in [(fixture.projectID, RemoteModelChoice(account: fixture.claude, model: "claude-opus-9")),
                                 (fixture.projectID, RemoteModelChoice(account: fixture.copilot, model: "auto")),
                                 (fixture.projectID, RemoteModelChoice(account: fixture.claude, model: "claude-opus-4-6", level: "loud")),
                                 (UUID(), choice)] {
            guard case .failure = model.remoteDraftModelPicker(in: project, choice: wrong) else { return XCTFail("\(wrong) is not offered.") }
        }
        guard case .failure = model.remoteDraftModelPicker(in: fixture.projectID, choice: choice, applying: .level("ultra")) else {
            return XCTFail("Claude Opus 4.6 has no such level.")
        }
        XCTAssertEqual(try Data(contentsOf: index), kept)

        // A star is saved at once, as in a thread's picker.
        picker = try model.remoteDraftModelPicker(in: fixture.projectID, choice: choice,
                                                  applying: .favorite(account: fixture.claude, model: "claude-opus-4-6")).get()
        XCTAssertEqual(picker.choice, choice)
        XCTAssertEqual(model.favoriteModels, [.init(account: fixture.claude, model: "claude-opus-4-6")])

        // The thread starts on the choice, which then is the last pick, as a pick in a draft on the Mac is.
        let threadID = try await model.startRemoteThread("Speed this up", in: fixture.projectID, model: choice).get()
        let started = try XCTUnwrap(fixture.saved().projects.first?.conversations.first { $0.id == threadID })
        XCTAssertEqual(started.modelSelection?.model, "claude-opus-4-6")
        XCTAssertEqual(started.modelSelection?.thinkingLevel, .low)
        XCTAssertEqual(started.modelSelection?.options, ["fastMode": .flag(true)])
        XCTAssertEqual(try fixture.saved().lastPickedModel, started.modelSelection)
        let worker = try XCTUnwrap(fixture.workers.last)
        XCTAssertEqual(worker.open?.config?.model, "claude-opus-4-6")
        XCTAssertEqual(worker.open?.config?.thinkingLevel, .low)
        XCTAssertEqual(worker.open?.config?.options?["fastMode"], .flag(true))

        // A choice the Mac no longer offers starts nothing.
        let threads = try fixture.saved().projects.first?.conversations.count
        let workers = fixture.workers.count
        let gone = await model.startRemoteThread("Hello", in: fixture.projectID,
                                                 model: RemoteModelChoice(account: fixture.claude, model: "claude-opus-9"))
        guard case .failure = gone else { return XCTFail("No such model.") }
        XCTAssertEqual(try fixture.saved().projects.first?.conversations.count, threads)
        XCTAssertEqual(fixture.workers.count, workers)

        // The model the picker opened on is no pick: the thread follows the workspace's model, as one made on the
        // Mac without a pick does.
        let plain = try PickerFixture()
        defer { plain.close() }
        let unpicked = try await plain.open().startRemoteThread(
            "And this", in: plain.projectID, model: RemoteModelChoice(account: plain.codex, model: "gpt-6.2-sol")).get()
        XCTAssertNil(try plain.saved().projects.first?.conversations.first { $0.id == unpicked }?.modelSelection)
        XCTAssertNil(try plain.saved().lastPickedModel)
        XCTAssertEqual(try XCTUnwrap(plain.workers.last).open?.config?.model, "gpt-6.2-sol")
    }

    func testTheServersModelRequestsReachTheModelAndGetThePicker() async throws {
        let fixture = try PickerFixture()
        defer { fixture.close() }
        let model = try fixture.open()
        let harness = Harness(root: root, model: model)
        try await harness.turnOn()
        let server = harness.server
        let thread = fixture.otherID.uuidString, project = fixture.projectID.uuidString
        func result(_ id: String) -> RemoteResult? { server.commands.compactMap { $0 as? RemoteResult }.last { $0.id == id } }

        server.emit(try event(#"{"type":"model","id":"m1","device":"d","threadID":"\#(thread)"}"#))
        XCTAssertEqual(try XCTUnwrap(result("m1")).picker?.choice, RemoteModelChoice(account: fixture.codex, model: "gpt-6.2-sol"))
        XCTAssertNil(result("m1")?.error)

        let pick = #"{"type":"model","id":"m2","device":"d","threadID":"\#(thread)","change":{"kind":"model","account":"\#(fixture.claude)","model":"claude-opus-4-6"}}"#
        server.emit(try event(pick))
        XCTAssertEqual(result("m2")?.picker?.choice.model, "claude-opus-4-6")
        server.emit(try event(#"{"type":"model","id":"m3","device":"d","threadID":"\#(thread)","change":{"kind":"option","id":"fastMode","value":true}}"#))
        XCTAssertEqual(result("m3")?.picker?.choice.options, ["fastMode": .flag(true)])
        server.emit(try event(#"{"type":"model","id":"m4","device":"d","threadID":"\#(thread)","change":{"kind":"level","level":"ultra"}}"#))
        XCTAssertNotNil(result("m4")?.error, "The device hears why nothing was picked.")
        XCTAssertNil(result("m4")?.picker)
        server.emit(try event(#"{"type":"model","id":"m5","device":"d","threadID":"\#(thread)","change":{"kind":"favorite","account":"\#(fixture.codex)","model":"gpt-6-luna"}}"#))
        XCTAssertNil(result("m5")?.error)
        XCTAssertEqual(model.favoriteModels, [.init(account: fixture.codex, model: "gpt-6-luna")])
        server.emit(try event(#"{"type":"model","id":"m6","device":"d","threadID":"\#(UUID().uuidString)"}"#))
        XCTAssertNotNil(result("m6")?.error)

        // A new thread's picker, for the choice the page holds, then the thread on that choice.
        let choice = #"{"account":"\#(fixture.claude)","model":"claude-opus-4-6","level":"low","options":{"contextWindow":"200k"}}"#
        server.emit(try event(#"{"type":"draftModel","id":"d1","device":"d","projectID":null}"#))
        XCTAssertEqual(result("d1")?.picker?.choice.model, "claude-opus-4-6", "New threads start on the last pick.")
        server.emit(try event(#"{"type":"draftModel","id":"d2","device":"d","projectID":"\#(project)","choice":\#(choice),"change":{"kind":"option","id":"fastMode","value":true}}"#))
        XCTAssertEqual(result("d2")?.picker?.choice,
                       RemoteModelChoice(account: fixture.claude, model: "claude-opus-4-6", level: "low",
                                         options: ["contextWindow": .choice("200k"), "fastMode": .flag(true)]))
        server.emit(try event(#"{"type":"draftModel","id":"d3","device":"d","projectID":"\#(UUID().uuidString)"}"#))
        XCTAssertNotNil(result("d3")?.error)
        server.emit(try event(#"{"type":"create","id":"c1","device":"d","projectID":"\#(project)","text":"Go","model":\#(choice)}"#))
        try await until { result("c1") != nil }
        let started = try XCTUnwrap(result("c1")?.threadID)
        XCTAssertEqual(model.panelThread(started)?.thread.modelSelection?.options, ["contextWindow": .choice("200k")])
        XCTAssertEqual(model.panelThread(started)?.thread.modelSelection?.thinkingLevel, .low)

        // What is no change at all is not read as one.
        XCTAssertThrowsError(try event(#"{"type":"model","id":"m7","device":"d","threadID":"\#(thread)","change":{"kind":"rename"}}"#))
        XCTAssertThrowsError(try event(#"{"type":"model","id":"m8","device":"d","threadID":"\#(thread)","change":{"kind":"option","id":"fastMode","value":1}}"#))
        harness.access.setEnabled(false)
    }

    // MARK: The app

    func testModelMakesRemoteAccessWhenAskedAndItStartsOff() throws {
        let fixture = try ThreadPanelTests.Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        model.findRemoteTailscale = { nil }
        let access = model.remoteAccess
        XCTAssertTrue(access === model.remoteAccess)
        XCTAssertFalse(access.isEnabled)
        XCTAssertEqual(access.state, .off)
        access.start()
        XCTAssertEqual(access.state, .off)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.root.appendingPathComponent(RemoteAccessStore.fileName).path))
    }

    func testSettingsPageIsListedLinkedAndFound() throws {
        XCTAssertEqual(SettingsPage.remote.rawValue, "remote-access")
        XCTAssertEqual(SettingsPage.remote.title, String(localized: "Remote access"))
        XCTAssertTrue(SettingsPage.navigationGroups.flatMap(\.pages).contains(.remote))
        XCTAssertEqual(SettingsDeepLink(url: try XCTUnwrap(URL(string: "tncode://settings/remote-access"))), .page(.remote))
        let availability = SettingsSearchAvailability(hasProjectScope: false, usesCustomSearch: false)
        var search = SettingsSearch()
        search.query = "iphone"
        XCTAssertEqual(search.results(available: availability).first?.page, .remote)
        search.query = "tailscale"
        XCTAssertEqual(search.results(available: availability).first?.page, .remote)
        search.query = "pairing code"
        XCTAssertEqual(search.results(available: availability).first?.id, "remote-access")
    }

    func testAddressBecomesASquareQRCode() throws {
        let image = try XCTUnwrap(RemoteQRCode.image(for: "https://mac.tail1234.ts.net:8443"))
        XCTAssertEqual(image.width, image.height)
        // Version 1 is 21 modules a side; an address needs more.
        XCTAssertGreaterThan(image.width, 21)
        XCTAssertLessThan(image.width, 100)
    }

    // MARK: Helpers

    private func event(_ json: String) throws -> RemoteServerEvent {
        try JSONDecoder().decode(RemoteServerEvent.self, from: Data(json.utf8))
    }

    private func wire(_ command: any Encodable) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(command)) as? [String: Any])
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out", file: file, line: line)
    }
}

/// A workspace on Codex with a thread the Mac shows and one it does not, where Codex and Claude report their models
/// and what each offers, and GitHub Copilot is installed but not signed in.
@MainActor
private final class PickerFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-picker-\(UUID())", isDirectory: true)
    let projectID = UUID()
    let openID = UUID()
    let otherID = UUID()
    private(set) var workers: [DelegationWorker] = []
    private var model: WorkspaceModel?

    let codex = "codex"
    let claude = "claude"
    let copilot = "copilot"

    /// `openIsDraft` leaves the thread the Mac shows unsent, as New thread opens it.
    init(openIsDraft: Bool = false) throws {
        let checkout = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        var state = Workspace()
        state.welcomeCompleted = true
        state.model = .init(provider: .codex, model: "gpt-6.2-sol")
        state.projects = [Project(id: projectID, path: checkout.path, title: "Project", permission: .fullAccess,
            conversations: [Conversation(id: openID, title: "Shown", isDraft: openIsDraft),
                            Conversation(id: otherID, title: "Elsewhere", isDraft: false)],
            selectedConversation: openID)]
        state.selectedProject = projectID
        try WorkspaceStore(root: root).save(state)
    }

    func saved() throws -> Workspace {
        try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: root.appending(path: WorkspaceStore.indexName)))
    }

    /// Opens the workspace with the agents' status checks answered.
    func open() throws -> WorkspaceModel {
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.remote-picker.fixture",
            piAgentDirectory: root.appending(path: "pi"),
            credentialExists: { _ in true }, readCredential: { _ in "fixture-key" },
            makeProcess: { _, _ in self.make() }, makeAgentProcess: { _, _ in self.make() })
        self.model = model
        model.checkAgents()
        let probe = try XCTUnwrap(workers.last)
        for json in [#"""
        {"provider": "codex", "installed": true, "auth": "authenticated", "models": [
          {"id": "gpt-6.2-sol", "name": "GPT-6.2 Sol", "isDefault": true, "efforts": ["low", "high", "ultra"], "defaultEffort": "high", "options": [
            {"id": "serviceTier", "label": "Service Tier", "type": "select", "currentValue": "default", "options": [
              {"id": "default", "label": "Standard"},
              {"id": "priority", "label": "Fast", "description": "2x speed, increased usage"},
              {"id": "ultrafast", "label": "Ultrafast"}]},
            {"id": "cyberAccessProgram", "label": "Cyber Access", "type": "select", "currentValue": "standard",
             "options": [{"id": "standard", "label": "Standard"}, {"id": "daybreakBlue", "label": "Daybreak Blue"}]}]},
          {"id": "gpt-6-luna", "name": "GPT-6 Luna"}]}
        """#, #"""
        {"provider": "claude", "installed": true, "auth": "authenticated", "models": [
          {"id": "claude-opus-4-6", "name": "Claude Opus 4.6", "isDefault": true, "efforts": ["low", "high"], "options": [
            {"id": "fastMode", "label": "Fast Mode", "type": "boolean"},
            {"id": "contextWindow", "label": "Context Window", "type": "select", "currentValue": "1m",
             "options": [{"id": "200k", "label": "200k"}, {"id": "1m", "label": "1M"}]}]},
          {"id": "claude-opus-5-5", "name": "Claude Opus 5.5", "efforts": ["low", "high"], "options": [
            {"id": "ultracode", "label": "Ultracode", "type": "boolean"}]},
          {"id": "claude-haiku-4-5", "name": "Claude Haiku 4.5", "options": [
            {"id": "thinking", "label": "Thinking", "type": "boolean", "currentValue": true}]}]}
        """#, #"""
        {"provider": "copilot", "installed": true, "auth": "unauthenticated", "models": [{"id": "auto", "name": "Auto", "isDefault": true}]}
        """#] {
            probe.emit(.agentStatus(try JSONDecoder().decode(AgentStatus.self, from: Data(json.utf8))))
        }
        probe.emit(.statusDone)
        return model
    }

    private func make() -> DelegationWorker {
        let worker = DelegationWorker()
        workers.append(worker)
        return worker
    }

    func close() {
        _ = model?.terminate()
        model = nil
        try? FileManager.default.removeItem(at: root)
    }
}

/// What a feed sent, for a closure to add to.
@MainActor
private final class Sent {
    var commands: [any Encodable] = []
}

@MainActor
private final class FakeRemoteServer: RemoteServerConnection {
    var onEvent: ((RemoteServerEvent) -> Void)?
    var onClose: (() -> Void)?
    private(set) var commands: [any Encodable] = []
    private(set) var closed = false

    var configures: [RemoteConfigure] { commands.compactMap { $0 as? RemoteConfigure } }

    func send(_ command: any Encodable) throws { commands.append(command) }
    func close() { closed = true }
    func emit(_ event: RemoteServerEvent) { onEvent?(event) }
}

/// A `tailscale` that keeps a Serve configuration: plain proxies by HTTPS port, and ports that serve something else.
private final class FakeTailscale: @unchecked Sendable {
    static let running = #"{"BackendState":"Running","Self":{"DNSName":"Mac.Tail1234.ts.net."},"CertDomains":["mac.tail1234.ts.net"]}"#
    static let withoutCertificates = #"{"BackendState":"Running","Self":{"DNSName":"mac.tail1234.ts.net."},"CertDomains":null}"#
    static let stopped = #"{"BackendState":"Stopped","Self":{"DNSName":""}}"#

    private let lock = NSLock()
    private var state = (status: FakeTailscale.running, proxies: [Int: String](), other: Set<Int>(),
                         failure: (status: Int32, error: String)?.none, calls: [[String]](), holdsServe: false)

    var status: String {
        get { lock.withLock { state.status } }
        set { lock.withLock { state.status = newValue } }
    }
    var proxies: [Int: String] {
        get { lock.withLock { state.proxies } }
        set { lock.withLock { state.proxies = newValue } }
    }
    var other: Set<Int> {
        get { lock.withLock { state.other } }
        set { lock.withLock { state.other = newValue } }
    }
    /// Every command fails this way while set.
    var failure: (status: Int32, error: String)? {
        get { lock.withLock { state.failure } }
        set { lock.withLock { state.failure = newValue } }
    }
    /// While set, a `serve --bg` call has started but has not taken effect yet.
    var holdsServe: Bool {
        get { lock.withLock { state.holdsServe } }
        set { lock.withLock { state.holdsServe = newValue } }
    }
    var calls: [[String]] { lock.withLock { state.calls } }

    var cli: TailscaleCLI {
        TailscaleCLI { [self] arguments in
            lock.withLock { state.calls.append(arguments) }
            while arguments.contains("--bg"), holdsServe { try await Task.sleep(for: .milliseconds(2)) }
            return try run(arguments)
        }
    }

    private func run(_ arguments: [String]) throws -> TailscaleCLI.Output {
        try lock.withLock {
            if let failure = state.failure { return .init(status: failure.status, output: Data(), error: failure.error) }
            func port() throws -> Int {
                let flag = try XCTUnwrap(arguments.first { $0.hasPrefix("--https=") })
                return try XCTUnwrap(Int(flag.dropFirst("--https=".count)))
            }
            var output = Data()
            switch arguments {
            case ["status", "--json"]:
                output = Data(state.status.utf8)
            case ["serve", "status", "--json"]:
                var tcp: [String: Any] = [:]
                var web: [String: Any] = [:]
                for (port, target) in state.proxies {
                    tcp["\(port)"] = ["HTTPS": true]
                    web["mac.tail1234.ts.net:\(port)"] = ["Handlers": ["/": ["Proxy": target]]]
                }
                for port in state.other {
                    tcp["\(port)"] = ["HTTPS": true]
                    web["mac.tail1234.ts.net:\(port)"] = ["Handlers": ["/": ["Path": "/tmp/site"]]]
                }
                output = try JSONSerialization.data(withJSONObject: tcp.isEmpty ? [:] : ["TCP": tcp, "Web": web])
            case _ where arguments.starts(with: ["serve", "--bg", "--yes"]):
                state.proxies[try port()] = try XCTUnwrap(arguments.last)
            case _ where arguments.last == "off":
                state.proxies[try port()] = nil
            default:
                return .init(status: 2, output: Data(), error: "unknown command")
            }
            return .init(status: 0, output: output, error: "")
        }
    }
}

@MainActor
private final class Harness {
    final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    let tailscale = FakeTailscale()
    let clock = Clock()
    var servers: [FakeRemoteServer] = []
    var hasTailscale = true
    private var made: RemoteAccess?

    var access: RemoteAccess { made! }

    var server: FakeRemoteServer { servers[servers.count - 1] }

    init(root: URL, model: WorkspaceModel? = nil) {
        let clock = self.clock
        made = RemoteAccess(root: root, model: model, appName: "tncode", isDev: false, now: { clock.now },
            makeServer: { [unowned self] in
                let server = FakeRemoteServer()
                self.servers.append(server)
                return server
            },
            findTailscale: { [unowned self] in self.hasTailscale ? self.tailscale.cli : nil })
    }

    /// Turns remote access on and waits until its address is ready.
    func turnOn(file: StaticString = #filePath, line: UInt = #line) async throws {
        access.setEnabled(true)
        server.emit(.listening(port: try XCTUnwrap(access.settings.port)))
        for _ in 0..<400 where access.state == .starting {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .ready = access.state else {
            XCTFail("Remote access is \(access.state).", file: file, line: line)
            return
        }
    }
}
