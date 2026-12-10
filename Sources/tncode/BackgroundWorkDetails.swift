import Foundation
import SwiftUI

/// The thread whose Background work details are open.
struct BackgroundWorkDetailsRequest: Identifiable, Equatable {
    let id = UUID()
    let threadID: UUID
    let projectID: UUID
}

/// T3 Code's Background work dialog (ThreadRouteView's BackgroundWorkDetails): a section for each subagent, command and
/// monitor the thread's agent runs in the background, with its status, its command, the end of its output while it
/// runs, and Open subagent for a subagent. It closes once that work has all ended, as the banner it opens from goes.
struct BackgroundWorkDetailsCard: View {
    @ObservedObject var model: WorkspaceModel
    let request: BackgroundWorkDetailsRequest
    let close: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let subagents = model.backgroundSubagents(of: request.threadID)
        // The shells a running turn started are shown too, so their command and output can be read while
        // they run, not only once the turn ended.
        let tasks = model.backgroundTasks(of: request.threadID)
        VStack(alignment: .leading, spacing: 0) {
            T3DialogHeader(title: String(localized: "Background work"), bottomPadding: 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(subagents) { subagent in
                        section(title: Self.subagentTitle(subagent), waiting: true,
                                startedAt: subagent.providerSubagent?.startedAt, command: nil, outputFile: nil,
                                subagent: subagent.id)
                    }
                    ForEach(tasks) { task in
                        section(title: Self.taskTitle(task), waiting: false, startedAt: task.startedAt,
                                command: task.command, outputFile: task.outputFile, subagent: nil)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
            .frame(maxHeight: 560)
            .fixedSize(horizontal: false, vertical: true)
            if !subagents.isEmpty || !tasks.isEmpty {
                HStack {
                    Spacer()
                    Button {
                        model.stopBackgroundWork(of: request.threadID)
                    } label: {
                        if model.isStoppingBackgroundWork(of: request.threadID) { Text("Stopping…") } else { Text("Stop") }
                    }
                    .buttonStyle(T3ChipButtonStyle(height: 24, horizontalPadding: 8,
                                                   foreground: palette.destructiveForeground))
                    .disabled(!model.canStopBackgroundWork(of: request.threadID))
                    .accessibilityIdentifier("background-work-details-stop")
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("background-work-details")
        .onChange(of: subagents.isEmpty && tasks.isEmpty) { _, ended in
            if ended { close() }
        }
    }

    /// A subagent's section is titled with what it was asked to do, as its banner names it.
    static func subagentTitle(_ subagent: Conversation) -> String {
        let title = ThreadLineage.subagentTitle(subagent.displayTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? String(localized: "subagent", comment: "kind of background work") : title
    }

    /// A shell's section is titled with its description, else Command when its command shows below, else its kind.
    static func taskTitle(_ task: AgentBackgroundTask) -> String {
        let label = task.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = task.command?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !label.isEmpty, label != command { return label }
        if command?.isEmpty == false { return String(localized: "Command", comment: "title of a background shell command") }
        return task.kind == .monitor ? String(localized: "monitor", comment: "kind of background work")
            : String(localized: "command", comment: "kind of background work")
    }

    @ViewBuilder
    private func section(title: String, waiting: Bool, startedAt: Date?, command: String?, outputFile: String?,
                         subagent: UUID?) -> some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let status = waiting ? String(localized: "Waiting", comment: "status of background work")
                             : String(localized: "Running", comment: "status of background work")
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: title)
                    .t3Font(size: 14, weight: .medium)
                    .foregroundStyle(palette.foreground)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                Group {
                    if let startedAt {
                        TimelineView(.periodic(from: startedAt, by: 1)) { context in
                            Text(verbatim: "\(status) · \(WorkspaceView.elapsedLabel(context.date.timeIntervalSince(startedAt)))")
                        }
                        .monospacedDigit()
                    } else {
                        Text(verbatim: status)
                    }
                }
                .t3Font(size: 12)
                .foregroundStyle(palette.mutedForeground)
                .fixedSize()
            }
            if let command, !command.isEmpty {
                Text(verbatim: command)
                    .t3CodeFont()
                    .foregroundStyle(palette.foreground)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(palette.muted.opacity(0.2), in: RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.border) }
                    .accessibilityIdentifier("background-work-command")
            }
            if let outputFile {
                BackgroundTaskOutputView(path: outputFile)
            }
            if let subagent {
                Button {
                    close()
                    model.selectConversation(subagent, in: request.projectID)
                } label: {
                    Text("Open subagent")
                }
                .buttonStyle(T3ButtonStyle(kind: .outline))
                .accessibilityIdentifier("background-work-open-subagent")
            }
        }
        .t3Font(size: 14)
    }
}

/// The end of a background shell's output while it runs, read again twice a second from the file the agent writes it
/// to, as T3 Code tails Claude Code's task output.
struct BackgroundTaskOutputView: View {
    let path: String
    @State private var text = ""
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        Group {
            if !text.isEmpty {
                ScrollViewReader { reader in
                    ScrollView {
                        Text(verbatim: text)
                            .t3CodeFont()
                            .foregroundStyle(palette.foreground)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("end")
                    }
                    .frame(maxHeight: 240)
                    .onChange(of: text) { reader.scrollTo("end", anchor: .bottom) }
                    .onAppear { reader.scrollTo("end", anchor: .bottom) }
                }
                .accessibilityIdentifier("background-work-output")
            }
        }
        .task(id: path) {
            while !Task.isCancelled {
                let path = path
                let read = await Task.detached(priority: .utility) { BackgroundTaskOutput.tail(of: path) }.value
                if let read, read != text { text = read }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
    }
}

/// Reading a background shell's output file.
enum BackgroundTaskOutput {
    /// At most this much of the file's end is read, as T3 Code reads Claude Code's task output.
    static let readLimit = 262_144
    /// And at most this many of its last lines show.
    static let lineLimit = 400

    /// The end of the file as it shows: its last lines, without terminal escapes; nil when it cannot be read.
    static func tail(of path: String) -> String? {
        guard path.hasPrefix("/"), path.hasSuffix(".output"),
              let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(readLimit) ? size - UInt64(readLimit) : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
        var text = String(decoding: data, as: UTF8.self)
        // A read that starts mid-file starts at the next whole line.
        if start > 0, let newline = text.firstIndex(of: "\n") { text = String(text[text.index(after: newline)...]) }
        return displayed(text)
    }

    /// Output as a terminal would leave it: escape sequences gone, each line as its last carriage return left it, and
    /// only the last `lineLimit` lines.
    static func displayed(_ output: String) -> String {
        let stripped = output
            .replacingOccurrences(of: "\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{1B}[@-Z\\\\-_]", with: "", options: .regularExpression)
        var lines = stripped.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.split(separator: "\r", omittingEmptySubsequences: false).last.map(String.init) ?? "" }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.suffix(lineLimit).joined(separator: "\n")
    }
}
