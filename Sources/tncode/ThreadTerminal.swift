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

        var keybinding: KeybindingCommand {
            switch self {
            case .new: .terminalNew
            case .split: .terminalSplit
            case .splitVertical: .terminalSplitVertical
            case .close: .terminalClose
            }
        }

        /// The key `TerminalSessionView.handleShortcut` runs the command with while a terminal has focus.
        func shortcut(in keybindings: KeybindingConfig) -> String? {
            keybindings.label(for: keybinding, in: TerminalSessionView.keybindingContext)
        }
    }

    let directory: String
    let number: Int
    let visible: Bool
    let focusRequest: Int?
    let onFocus: () -> Void
    let onCycle: (Int) -> Bool
    var identifier: String? = nil
    var onCommand: ((Command) -> Void)? = nil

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
            view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            view.isHidden = true
            view.setAccessibilityRole(.textArea)
            view.setAccessibilityLabel(String(localized: "Terminal \(terminal.number)"))
            view.start(in: terminal.directory)
            return view
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: TerminalSessionView, context: Context) -> CGSize? {
            proposal.replacingUnspecifiedDimensions()
        }

        func updateNSView(_ view: TerminalSessionView, context: Context) {
            view.onFocus = terminal.onFocus
            view.onCycle = terminal.onCycle
            view.onCommand = terminal.onCommand
            view.setAccessibilityIdentifier(terminal.identifier ??
                (terminal.focusRequest != nil ? "thread-terminal" : "terminal-pane-\(terminal.number)"))
            view.setPresentation(terminal.visible, focusRequest: terminal.focusRequest)
        }

        static func dismantleNSView(_ terminal: TerminalSessionView, coordinator: ()) {
            terminal.onFocus = nil
            terminal.onCycle = nil
            terminal.onCommand = nil
            terminal.setPresentation(false, focusRequest: nil)
            terminal.closeSession()
        }
    }
}

struct ThreadTerminalKeyboard: NSViewRepresentable {
    var keybindings = KeybindingConfig.defaults

    final class Coordinator {
        var monitor: Any?
        var keybindings = KeybindingConfig.defaults
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let anchor = NSView()
        let coordinator = context.coordinator
        coordinator.keybindings = keybindings
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak anchor, weak coordinator] event in
            guard let window = anchor?.window, event.window === window,
                  window.attachedSheet == nil, NSApp.modalWindow == nil,
                  let terminal = window.firstResponder as? TerminalSessionView, let coordinator,
                  terminal.handleShortcut(event, keybindings: coordinator.keybindings) else { return event }
            return nil
        }
        return anchor
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.keybindings = keybindings
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }
}

final class TerminalSessionView: LocalProcessTerminalView {
    var onFocus: (() -> Void)?
    var onCycle: ((Int) -> Bool)?
    var onCommand: ((ThreadTerminal.Command) -> Void)?
    private var presented = false
    private var focusRequest: Int?

    func closeSession() {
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
        guard presented, window?.firstResponder === self, let onCommand else { return false }
        let command: ThreadTerminal.Command
        switch keybindings.command(for: event, in: Self.keybindingContext) {
        case .terminalNew?: command = .new
        case .terminalSplit?: command = .split
        case .terminalSplitVertical?: command = .splitVertical
        case .terminalClose?: command = .close
        default: return false
        }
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

    func start(in directory: String) {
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
        startProcess(executable: shell, args: ["-l"], environment: [
            "HOME=\(NSHomeDirectory())",
            "USER=\(user)",
            "LOGNAME=\(user)",
            "SHELL=\(shell)",
            "PATH=\(environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")",
            "LANG=\(environment["LANG"] ?? "en_US.UTF-8")",
            "TERM=xterm-256color",
            "COLORTERM=truecolor"
        ], currentDirectory: directory)
    }

    override func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        super.processTerminated(source, exitCode: exitCode)
        feed(text: "\r\n[" + String(localized: "Shell exited. Close this terminal to start another.") + "]\r\n")
    }
}
