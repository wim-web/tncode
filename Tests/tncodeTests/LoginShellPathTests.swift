import XCTest
@testable import tncode

final class LoginShellPathTests: XCTestCase {
    func testSlowProfileFallsBackToInheritedPathAndStandardLocations() async throws {
        let shell = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try "#!/bin/sh\nexec /bin/sleep 5\n".write(to: shell, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: shell) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
        let start = ContinuousClock.now
        let environment = await LoginShellEnvironment.read(inherited: ["SHELL": shell.path, "PATH": "/custom/bin"],
                                                          timeout: .milliseconds(100))
        XCTAssertLessThan(start.duration(to: .now), .seconds(4))
        let paths = try XCTUnwrap(environment["PATH"]).split(separator: ":")
        XCTAssertEqual(paths.first, "/custom/bin")
        XCTAssertTrue(paths.contains("/opt/homebrew/bin"))
        XCTAssertTrue(paths.contains("/opt/local/bin"))
    }

    @MainActor
    func testGitHubGitAndPiShareOneLoginShellPath() async throws {
        let manager = FileManager.default
        let fixtureKey = "TNCODE_TEST_LOGIN_SHELL_FIXTURE"
        if let directory = ProcessInfo.processInfo.environment[fixtureKey] {
            let reader = GitHubReader(directory: directory)
            async let gh = reader.capture(["--version"], for: .pullRequests)
            async let git = GitWorkspace(path: directory).run(["-c", "alias.probe=!tncode-path-probe", "probe"])
            let outputs = try await (gh, git)
            XCTAssertEqual(String(decoding: outputs.0.bytes, as: UTF8.self), "from login PATH\n")
            XCTAssertEqual(String(decoding: outputs.1.output.bytes, as: UTF8.self), "from login PATH\n")
            await LoginShellEnvironment.load()
            let path = try XCTUnwrap(LoginShellEnvironment.available["PATH"]).split(separator: ":")
            XCTAssertEqual(path.first, Substring(directory))
            XCTAssertTrue(path.contains("/tncode-launch-only"))
            let config = URL(fileURLWithPath: directory).appendingPathComponent("pi")
            let worker = try PiProcess(config: config, cwd: directory, executable: URL(fileURLWithPath: "/bin/sh"),
                                       arguments: ["-c", "tncode-path-probe > \"$PI_CODING_AGENT_DIR/output\""])
            defer { worker.close() }
            let finished = expectation(description: "Pi helper exited")
            worker.onClose = { finished.fulfill() }
            await fulfillment(of: [finished], timeout: 5)
            XCTAssertEqual(try String(contentsOf: config.appendingPathComponent("output"), encoding: .utf8), "from login PATH\n")
            return
        }

        // A fresh process has no cached shell environment from other tests.
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("aqua.yaml"))
        try """
        export PATH="$ZDOTDIR:/usr/bin:/bin"
        export AQUA_GLOBAL_CONFIG="$ZDOTDIR/aqua.yaml"
        export TNCODE_PROFILE_ONLY=1
        echo loaded >> "$ZDOTDIR/profile-reads"
        """.write(to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        for (name, body) in [
            ("gh", "exec tncode-path-probe"),
            ("tncode-path-probe", "test -f \"$AQUA_GLOBAL_CONFIG\" && test -z \"$TNCODE_PROFILE_ONLY\" && echo 'from login PATH'"),
        ] {
            let file = root.appendingPathComponent(name)
            try ("#!/bin/sh\n" + body + "\n").write(to: file, atomically: true, encoding: .utf8)
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }

        let test = Process()
        test.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        test.arguments = ["xctest", "-XCTest", "\(String(reflecting: Self.self))/\(#function.dropLast(2))",
                          Bundle(for: Self.self).bundlePath]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/usr/bin:/bin:/tncode-launch-only"
        environment["SHELL"] = "/bin/zsh"
        environment["ZDOTDIR"] = root.path
        environment[fixtureKey] = root.path
        test.environment = environment
        try test.run()
        test.waitUntilExit()
        XCTAssertEqual(test.terminationStatus, 0)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("profile-reads"), encoding: .utf8), "loaded\n")
    }
}
