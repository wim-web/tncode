import SwiftUI

/// A side chat in the right panel (T3 Code's SideThreadPane): a 36pt header, the conversation under a
/// "Context from" divider naming the parent thread, and a composer.
struct SideChatPane: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var session: SideChatSession
    let child: SideChat
    let parentTitle: String
    let pasteboard: NSPasteboard
    let focus: FocusState<UUID?>.Binding
    let delete: () -> Void
    let close: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }
    private var scope: SideChatScope { session.scope }

    /// The side chat's `@`, `/`, `$` and `#` menus: its parent's files, threads and pull requests, and Pi's commands
    /// and skills for the folder. Model changes, side chats and `/clear` belong to the main composer.
    private var commandMenuContext: ComposerCommandMenu.Context {
        guard let project = model.project, let thread = model.conversation else { return .init() }
        return .init(location: WorkspaceFilesLocation(thread: thread, project: project),
                     piCommands: model.piCommands(in: model.workingDirectory),
                     threads: model.composerThreadCandidates(excluding: thread.id),
                     mentionThread: { [model] in model.composerThreadMention($0) },
                     pullRequests: model.composerPullRequestSource)
    }
    private var canSend: Bool {
        session.phase == .ready && child.submissionID == nil &&
            (!child.prompt.isEmpty || !(child.attachments ?? []).isEmpty)
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SideChatPane.body")
        VStack(spacing: 0) {
            // The model refuses to delete a side chat while it connects or answers, so the button waits too.
            SideChatHeader(title: child.displayTitle, canAddToChat: model.canAddSideChatToParent(scope),
                           addToChat: { model.addSideChatToParent(scope) },
                           canDelete: session.phase != .connecting && !session.phase.isRunning,
                           delete: delete, close: close)
            PanelTranscript(threadID: scope.id, messages: session.messages, partial: session.partial,
                            pasteboard: pasteboard, identifier: "side-chat") {
                PanelParentDivider(label: "Context from", glyph: .messagesSquare, parentTitle: parentTitle,
                                   identifier: "side-chat-parent")
                    .padding(.top, 4)
                    .padding(.bottom, 12)
            }
            .environment(\.chatVisualizationDirectory, model.workingDirectory)
            composer
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("side-chat-pane")
        .task(id: scope) {
            await Task.yield()
            if !Task.isCancelled { focus.wrappedValue = scope.id }
        }
    }

    private var composer: some View {
        let _ = DiagnosticActivity.shared.count("SideChatPane.composer")
        return VStack(alignment: .leading, spacing: 8) {
            if let error = session.error {
                Text(error)
                    .t3Font(size: 12)
                    .foregroundStyle(palette.destructive)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("side-chat-error")
            }
            if session.phase == .closed {
                Button("Reconnect") { model.retrySideChat(scope) }
                    .buttonStyle(T3SmallButtonStyle(kind: .outline))
                    .accessibilityIdentifier("reconnect-side-chat")
            }
            if let approval = session.approval, let directory = model.workingDirectory {
                ToolApprovalCard(approval: approval, directory: directory) {
                    model.approveSideChatTool(approval, in: scope, decision: $0)
                }
            }
            if let question = session.question, let secret = question.request.secret {
                SecretRequestCard(request: secret, submitting: question.submitting, error: question.error,
                                  save: { model.saveSideChatSecret($0, for: question.request.scope, in: scope) },
                                  decline: { model.answerSideChatQuestion(question.request.scope, in: scope, decision: .decline) })
                    .id(question.request.scope.requestID)
                composerCard
            } else if let question = session.question {
                AgentQuestionCard(request: question.request, submitting: question.submitting, error: question.error,
                                  respond: { model.answerSideChatQuestion(question.request.scope, in: scope, decision: $0) },
                                  stop: { model.stopSideChat(scope) })
                    .id(question.request.scope.requestID)
            } else {
                composerCard
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 12)
    }

    private var composerCard: some View {
        let _ = DiagnosticActivity.shared.count("SideChatPane.composerCard")
        return PanelComposerCard(target: .init(threadID: child.id),
                          text: Binding(get: { model.sideChat(scope)?.draft ?? "" },
                                        set: { model.editSideChat($0, in: scope) }),
                          pasteboard: pasteboard, focus: focus, focusID: scope.id, identifier: "side-chat",
                          commandMenuContext: commandMenuContext, editable: child.submissionID == nil,
                          running: session.phase.isRunning, canStop: session.phase.canStop, canSend: canSend,
                          send: { model.sendSideChat(scope) }, stop: { model.stopSideChat(scope) }) {
            ForEach(child.attachments ?? []) { attachment in
                HStack(spacing: 6) {
                    Label(attachment.name, systemImage: "paperclip").lineLimit(1)
                    Spacer(minLength: 0)
                    Button { model.removeSideChatFile(attachment.id, in: scope) } label: {
                        Image(systemName: "xmark").t3Font(size: 10, weight: .semibold)
                    }
                    .buttonStyle(T3IconButtonStyle(size: 20))
                    .help(String(localized: "Remove \(attachment.name)"))
                    .accessibilityLabel(String(localized: "Remove \(attachment.name)"))
                    .accessibilityIdentifier("remove-side-file-\(attachment.id)")
                    .disabled(child.submissionID != nil)
                }
                .t3Font(size: 12)
                .foregroundStyle(palette.mutedForeground)
            }
        }
    }
}

/// A conversation in the right panel: the user's words in a right-aligned bubble and replies as plain Markdown, as
/// the main transcript shows them, under a leading row and over the reply streaming in. Side chats and threads opened
/// beside the main view show their messages this way. `identifier` prefixes the accessibility identifiers.
struct PanelTranscript<Leading: View, Trailing: View>: View {
    let threadID: UUID
    let messages: [ChatMessage]
    let partial: String
    let pasteboard: NSPasteboard
    let identifier: String
    let leading: Leading
    let trailing: Trailing
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.t3Typography) private var typography
    @State private var expandedProgress: Set<String> = []
    @State private var transcriptSelection = TranscriptSelectionController()

    init(threadID: UUID, messages: [ChatMessage], partial: String, pasteboard: NSPasteboard, identifier: String,
         @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.threadID = threadID
        self.messages = messages
        self.partial = partial
        self.pasteboard = pasteboard
        self.identifier = identifier
        self.leading = leading()
        self.trailing = trailing()
    }

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }
    private var bottom: String { "\(identifier)-bottom" }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PanelTranscript.body")
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    leading
                    ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                        let _ = DiagnosticActivity.shared.count("SideChatPane row")
                        messageRow(message.text, role: message.role, attachments: message.attachments ?? [])
                            .environment(\.transcriptSelectionRow, .init(owner: transcriptSelection, index: index))
                            .modifier(TranscriptProgressDisclosure(id: message.isProgress == true ? message.id : nil,
                                                                   expanded: $expandedProgress))
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("\(identifier)-message-\(message.id)")
                            .padding(.bottom, 16)
                    }
                    if !partial.isEmpty {
                        messageRow(partial, role: .assistant)
                            .environment(\.transcriptSelectionRow, .init(owner: transcriptSelection, index: messages.count))
                            .accessibilityIdentifier("\(identifier)-streaming-reply")
                            .padding(.bottom, 8)
                    }
                    trailing
                    Color.clear.frame(height: 1).id(bottom)
                }
                .padding(.horizontal, 16)
                .background {
                    TranscriptSelectionSurface(owner: transcriptSelection, thread: threadID, bottomInset: 0,
                                               pasteboard: pasteboard, document: .init(messages: messages,
                                               partial: partial, expandedProgress: expandedProgress))
                }
            }
            .onChange(of: threadID, initial: true) { _, _ in
                reader.scrollTo(bottom)
            }
            .onChange(of: messages.last?.id) { _, _ in
                if !transcriptSelection.holdsScrollPosition { reader.scrollTo(bottom) }
            }
            .onChange(of: partial) { _, _ in
                if !transcriptSelection.holdsScrollPosition { reader.scrollTo(bottom) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(identifier)-transcript")
    }

    /// The main transcript's look: the user's words in a right-aligned bubble, replies as plain Markdown.
    @ViewBuilder
    private func messageRow(_ source: String, role: ChatMessage.Role, attachments: [SentAttachment] = []) -> some View {
        let _ = DiagnosticActivity.shared.count("PanelTranscript.messageRow")
        let text = TranscriptText.displaySource(source, role: role, format: .markdownBlocks)
        let body = VStack(alignment: .leading, spacing: 6) {
            if !text.isEmpty {
                if role == .assistant {
                    ChatMarkdownView(text: text)
                } else {
                    let spacing = T3Type.bodyLineSpacing * typography.scale
                    SelectableTranscriptText(TranscriptText.rendered(source, role: role), color: palette.foreground, spacing: spacing)
                        .padding(.vertical, spacing / 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(attachments) { attachment in
                Label(attachment.name, systemImage: attachment.mimeType.hasPrefix("image/") ? "photo" : "doc.text")
                    .t3Font(size: 12)
                    .foregroundStyle(palette.mutedForeground)
                    .lineLimit(1)
            }
        }
        if role == .user {
            HStack(spacing: 0) {
                Spacer(minLength: 48)
                body
                    .padding(12)
                    .background(palette.userBubble, in: RoundedRectangle(cornerRadius: 16))
            }
        } else {
            body
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The main composer's card in the right panel and its round 32pt Send / Stop button, with the `@`, `/`, `$` and `#`
/// menu over it. `identifier` names the field (`{identifier}-composer`) and its buttons (`send-{identifier}`,
/// `stop-{identifier}`); `attachments` lists files above the field.
struct PanelComposerCard<Attachments: View>: View {
    let target: ComposerAttachmentTarget
    @Binding var text: String
    let pasteboard: NSPasteboard
    let focus: FocusState<UUID?>.Binding
    let focusID: UUID
    let identifier: String
    let commandMenuContext: ComposerCommandMenu.Context
    var sendShortcut = ComposerSendShortcut.initial
    /// Return sends when set; without it the window's ⌘Return does.
    var submit: ((ComposerTextField.Submission) -> Void)? = nil
    let editable: Bool
    let running: Bool
    let canStop: Bool
    let canSend: Bool
    let send: () -> Void
    let stop: () -> Void
    let attachments: Attachments
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var commandMenu = ComposerCommandMenu()

    init(target: ComposerAttachmentTarget, text: Binding<String>, pasteboard: NSPasteboard,
         focus: FocusState<UUID?>.Binding, focusID: UUID, identifier: String,
         commandMenuContext: ComposerCommandMenu.Context, sendShortcut: ComposerSendShortcut = .initial,
         submit: ((ComposerTextField.Submission) -> Void)? = nil, editable: Bool, running: Bool, canStop: Bool,
         canSend: Bool, send: @escaping () -> Void, stop: @escaping () -> Void,
         @ViewBuilder attachments: () -> Attachments = { EmptyView() }) {
        self.target = target
        _text = text
        self.pasteboard = pasteboard
        self.focus = focus
        self.focusID = focusID
        self.identifier = identifier
        self.commandMenuContext = commandMenuContext
        self.sendShortcut = sendShortcut
        self.submit = submit
        self.editable = editable
        self.running = running
        self.canStop = canStop
        self.canSend = canSend
        self.send = send
        self.stop = stop
        self.attachments = attachments()
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PanelComposerCard.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let shape = RoundedRectangle(cornerRadius: 16)
        return VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 6) {
                attachments
                ComposerTextField(target: target, placeholder: String(localized: "Ask anything..."), text: $text,
                                  pasteboard: pasteboard,
                                  drop: .init(canDrop: false, perform: { _ in false }, isTargeted: { _ in }),
                                  fileMentionRevision: nil, identifier: "\(identifier)-composer",
                                  sendShortcut: sendShortcut, submit: submit,
                                  commandMenu: commandMenu, commandMenuContext: commandMenuContext,
                                  foldPastedText: { _, _ in false })
                    .focused(focus, equals: focusID)
                    .focusedValue(\.editingComposer, true)
                    .accessibilityIdentifier("\(identifier)-composer")
                    .disabled(!editable)
            }
            .padding(.horizontal, WorkspaceLayout.editorInset)
            .padding(.top, WorkspaceLayout.editorInset)
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                if running {
                    Button(action: stop) {
                        RoundedRectangle(cornerRadius: 1.5).frame(width: 8, height: 8)
                    }
                    .buttonStyle(T3StopButtonStyle())
                    .help("Stop")
                    .accessibilityLabel("Stop")
                    .accessibilityIdentifier("stop-\(identifier)")
                    .disabled(!canStop)
                } else {
                    Button(action: send) {
                        T3SendGlyph()
                    }
                    .buttonStyle(T3SendButtonStyle())
                    .accessibilityLabel("Send")
                    .accessibilityIdentifier("send-\(identifier)")
                    .disabled(!canSend)
                }
            }
            .frame(minHeight: 32)
            .padding(.horizontal, 9)
            .padding(.bottom, 9)
        }
        .background {
            shape
                .fill(palette.composerFill)
                .background(.ultraThinMaterial, in: shape)
                .shadow(color: .black.opacity(palette.isDark ? 0 : 0.05), radius: 1, y: 1)
        }
        .overlay { shape.strokeBorder(palette.composerBorder).allowsHitTesting(false) }
        .overlay(alignment: .top) {
            ComposerTopMenu(menu: commandMenu, maxHeight: 240) { EmptyView() }
                .padding(.horizontal, ComposerShoulder.inset)
                .alignmentGuide(.top) { $0[.bottom] - ComposerShoulder.overlap }
        }
        .zIndex(1)
    }
}

/// The side chat header: title, "Add to chat", delete and close (T3 Code's SideThreadPane header).
private struct SideChatHeader: View {
    let title: String
    let canAddToChat: Bool
    let addToChat: () -> Void
    let canDelete: Bool
    let delete: () -> Void
    let close: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SideChatHeader.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 4) {
            Text(verbatim: title)
                .t3Font(size: 12, weight: .medium)
                .foregroundStyle(palette.foreground)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Add to chat", action: addToChat)
                .buttonStyle(T3SmallButtonStyle(kind: .ghost, height: 24))
                .help(Text(localized: canAddToChat ? "Adds this side chat to the main thread's next message."
                                                   : "Available after the first message."))
                .accessibilityIdentifier("add-side-chat-to-chat")
                .disabled(!canAddToChat)
            iconButton(.trash2, "Delete side chat", id: "delete-side-chat", action: delete)
                .disabled(!canDelete)
            iconButton(.x, "Close side chat", id: "close-side-chat", action: close)
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(height: 36)
        .overlay(alignment: .bottom) { palette.border.frame(height: 1) }
    }

    private func iconButton(_ glyph: LucideGlyph, _ title: String, id: String,
                            action: @escaping () -> Void) -> some View {
        let _ = DiagnosticActivity.shared.count("SideChatHeader.iconButton")
        return Button(action: action) {
            LucideIcon(glyph, size: 14)
        }
        .buttonStyle(T3IconButtonStyle(size: 24))
        .accessibilityLabel(Text(localized: title))
        .accessibilityIdentifier(id)
    }
}

/// T3 Code's TimelineSystemDivider over a panel conversation: lines on both sides of "{label} · {parent}". With an
/// action the middle becomes a pill button that opens the parent thread.
struct PanelParentDivider: View {
    let label: LocalizedStringKey
    let glyph: LucideGlyph
    let parentTitle: String
    var actionLabel: String? = nil
    var action: (() -> Void)? = nil
    let identifier: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var hovering = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PanelParentDivider.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 8) {
            palette.border.opacity(0.7).frame(height: 1)
            if let action {
                Button(action: action) {
                    content
                        .foregroundStyle(hovering ? palette.foreground : palette.mutedForeground)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(hovering ? palette.accentFill : palette.canvas, in: Capsule())
                        .overlay { Capsule().strokeBorder(palette.border.opacity(0.7)) }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .help(Text(verbatim: actionLabel ?? ""))
                .accessibilityLabel(Text(verbatim: actionLabel ?? ""))
                .layoutPriority(1)
            } else {
                content
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .layoutPriority(1)
            }
            palette.border.opacity(0.7).frame(height: 1)
        }
        .t3Font(size: 11)
        .foregroundStyle(palette.mutedForeground)
        .padding(.vertical, 8)
        .accessibilityElement(children: action == nil ? .combine : .contain)
        .accessibilityIdentifier(identifier)
    }

    private var content: some View {
        let _ = DiagnosticActivity.shared.count("PanelParentDivider.content")
        return HStack(spacing: 6) {
            HStack(spacing: 6) {
                LucideIcon(glyph, size: 12)
                Text(label)
                    .fontWeight(.medium)
            }
            .fixedSize()
            // max-w-80: at most 320pt, and no wider than the title.
            CappedWidth(max: 320) {
                Text(verbatim: "·\u{00a0}\(parentTitle)")
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .opacity(0.7)
            }
        }
    }

    /// Offers its content at most `max` points and takes only the width the content uses, where a flexible frame
    /// would spread a short title across all of it.
    private struct CappedWidth: Layout {
        let max: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            DiagnosticActivity.shared.count("CappedWidth.sizeThatFits")
            let width = proposal.width.map { Swift.min($0, max) } ?? max
            return subviews.first?.sizeThatFits(.init(width: width, height: proposal.height)) ?? .zero
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            DiagnosticActivity.shared.count("CappedWidth.placeSubviews")
            subviews.first?.place(at: bounds.origin, proposal: .init(width: bounds.width, height: bounds.height))
        }
    }
}

/// What the right panel shows for a side chat that no longer exists.
struct SideChatMissingPane: View {
    let close: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SideChatMissingPane.body")
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(alignment: .leading, spacing: 0) {
            SideChatHeader(title: String(localized: "Side chat"), canAddToChat: false, addToChat: {},
                           canDelete: false, delete: {}, close: close)
            Text("This side chat was deleted.")
                .t3Font(size: 12)
                .foregroundStyle(palette.mutedForeground)
                .padding(12)
                .accessibilityIdentifier("side-chat-deleted")
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("side-chat-pane")
    }
}

struct SideChatDeletion {
    let scope: SideChatScope
    let title: String
}

/// In-app confirmation in the T3 dialog style: glass card, 24pt header, footer band with Cancel and Confirm.
struct SideChatDeleteConfirmation: View {
    let request: SideChatDeletion
    let finish: (Bool) -> Void
    private enum Choice { case cancel, confirm }
    @FocusState private var choice: Choice?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SideChatDeleteConfirmation.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let shape = RoundedRectangle(cornerRadius: 16)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Delete side chat \"\(request.title)\"?")
                    .t3Font(size: 20, weight: .semibold)
                    .foregroundStyle(palette.foreground)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("side-chat-delete-title")
                Text("This permanently clears its conversation history.")
                    .t3Font(size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("side-chat-delete-message")
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { finish(false) }
                    .buttonStyle(T3ButtonStyle(kind: .outline))
                    .focused($choice, equals: .cancel)
                    .accessibilityIdentifier("cancel-side-chat-delete")
                Button("Confirm", role: .destructive) { finish(true) }
                    .buttonStyle(SideChatDestructiveButtonStyle())
                    .focused($choice, equals: .confirm)
                    .accessibilityIdentifier("confirm-side-chat-delete")
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(palette.dialogFooterFill)
            .overlay(alignment: .top) { palette.dialogBorder.frame(height: 1) }
        }
        .onExitCommand { finish(false) }
        .onKeyPress(.return) {
            finish(choice == .confirm)
            return .handled
        }
        .frame(maxWidth: 512)
        .background(.ultraThinMaterial, in: shape)
        .background(palette.dialogGlass, in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(palette.dialogBorder).allowsHitTesting(false) }
        .shadow(color: .black.opacity(palette.isDark ? 0.6 : 0.2), radius: 24, y: 12)
        .padding(24)
        .task { choice = .cancel }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("side-chat-delete-confirmation")
    }
}

/// Filled destructive button, 28pt tall, radius 8 (ui/button.tsx `variant="destructive" size="sm"`).
private struct SideChatDestructiveButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("SideChatDestructiveButtonStyle.makeBody")
        Chrome(configuration: configuration, palette: T3Palette(colorScheme, t3Themes))
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let palette: T3Palette
        @State private var hovering = false

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            configuration.label
                .t3Font(size: 14, weight: .medium)
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(minHeight: 28)
                .background(palette.destructive.opacity(hovering ? 0.9 : 1), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .onHover { hovering = $0 }
        }
    }
}
