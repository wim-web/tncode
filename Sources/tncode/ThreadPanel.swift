import SwiftUI

/// Another thread's conversation as the right panel shows it beside the open one (T3 Code's side thread pane): kept
/// current from its turn running in the background, or from its saved transcript while it is idle.
@MainActor
final class ThreadPanelSession: ObservableObject {
    struct State {
        var phase: WorkspaceModel.Phase
        var messages: [ChatMessage]
        var partial = ""
        var activity = ""
        var approval: ToolApproval?
        var question: WorkspaceModel.PendingAgentQuestion?
        var error: String?
    }

    let threadID: UUID
    @Published private(set) var phase: WorkspaceModel.Phase = .ready
    @Published private(set) var messages: [ChatMessage] = [] {
        didSet { messagesRevision &+= 1 }
    }
    private(set) var messagesRevision: UInt64 = 0
    private var snapshotRevision: FileContentRevision?
    let stream = TranscriptStream()
    @Published private(set) var approval: ToolApproval?
    @Published private(set) var question: WorkspaceModel.PendingAgentQuestion?
    @Published private(set) var error: String?

    init(threadID: UUID) {
        self.threadID = threadID
    }

    func loadSavedMessages(from folder: URL) {
        if let saved = TranscriptSnapshot.loadIfChanged(threadID: threadID, from: folder, since: &snapshotRevision),
           saved != messages { messages = saved }
    }

    /// Publishes only what changed, so a streamed chunk redraws the reply rather than every message.
    func apply(_ state: State) {
        if phase != state.phase { phase = state.phase }
        if messages != state.messages {
            snapshotRevision = nil
            messages = state.messages
        }
        stream.setPartial(state.partial)
        stream.setActivity(state.activity)
        if approval?.requestID != state.approval?.requestID { approval = state.approval }
        if question?.request.scope != state.question?.request.scope || question?.submitting != state.question?.submitting
            || question?.error != state.question?.error {
            question = state.question
        }
        if error != state.error { error = state.error }
    }
}

/// What closes a thread's pane in the right panel. App-owned subagents (`delegate_task`) take messages like any
/// thread; a provider's own subagent is driven by its parent agent, so it gets T3 Code's read-only status bar.
enum ThreadPanelFooter: Equatable {
    case composer, readOnly

    init(_ thread: Conversation) {
        self = thread.providerSubagent == nil ? .composer : .readOnly
    }
}

/// A thread in the right panel (T3 Code's SideThreadPane for a subagent): no header, as its tab names it; its
/// conversation under a "Subagent of" divider that opens the parent thread; then a composer or the read-only bar.
struct ThreadPanelPane: View {
    struct Parent {
        let title: String
        let open: () -> Void
    }

    @ObservedObject var model: WorkspaceModel
    @ObservedObject var session: ThreadPanelSession
    let thread: Conversation
    let project: Project
    /// The thread whose agent started this one, for a subagent.
    let parent: Parent?
    let pasteboard: NSPasteboard
    let focus: FocusState<UUID?>.Binding
    let openInMainView: () -> Void
    @AppStorage(ComposerSendShortcut.key) private var sendShortcut = ComposerSendShortcut.initial
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    private var commandMenuContext: ComposerCommandMenu.Context {
        let location = WorkspaceFilesLocation(thread: thread, project: project)
        return .init(location: location, piCommands: model.piCommands(in: location?.directory),
                     threads: model.composerThreadCandidates(excluding: thread.id),
                     mentionThread: { [model] in model.composerThreadMention($0) })
    }

    var body: some View {
        let footerKey = "\(session.phase)-\(session.approval?.requestID ?? "")-\(session.question?.request.scope.requestID.uuidString ?? "")-\(model.workingSince(thread.id)?.timeIntervalSinceReferenceDate ?? 0)"
        return VStack(spacing: 0) {
            PanelTranscript(threadID: thread.id, submissions: model.composerDidSubmit, messages: session.messages,
                            messagesRevision: session.messagesRevision, stream: session.stream,
                            pasteboard: pasteboard, identifier: "thread-panel",
                            headerKey: parent?.title ?? "", footerKey: footerKey) {
                if let parent {
                    PanelParentDivider(label: "Subagent of", glyph: .bot, parentTitle: parent.title,
                                       actionLabel: String(localized: "Open parent thread"), action: parent.open,
                                       identifier: "thread-panel-parent")
                        .padding(.top, 4)
                        .padding(.bottom, 12)
                } else {
                    Color.clear.frame(height: 12)
                }
            } trailing: {
                if session.phase.isRunning || session.phase == .connecting {
                    TranscriptStreamReader(stream: session.stream) { stream in
                        PanelWorkingRow(since: model.workingSince(thread.id), activity: stream.activity,
                                        waiting: session.approval != nil || session.question != nil)
                    }
                }
            }
            .environment(\.chatVisualizationDirectory, WorkspaceFilesLocation(thread: thread, project: project)?.directory)
            .environment(\.chatWidgetDirectory, model.historyDirectory(project: project.id, thread: thread.id))
            footer
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("thread-panel-pane")
    }

    @ViewBuilder
    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = session.error {
                Text(verbatim: error)
                    .t3Font(size: 12)
                    .foregroundStyle(palette.destructive)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("thread-panel-error")
            }
            if let approval = session.approval {
                ToolApprovalCard(approval: approval, directory: thread.workingLocation.directory(in: project)) {
                    model.respondThreadPanel(approval, decision: $0)
                }
            }
            switch ThreadPanelFooter(thread) {
            case .composer:
                if let question = session.question, question.request.secret == nil {
                    AgentQuestionCard(request: question.request, submitting: question.submitting, error: question.error,
                                      respond: { model.answerThreadPanelQuestion(question.request.scope, decision: $0) },
                                      stop: { model.stopThreadPanel(thread.id) })
                        .id(question.request.scope.requestID)
                } else {
                    if session.question != nil {
                        // A secret goes to the agent from the main view, where its card can read the Keychain.
                        Button("Open in main view", action: openInMainView)
                            .buttonStyle(T3SmallButtonStyle(kind: .outline))
                            .accessibilityIdentifier("thread-panel-open-in-main-view")
                    }
                    composerCard
                }
            case .readOnly:
                ThreadPanelReadOnlyBar(provider: model.modelSettings(for: thread, in: project).provider,
                                       model: readOnlyModel, effort: readOnlyEffort, openParent: parent?.open)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 12)
    }

    private var composerCard: some View {
        PanelComposerCard(target: .init(threadID: thread.id),
                          text: Binding(get: { model.panelThread(thread.id)?.thread.composerText ?? "" },
                                        set: { model.editThreadPanelDraft($0, in: thread.id) }),
                          pasteboard: pasteboard, focus: focus, focusID: thread.id, identifier: "thread-panel",
                          commandMenuContext: commandMenuContext, sendShortcut: sendShortcut,
                          submit: { _ in model.sendThreadPanel(thread.id) },
                          editable: model.canEditThreadPanel(thread.id),
                          running: session.phase.isRunning || session.phase == .connecting,
                          canStop: session.phase.canStop || session.phase == .connecting,
                          canSend: model.canSendThreadPanel(thread.id),
                          send: { model.sendThreadPanel(thread.id) }, stop: { model.stopThreadPanel(thread.id) })
    }

    private var readOnlyModel: String {
        var settings = model.modelSettings(for: thread, in: project)
        if let reported = thread.providerSubagent?.model, !reported.isEmpty { settings.model = reported }
        return model.modelName(settings)
    }

    private var readOnlyEffort: String? {
        thread.providerSubagent?.effortLabel ?? model.modelSettings(for: thread, in: project).thinkingLevel?.label
    }
}

/// T3 Code's SubagentComposerStatusBar, in the composer's place for a provider's own subagent: its provider's logo,
/// model and effort, then "Runs on its own" (hidden below 640pt) and a ghost Open parent button.
struct ThreadPanelReadOnlyBar: View {
    let provider: Provider
    let model: String
    let effort: String?
    let openParent: (() -> Void)?
    @State private var width: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let shape = RoundedRectangle(cornerRadius: 16)
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                ProviderLogoMark(provider: provider)
                    .frame(width: 16, height: 16)
                Text(verbatim: model)
                    .t3Font(size: 14, weight: .medium)
                    .foregroundStyle(palette.foreground)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let effort {
                    Text(verbatim: effort)
                        .t3Font(size: 14)
                        .foregroundStyle(palette.mutedForeground)
                        .fixedSize()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if width > 640 {
                Text("Runs on its own")
                    .t3Font(size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .fixedSize()
            }
            if let openParent {
                Button(action: openParent) {
                    HStack(spacing: 6) {
                        LucideIcon(.arrowUpLeft, size: 16)
                        if width > 320 { Text("Open parent") }
                    }
                }
                .buttonStyle(T3SmallButtonStyle(kind: .ghost))
                .accessibilityLabel(Text("Open parent"))
                .accessibilityIdentifier("thread-panel-open-parent")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 48)
        .background {
            shape
                .fill(palette.composerFill)
                .background(.ultraThinMaterial, in: shape)
        }
        .overlay { shape.strokeBorder(palette.composerBorder).allowsHitTesting(false) }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("thread-panel-read-only")
    }
}

/// The main transcript's working row, for a thread in the right panel: how long its turn has run and what it is
/// doing now.
private struct PanelWorkingRow: View {
    let since: Date?
    let activity: String
    let waiting: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        // As the main transcript's working row: a fixed size with the text over it, so the time's change every
        // second does not have the transcript laid out again.
        Color.clear
            .frame(height: 24)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .leading) {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Group {
                            if let since {
                                Text("Working for \(WorkspaceView.elapsedLabel(context.date.timeIntervalSince(since)))")
                            } else {
                                Text("Working...")
                            }
                        }
                        .fixedSize()
                        if !activity.isEmpty && !waiting {
                            Text(verbatim: activity).foregroundStyle(palette.mutedForeground.opacity(0.7)).lineLimit(1)
                        }
                    }
                    .t3Font(size: 14)
                    .monospacedDigit()
                    .foregroundStyle(palette.mutedForeground)
                    .padding(.horizontal, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 8)
            .accessibilityIdentifier("thread-panel-working")
    }
}

/// What the right panel shows for a thread that no longer exists.
struct ThreadPanelMissingPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        Text("This thread is no longer available.")
            .t3Font(size: 14)
            .foregroundStyle(palette.mutedForeground)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("thread-panel-missing")
    }
}
