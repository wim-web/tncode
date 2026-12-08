import AppKit
import Darwin
import SwiftTerm
import SwiftUI

enum TerminalPreference {
    static let confirmClose = "confirmTerminalClose"
    static let defaultConfirmClose = true
}

struct ThreadTerminal: View {
    static let maxPanesPerGroup = 4

    enum Command {
        case new, split, splitVertical, close

        /// Nil for close: its keys hide the terminal instead (terminal.toggle), and only its buttons end the shell.
        var keybinding: KeybindingCommand? {
            switch self {
            case .new: .terminalNew
            case .split: .terminalSplit
            case .splitVertical: .terminalSplitVertical
            case .close: nil
            }
        }

        /// The key `TerminalSessionView.handleShortcut` runs the command with while a terminal has focus.
        func shortcut(in keybindings: KeybindingConfig) -> String? {
            keybinding.flatMap { keybindings.label(for: $0, in: TerminalSessionView.keybindingContext) }
        }
    }

    let location: ThreadTerminalLocation
    let number: Int
    let visible: Bool
    let focusRequest: Int?
    let onFocus: () -> Void
    let onCycle: (Int) -> Bool
    var identifier: String? = nil
    var onCommand: ((Command) -> Void)? = nil
    /// terminal.toggle while this terminal has focus: hides the drawer or panel it sits in.
    var onHide: (() -> Void)? = nil

    static func hasFocus(in window: NSWindow) -> Bool {
        window.firstResponder is TerminalSessionView
    }

    var body: some View {
        TerminalHost(terminal: self)
    }

    private struct TerminalHost: NSViewRepresentable {
        let terminal: ThreadTerminal

        func makeNSView(context: Context) -> TerminalSessionView {
            let view = TerminalSessionView(frame: NSRect(x: 0, y: 0, width: 360, height: TerminalDrawerHeight.defaultContent))
            view.font = context.environment.t3Typography.terminalNSFont
            view.isHidden = true
            view.setAccessibilityRole(.textArea)
            view.setAccessibilityLabel(String(localized: "Terminal \(terminal.number)"))
            view.number = terminal.number
            view.start(in: terminal.location)
            return view
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: TerminalSessionView, context: Context) -> CGSize? {
            proposal.replacingUnspecifiedDimensions()
        }

        func updateNSView(_ view: TerminalSessionView, context: Context) {
            let font = context.environment.t3Typography.terminalNSFont
            if view.font != font { view.font = font }
            view.onFocus = terminal.onFocus
            view.onCycle = terminal.onCycle
            view.onCommand = terminal.onCommand
            view.onHide = terminal.onHide
            view.setAccessibilityIdentifier(terminal.identifier ??
                (terminal.focusRequest != nil ? "thread-terminal" : "terminal-pane-\(terminal.number)"))
            view.setPresentation(terminal.visible, focusRequest: terminal.focusRequest)
        }

        static func dismantleNSView(_ terminal: TerminalSessionView, coordinator: ()) {
            terminal.onFocus = nil
            terminal.onCycle = nil
            terminal.onCommand = nil
            terminal.onHide = nil
            terminal.setPresentation(false, focusRequest: nil)
            terminal.closeSession()
        }
    }
}

struct ThreadTerminalKeyboard: View {
    var keybindings = KeybindingConfig.defaults

    var body: some View {
        WindowKeyMonitor { event, window in
            guard window.attachedSheet == nil, NSApp.modalWindow == nil,
                  let terminal = window.firstResponder as? TerminalSessionView else { return false }
            return terminal.handleShortcut(event, keybindings: keybindings)
        }
    }
}

final class TerminalSessionView: LocalProcessTerminalView {
    private static let sessions = NSHashTable<TerminalSessionView>.weakObjects()
    private var threadID: UUID?
    var onFocus: (() -> Void)?
    var onCycle: ((Int) -> Bool)?
    var onCommand: ((ThreadTerminal.Command) -> Void)?
    var onHide: (() -> Void)?
    private var presented = false
    private var focusRequest: Int?
    /// The terminal's number in its thread, which the drawer and the right panel count together.
    var number = 0
    private var marks: TerminalOscObservation?
    /// Follows the shell's commands, for the ones a reply's Run in terminal types here (TerminalCommandRun.swift).
    private(set) lazy var commands = TerminalCommandTracker(
        snapshot: { [weak self] in self?.terminalContentSnapshot(region: $0) },
        type: { [weak self] in self?.send(txt: $0) })

    private struct PaneKey: Hashable {
        let thread: UUID
        let number: Int
    }

    /// Commands waiting for a terminal the drawer has yet to show.
    private static var pendingRuns: [PaneKey: (command: String, completion: (TerminalCommandTracker.Result?) -> Void)] = [:]

    private static func session(in thread: UUID, pane: Int) -> TerminalSessionView? {
        sessions.allObjects.first { $0.threadID == thread && $0.number == pane }
    }

    /// Whether a command typed into this terminal now would reach its shell's prompt: the shell runs and has no
    /// command under way. A terminal not shown yet starts with a prompt.
    static func canRunCommand(in thread: UUID, pane: Int) -> Bool {
        guard let session = session(in: thread, pane: pane) else { return true }
        guard session.process.running else { return false }
        return session.commands.isIdle ?? !shellHasChildren(session.process.shellPid)
    }

    /// Types `command` at the prompt of a thread's terminal, also one that opens after this call. `completion` gets
    /// how the command ended, or nil when the shell does not say or the terminal closed first.
    static func runCommand(_ command: String, in thread: UUID, pane: Int,
                           completion: @escaping (TerminalCommandTracker.Result?) -> Void) {
        if let session = session(in: thread, pane: pane) {
            session.commands.run(command, completion: completion)
        } else {
            let key = PaneKey(thread: thread, number: pane)
            pendingRuns.removeValue(forKey: key)?.completion(nil)
            pendingRuns[key] = (command, completion)
        }
    }

    static func hasRunningJobs(in thread: UUID) -> Bool {
        sessions.allObjects.contains { view in
            view.threadID == thread && view.process.running && shellHasChildren(view.process.shellPid)
        }
    }

    /// How many of each thread's terminals run a process in their shell, for the sidebar's running terminals.
    static func runningJobsByThread() -> [UUID: Int] {
        sessions.allObjects.reduce(into: [:]) { counts, view in
            guard let thread = view.threadID, view.process.running, shellHasChildren(view.process.shellPid) else { return }
            counts[thread, default: 0] += 1
        }
    }

    /// Whether any terminal's shell still runs, so one could start a process.
    static var hasLiveSessions: Bool { sessions.allObjects.contains { $0.process.running } }

    /// Each running terminal's shell and its thread, so Thread details' Servers can attribute what it starts.
    static func runningShells() -> [ThreadServerDiscovery.TerminalShell] {
        sessions.allObjects.compactMap { view in
            guard let thread = view.threadID, view.process.running, view.process.shellPid > 0 else { return nil }
            return ThreadServerDiscovery.TerminalShell(threadID: thread, pid: view.process.shellPid)
        }
    }

    static func shellHasChildren(_ shell: pid_t) -> Bool {
        guard shell > 0 else { return false }
        var child: pid_t = 0
        return proc_listchildpids(shell, &child, Int32(MemoryLayout<pid_t>.size)) > 0
    }

    func closeSession() {
        commands.cancel()
        let process: LocalProcess = process
        guard case let .success(descriptor?) = process.duplicatePrimaryDescriptor() else {
            process.terminate()
            return
        }
        let shell = process.shellPid
        let foreground = tcgetpgrp(descriptor)
        _ = ioctl(descriptor, TIOCSIG, SIGHUP)
        if shell > 0, foreground != shell, getsid(shell) == shell {
            _ = kill(-shell, SIGHUP)
        }
        Darwin.close(descriptor)
        // Keep the process alive long enough for the shell's hangup handler to notify its jobs.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) {
            process.terminate()
        }
    }

    func setPresentation(_ presented: Bool, focusRequest: Int?) {
        guard self.presented != presented || self.focusRequest != focusRequest else { return }
        self.presented = presented
        self.focusRequest = focusRequest
        isHidden = !presented
        setAccessibilityElement(presented)
        updateFocus()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { updateFocus() }
    }

    private func updateFocus() {
        let request = focusRequest
        let shown = presented
        DispatchQueue.main.async { [weak self] in
            guard let self, self.presented == shown, self.focusRequest == request else { return }
            if shown && request != nil {
                self.window?.makeFirstResponder(self)
            } else if !shown {
                self.setAccessibilityFocused(false)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        setAccessibilityFocused(true)
        super.mouseDown(with: event)
    }

    /// A focused terminal: what keybindings' `when` clauses see while one has the keys.
    static let keybindingContext = KeybindingContext(terminalFocus: true, terminalOpen: true)

    /// terminal.previous and terminal.next: the pane before or after this one.
    func cycleFocus(for event: NSEvent, keybindings: KeybindingConfig = .defaults) -> Bool {
        guard presented, window?.firstResponder === self else { return false }
        switch keybindings.command(for: event, in: Self.keybindingContext) {
        case .terminalPrevious?: return onCycle?(-1) ?? false
        case .terminalNext?: return onCycle?(1) ?? false
        default: return false
        }
    }

    func handleShortcut(_ event: NSEvent, keybindings: KeybindingConfig = .defaults) -> Bool {
        if cycleFocus(for: event, keybindings: keybindings) { return true }
        guard presented, window?.firstResponder === self else { return false }
        let command: ThreadTerminal.Command
        switch keybindings.command(for: event, in: Self.keybindingContext) {
        case .terminalToggle?:
            guard let onHide else { return false }
            if !event.isARepeat { onHide() }
            return true
        case .terminalNew?: command = .new
        case .terminalSplit?: command = .split
        case .terminalSplitVertical?: command = .splitVertical
        default: return false
        }
        guard let onCommand else { return false }
        if !event.isARepeat { onCommand(command) }
        return true
    }

    override func isAccessibilityFocused() -> Bool {
        presented && window?.firstResponder === self
    }

    override func setAccessibilityFocused(_ focused: Bool) {
        if focused {
            if presented && window?.makeFirstResponder(self) == true { onFocus?() }
        } else if window?.firstResponder === self {
            window?.makeFirstResponder(nil)
        }
    }

    override func accessibilityValue() -> Any? {
        terminalContentSnapshot(region: .viewport)?.rows.map(\.text).joined(separator: "\n")
    }

    func start(in location: ThreadTerminalLocation) {
        let directory = location.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
              isDirectory.boolValue, access(directory, X_OK) == 0 else {
            feed(text: String(localized: "The workspace folder is unavailable.") + "\r\n")
            return
        }

        let user = NSUserName()
        let environment = ProcessInfo.processInfo.environment
        let configured = environment["SHELL"]
            ?? getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_shell) }
        let shell = configured.flatMap {
            $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil
        } ?? "/bin/zsh"
        threadID = location.thread
        Self.sessions.add(self)
        let launch = TerminalShellIntegration.launch(shell: shell)
        marks = observeOscEvents(codes: [TerminalShellIntegration.oscCode]) { [weak self] event in
            guard let mark = TerminalShellIntegration.Mark(event.payload) else { return }
            DispatchQueue.main.async { self?.commands.receive(mark, cursor: event.cursor) }
        }
        startProcess(executable: shell, args: launch.arguments, environment: launch.environment + [
            "HOME=\(NSHomeDirectory())",
            "USER=\(user)",
            "LOGNAME=\(user)",
            "SHELL=\(shell)",
            "PATH=\(environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")",
            "LANG=\(environment["LANG"] ?? "en_US.UTF-8")",
            "TERM=xterm-256color",
            "COLORTERM=truecolor",
            // As T3 Code's terminals: a server started here stays the thread's after the terminal closes.
            "\(ThreadServerDiscovery.threadVariable)=\(location.thread.uuidString)"
        ], currentDirectory: directory)
        TerminalActivity.shared.watch()
        if let waiting = Self.pendingRuns.removeValue(forKey: PaneKey(thread: location.thread, number: number)) {
            commands.run(waiting.command, completion: waiting.completion)
        }
    }

    override func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        super.processTerminated(source, exitCode: exitCode)
        commands.cancel()
        TerminalActivity.shared.refresh()
        feed(text: "\r\n[" + String(localized: "Shell exited. Close this terminal to start another.") + "]\r\n")
    }
}
