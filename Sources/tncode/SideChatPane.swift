import Combine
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
    let previewFocus: FocusState<ChatAttachment.Opener?>.Binding
    let openPreview: (ChatAttachment.Opener) -> Void
    let openFilePreview: (ChatAttachment.Opener) -> Void
    let delete: () -> Void
    let close: () -> Void
    @AppStorage(ComposerSendShortcut.key) private var sendShortcut = ComposerSendShortcut.initial
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var commandMenu = ComposerCommandMenu()
    @State private var modelPickerProviders: [ComposerModelProvider]?
    @State private var targetingDrop = false

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }
    private var scope: SideChatScope { session.scope }

    private var commandMenuContext: ComposerCommandMenu.Context {
        guard let project = model.project, let thread = model.conversation else { return .init() }
        return .init(location: WorkspaceFilesLocation(thread: thread, project: project),
                     canChooseModel: model.canChooseSideChatModel(scope), openModelPicker: openModelPicker,
                     piCommands: model.piCommands(in: model.workingDirectory),
                     threads: model.composerThreadCandidates(excluding: thread.id),
                     mentionThread: { [model] in model.composerThreadMention($0) },
                     pullRequests: model.composerPullRequestSource)
    }

    var body: some View {
        VStack(spacing: 0) {
            // The model refuses to delete a side chat while it connects or answers, so the button waits too.
            SideChatHeader(title: child.displayTitle, canAddToChat: model.canAddSideChatToParent(scope),
                           addToChat: { model.addSideChatToParent(scope) },
                           canDelete: session.phase != .connecting && !session.phase.isRunning,
                           delete: delete, close: close)
            PanelTranscript(threadID: scope.id, submissions: model.composerDidSubmit, messages: session.messages,
                            messagesRevision: session.messagesRevision, stream: session.stream,
                            pasteboard: pasteboard, identifier: "side-chat",
                            headerKey: parentTitle, footerKey: 0) {
                PanelParentDivider(label: "Context from", glyph: .messagesSquare, parentTitle: parentTitle,
                                   identifier: "side-chat-parent")
                    .padding(.top, 4)
                    .padding(.bottom, 12)
            }
            .environment(\.chatVisualizationDirectory, model.workingDirectory)
            .environment(\.chatWidgetDirectory, model.sideChatHistoryDirectory(scope))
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
        VStack(alignment: .leading, spacing: 8) {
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

    @ViewBuilder
    private var composerCard: some View {
        if let target = model.sideChatAttachmentTarget(scope) {
            let drop = AttachmentDropDestination(model: model, target: target, isTargeted: { targetingDrop = $0 })
            let draft = Binding(get: { model.sideChat(scope)?.draft ?? "" }, set: {
                guard model.isCurrentAttachmentTarget(target) else { return }
                model.editSideChat($0, in: scope)
            })
            let send = {
                guard model.isCurrentAttachmentTarget(target), !model.showingSettings,
                      !model.showingCommandPalette, !model.showingWelcome else { return }
                model.sendSideChat(scope)
            }
            ComposerAttachmentsView(model: model, target: target, previewFocus: previewFocus,
                                    openPreview: openPreview, openFilePreview: openFilePreview) {
                ComposerTextField(target: target, placeholder: String(localized: "Ask anything..."), text: draft,
                                  pasteboard: pasteboard, drop: drop, fileMentionRevision: nil,
                                  identifier: "side-chat-composer", sendShortcut: sendShortcut, submit: { _ in send() },
                                  commandMenu: commandMenu, commandMenuContext: commandMenuContext,
                                  foldPastedText: { model.foldPastedText($0, inlineLength: $1, in: target) })
                    .focused(focus, equals: scope.id)
                    .focusedValue(\.editingComposer, true)
                    .accessibilityIdentifier("side-chat-composer")
                    .disabled(!model.canReceiveAttachments(in: target))
            } controls: {
                HStack(spacing: 6) {
                    modelButton
                    PanelComposerActions(identifier: "side-chat", running: session.phase.isRunning,
                                         canStop: session.phase.canStop, canSend: model.canSendSideChat(scope),
                                         send: send, stop: { model.stopSideChat(scope) })
                        .fixedSize()
                }
            }
            .composerCardChrome(palette, targetingDrop: targetingDrop)
            .overlay(alignment: .top) { PanelComposerMenu(menu: commandMenu) }
            .background { drop.accessibilityHidden(true) }
            .zIndex(1)
        }
    }

    private var modelButton: some View {
        ComposerModelButton(model: model, settings: child.model, active: modelPickerProviders != nil,
                            canChoose: model.canChooseSideChatModel(scope), identifier: "side-chat-active-model") {
            if modelPickerProviders == nil { openModelPicker() } else { closeModelPicker() }
        }
        .t3Popup(item: Binding(get: { modelPickerProviders }, set: {
            if $0 == nil { closeModelPicker() }
        }), placement: .init(side: .top, align: .end)) { providers in
            let current = (try? child.model.validated()) ?? child.model
            ComposerModelPicker(
                providers: providers, favorites: model.favoriteModels, current: current,
                currentName: model.modelName(current), effort: model.effort(for: current),
                options: model.modelOptions(for: current), disabled: !model.canChooseSideChatModel(scope),
                choose: { option in
                    if model.chooseSideChatModel(option, in: scope) { refreshModelPicker() }
                }, chooseLevel: { level in
                    if model.chooseSideChatThinkingLevel(level, in: scope) { refreshModelPicker() }
                }, chooseOption: { id, value in
                    if model.chooseSideChatModelOption(id, value, in: scope) { refreshModelPicker() }
                }, toggleFavorite: { model.toggleFavoriteModel($0) },
                openSetup: { provider in
                    modelPickerProviders = nil
                    model.openSettings(.model, provider: provider)
                }, close: closeModelPicker)
            .frame(height: ComposerModelPicker.height)
        }
        .onChange(of: model.showingSettings) { _, showing in
            if showing { modelPickerProviders = nil }
        }
    }

    private func openModelPicker() {
        guard model.canChooseSideChatModel(scope) else { return }
        refreshModelPicker()
    }

    private func refreshModelPicker() {
        modelPickerProviders = model.sideChatModelProviders(scope)
    }

    private func closeModelPicker() {
        modelPickerProviders = nil
        focus.wrappedValue = scope.id
    }
}

/// A conversation in the right panel: the user's words in a right-aligned bubble and replies as plain Markdown, as
/// the main transcript shows them, under a leading row and over the reply streaming in. Side chats and threads opened
/// beside the main view show their messages this way. `identifier` prefixes the accessibility identifiers.
struct PanelTranscript<HeaderKey: Equatable, FooterKey: Equatable, Leading: View, Trailing: View>: View {
    let threadID: UUID
    let submissions: PassthroughSubject<UUID, Never>
    let messages: [ChatMessage]
    let messagesRevision: UInt64
    let stream: TranscriptStream
    let pasteboard: NSPasteboard
    let identifier: String
    let headerKey: HeaderKey
    let footerKey: FooterKey
    let leading: Leading
    let trailing: Trailing
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.t3Typography) private var typography
    @State private var expandedProgress: Set<String> = []
    @State private var transcriptSelection = TranscriptSelectionController()
    @State private var heightCache = TranscriptHeightCache()

    init(threadID: UUID, submissions: PassthroughSubject<UUID, Never>, messages: [ChatMessage],
         messagesRevision: UInt64, stream: TranscriptStream,
         pasteboard: NSPasteboard, identifier: String,
         headerKey: HeaderKey, footerKey: FooterKey,
         @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.threadID = threadID
        self.submissions = submissions
        self.messages = messages
        self.messagesRevision = messagesRevision
        self.stream = stream
        self.pasteboard = pasteboard
        self.identifier = identifier
        self.headerKey = headerKey
        self.footerKey = footerKey
        self.leading = leading()
        self.trailing = trailing()
    }

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    private struct PanelFooterKey: Equatable {
        let key: FooterKey
        let messageCount: Int
    }

    var body: some View {
        TranscriptScrollView(
            threadID: threadID,
            messages: messages,
            messagesRevision: messagesRevision,
            headerKey: headerKey,
            rowKey: expandedProgress,
            footerKey: PanelFooterKey(key: footerKey, messageCount: messages.count),
            laneWidth: nil,
            laneLeading: 16,
            horizontalPadding: 16,
            bottomInset: 0,
            selection: transcriptSelection,
            pasteboard: pasteboard,
            stream: stream,
            expandedProgress: expandedProgress,
            foundSelection: nil,
            tracksDocumentEnd: true,
            submissions: submissions,
            heightCache: heightCache,
            accessibilityID: "\(identifier)-transcript",
            isPanel: true,
            header: { leading },
            rowContent: { index, message in
                PanelMessageRow(
                    inputs: .init(message: message, index: index,
                                  progressExpanded: expandedProgress.contains(message.id),
                                  identifier: identifier, colorScheme: colorScheme,
                                  themes: t3Themes, typography: typography),
                    selection: transcriptSelection,
                    expandedProgress: $expandedProgress)
                    .equatable()
            },
            footer: {
                VStack(alignment: .leading, spacing: 0) {
                    TranscriptStreamReader(stream: stream) { stream in
                        if !stream.partial.isEmpty {
                            PanelMessageBody(source: stream.partial, role: .assistant, attachments: [],
                                             palette: palette, typography: typography)
                                .environment(\.transcriptSelectionRow, .init(owner: transcriptSelection, index: messages.count))
                                .accessibilityIdentifier("\(identifier)-streaming-reply")
                                .padding(.bottom, 8)
                        }
                    }
                    trailing
                }
            }
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(identifier)-transcript")
    }
}

private struct PanelMessageRow: View, Equatable {
    struct Inputs: Equatable {
        let message: ChatMessage
        let index: Int
        let progressExpanded: Bool
        let identifier: String
        let colorScheme: ColorScheme
        let themes: T3ThemeChoice
        let typography: T3Typography
    }

    let inputs: Inputs
    let selection: TranscriptSelectionController
    let expandedProgress: Binding<Set<String>>

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.inputs == rhs.inputs }

    var body: some View {
        let message = inputs.message
        Group {
            if let widget = message.widget {
                ChatWidgetPreview(widget: widget)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
            } else {
                PanelMessageBody(source: message.text, role: message.role, attachments: message.attachments ?? [],
                                 palette: T3Palette(inputs.colorScheme, inputs.themes), typography: inputs.typography)
                    .environment(\.transcriptSelectionRow, .init(owner: selection, index: inputs.index))
                    .modifier(TranscriptProgressDisclosure(id: message.isProgress == true ? message.id : nil,
                                                           expanded: expandedProgress))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(inputs.identifier)-message-\(message.id)")
        .padding(.bottom, 16)
    }
}

/// The main transcript's look in the right panel: the user's words in a right-aligned bubble, replies as plain Markdown.
private struct PanelMessageBody: View {
    let source: String
    let role: ChatMessage.Role
    let attachments: [SentAttachment]
    let palette: T3Palette
    let typography: T3Typography

    var body: some View {
        let text = TranscriptText.displaySource(source, role: role, format: .markdownBlocks)
        let content = VStack(alignment: .leading, spacing: 6) {
            if !text.isEmpty {
                if role == .assistant {
                    ChatMarkdownView(text: text)
                } else {
                    let spacing = typography.bodyLineSpacing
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
                content
                    .padding(12)
                    .background(palette.userBubble, in: RoundedRectangle(cornerRadius: 16))
            }
        } else {
            content
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct PanelComposerCard: View {
    let target: ComposerAttachmentTarget
    @Binding var text: String
    let pasteboard: NSPasteboard
    let focus: FocusState<UUID?>.Binding
    let focusID: UUID
    let identifier: String
    let commandMenuContext: ComposerCommandMenu.Context
    let sendShortcut: ComposerSendShortcut
    let submit: (ComposerTextField.Submission) -> Void
    let editable: Bool
    let running: Bool
    let canStop: Bool
    let canSend: Bool
    let send: () -> Void
    let stop: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var commandMenu = ComposerCommandMenu()

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        return VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 6) {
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
                PanelComposerActions(identifier: identifier, running: running, canStop: canStop, canSend: canSend,
                                     send: send, stop: stop)
            }
            .frame(minHeight: 32)
            .padding(.horizontal, 9)
            .padding(.bottom, 9)
        }
        .composerCardChrome(palette)
        .overlay(alignment: .top) { PanelComposerMenu(menu: commandMenu) }
        .zIndex(1)
    }
}

private struct PanelComposerActions: View {
    let identifier: String
    let running: Bool
    let canStop: Bool
    let canSend: Bool
    let send: () -> Void
    let stop: () -> Void

    var body: some View {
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
}

private struct PanelComposerMenu: View {
    let menu: ComposerCommandMenu

    var body: some View {
        ComposerTopMenu(menu: menu, maxHeight: 240) { EmptyView() }
            .padding(.horizontal, ComposerShoulder.inset)
            .alignmentGuide(.top) { $0[.bottom] - ComposerShoulder.overlap }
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
        Button(action: action) {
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
        HStack(spacing: 6) {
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
            let width = proposal.width.map { Swift.min($0, max) } ?? max
            return subviews.first?.sizeThatFits(.init(width: width, height: proposal.height)) ?? .zero
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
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
        Chrome(configuration: configuration, palette: T3Palette(colorScheme, t3Themes))
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let palette: T3Palette
        @State private var hovering = false

        var body: some View {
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
