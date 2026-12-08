import Foundation
import SwiftTerm
import SwiftUI

/// A command from a reply's code block, run in the thread's terminal (T3 Code's Run in terminal). Beyond T3 Code, the
/// thread hears how it ended: once the command is done, its exit code and output go to the thread as the next
/// message, so the agent carries on without anyone copying the output over.
enum ChatCommand {
    private static let shells: Set<String> = ["sh", "bash", "zsh", "fish", "shell", "powershell", "pwsh"]

    /// The command a code block offers to run, as T3 Code's MarkdownCodeBlock decides: a closed shell fence holding
    /// one line, with nothing invisible in it that could make the terminal receive something else than what shows.
    static func runnable(language: String?, code: String, closed: Bool) -> String? {
        guard closed, let language = PullRequestMarkdownSyntax.languageName(language), shells.contains(language) else { return nil }
        let command = code.trimmingCharacters(in: .whitespaces)
        guard !command.isEmpty, !command.hasSuffix("\\"),
              !code.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
              }) else { return nil }
        return command
    }

    /// How a command ended, as the thread's next message. The output keeps its end, where a failure says why.
    static func report(_ command: String, result: TerminalCommandTracker.Result) -> String {
        func fenced(_ text: String, _ language: String = "") -> String {
            let longest = text.split(omittingEmptySubsequences: true, whereSeparator: { $0 != "`" }).map(\.count).max() ?? 0
            let fence = String(repeating: "`", count: max(3, longest + 1))
            return "\(fence)\(language)\n\(text)\n\(fence)"
        }
        var parts = [String(localized: "I ran this command in the thread's terminal:"), fenced(command, "sh")]
        let ending = result.exitCode.map { String(localized: "It exited with code \($0).") }
            ?? String(localized: "It finished.")
        if result.output.isEmpty {
            parts.append(ending + " " + String(localized: "It printed nothing."))
        } else {
            parts.append(ending + " " + String(localized: "Its output:"))
            parts.append(fenced(result.output))
        }
        return parts.joined(separator: "\n\n")
    }
}

private struct RunChatCommandKey: EnvironmentKey {
    static let defaultValue: (@MainActor (String) -> Void)? = nil
}

extension EnvironmentValues {
    /// Runs a command from a reply in the open thread's terminal; nil where a reply's commands cannot run.
    var runChatCommand: (@MainActor (String) -> Void)? {
        get { self[RunChatCommandKey.self] }
        set { self[RunChatCommandKey.self] = newValue }
    }
}

/// What tncode adds to a terminal's shell so it says when it shows a prompt, starts a command and ends one, with the
/// command's exit code: an OSC sequence of tncode's own, which leaves the shell's OSC 133 marks to the terminal.
enum TerminalShellIntegration {
    static let oscCode = 6973

    enum Mark: Equatable {
        /// The shell is about to show a prompt.
        case prompt
        case started
        case finished(exitCode: Int?)

        init?(_ payload: [UInt8]) {
            let fields = String(decoding: payload, as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false)
            switch fields.first {
            case "P": self = .prompt
            case "C": self = .started
            case "D": self = .finished(exitCode: fields.dropFirst().first.flatMap { Int($0) })
            default: return nil
            }
        }
    }

    struct Launch: Equatable {
        var arguments = ["-l"]
        /// `NAME=value` entries added to the shell's environment.
        var environment: [String] = []
    }

    private static let fish = """
    function __tncode_prompt --on-event fish_prompt; printf '\\e]\(oscCode);P\\a'; end; \
    function __tncode_preexec --on-event fish_preexec; printf '\\e]\(oscCode);C\\a'; end; \
    function __tncode_postexec --on-event fish_postexec; printf '\\e]\(oscCode);D;%s\\a' $status; end
    """

    /// zsh reads this in place of the user's `.zshenv`: it hands `ZDOTDIR` back, so every later startup file is the
    /// user's own, reads their `.zshenv`, and adds the hooks to an interactive shell.
    private static let zshenv = """
    if [[ -n "${TNCODE_USER_ZDOTDIR+x}" ]]; then
      export ZDOTDIR="$TNCODE_USER_ZDOTDIR"
    else
      unset ZDOTDIR
    fi
    unset TNCODE_USER_ZDOTDIR
    [[ -r "${ZDOTDIR:-$HOME}/.zshenv" ]] && source "${ZDOTDIR:-$HOME}/.zshenv"
    if [[ -o interactive ]]; then
      autoload -Uz add-zsh-hook
      __tncode_precmd() { printf '\\e]\(oscCode);D;%s\\a\\e]\(oscCode);P\\a' "$?" }
      __tncode_preexec() { printf '\\e]\(oscCode);C\\a' }
      add-zsh-hook precmd __tncode_precmd
      add-zsh-hook preexec __tncode_preexec
    fi

    """

    /// How `shell` starts with the hooks: fish takes them as an init command, zsh from a `.zshenv` in `support`.
    /// Any other shell starts as before, and its commands run without the thread hearing how they end.
    static func launch(shell: String, userZDOTDIR: String? = nil,
                       support: URL = FileManager.default.temporaryDirectory.appendingPathComponent("tncode-shell-integration")) -> Launch {
        switch URL(fileURLWithPath: shell).lastPathComponent {
        case "fish":
            return Launch(arguments: ["-l", "-C", fish])
        case "zsh":
            let folder = support.appendingPathComponent("zsh", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try Data(zshenv.utf8).write(to: folder.appendingPathComponent(".zshenv"), options: .atomic)
            } catch {
                return Launch()
            }
            return Launch(environment: ["ZDOTDIR=\(folder.path)"] + (userZDOTDIR.map { ["TNCODE_USER_ZDOTDIR=\($0)"] } ?? []))
        default:
            return Launch()
        }
    }
}

/// Follows one terminal's shell through its marks, types a command at its prompt, and reads what the command printed
/// from the terminal once the next prompt shows.
///
/// The marks arrive after the terminal has drawn on, each with the cursor's row on screen when the shell sent it, so
/// rows are settled against a snapshot taken once the terminal is quiet: the command's line is the one the cursor
/// sat on when it was typed, and its output ends where the next prompt starts.
@MainActor
final class TerminalCommandTracker {
    struct Result: Equatable {
        /// Nil when the shell did not say.
        let exitCode: Int?
        let output: String
    }

    /// The most a report carries of a command's output, from its end.
    static let outputLimit = 30_000

    private enum Phase {
        case waiting
        case typed(row: Int)
        case running(row: Int)
        case finished(row: Int, exitCode: Int?, cursor: Position)
    }

    private struct Run {
        let command: String
        let completion: (Result?) -> Void
        var phase = Phase.waiting
    }

    private let snapshot: (TerminalContentRegion) -> TerminalContentSnapshot?
    private let type: (String) -> Void
    private let settle: Duration
    private let fallback: Duration
    private var run: Run?
    private var pending: Task<Void, Never>?
    /// Whether the shell sends marks at all.
    private(set) var integrated = false
    private var atPrompt = false
    /// The screen row the shell was on when it announced its latest prompt.
    private var promptRow: Int?
    /// How many rows a prompt takes above the line it reads input on: the least seen on a prompt that did not
    /// scroll the screen while it was drawn. Too few leaves a prompt's row in a report; too many would cut output.
    private var promptLead: Int?

    /// `snapshot` copies the terminal's rows and `type` sends it input. A command is typed, and its output read,
    /// `settle` after the shell's prompt mark, when the prompt is drawn. A shell that sends no mark within `fallback`
    /// gets the command typed anyway.
    init(settle: Duration = .milliseconds(150), fallback: Duration = .seconds(3),
         snapshot: @escaping (TerminalContentRegion) -> TerminalContentSnapshot?, type: @escaping (String) -> Void) {
        self.snapshot = snapshot
        self.type = type
        self.settle = settle
        self.fallback = fallback
    }

    /// Whether the shell sits at its prompt with no command of the chat's under way, or nil for a shell that sends
    /// no marks.
    var isIdle: Bool? { integrated ? atPrompt && run == nil : nil }

    /// Types `command` at the shell's prompt. `completion` gets how it ended, or nil when the shell does not say or
    /// the terminal closed first.
    func run(_ command: String, completion: @escaping (Result?) -> Void) {
        guard run == nil else { return completion(nil) }
        run = Run(command: command, completion: completion)
        if atPrompt {
            after(settle) { $0.typeCommand() }
        } else {
            // A shell that just started has yet to show its first prompt; one without the hooks never says.
            after(fallback) { $0.typeUntracked() }
        }
    }

    func receive(_ mark: TerminalShellIntegration.Mark, cursor: Position) {
        integrated = true
        switch mark {
        case .prompt:
            atPrompt = true
            promptRow = cursor.row
            switch run?.phase {
            case .waiting: after(settle) { $0.typeCommand() }
            case .finished: after(settle) { $0.finish() }
            default: break
            }
        case .started:
            atPrompt = false
            if case .typed(let row) = run?.phase { run?.phase = .running(row: row) }
        case .finished(let exitCode):
            if case .running(let row) = run?.phase {
                run?.phase = .finished(row: row, exitCode: exitCode, cursor: cursor)
                // The prompt mark follows at once; without it the output is read anyway.
                after(fallback) { $0.finish() }
            }
        }
    }

    /// The terminal closed: a command still under way ends without a report.
    func cancel() {
        pending?.cancel()
        pending = nil
        let ended = run
        run = nil
        ended?.completion(nil)
    }

    private func after(_ delay: Duration, _ action: @escaping (TerminalCommandTracker) -> Void) {
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self else { return }
            self.pending = nil
            action(self)
        }
    }

    private func typeUntracked() {
        guard let current = run, case .waiting = current.phase else { return }
        run = nil
        type(current.command + "\r")
        current.completion(nil)
    }

    private func typeCommand() {
        guard let current = run, case .waiting = current.phase, let rows = snapshot(.viewport) else { return }
        measurePrompt(rows, partialLine: false)
        run?.phase = .typed(row: rows.cursorRow)
        type(current.command + "\r")
    }

    /// A prompt that ends above the screen's last row did not scroll while it was drawn, so the rows between its
    /// mark and the cursor are its own, less the row of a line the command left without a newline: the shell marks
    /// that line and moves on to the next row before it draws.
    private func measurePrompt(_ rows: TerminalContentSnapshot, partialLine: Bool) {
        let cursor = rows.cursorRow - rows.liveTopRow
        guard let promptRow, cursor < rows.dimensions.rows - 1 else { return }
        let lead = max(0, cursor - promptRow - (partialLine ? 1 : 0))
        promptLead = min(promptLead ?? lead, lead)
    }

    private func finish() {
        guard let current = run, case .finished(let row, let exitCode, let cursor) = current.phase else { return }
        run = nil
        guard let rows = snapshot(.rows(row..<Int.max)) else { return current.completion(nil) }
        // Output that ended without a newline was still on the cursor's row when the shell announced its prompt.
        let partialLine = cursor.col > 0 && cursor.row == promptRow
        measurePrompt(rows, partialLine: partialLine)
        let screenCursor = rows.cursorRow - rows.liveTopRow
        // A prompt drawn at the bottom scrolled the screen by an unknown count, so it shows at least this much.
        let seen = promptRow.map { screenCursor - $0 - (partialLine ? 1 : 0) } ?? 0
        let end = rows.cursorRow - max(promptLead ?? 0, seen, 0)
        current.completion(Result(exitCode: exitCode, output: Self.output(in: rows.rows, after: row, before: end)))
    }

    /// The text between the logical line that starts at row `after`, which holds the prompt and the command typed
    /// at it, and row `before`. Wrapped rows join into the line they continue.
    static func output(in rows: [TerminalContentRowSnapshot], after start: Int, before end: Int) -> String {
        // Rows the scrollback dropped took the command's line with them; what is left is all output.
        var first = start + 1
        for row in rows where row.absoluteRow > start {
            guard row.absoluteRow == first, row.isWrapped else { break }
            first += 1
        }
        var lines: [String] = []
        for row in rows where row.absoluteRow >= first && row.absoluteRow < end {
            if row.isWrapped, !lines.isEmpty {
                lines[lines.count - 1] += row.text
            } else {
                lines.append(row.text)
            }
        }
        var text = lines.map { line in
            var line = Substring(line)
            while line.last == " " || line.last == "\0" { line.removeLast() }
            return String(line)
        }
        while text.last?.isEmpty == true { text.removeLast() }
        while text.first?.isEmpty == true { text.removeFirst() }
        let joined = text.joined(separator: "\n")
        guard joined.count > outputLimit else { return joined }
        return "…\n" + joined.suffix(outputLimit)
    }
}
