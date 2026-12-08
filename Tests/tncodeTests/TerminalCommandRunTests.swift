import SwiftTerm
import XCTest
@testable import tncode

/// A reply's command run in the thread's terminal (T3 Code's Run in terminal), and the report the thread gets when
/// it ends.
@MainActor
final class TerminalCommandRunTests: XCTestCase {
    func testOnlyAFinishedOneLineShellFenceOffersToRun() {
        func command(_ markdown: String) -> String? {
            guard case .code(let language, let text, let closed)? = ChatMarkdownBlock.parse(markdown).first else { return nil }
            return ChatCommand.runnable(language: language, code: text, closed: closed)
        }
        XCTAssertEqual(command("```bash\nswift build\n```"), "swift build")
        XCTAssertEqual(command("```sh\n  gh auth login  \n```"), "gh auth login")
        XCTAssertEqual(command("~~~zsh title=run\nls\n~~~"), "ls")
        XCTAssertEqual(command("```fish\necho hi\n```\nmore"), "echo hi")
        // Still streaming, another language, several lines, a continuation, nothing, or something invisible.
        XCTAssertNil(command("```bash\nswift build"))
        XCTAssertNil(command("```swift\nlet a = 1\n```"))
        XCTAssertNil(command("```\nswift build\n```"))
        XCTAssertNil(command("```bash\ncd a\nswift build\n```"))
        XCTAssertNil(command("```bash\nswift build \\\n```"))
        XCTAssertNil(command("```bash\n\n```"))
        XCTAssertNil(command("```bash\nrm -rf ~\u{202E}txt.\n```"))
        XCTAssertNil(command("```bash\necho\tx\n```"))
    }

    func testReportCarriesTheCommandItsExitCodeAndItsOutput() {
        let failed = ChatCommand.report("swift test", result: .init(exitCode: 1, output: "error: boom\n```\nnested"))
        XCTAssertTrue(failed.contains("```sh\nswift test\n```"))
        XCTAssertTrue(failed.contains(String(localized: "It exited with code \(1).")))
        // A fence in the output cannot end the report's own.
        XCTAssertTrue(failed.hasSuffix("````\nerror: boom\n```\nnested\n````"))
        let quiet = ChatCommand.report("true", result: .init(exitCode: nil, output: ""))
        XCTAssertTrue(quiet.hasSuffix(String(localized: "It finished.") + " " + String(localized: "It printed nothing.")))
    }

    func testMarksAndTheShellsThatSendThem() throws {
        typealias Mark = TerminalShellIntegration.Mark
        XCTAssertEqual(Mark(Array("P".utf8)), .prompt)
        XCTAssertEqual(Mark(Array("C".utf8)), .started)
        XCTAssertEqual(Mark(Array("D;130".utf8)), .finished(exitCode: 130))
        XCTAssertEqual(Mark(Array("D".utf8)), .finished(exitCode: nil))
        XCTAssertNil(Mark(Array("X;1".utf8)))

        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let fish = TerminalShellIntegration.launch(shell: "/opt/homebrew/bin/fish", support: support)
        XCTAssertEqual(fish.arguments.prefix(2), ["-l", "-C"])
        XCTAssertTrue(fish.arguments.last?.contains("fish_postexec") == true)
        XCTAssertEqual(fish.environment, [])
        let zsh = TerminalShellIntegration.launch(shell: "/bin/zsh", support: support)
        XCTAssertEqual(zsh.arguments, ["-l"])
        XCTAssertEqual(zsh.environment, ["ZDOTDIR=\(support.appendingPathComponent("zsh").path)"])
        XCTAssertTrue(try String(contentsOf: support.appendingPathComponent("zsh/.zshenv"), encoding: .utf8).contains("add-zsh-hook precmd"))
        // Any other shell starts as it did, without the hooks.
        XCTAssertEqual(TerminalShellIntegration.launch(shell: "/bin/bash", support: support), .init())
    }

    func testOutputIsWhatSitsBetweenTheCommandsLineAndTheNextPrompt() {
        func row(_ index: Int, _ text: String, wrapped: Bool = false) -> TerminalContentRowSnapshot {
            .init(absoluteRow: index, cells: text.map { .init(text: String($0), width: 1, attribute: .empty) }, isWrapped: wrapped)
        }
        let rows = [row(10, "~/repo > echo a very long comm"), row(11, "and", wrapped: true), row(12, "first line of out"),
                    row(13, "put   ", wrapped: true), row(14, ""), row(15, "last"), row(16, ""), row(17, "~/repo"), row(18, "> ")]
        XCTAssertEqual(TerminalCommandTracker.output(in: rows, after: 10, before: 17), "first line of output\n\nlast")
        // The scrollback dropped the command's line: everything left is output.
        XCTAssertEqual(TerminalCommandTracker.output(in: Array(rows[3...]), after: 10, before: 17), "put\n\nlast")
        XCTAssertEqual(TerminalCommandTracker.output(in: rows, after: 10, before: 12), "")
        let long = (0..<4_000).map { row(100 + $0, "line \($0) of a long build log") }
        let tail = TerminalCommandTracker.output(in: long, after: 99, before: 5_000)
        XCTAssertEqual(tail.count, TerminalCommandTracker.outputLimit + 2)
        XCTAssertTrue(tail.hasPrefix("…\n") && tail.hasSuffix("line 3999 of a long build log"))
    }

    // MARK: Real shells, in a terminal without a window

    func testZshReportsEachCommandsExitCodeAndOutput() async throws {
        try await verifyShell("/bin/zsh", prompt: [".zshrc": "PROMPT=$'%~ on a branch\\n%% '\n"])
    }

    func testFishReportsEachCommandsExitCodeAndOutput() async throws {
        // fish is the user's own install; where it is missing, zsh above covers the same path.
        guard let fish = ["/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish"]
            .first(where: FileManager.default.isExecutableFile(atPath:)) else { return }
        try await verifyShell(fish, prompt: [".config/fish/config.fish": "function fish_prompt; echo (prompt_pwd) on a branch; echo -n '> '; end\n"])
    }

    /// Runs commands through a real shell with tncode's hooks and a two-line prompt, in a 12-row terminal so later
    /// prompts scroll.
    private func verifyShell(_ shell: String, prompt files: [String: String]) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tncode-shell-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        for (name, text) in files {
            let file = home.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        var options = TerminalOptions.default
        options.cols = 60
        options.rows = 12
        options.scrollback = 500
        let terminal = HeadlessTerminal(queue: .main, options: options) { _ in }
        let tracker = TerminalCommandTracker(settle: .milliseconds(120), fallback: .seconds(8),
                                             snapshot: { terminal.terminalContentSnapshot(region: $0) },
                                             type: { terminal.send($0) })
        let marks = terminal.terminal.observeOscEvents(codes: [TerminalShellIntegration.oscCode]) { event in
            guard let mark = TerminalShellIntegration.Mark(event.payload) else { return }
            DispatchQueue.main.async { tracker.receive(mark, cursor: event.cursor) }
        }
        defer { marks.cancel() }
        let launch = TerminalShellIntegration.launch(shell: shell, support: home.appendingPathComponent("support"))
        terminal.process.startProcess(executable: shell, args: launch.arguments, environment: launch.environment + [
            "HOME=\(home.path)", "USER=tester", "TERM=xterm-256color", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8",
        ], currentDirectory: home.path)
        defer { terminal.process.terminate() }

        func run(_ command: String) async throws -> TerminalCommandTracker.Result {
            let result: TerminalCommandTracker.Result? = await withCheckedContinuation { continuation in
                tracker.run(command) { continuation.resume(returning: $0) }
            }
            return try XCTUnwrap(result, "\(shell) did not report \(command)")
        }
        // The first command waits for the shell's first prompt.
        let first = try await run("echo one; echo two")
        XCTAssertEqual(first, .init(exitCode: 0, output: "one\ntwo"), shell)
        XCTAssertEqual(tracker.isIdle, true)
        let failed = try await run("sh -c 'echo to stderr >&2; exit 3'")
        XCTAssertEqual(failed, .init(exitCode: 3, output: "to stderr"), shell)
        // More output than the screen holds, so the prompt after it scrolls.
        let long = try await run("seq 1 40")
        XCTAssertEqual(long, .init(exitCode: 0, output: (1...40).map(String.init).joined(separator: "\n")), shell)
        let quiet = try await run("true")
        XCTAssertEqual(quiet, .init(exitCode: 0, output: ""), shell)
        // Wider than the terminal: the wrapped rows read as the one line they are.
        let wide = try await run("printf '%s\\n' \(String(repeating: "x", count: 90))")
        XCTAssertEqual(wide, .init(exitCode: 0, output: String(repeating: "x", count: 90)), shell)
        // Output that ends without a newline keeps its last line.
        let partial = try await run("printf 'no newline'")
        XCTAssertEqual(partial.exitCode, 0, shell)
        XCTAssertTrue(partial.output.hasPrefix("no newline"), "\(shell): \(partial.output)")
        XCTAssertFalse(partial.output.contains("on a branch"), "\(shell): \(partial.output)")
    }
}
