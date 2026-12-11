import AppKit
import Carbon
import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct DroppedProjectFolder: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .fileURL) { data in
            guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else {
                throw WorkspaceError("Choose a local folder.")
            }
            return Self(url: url)
        }
    }
}

struct WorkspaceView: View {
    @ObservedObject var model: WorkspaceModel
    let chatWidthMode: ChatWidth
    var browserDefaults: UserDefaults = .standard
    var workspacePasteboard: NSPasteboard = .general
    var attachmentSavePicker: ChatFileSavePicker = .native
    @Environment(\.openURL) private var openURL
    @AppStorage(DiffPreferences.pullRequestLinksOpenInApp) private var pullRequestLinksOpenInApp = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.t3Typography) private var typography
    /// A Dev build's sidebar artwork or version pill (SidebarChromeHeader).
    @Environment(\.environmentIdentification) private var identification
    @AppStorage(SidebarPreference.groupByProject) private var grouped = false
    @AppStorage(SidebarPreference.folderRowsMultiline) private var folderRowsMultiline = false
    @AppStorage(ComposerSendShortcut.key) private var sendShortcut = ComposerSendShortcut.initial
    @AppStorage(ComposerFollowUp.key) private var followUpBehavior = ComposerFollowUp.initial
    @AppStorage(SideThreadOpenTarget.key) private var sideThreadOpenTarget = SideThreadOpenTarget.initial
    @AppStorage(TerminalPreference.confirmClose) private var confirmTerminalClose = TerminalPreference.defaultConfirmClose
    @State private var sidebarWidth = WorkspaceLayout.defaultSidebarWidth
    @GestureState private var sidebarDrag: CGFloat = 0
    @State private var rightPanelWidths: [UUID: CGFloat] = [:]
    @GestureState private var rightPanelDrag: CGFloat = 0
    @State private var showingSidebarFilters = false
    @FocusState private var sidebarProjectsFocused: Bool
    @FocusState private var findFocused: Bool
    @State private var findSelection: ComposerTextField.FindSelection?
    @AppStorage(ThreadDetailsVisibility.storageKey) private var closedDetailsThreads = ""
    @State private var detailsPopovers: Set<UUID> = []
    /// Whether the current thread's details show as the inline card or as the header's popover.
    @State private var detailsPresentation = ThreadDetailsVisibility.Presentation.inline
    @AppStorage(ThreadDetailsItems.storageKey) private var hiddenDetailsItems = ""
    @AppStorage(ExternalEditor.storageKey) private var preferredEditor = ""
    @State private var detailsMenu: DetailsMenu?
    /// A click on the delegated-from row is checking that the parent thread still exists.
    @State private var openingDelegationParent = false
    @State private var detailsExpanded: Set<String> = []
    @State private var detailsListLimits: [String: Int] = [:]
    @State private var detailsHeights = DetailsHeights()
    /// The branch picker opened from the details card, so it hangs under that row instead of showing as a sheet.
    @State private var branchPickerInDetails = false
    @State private var maximizedPanels: Set<UUID> = []
    @State private var panelAddButtonFrame: CGRect?
    @State private var detailsChanges: DetailsChanges?
    @State private var commandHeld = false
    @State private var showingPermissions = false
    @State private var branchPickerApplying = false
    @AppStorage("sidebarHidden") private var sidebarHidden = false
    @State private var linkingGitHubItem: ThreadGitHubLinkRequest?
    private static let detailSpace = "workspace-detail"
    @State private var utilityPage: WorkspaceUtilityPage?
    @State private var showsPanelOnUtilityPage = false
    @State private var browserPanels: [UUID: ThreadBrowserPreview] = [:]
    @State private var rightPanels: [UUID: WorkspaceRightPanelState] = [:]
    @State private var proactivePullRequestPanels = ThreadPullRequestPanelObservation()
    @State private var addingPanelSurface: UUID?
    @State private var closingTerminals: TerminalClose?
    @State private var deletingSideChat: SideChatDeletion?
    @State private var selectedFiles: [WorkspaceFilesLocation: String] = [:]
    @State private var fileLineReveal: WorkspaceFileLineReveal?
    @State private var choosingWorkspace = false
    @State private var composerWorkspace: DraftProjectScope?
    @State private var choosingBranch: WorkspaceModel.BranchPickerScope?
    @State private var loadedBranch: (scope: WorkspaceModel.BranchPickerScope, branch: String?)?
    @State private var restoreBranchComposerFocus = false
    @State private var terminalWorkspaceChange: WorkspaceChange?
    @State private var draftProjectPicker: DraftProjectPickerPresentation?
    @State private var composerModelPicker: ComposerModelPresentation?
    @State private var paletteStart = CommandPaletteSession()
    @State private var paletteAction: CommandPaletteAction?
    @State private var paletteReturnFocus: PaletteReturnFocus?
    @State private var openTerminals: [ThreadTerminalDrawerState] = []
    @State private var terminalDrawerReservedHeight: CGFloat = 0
    @AppStorage("sidebarSettledShelfExpanded") private var settledExpanded = false
    @State private var customSnooze: SnoozeRequest?
    @State private var openOptionsAfterSnooze = false
    @State private var inlineRename: InlineRename?
    @FocusState private var inlineRenameFocused: Bool
    @State private var title = ""
    @State private var archiveConfirmation: ArchiveRequest?
    @State private var sentMessageRewind: SentMessageRewindRequest?
    @State private var checkoutBranches: [String: String] = [:]
    @State private var copyTask: Task<Void, Never>?
    @State private var composerOverlayHeight: CGFloat = 0
    @State private var transcriptSelection = TranscriptSelectionController()
    @State private var transcriptHeightCache = TranscriptHeightCache()
    @State private var transcriptActionAvailability = TranscriptActionAvailability()
    @FocusState private var focusedComposer: UUID?
    @FocusState private var focusedDraftProject: UUID?
    @State private var focusScratchHeadline: DraftProjectScope?
    @State private var composerFileMentionRevision: Int?
    @State private var showingComposerStash = false
    @State private var backgroundWorkDetails: BackgroundWorkDetailsRequest?
    /// The `@` and `/` suggestions of the main composer; only the menu's own view observes it.
    @State private var composerMenu = ComposerCommandMenu()
    /// The composer card's top edge in the window, which bounds the `@` and `/` menu's height.
    @State private var composerCardTop: CGFloat = .infinity
    /// The composer's limits panel stays open, across threads and launches, until its tab closes it.
    @AppStorage("composerLimitsOpen") private var showingComposerLimits = false
    @AppStorage(SidebarLimitsSelection.storageKey) private var sidebarLimits = ""
    @FocusState private var welcomeFocus: WelcomeFocus?
    @State private var focusAfterPicker: DraftProjectScope?
    @State private var focusAfterPromptLink: DraftProjectScope?
    @State private var targetingProjectDrop = false
    @State private var targetingAttachmentRow: UUID?
    @StateObject private var sidebarThreadDrag = SidebarThreadDrag()
    /// Thread details' Git actions: each folder's status, running action and dialogs.
    @StateObject private var gitActions = GitActionsStore()
    @StateObject private var threadServers = ThreadServersStore()
    /// Which threads' terminals run a process now, for the sidebar rows.
    @ObservedObject private var terminalActivity = TerminalActivity.shared
    @State private var targetingComposerDrop = false
    @State private var imagePreview: ChatImagePreview?
    @State private var filePreview: ChatAttachment.Opener?
    /// Whether focus showed its ring when a preview opened; closing returns focus to the opener the same way, as
    /// T3 Code's media dialog does, so a click-opened image is not left outlined.
    @State private var previewOpenerFocusVisible = false
    @State private var expandedProgress: Set<String> = []
    @State private var fileSaveRequest: FileSaveRequest?
    @FocusState private var focusedAttachmentOpener: ChatAttachment.Opener?
    @FocusState private var focusedFileDownload: ChatAttachment.Opener?

    private struct FilePreviewContent: Equatable {
        let name: String
        var payload: ComposerAttachment.Payload?
    }

    private struct FileSaveRequest {
        let id = UUID()
        let opener: ChatAttachment.Opener
        let content: FilePreviewContent
        let fromPreview: Bool
        let threadRevision: Int
    }

    private struct ComposerModelPresentation {
        let scope: DraftProjectScope
        var providers: [ComposerModelProvider]
    }

    private struct ComposerModelAnchor: PreferenceKey {
        static var defaultValue: Anchor<CGRect>? { nil }
        static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
            value = nextValue() ?? value
        }
    }

    private struct ComposerWorkspaceAnchor: PreferenceKey {
        static var defaultValue: DraftProjectScope? { nil }
        static func reduce(value: inout DraftProjectScope?, nextValue: () -> DraftProjectScope?) {
            value = nextValue() ?? value
        }
    }

    private struct WorkspaceChange {
        let scope: DraftProjectScope
        let choice: ThreadLocationChoice
    }

    private struct SidebarProjectsAnchor: PreferenceKey {
        static var defaultValue: Anchor<CGRect>? { nil }
        static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
            value = nextValue() ?? value
        }
    }

    private struct TerminalClose: Identifiable {
        struct Tab {
            let tab: WorkspacePanelTab
            let panes: [Int]
        }

        enum Target {
            case drawer(session: UUID, pane: Int)
            case rightPane(thread: UUID, tab: WorkspacePanelTab, pane: Int)
            case rightTabs(thread: UUID, tabs: [Tab])
        }

        let id = UUID()
        let target: Target

        var panes: [Int] {
            switch target {
            case .drawer(_, let pane), .rightPane(_, _, let pane): [pane]
            case .rightTabs(_, let tabs): tabs.flatMap(\.panes)
            }
        }

        var title: String {
            if panes.count == 1, let pane = panes.first { return String(localized: "Close terminal \"Terminal \(pane)\"?") }
            return String(localized: "Close \(panes.count) terminals?")
        }

        var message: String {
            if panes.count == 1 { return String(localized: "This stops the running process and clears its history.") }
            let labels = panes.map { String(localized: "\"Terminal \($0)\"") }.joined(separator: ", ")
            return String(localized: "This stops their running processes and clears their histories: \(labels).")
        }

        var accessibilitySuffix: String {
            if case .drawer = target { return "terminal" }
            return "right-terminal"
        }
    }

    private struct SnoozeRequest: Identifiable {
        let target: ThreadSnoozeTarget
        let fromSidebar: Bool
        var id: ThreadSnoozeTarget { target }
    }

    private struct ArchiveRequest {
        let projectID: UUID
        let threadID: UUID
        let title: String
    }

    private struct SentMessageRewindRequest {
        let scope: DraftProjectScope
        let messageID: String
        let messagesRevision: UInt64
        let resend: Bool

        var title: String {
            resend ? String(localized: "Run again?") : String(localized: "Edit from here?")
        }

        var message: String {
            if resend {
                return String(localized: "This message and the conversation after it will be removed from this thread. Your worktree files will be kept. The original prompt and its attachments will be sent again immediately.")
            }
            return String(localized: "This message and the conversation after it will be removed from this thread. Your worktree files will be kept. The original prompt and its attachments will be restored to the composer.")
        }

        var identifier: String { resend ? "run-sent-message" : "edit-sent-message" }
    }

    private struct DetailsChanges: Equatable {
        let location: WorkspaceFilesLocation
        let base: String?
        let insertions: Int
        let deletions: Int
    }

    /// T3 Code renames a thread in place: the header title or the sidebar row turns into a field.
    private struct InlineRename: Equatable {
        let threadID: UUID
        let projectID: UUID
        let inHeader: Bool
        let original: String
    }

    private enum PaletteReturnFocus {
        case composer(UUID)
        case threadFind
    }

    private struct DraftProjectPickerPresentation: Identifiable {
        let id = UUID()
        let scope: DraftProjectScope
        let restoreComposerFocus: Bool
    }

    private enum WelcomeFocus: Hashable {
        case finish, addProject
    }

    private struct BranchReadRequest: Equatable {
        let scope: WorkspaceModel.BranchPickerScope?
        let revision: Int
    }

    private struct CopyBranchReadRequest: Equatable {
        let paths: Set<String>
        let revision: Int
    }

    private struct SidebarScrollTarget: Equatable {
        let id: UUID
        let isDraft: Bool
    }

    private var projectFilter: SidebarProjectFilter { model.sidebarProjectFilter }
    private var orderedProjects: [Project] { model.sidebarProjectGroups }
    private var filteredProjects: [Project] { projectFilter.projects(in: orderedProjects) }
    private var canReorderThreads: Bool { !grouped && !model.showArchive }

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }
    private var rail: Color { palette.sidebar }
    private var canvas: Color { palette.canvas }
    private var workspaceEdge: Color? { palette.isDark ? Color(white: 20 / 255) : palette.border }
    private var emptyStateForeground: Color { palette.mutedForeground }
    private var surface: Color { colorScheme == .dark ? Color.white.opacity(0.065) : Color.black.opacity(0.042) }
    private var accent: Color { palette.primary }

    var body: some View {
        // Each AnyView here, in workspaceBody and in workspaceContent ends one modifier chain's type. Left as one
        // type nested through all three, Swift resolved its metadata layer by layer at launch, about 0.3 s of the
        // 1.2 s until the window showed.
        AnyView(workspaceBody)
            // The window hides its title bar; the sidebar strip and header share its 52pt band.
            .ignoresSafeArea(.container, edges: .top)
            .overlayPreferenceValue(ComposerModelAnchor.self) { anchor in
                if let anchor, let picker = composerModelPicker, imagePreview == nil, filePreview == nil {
                    composerModelOverlay(picker, anchoredAt: anchor)
                }
            }
            .disabled(model.showingCommandPalette || model.projectPicker != nil)
            .accessibilityHidden(model.showingCommandPalette || model.projectPicker != nil)
            .overlay {
                if model.showingCommandPalette { commandPaletteOverlay }
            }
            .overlay {
                if let request = model.projectPicker { addProjectOverlay(request) }
            }
            .onChange(of: model.showingCommandPalette) { _, open in
                if open { composerWorkspace = nil } else { finishCommandPalette() }
            }
            .onChange(of: model.projectPicker?.id) { _, id in
                if id == nil { finishProjectPicker() }
            }
            .onChange(of: model.canChooseComposerModel) { _, canChoose in
                // A pick reconnects the thread; the picker stays open through it, as T3 Code's docked picker does.
                if !canChoose && model.phase != .connecting { composerModelPicker = nil }
            }
            .onChange(of: model.showingSettings) { _, showing in
                if showing {
                    composerWorkspace = nil
                    composerModelPicker = nil
                    showingSidebarFilters = false
                }
            }
            // Leaving the thread a utility page opened over returns to the main app, as T3 Code's routes do.
            .onChange(of: model.threadSelectionRevision) { _, _ in utilityPage = nil }
            .onChange(of: model.conversation?.id) { _, _ in utilityPage = nil }
            .onChange(of: utilityPage) { _, _ in showsPanelOnUtilityPage = false }
            .onChange(of: model.scheduledTasksRequest, initial: true) { _, request in
                guard let request else { return }
                utilityPage = .scheduledTasks(task: request.task)
                model.scheduledTasksRequest = nil
            }
    }

    private var commandPaletteOverlay: some View {
        GeometryReader { viewport in
            ZStack(alignment: .top) {
                Button { dismissCommandPalette(nil) } label: {
                    palette.backdrop.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("command-palette-backdrop")

                CommandPaletteView(
                    contents: paletteContents(includeSettings: true), latestMessageID: model.messages.last?.id,
                    startingAt: paletteStart, filesLocation: paletteFilesLocation,
                    activeFilesLocation: { paletteFilesLocation }, searchMessages: model.searchMessages,
                    toggleProjectPin: { id in
                        guard let project = model.projects.first(where: { $0.id == id }) else { return }
                        model.setProjectPinned(id, pinned: project.pinned != true)
                    },
                    finish: dismissCommandPalette
                )
                .frame(width: min(576, max(0, viewport.size.width - 32)))
                .background(palette.dialogGlass)
                .background(.ultraThinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(palette.dialogBorder).allowsHitTesting(false) }
                .shadow(color: .black.opacity(0.25), radius: 16, y: 8)
                .padding(.top, max(WorkspaceLayout.headerHeight + 8, viewport.size.height * 0.1))
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    /// Add project in T3 Code's command dialog, at the command palette's place over the dimmed window.
    private func addProjectOverlay(_ request: ProjectPickerRequest) -> some View {
        GeometryReader { viewport in
            ZStack(alignment: .top) {
                Button {
                    // A clone keeps the dialog until it finishes or Escape stops it.
                    if !model.gitMutationInProgress { closeProjectPicker(request) }
                } label: {
                    palette.backdrop.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("add-project-backdrop")

                AddProjectView(
                    request: request, toasts: model.toasts, loadCatalog: model.ghqCatalog,
                    isRegistered: { path in model.projects.contains { $0.path == path } },
                    open: { source in
                        try await model.openProject(source, request: request)
                        focusAfterPicker = model.draftProjectScope
                        revealOpenedProject()
                    },
                    close: { closeProjectPicker(request) }
                )
                .frame(width: min(576, max(0, viewport.size.width - 32)))
                .background(palette.dialogGlass)
                .background(.ultraThinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(palette.dialogBorder).allowsHitTesting(false) }
                .shadow(color: .black.opacity(0.25), radius: 16, y: 8)
                .padding(.top, max(WorkspaceLayout.headerHeight + 8, viewport.size.height * 0.1))
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .id(request.id)
    }

    private func closeProjectPicker(_ request: ProjectPickerRequest) {
        if model.projectPicker?.id == request.id { model.projectPicker = nil }
    }

    /// Where typing goes once Add project closes: the draft it opened, the draft it was started from, or Welcome.
    private func finishProjectPicker() {
        if let focusAfterPicker, focusAfterPicker == model.draftProjectScope {
            focusedComposer = focusAfterPicker.threadID
        } else if !model.showingWelcome && !model.showingSettings {
            focusCurrentComposer()
        }
        if model.showingWelcome { welcomeFocus = .addProject }
        focusAfterPicker = nil
    }

    private func dismissCommandPalette(_ action: CommandPaletteAction?) {
        guard model.showingCommandPalette else { return }
        paletteAction = action
        model.showingCommandPalette = false
    }

    private func workspaceSurface(images: [ChatImagePreview.ImageItem], imageIndex: Int?,
                                  fileContent: FilePreviewContent?) -> some View {
        let blocked = model.showingWelcome || imageIndex != nil || fileContent != nil || deletingSideChat != nil
        let saveRequest = fileSavePanelRequest
        let shelves = SidebarShelves(model: model, grouped: grouped)
        // Built here rather than in the GeometryReader: a resize reruns only the reader's content, which then hands
        // SwiftUI this same sidebar again instead of a rebuilt one, and SwiftUI leaves it alone.
        let sidebarColumn = sidebar(shelves: shelves)
        return ZStack {
            GeometryReader { window in
                let viewportWidth = window.size.width
                let width = WorkspaceLayout.sidebarWidth(in: viewportWidth, preferred: sidebarWidth, drag: sidebarDrag)
                HStack(spacing: 0) {
                    // A hidden sidebar stays mounted at zero width so its scroll position and state survive.
                    sidebarColumn
                        .frame(width: sidebarHidden ? 0 : width)
                        .clipped()
                        .allowsHitTesting(!sidebarHidden)
                        .accessibilityHidden(sidebarHidden)
                    if !sidebarHidden {
                        WorkspaceDivider(label: "Resize sidebar", width: width, drag: $sidebarDrag,
                                         color: workspaceEdge) { translation in
                            sidebarWidth = WorkspaceLayout.sidebarWidth(
                                in: viewportWidth, preferred: sidebarWidth, drag: translation)
                        }
                        .zIndex(1)
                    }
                    detail(viewport: window.size)
                        .environment(\.openWorkspaceContentLink, openWorkspaceContentLink)
                        .environment(\.openWorkspaceFile, openWorkspaceFile)
                        .environment(\.pullRequestWorkspace, model)
                }
                .accessibilityHidden(showingSidebarFilters)
                .overlayPreferenceValue(SidebarProjectsAnchor.self) { anchor in
                    if showingSidebarFilters, let anchor {
                        sidebarProjectPicker(anchoredAt: window[anchor], viewport: window.size)
                    }
                }
            }
            .opacity(model.showingWelcome ? 0 : 1)
            .accessibilityHidden(blocked)
            .disabled(blocked)
            .overlay(alignment: .topLeading) {
                if !model.showingWelcome { sidebarToggle }
            }
            if model.showingWelcome { welcome }
            if let imagePreview, let imageIndex {
                ChatImagePreviewDialog(items: images, index: imageIndex, close: closeImagePreview,
                                       navigate: navigateImagePreview, load: { item in
                    if case .sent(let threadID, let messageID) = imagePreview.opener.owner {
                        return await model.readSentImage(threadID: threadID, messageID: messageID, attachmentID: item.id)
                    }
                    return item.payload
                }, pasteboard: workspacePasteboard)
            }
            if let filePreview, let fileContent {
                filePreviewDialog(filePreview, content: fileContent)
                    .id(filePreview)
            }
            if let request = deletingSideChat {
                Color.black.opacity(0.28)
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
                SideChatDeleteConfirmation(request: request) { confirmed in
                    finishSideChatDeletion(request, confirmed: confirmed)
                }
            }
        }
        .onChange(of: imageIndex) { _, index in
            if index == nil { closeImagePreview() }
        }
        .onChange(of: fileContent) { _, content in
            if content == nil { filePreview = nil }
        }
        .onChange(of: saveRequest?.id) { _, id in
            if id == nil { fileSaveRequest = nil }
        }
        .background(ChatFileSavePanel(request: saveRequest, picker: attachmentSavePicker))
        .tint(accent)
        .backgroundPreferenceValue(ComposerWorkspaceAnchor.self) { workspaceAnchor in
            WindowKeyMonitor { event, window in
                guard imageIndex == nil else { return false }
                if fileContent != nil {
                    if event.keyCode == kVK_Escape, event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty {
                        closeFilePreview()
                        return true
                    }
                    return false
                }
                if let request = deletingSideChat {
                    let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
                    if modifiers.isEmpty && event.keyCode == kVK_Escape {
                        finishSideChatDeletion(request, confirmed: false)
                        return true
                    }
                    return modifiers.contains(.command)
                }
                if showingComposerStash, event.keyCode == kVK_Escape,
                   event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
                   acceptsWorkspaceKeys(in: window),
                   (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true {
                    showingComposerStash = false
                    return true
                }
                let command = model.keybindings.config.command(for: event, in: keybindingContext(in: window))
                if handleFindKey(event, command: command, in: window) { return true }
                let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
                if command == .threadCopyReference, utilityPage == nil, acceptsWorkspaceKeys(in: window),
                   let project = model.project, let thread = model.conversation, thread.isDraft != true {
                    if !event.isARepeat { copyThreadReference(thread.id, in: project.id) }
                    return true
                }
                if command == .rightPanelClose, (utilityPage == nil || showsPanelOnUtilityPage),
                   acceptsWorkspaceKeys(in: window), let thread = model.conversation?.id,
                   let tab = rightPanels[thread]?.visibleTab {
                    if !event.isARepeat { requestRightPanelClose([tab], in: thread) }
                    return true
                }
                guard !event.isARepeat else { return false }
                if command == .sidebarToggle, acceptsWorkspaceKeys(in: window) {
                    toggleSidebar()
                    return true
                }
                // A focused terminal hides itself (TerminalSessionView.onHide).
                if command == .terminalToggle, activeTerminal != nil, acceptsWorkspaceKeys(in: window) {
                    toggleTerminal()
                    return true
                }
                switch command {
                case .commandPaletteToggle?: return openCommandPalette(in: window)
                case .filePickerToggle?: return openCommandPalette(in: window, startingAt: .init(fileSearchMode: .files))
                case .projectSearchToggle?:
                    return openCommandPalette(in: window, startingAt: .init(fileSearchMode: .contents))
                default: break
                }
                if let shortcut = SidebarThreadShortcut(command) {
                    return navigateSidebar(shortcut, shelves: shelves, in: window)
                }
                if handleNewThreadKey(command, in: window) { return true }
                if handleRightPanelKey(event, command: command, modifiers: modifiers, in: window) { return true }
                if modifiers == .command, event.keyCode == kVK_Return, acceptsWorkspaceKeys(in: window),
                   let editor = window.firstResponder as? ComposerTextField.Editor,
                   let id = editor.owner?.composerTarget?.threadID, let parent = model.conversation?.id,
                   rightPanels[parent]?.visibleTab == .sideChat(id), let project = model.project {
                    if !editor.hasMarkedText() {
                        model.sendSideChat(.init(projectID: project.id, parentID: parent, id: id))
                    }
                    return true
                }
                switch command {
                case .navigationBack?: return navigate(.back, in: window)
                case .navigationForward?: return navigate(.forward, in: window)
                default: break
                }
                let composing = (window.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
                // ⌘S saves a file being edited, as an editor's own key does; the stash keybinding comes after it.
                if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "s",
                   acceptsWorkspaceKeys(in: window), !composing, WorkspaceFilesView.saveFocusedFile(in: window) {
                    return true
                }
                if command == .composerStash, acceptsWorkspaceKeys(in: window), !composing {
                    guard let editor = window.firstResponder as? ComposerTextField.Editor,
                          let target = editor.owner?.composerTarget, model.conversation?.id == target.threadID,
                          model.attachmentTarget(for: target.threadID) == target, model.conversation?.archived == false,
                          model.pendingToolApproval == nil, model.pendingAgentQuestion == nil else { return false }
                    return handleComposerStashShortcut()
                }
                if command == .usageOpen, acceptsWorkspaceCommands(in: window) {
                    model.openSettings(.usage)
                    return true
                }
                guard acceptsWorkspaceCommands(in: window) else { return false }
                switch command {
                case .composerWorkspace?:
                    guard let workspaceAnchor, workspaceAnchor == model.draftProjectScope, model.canChangeWorkspace else { return false }
                    composerWorkspace = workspaceAnchor
                    return true
                case .composerBranch? where branchDisplay != nil:
                    return openBranchPicker()
                default:
                    return false
                }
            }
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
        .background(ThreadTerminalKeyboard(keybindings: model.keybindings.config))
    }

    private var workspaceContent: some View {
        let findRequest = model.activeThreadFind?.request
        let images = imagePreview.map { previewImages(for: $0.opener.owner) } ?? []
        let imageIndex = imagePreview?.index(in: images)
        let fileContent = filePreview.flatMap { filePreviewContent(for: $0) }
        return AnyView(workspaceSurface(images: images, imageIndex: imageIndex, fileContent: fileContent))
        .onReceive(model.sidebarCommand) { command in
            if imageIndex == nil && fileContent == nil && deletingSideChat == nil { handleSidebarCommand(command) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshSnoozes()
        }
        .background(WorkspaceViewingProbe { model.setWorkspaceViewed($0) })
        .onChange(of: model.threadFindScope) { _, scope in
            findSelection = nil
            if model.threadFind?.thread != scope { model.threadFind = nil }
        }
        .onChange(of: model.draftProjectScope) { _, scope in
            if focusScratchHeadline != scope { focusScratchHeadline = nil }
            if let draftProjectPicker, draftProjectPicker.scope != scope { self.draftProjectPicker = nil }
            if composerModelPicker?.scope != scope { composerModelPicker = nil }
            if sentMessageRewind?.scope != scope { sentMessageRewind = nil }
            composerWorkspace = nil
            choosingWorkspace = false
            terminalWorkspaceChange = nil
            showingComposerStash = false
        }
        .onChange(of: model.conversation?.id) { _, _ in
            addingPanelSurface = nil
            deletingSideChat = nil
        }
        .onChange(of: proactivePullRequestPanelInput, initial: true) { _, input in
            guard let input else { return }
            let thread = input.scope.threadID
            let panel = rightPanels[thread] ?? .init()
            if let tab = proactivePullRequestPanels.observe(input, panel: panel) {
                rightPanels[thread, default: .init()].showProactive(tab)
            }
        }
        // The open thread finds its branch's pull request as it shows and after each turn, with or without a panel
        // listing it, so the sidebar and the thread details show it.
        .task(id: selectedPullRequestDiscovery) {
            if let request = selectedPullRequestDiscovery { await model.discoverSelectedPullRequests(request) }
        }
        .onChange(of: model.threadSelectionRevision) { _, _ in
            expandedProgress.removeAll()
            filePreview = nil
            fileSaveRequest = nil
        }
        .onChange(of: model.sideChatToOpen) { _, request in
            if let scope = request?.scope, model.conversation?.id == scope.parentID {
                rightPanels[scope.parentID, default: .init()].show(.sideChat(scope.id))
            }
        }
        .onChange(of: model.messages.last?.id) { _, _ in
            if model.activeThreadFind != nil { model.threadFind?.refresh() }
        }
        .task(id: findRequest) {
            if let findRequest { await loadFindMatches(findRequest) }
        }
        .onChange(of: model.showingWelcome) { _, showing in
            if showing {
                composerWorkspace = nil
                showingSidebarFilters = false
                focusedComposer = nil
            } else if model.projectPicker == nil {
                focusCurrentComposer()
            }
        }
    }

    private func handleSidebarCommand(_ command: WorkspaceModel.SidebarCommand) {
        switch command {
        case .commandPalette: openCommandPalette()
        case .newThread, .newScratchThread:
            guard let window = NSApp.mainWindow, acceptsWorkspaceKeys(in: window),
                  !model.blocksLeavingThread else { return }
            if command == .newThread {
                openNewThread(in: window)
            } else {
                startScratchThread()
            }
        }
    }

    private var workspaceBody: some View {
        let branchRequest = copyBranchReadRequest
        return AnyView(workspaceContent)
        .task(id: branchRequest) {
            var branches: [String: String] = [:]
            for path in branchRequest.paths {
                if Task.isCancelled { return }
                if let branch = try? await GitWorkspace(path: path).currentBranch(), !branch.isEmpty {
                    branches[path] = branch
                }
            }
            if !Task.isCancelled { checkoutBranches = branches }
        }
        .sheet(isPresented: $choosingWorkspace) {
            if let project = model.project, let thread = model.conversation, let scope = model.draftProjectScope {
                ThreadLocationView(project: project, thread: thread, model: model) { choice in
                    try await applyWorkspaceChange(.init(scope: scope, choice: choice))
                }
            }
        }
        .t3Dialog(item: $backgroundWorkDetails, width: 512) { request in
            BackgroundWorkDetailsCard(model: model, request: request, close: { backgroundWorkDetails = nil })
        }
        .t3Dialog(item: $gitActions.commitDialog) { request in
            GitCommitDialog(store: gitActions, model: model, request: request,
                            status: gitActions.reads[request.context.directory]?.status)
        }
        .t3Dialog(item: $gitActions.confirmation, width: 576, dismissesOnBackdrop: false) { request in
            GitDefaultBranchDialog(store: gitActions, model: model, request: request)
        }
        .t3Dialog(item: $gitActions.publishDialog, dismissesOnBackdrop: false) { request in
            GitPublishDialog(store: gitActions, model: model, request: request)
        }
        .t3Dialog(item: $customSnooze, width: CustomSnoozeView.width, onDismiss: {
            guard openOptionsAfterSnooze else { return }
            openOptionsAfterSnooze = false
            model.openSettings(.threads, anchor: .snoozeOptions)
        }) { request in
            CustomSnoozeView(model: model, target: request.target, editOptions: {
                openOptionsAfterSnooze = true
                customSnooze = nil
            }) { confirmed in
                customSnooze = nil
                if confirmed { finishSnooze(request) }
            }
        }
        .sheet(item: Binding(get: { branchPickerInStrip || branchPickerInDetails ? nil : choosingBranch },
                             set: { if $0 == nil { choosingBranch = nil } })) { scope in
            BranchPickerView(scope: scope, model: model, pasteboard: workspacePasteboard) { choosingBranch = nil }
        }
        .onChange(of: choosingBranch == nil) { _, closed in
            guard closed else { return }
            branchPickerInDetails = false
            if restoreBranchComposerFocus { focusCurrentComposer() }
            restoreBranchComposerFocus = false
        }
        .task(id: BranchReadRequest(scope: model.branchPickerScope, revision: model.repositoryRevision)) {
            guard let scope = model.branchPickerScope else { return }
            if scope.location.awaitsDefaultBase {
                await model.chooseDefaultWorktreeBase(in: scope)
                guard model.branchPickerScope == scope else { return }
            }
            do {
                let branch = try await GitWorkspace(path: scope.directory).currentBranch()
                if !Task.isCancelled { loadedBranch = (scope, branch) }
            } catch {
                if !Task.isCancelled { loadedBranch = nil }
            }
        }
        .t3ConfirmDialog(item: $terminalWorkspaceChange,
                         title: { _ in String(localized: "Close this thread’s terminals?") },
                         message: { _ in String(localized: "Workspace changes require a new terminal in the selected folder.") },
                         destructive: true, identifier: { _ in "terminal-workspace-change" }) { change in
            changeWorkspace(change, closeTerminals: true)
        }
        .t3ConfirmDialog(item: $closingTerminals, title: { $0.title }, message: { $0.message }, destructive: true,
                         identifier: { "close-\($0.accessibilitySuffix)" }) { request in
            closeTerminals(request.target)
        }
        .sheet(item: $model.promptLinkReview, onDismiss: {
            if let scope = focusAfterPromptLink, scope == model.draftProjectScope {
                focusCurrentComposer()
            }
            focusAfterPromptLink = nil
        }) { review in
            PromptLinkView(model: model, review: review) {
                focusAfterPromptLink = model.draftProjectScope
                if model.project?.isScratch == true {
                    model.updateSidebarScope { $0.clear() }
                } else {
                    revealOpenedProject()
                }
            }
        }
        .t3ConfirmDialog(item: $archiveConfirmation,
                         title: { String(localized: "Archive thread \"\($0.title)\"?") },
                         identifier: { _ in "archive-thread" }) { request in
            archive(request)
        }
        .t3ConfirmDialog(item: $sentMessageRewind, title: { $0.title }, message: { $0.message },
                         confirmTitle: sentMessageRewind?.resend == true ? "Run again" : "Edit from here",
                         destructive: true, identifier: { $0.identifier }) { request in
            Task {
                guard model.draftProjectScope == request.scope, model.messagesRevision == request.messagesRevision,
                      model.canEditSentMessages else { return }
                let threadID = request.scope.threadID
                let rewound = await model.rewindSentMessage(request.messageID, in: threadID, resend: request.resend)
                if rewound, !request.resend, model.draftProjectScope == request.scope {
                    showingComposerStash = false
                    focusedComposer = threadID
                }
            }
        }
        // Menus, selects and popovers of the workspace and of its dialogs float over all of it.
        .t3PopupHost()
        .environment(\.keybindings, model.keybindings.config)
    }

    private func finishSideChatDeletion(_ request: SideChatDeletion, confirmed: Bool) {
        deletingSideChat = nil
        let scope = request.scope
        guard scope.parentID == model.conversation?.id, scope.projectID == model.project?.id else { return }
        if confirmed { model.deleteSideChat(scope) }
        if model.sideChat(scope) == nil {
            rightPanels[scope.parentID]?.close([.sideChat(scope.id)])
            focusedComposer = scope.parentID
        } else {
            focusedComposer = scope.id
        }
    }

    private var welcome: some View {
        let defaultModel = model.selectableModel(model.workspace.model)
        let ready = model.hasCredential(for: defaultModel)
        let returning = model.workspace.welcomeCompleted == true || !model.workspace.projects.isEmpty
        return VStack(alignment: .leading, spacing: 18) {
            Text("Welcome to tncode")
                .t3Font(size: 30, weight: .semibold)
                .tracking(-0.75)
                .foregroundStyle(palette.foreground)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("welcome-title")
            Text(ready ? LocalizedStringKey("Open a project to start chatting.")
                 : "Sign in with your account to start chatting. You can also open a project first.")
                .t3Font(size: 14)
                .foregroundStyle(palette.mutedForeground)
            LabeledContent("Model", value: defaultModel.displayModel)
                .t3Font(size: 14)
            HStack(spacing: 8) {
                Button(ready ? "Provider Settings…" : "Sign in…") {
                    model.openSettings(.model, anchor: ready ? nil : .accountSignIn)
                }
                    .buttonStyle(T3ButtonStyle(kind: .outline))
                    .accessibilityIdentifier("model-settings")
                Button("Add Project…") { model.openFolder() }
                    .buttonStyle(T3ButtonStyle(kind: .outline))
                    .focused($welcomeFocus, equals: .addProject)
                    .accessibilityIdentifier("welcome-add-project")
                    .disabled(model.blocksLeavingThread)
            }
            WelcomeProjectsSection(model: model)
            if !returning, let error = model.error { Text(error).foregroundStyle(palette.destructive) }
            Button(returning ? "Close" : ready ? "Start" : "Start without an agent", action: model.finishWelcome)
                .buttonStyle(T3ButtonStyle(kind: .primary))
                .keyboardShortcut(returning ? .cancelAction : .defaultAction)
                .focused($welcomeFocus, equals: .finish)
                .accessibilityIdentifier(returning ? "welcome-close" : "start-workspace")
        }
        .defaultFocus($welcomeFocus, .finish)
        .padding(32)
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(canvas)
        .overlay(alignment: .top) {
            WindowDragArea().frame(height: WorkspaceLayout.headerHeight).padding(.leading, 80)
        }
    }

    private func sidebar(shelves: SidebarShelves) -> some View {
        // On a Dev build's artwork the brand and its buttons turn white, as in T3 Code's SidebarChromeHeader.
        let onBackdrop = identification.artwork != nil
        let scrollTarget = model.conversation.map { thread in
            let hiddenDraft = thread.canDiscardDraft && !shelves.drafts.contains { $0.id == thread.id }
            let projectID = hiddenDraft ? model.project?.id : nil
            return SidebarScrollTarget(id: projectID ?? thread.id, isDraft: thread.isDraft == true)
        }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Button(action: openHomeDraft) {
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        // "tncode" set like T3 Code's wordmark: a bold mark followed by a muted word.
                        Text(verbatim: "tn").t3Font(size: 15, weight: .bold)
                            .foregroundStyle(onBackdrop ? Color.white : palette.sidebarForeground)
                        Text(verbatim: "code").t3Font(size: 14, weight: .medium).tracking(-0.35)
                            .foregroundStyle(onBackdrop ? Color.white.opacity(0.7) : palette.mutedForeground)
                    }
                    .padding(.horizontal, 4)
                    .frame(height: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("tncode home")
                .accessibilityIdentifier("sidebar-home")
                .disabled(model.blocksLeavingThread || model.editingQueuedMessageID != nil)
                .padding(.trailing, 4)
                navigationButton(.back, onBackdrop: onBackdrop)
                navigationButton(.forward, onBackdrop: onBackdrop)
                if let pill = identification.pill {
                    EnvironmentPill(label: pill)
                        .padding(.leading, 12)
                }
                Spacer(minLength: 0)
            }
            // The brand starts at T3 Code's title bar content inset, past the sidebar toggle.
            .padding(.leading, WorkspaceLayout.titlebarContentLeft - 4)
            .padding(.trailing, 8)
            .frame(height: WorkspaceLayout.headerHeight)
            .background(WindowDragArea())

            sidebarControls

            if model.showArchive {
                Button {
                    model.showArchive = false
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "archivebox").t3Font(size: 12)
                        Text("Archived threads")
                        Spacer(minLength: 0)
                        Image(systemName: "xmark").t3Font(size: 10)
                    }
                    .t3Font(size: 12, weight: .medium)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.sidebarMuted)
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
            }

            GeometryReader { viewport in
                ScrollViewReader { reader in
                    ScrollView {
                        if !model.showArchive && model.threadProjects.isEmpty && !shelves.hasThreads {
                            sidebarEmptyState
                        } else {
                            // Like T3 Code's `min-h-full` list with `mt-auto` on the first shelf header, a short list
                            // leaves Snoozed and Settled at the bottom of the sidebar, and a long one scrolls them in after it.
                            VStack {
                                LazyVStack(alignment: .leading, spacing: 1) {
                                    threadShelves(shelves)
                                    sidebarNoThreads(shelves)
                                }
                                .padding(.horizontal, 8)
                                VStack(alignment: .leading, spacing: 1) {
                                    bottomShelves(shelves)
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                                .padding(.horizontal, 8)
                                .padding(.bottom, 8)
                            }
                            .frame(minHeight: viewport.size.height, alignment: .top)
                        }
                    }
                    .onChange(of: scrollTarget) { _, target in
                        guard let id = target?.id else { return }
                        if let snoozed = shelves.snoozed.first(where: { $0.link.id == id }) {
                            reader.scrollTo(snoozed.id)
                        } else {
                            reader.scrollTo(id)
                        }
                    }
                }
            }

            // The chosen accounts' limits, on their own row above the footer's buttons.
            if utilityPage == nil, model.startupFailure == nil {
                SidebarLimitsRow(store: model.providerLimits, stored: $sidebarLimits, running: model.phase.isRunning,
                                 refresh: { model.refreshProviderLimits(automatic: true) },
                                 poll: { model.pollProviderLimits() },
                                 openUsage: {
                                     UsageSettingsView.showLimitsNext()
                                     model.openSettings(.usage)
                                 },
                                 chooseLimits: { model.openSettings(.appearance, anchor: .sidebarLimits, focusDestination: true) })
            }
            sidebarFooter
        }
        .background(alignment: .top) {
            ZStack(alignment: .top) {
                rail
                if let artwork = identification.artwork { SidebarStageBackdrop(artwork: artwork, fade: rail) }
            }
        }
        .onChange(of: canReorderThreads) { _, allowed in
            if !allowed { sidebarThreadDrag.cancel() }
        }
        .onChange(of: projectFilter.selection) { _, _ in sidebarThreadDrag.cancel() }
        .onDisappear { sidebarThreadDrag.cancel() }
        .contentShape(Rectangle())
        .overlay {
            if targetingProjectDrop && targetingAttachmentRow == nil && !model.blocksLeavingThread {
                VStack(spacing: 8) {
                    LucideIcon(.folderPlus, size: 20).foregroundStyle(palette.mutedForeground)
                    Text("Drop folders to add projects")
                        .t3Font(size: 14)
                        .foregroundStyle(palette.sidebarForeground)
                }
                .multilineTextAlignment(.center)
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(rail.opacity(0.9), in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(palette.primary.opacity(0.7), lineWidth: 1)
                }
                .padding(6)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .dropDestination(for: DroppedProjectFolder.self) { items, _ in
            openDroppedProjects(items.map(\.url))
        } isTargeted: {
            targetingProjectDrop = $0
        }
    }

    /// T3 Code's SidebarChromeFooter: Settings and Usage, or Back while a utility page is open,
    /// then the update button at the end.
    private var sidebarFooter: some View {
        HStack(spacing: 4) {
            if utilityPage != nil {
                Button { utilityPage = nil } label: {
                    HStack(spacing: 8) {
                        LucideIcon(.arrowLeft).foregroundStyle(palette.sidebarIcon)
                        Text("Back").t3Font(size: 14, weight: .medium)
                            .foregroundStyle(palette.sidebarMuted.opacity(0.8))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(T3SidebarRowButtonStyle())
                .accessibilityIdentifier("sidebar-back")
            } else {
                sidebarUtilityButton("Settings", icon: .settings, id: "model-settings") { model.openSettings() }
                sidebarUtilityButton("Usage", icon: .chartNoAxesColumn, id: "sidebar-usage") { model.openSettings(.usage) }
                    .disabled(model.startupFailure != nil)
                Spacer(minLength: 0)
            }
            if model.snoozeUndoCount > 0 { snoozeUndoNotice }
            SidebarUpdateButton(updater: model.appUpdater)
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    /// SidebarThreadUndoNotice: "Snoozed," with an Undo link, at the end of the footer row.
    private var snoozeUndoNotice: some View {
        let count = model.snoozeUndoCount
        return HStack(spacing: 4) {
            Text(count == 1 ? "Snoozed," : "Snoozed \(count),")
                .foregroundStyle(palette.sidebarMuted)
            Button("Undo", action: model.undoSnooze)
                .buttonStyle(T3TextLinkStyle(color: palette.sidebarForeground, underline: true))
                .accessibilityIdentifier("undo-snooze")
        }
        .t3Font(size: 11)
        .lineLimit(1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(count == 1 ? "Snoozed 1 thread" : "Snoozed \(count) threads")
        .accessibilityIdentifier("snooze-undo-notice")
    }

    private func sidebarUtilityButton(_ label: String, icon: LucideGlyph, id: String,
                                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            LucideIcon(icon)
        }
        .buttonStyle(T3SidebarIconButtonStyle(size: 32))
        .help(Text(localized: label))
        .accessibilityLabel(Text(localized: label))
        .accessibilityIdentifier(id)
    }

    /// AppSidebarLayout's SidebarTrigger: fixed past the traffic lights whether or not the sidebar shows.
    private var sidebarToggle: some View {
        Button(action: toggleSidebar) {
            LucideIcon(sidebarHidden ? .panelLeft : .panelLeftClose)
        }
        .buttonStyle(T3IconButtonStyle(size: WorkspaceLayout.titlebarControlSize, hoverFill: palette.sidebarAccent,
                                       onBackdrop: !sidebarHidden && identification.artwork != nil))
        .help(shortcutHint("Toggle main sidebar", .sidebarToggle))
        .accessibilityLabel("Toggle main sidebar")
        .accessibilityAddTraits(sidebarHidden ? [] : .isSelected)
        .accessibilityIdentifier("toggle-sidebar")
        .padding(.leading, WorkspaceLayout.sidebarToggleX)
        .frame(height: WorkspaceLayout.headerHeight)
    }

    /// A tooltip naming the command's key, such as "Toggle main sidebar (⌘B)"; just the text when it has none.
    private func shortcutHint(_ text: String, _ command: KeybindingCommand,
                              in context: KeybindingContext = .init()) -> String {
        model.keybindings.config.hint(NSLocalizedString(text, comment: "Tooltip"), for: command, in: context)
    }

    private func toggleSidebar() {
        if !sidebarHidden { showingSidebarFilters = false }
        withAnimation(.easeOut(duration: 0.2)) { sidebarHidden.toggle() }
    }

    private func navigationButton(_ direction: WorkspaceModel.NavigationDirection, onBackdrop: Bool) -> some View {
        let back = direction == .back
        let label = back ? "Go back" : "Go forward"
        return Button { model.navigate(direction) } label: {
            LucideIcon(back ? .arrowLeft : .arrowRight, size: 14)
        }
        .buttonStyle(T3IconButtonStyle(hoverFill: palette.sidebarAccent, onBackdrop: onBackdrop))
        .help(shortcutHint(label, back ? .navigationBack : .navigationForward))
        .accessibilityLabel(Text(localized: label))
        .accessibilityIdentifier(back ? "workspace-history-back" : "workspace-history-forward")
        .disabled(!model.canNavigate(direction))
    }

    /// T3 Code's message when the scope leaves no pinned, active or snoozed rows to show.
    @ViewBuilder
    private func sidebarNoThreads(_ shelves: SidebarShelves) -> some View {
        let shown = shelves.drafts.count + shelves.pinned.count + shelves.active.count + shelves.snoozed.count
        let scoped = orderedProjects.filter { projectFilter.selection.contains($0.id) }
        if !model.showArchive, shelves.groups.isEmpty, shown == 0, shelves.settled.isEmpty || !scoped.isEmpty {
            VStack(spacing: 8) {
                if scoped.isEmpty {
                    Text("No threads yet")
                } else {
                    Group {
                        if !shelves.settled.isEmpty {
                            scoped.count > 1 ? Text("No active threads in these projects")
                                : Text("No active threads in \(scoped[0].displayTitle)")
                        } else {
                            scoped.count > 1 ? Text("No threads in these projects yet")
                                : Text("No threads in \(scoped[0].displayTitle) yet")
                        }
                    }
                    Button("Show all projects") { model.updateSidebarScope { $0.clear() } }
                        .buttonStyle(T3SidebarOutlineButtonStyle())
                        .accessibilityIdentifier("sidebar-clear-project-scope")
                }
            }
            .t3Font(size: 12)
            .foregroundStyle(palette.mutedForeground.opacity(0.6))
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 8)
            .padding(.vertical, 24)
            .accessibilityIdentifier("sidebar-no-threads")
        }
    }

    private var sidebarEmptyState: some View {
        VStack(spacing: 8) {
            Text("No projects yet")
                .t3Font(size: 12)
                .foregroundStyle(palette.mutedForeground.opacity(0.6))
                .frame(minHeight: 16)
            Button {
                model.openFolder()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus").t3Font(size: 10, weight: .medium)
                    Text("Add project")
                }
            }
            .buttonStyle(T3SidebarOutlineButtonStyle())
            .accessibilityIdentifier("sidebar-add-project")
            .disabled(model.blocksLeavingThread)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    private func openDroppedProjects(_ urls: [URL]) -> Bool {
        do {
            guard try model.openDroppedProjects(urls) else { return false }
            revealOpenedProject()
            focusedComposer = model.conversation?.id
            return true
        } catch {
            model.toasts.error(String(localized: "Failed to add project"), error)
            return false
        }
    }

    private func revealOpenedProject() {
        guard let project = model.project else { return }
        let id = model.sidebarGroupID(for: project)
        if !projectFilter.selection.isEmpty, !projectFilter.selection.contains(id) {
            model.updateSidebarScope { $0.clear() }
        }
        model.setSidebarFolderCollapsed(false, for: id)
        guard SidebarShelves.showsGroupSections(model: model, grouped: grouped) else { return }
        let parents = model.projectGroups.filter { $0.contains(project) }
        if parents.allSatisfy({ $0.sidebarCollapsed == true }) {
            // A project outside the named groups belongs to the ungrouped section.
            model.setProjectGroupCollapsed(parents.first?.id, collapsed: false)
        }
    }

    /// SidebarThreadHeader: the project scope button and New thread, side by side with no gap.
    private var sidebarControls: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            if !orderedProjects.isEmpty {
                scheduledTasksButton
                sidebarOptions
            }
            Button {
                let event = NSApp.currentEvent
                let mouseClick = event?.type == .leftMouseUp || event?.type == .leftMouseDown
                newThread(inCurrentProject: mouseClick && event?.modifierFlags.contains(.shift) == true)
            } label: {
                LucideIcon(.squarePen)
            }
            .buttonStyle(T3SidebarIconButtonStyle())
            .help(orderedProjects.count > 1
                  ? shortcutHint("New thread", .chatNew) + "\n"
                      + shortcutHint("New thread in current project: Shift+click", .chatNewLocal)
                  : shortcutHint("New thread", .chatNew))
            .accessibilityLabel("New thread")
            .accessibilityIdentifier("new-conversation")
            .disabled(orderedProjects.isEmpty || model.blocksLeavingThread)
        }
        .padding(8)
    }

    /// Opens the Scheduled tasks page over the thread, and closes it again from its list. From a task's page it
    /// goes back to the list.
    private var scheduledTasksButton: some View {
        let showing = utilityPage?.isScheduledTasks == true
        return Button {
            utilityPage = utilityPage == .scheduledTasks() ? nil : .scheduledTasks()
        } label: {
            LucideIcon(.timer)
        }
        .buttonStyle(T3SidebarIconButtonStyle(active: showing))
        .help(Text("Scheduled tasks"))
        .accessibilityLabel(Text("Scheduled tasks"))
        .accessibilityAddTraits(showing ? .isSelected : [])
        .accessibilityIdentifier("sidebar-scheduled-tasks")
        .disabled(model.blocksLeavingThread)
    }

    /// The projects in the order the grouped sidebar shows their folders, each once.
    private var groupedFolderOrder: [Project] {
        guard SidebarShelves.showsGroupSections(model: model, grouped: grouped) else { return filteredProjects }
        var seen = Set<UUID>()
        return SidebarGroupSections.arrange(filteredProjects, groups: model.projectGroups, project: { $0 })
            .flatMap(\.folders).filter { seen.insert($0.id).inserted }
    }

    private func visibleSnoozedRows(_ rows: [SnoozedRow]) -> [SnoozedRow] {
        if model.workspace.snoozedShelfExpanded == true { return rows }
        return rows.filter { $0.link.id == model.conversation?.id }
    }

    @ViewBuilder
    private func threadShelves(_ shelves: SidebarShelves) -> some View {
        let dragging = canReorderThreads && sidebarThreadDrag.isDragging
        if !shelves.drafts.isEmpty {
            ForEach(shelves.drafts) { link in threadRow(link, variant: .card) }
            if !shelves.pinned.isEmpty || !shelves.active.isEmpty || !shelves.groups.isEmpty || !shelves.emptyProjects.isEmpty {
                Rectangle().fill(palette.border.opacity(0.6)).frame(height: 1)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .accessibilityHidden(true)
            }
        }
        // T3 Code names the Pinned shelf only while a drag can drop into it.
        if dragging {
            shelfDropTarget(.init(shelf: .pinned, slot: .first), label: "Pinned", id: "sidebar-pinned-drop")
        }
        ForEach(shelves.pinned) { link in threadRow(link, variant: .card, reorder: canReorderThreads) }
        if grouped {
            ForEach(shelves.active) { link in threadRow(link, variant: .card) }
            if shelves.sections.isEmpty {
                ForEach(shelves.groups) { group in
                    projectGroup(group.project, items: group.rows, hidden: group.hidden,
                                 first: group.id == shelves.groups.first?.id && shelves.pinned.isEmpty && shelves.active.isEmpty)
                }
            } else {
                ForEach(shelves.sections) { section in
                    groupSectionHeader(section,
                                       first: section.id == shelves.sections.first?.id && shelves.pinned.isEmpty)
                    if !section.collapsed {
                        ForEach(section.folders) { group in
                            projectGroup(group.project, items: group.rows, hidden: group.hidden,
                                         first: group.id == section.folders.first?.id)
                        }
                    }
                }
            }
        } else {
            if dragging {
                if !shelves.pinned.isEmpty {
                    shelfDropTarget(.init(shelf: .pinned, slot: .last), id: "sidebar-pinned-end-drop")
                }
                shelfDropTarget(.init(shelf: .active, slot: .first), label: "Active", id: "sidebar-active-drop")
            }
            ForEach(shelves.active) { link in threadRow(link, variant: .card, reorder: canReorderThreads) }
            if dragging && !shelves.active.isEmpty {
                shelfDropTarget(.init(shelf: .active, slot: .last), id: "sidebar-active-end-drop")
            }
            ForEach(shelves.emptyProjects) { project in emptyProjectRow(project) }
        }
    }

    /// Snoozed and Settled sit after the rows, like T3 Code's shelf block. They are built eagerly so the
    /// headers exist even when a long list pushes them below the fold.
    @ViewBuilder
    private func bottomShelves(_ shelves: SidebarShelves) -> some View {
        if !shelves.snoozed.isEmpty {
            let expanded = model.workspace.snoozedShelfExpanded == true
            Button {
                model.setSnoozedShelfExpanded(!expanded)
            } label: {
                shelfHeader("Snoozed", count: shelves.snoozed.count, expanded: expanded)
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            .accessibilityIdentifier("snoozed-shelf")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            ForEach(visibleSnoozedRows(shelves.snoozed)) { row in
                threadRow(row.link, variant: .snoozed(until: row.deadline), reorder: canReorderThreads)
            }
        }
        if !shelves.settled.isEmpty {
            Button {
                settledExpanded.toggle()
            } label: {
                shelfHeader("Settled", count: shelves.settled.count, expanded: settledExpanded)
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            .accessibilityIdentifier("settled-shelf")
            .accessibilityValue(settledExpanded ? "Expanded" : "Collapsed")
            if settledExpanded {
                ForEach(shelves.settled) { link in threadRow(link, variant: .settled, reorder: canReorderThreads) }
            }
        }
    }

    private func shelfHeader(_ title: String, count: Int, expanded: Bool) -> some View {
        HStack(spacing: 8) {
            Text(localized: title).fontWeight(.medium)
            Spacer(minLength: 0)
            Text(count.formatted())
            Image(systemName: "chevron.down")
                .t3Font(size: 10, weight: .medium)
                .rotationEffect(.degrees(expanded ? 0 : -90))
        }
        .t3Font(size: 12)
        .foregroundStyle(palette.sidebarMuted)
        .padding(.horizontal, 8)
        .frame(height: 32)
        .padding(.horizontal, 2)
        .contentShape(Rectangle())
    }

    /// A project group's heading in the grouped sidebar: a click opens or closes it, and a closed one keeps the
    /// most urgent state of the threads under it in view.
    private func groupSectionHeader(_ section: SidebarGroupSection, first: Bool) -> some View {
        let groupID: UUID? = if case .group(let id) = section.kind { id } else { nil }
        let identifier = groupID.map { "project-group-section-\($0)" } ?? "project-group-section-ungrouped"
        return Button {
            model.setProjectGroupCollapsed(groupID, collapsed: !section.collapsed)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down")
                    .t3Font(size: 9, weight: .semibold)
                    .rotationEffect(.degrees(section.collapsed ? -90 : 0))
                    .foregroundStyle(palette.sidebarIcon)
                Text(verbatim: section.title)
                    .t3Font(size: 12, weight: groupID == nil ? .medium : .semibold)
                    .foregroundStyle(groupID == nil ? palette.sidebarMuted : palette.sidebarForeground.opacity(0.9))
                    .lineLimit(1)
                if section.collapsed, let dot = folderDot(section.threads) {
                    Circle().fill(dot).frame(width: 6, height: 6).accessibilityHidden(true)
                }
                Rectangle().fill(palette.border).frame(height: 1).frame(maxWidth: .infinity)
                    .accessibilityHidden(true)
                Text(section.folders.count.formatted())
                    .t3Font(size: 12)
                    .monospacedDigit()
                    .foregroundStyle(palette.sidebarMuted)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, first ? 0 : 10)
        .contextMenu {
            if let groupID {
                Button("Show only this group") { model.showProjectGroup(groupID) }
            }
        }
        .accessibilityIdentifier(identifier)
        .accessibilityValue(section.collapsed ? "Collapsed" : "Expanded")
    }

    private func sidebarDrop(at placement: SidebarThreadPlacement) -> SidebarThreadDrag.Destination? {
        guard canReorderThreads else { return nil }
        return .init(drag: sidebarThreadDrag, placement: placement, order: { origin in
            model.sidebarDropOrder(origin, at: placement, settledExpanded: settledExpanded)
        }, receive: { origin in
            model.dropSidebarThread(origin, at: placement, settledExpanded: settledExpanded)
        })
    }

    private func shelfDropTarget(_ placement: SidebarThreadPlacement, label: String? = nil, id: String) -> some View {
        Group {
            if let label {
                Text(localized: label).t3Font(size: 12, weight: .medium).foregroundStyle(palette.sidebarMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 10).padding(.top, 4).padding(.bottom, 2)
                    .accessibilityIdentifier(id)
            } else {
                Color.clear.frame(height: 8)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(placement.shelf == .pinned ? "End of Pinned" : "End of Active")
                    .accessibilityIdentifier(id)
            }
        }
        .background(alignment: .bottom) {
            if sidebarThreadDrag.insertion?.placement == placement {
                Rectangle().fill(accent).frame(height: 2)
            }
        }
        .background {
            AttachmentDropDestination(canDrop: false, perform: { _ in false }, isTargeted: { _ in },
                                      threadDrop: sidebarDrop(at: placement), receivesAttachments: false)
                .accessibilityHidden(true)
        }
    }

    /// The project filter. T3 Code shows a folder here; tncode shows a filter, or the name of the group it shows.
    private var sidebarOptions: some View {
        let selected = orderedProjects.filter { projectFilter.selection.contains($0.id) }
        let group = model.activeProjectGroup
        let label = if let group {
            String(localized: "Group: \(group.name)")
        } else if selected.isEmpty {
            String(localized: "Projects")
        } else {
            String(localized: "Projects: \(selected.map(\.displayTitle).joined(separator: ", "))")
        }
        return Button { showingSidebarFilters.toggle() } label: {
            if let group {
                HStack(spacing: 4) {
                    // Shortened by hand: a width cap would stretch a short name to the cap.
                    Text(verbatim: group.name.count > 16 ? group.name.prefix(15) + "…" : group.name)
                        .t3Font(size: 13)
                        .foregroundStyle(palette.sidebarForeground)
                        .lineLimit(1)
                        .fixedSize()
                    LucideIcon(.chevronDown, size: 12)
                }
            } else if selected.isEmpty {
                LucideIcon(.listFilter)
            } else {
                HStack(spacing: -4) {
                    ForEach(selected.prefix(2)) { project in
                        ProjectIconView(icon: project.icon, size: selected.count == 1 ? 16 : 14,
                                        fallback: "bubble.left", projectName: project.isScratch ? nil : project.title)
                            .background(rail, in: RoundedRectangle(cornerRadius: 4))
                    }
                }
            }
        }
        .buttonStyle(T3SidebarIconButtonStyle(fitsLabel: group != nil))
        .focused($sidebarProjectsFocused)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("thread-filters")
        .anchorPreference(key: SidebarProjectsAnchor.self, value: .bounds) { $0 }
        .onDisappear { showingSidebarFilters = false }
    }

    private func sidebarProjectPicker(anchoredAt button: CGRect, viewport: CGSize) -> some View {
        let width = min(288, viewport.width)
        let x = min(button.minX, viewport.width - width)
        let y = button.maxY + 4
        return ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle())
                .onTapGesture { showingSidebarFilters = false }
                .accessibilityHidden(true)
            SidebarProjectScopePicker(
                model: model, availableHeight: min(368, viewport.height - y),
                dismiss: {
                    showingSidebarFilters = false
                    if NSApp.currentEvent?.type == .keyDown { sidebarProjectsFocused = true }
                }
            )
            .frame(width: width)
            .offset(x: x, y: y)
        }
    }

    /// resolveSidebarFolderDot: the most urgent state among a closed folder's threads.
    private func folderDot(_ hidden: [SidebarThread]) -> Color? {
        let states = hidden.map {
            SidebarRowState(turn: model.sidebarTurnStatus(of: $0.id, automationApproval: $0.thread.automationRun?.stage == .waitingForApproval), result: $0.thread.unseenTurnEnd,
                            worktreeLaunch: $0.thread.worktreeLaunch, woke: false)
        }
        if states.contains(where: { $0.status == .input || $0.status == .approval }) { return palette.warning }
        if states.contains(where: { $0.status == .failed }) { return palette.destructiveForeground }
        if states.contains(where: { $0.status == .ready && $0.isUnread }) { return palette.success }
        if states.contains(where: \.isWorking) { return palette.info }
        return nil
    }

    @ViewBuilder
    private func projectRowLabel(_ project: Project) -> some View {
        ProjectIconView(icon: project.icon, fallback: "bubble.left",
                        projectName: project.isScratch ? nil : project.title)
            .accessibilityHidden(true)
        Text(project.displayTitle).lineLimit(1)
            .t3Font(size: 14, weight: .medium)
            .foregroundStyle(palette.sidebarForeground.opacity(0.9))
    }

    private func emptyProjectRow(_ project: Project) -> some View {
        Button { startThread(in: project.id) } label: {
            HStack(spacing: 10) {
                projectRowLabel(project)
                Spacer(minLength: 0)
                LucideIcon(.squarePen, size: 14).foregroundStyle(palette.sidebarIcon)
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
        }
        .buttonStyle(T3SidebarRowButtonStyle())
        .help("New thread in \(project.displayTitle)")
        .accessibilityLabel("New thread in \(project.displayTitle)")
        .accessibilityIdentifier("sidebar-empty-project-\(project.id)")
        .disabled(model.blocksLeavingThread)
        .contextMenu { DeferredMenuContent { projectActions(project) } }
    }

    private func projectGroup(_ project: Project, items: [SidebarThread], hidden: [SidebarThread] = [],
                              first: Bool = false) -> some View {
        let expanded = project.sidebarFolderCollapsed != true
        return VStack(alignment: .leading, spacing: 1) {
            SidebarRowHover { hovering in
                Button {
                    model.setSidebarFolderCollapsed(expanded, for: project.id)
                } label: {
                    HStack(spacing: 10) {
                        projectRowLabel(project)
                        if !expanded, let dot = folderDot(hidden) {
                            Circle().fill(dot).frame(width: 6, height: 6).accessibilityHidden(true)
                        }
                        Spacer(minLength: 0)
                        if hovering {
                            Color.clear.frame(width: 24, height: 1).accessibilityHidden(true)
                        } else if !expanded && !hidden.isEmpty {
                            Text(hidden.count.formatted()).t3Font(size: 12).monospacedDigit()
                        }
                        Image(systemName: "chevron.down")
                            .t3Font(size: 10, weight: .medium)
                            .rotationEffect(.degrees(expanded ? 0 : -90))
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("project-group-\(project.id)")
                .accessibilityValue(project.icon?.summary ?? String(localized: "Default project icon"))
                .accessibilityAddTraits(expanded ? .isSelected : [])
                .overlay(alignment: .trailing) {
                    Button { startThread(in: project.id) } label: {
                        SidebarFolderActionGlyph(hovering: hovering)
                    }
                    .buttonStyle(T3SidebarIconButtonStyle(size: 24))
                    .help("New thread in \(project.displayTitle)")
                    .accessibilityLabel("New thread in \(project.displayTitle)")
                    .accessibilityIdentifier("project-new-thread-\(project.id)")
                    .disabled(model.blocksLeavingThread)
                    .padding(.trailing, 24)
                }
            }
            .foregroundStyle(palette.sidebarMuted)
            .modifier(T3SidebarRowBackground(selected: false, targeted: false, draft: false))
            .padding(.top, first ? 0 : 8)
            .contextMenu { DeferredMenuContent { projectActions(project) } }

            ForEach(items) { link in threadRow(link, variant: .folder) }
        }
    }

    private func threadRow(_ link: SidebarThread, variant: SidebarRowVariant, reorder: Bool = false) -> some View {
        let thread = link.thread
        let project = link.project
        let selected = model.conversation?.id == link.id
        let acceptsAttachments = !thread.archived && thread.importedPiSessionID == nil && thread.worktreeLaunch == nil &&
            thread.composerSubmission == nil && (!model.blocksLeavingThread || selected)
        let origin = reorder ? model.sidebarDragOrigin(for: link) : nil
        let source: SidebarThreadDrag.Source? = origin.map { _ in
            .init(drag: sidebarThreadDrag, origin: {
                model.sidebarDragOrigin(threadID: link.id, in: link.project.id)
            })
        }
        let drop = origin?.section.orderedShelf.flatMap {
            sidebarDrop(at: .init(shelf: $0, slot: .row(link.id)))
        }
        var wokeAt: Date?
        if case let .woke(at: deadline) = thread.snoozeStatus(at: model.snoozeClock) { wokeAt = deadline }
        var deadline: String?
        if case let .snoozed(until: date) = variant {
            deadline = ThreadSnoozeSchedule.deadlineLabel(date, after: model.snoozeClock)
        }
        let rename = inlineRename.flatMap { !$0.inHeader && $0.threadID == link.id ? $0 : nil }
        let row = SidebarRowContext(
            threadID: link.id, projectID: project.id, variant: variant, selected: selected,
            state: SidebarRowState(turn: model.sidebarTurnStatus(of: link.id, automationApproval: thread.automationRun?.stage == .waitingForApproval), result: thread.unseenTurnEnd,
                                   worktreeLaunch: thread.worktreeLaunch, woke: wokeAt != nil,
                                   waiting: model.isWaitingOnBackgroundWork(link.id)),
            wokeAt: wokeAt, workingSince: model.workingSince(link.id), unsent: !selected && thread.hasUnsentMessage,
            isDraft: thread.isDraft == true, pinned: thread.threadShelf == .pinned, title: thread.displayTitle,
            draftTitle: thread.isDraft == true ? model.openDraftListing(for: thread)?.title ?? thread.sidebarDraftTitle : nil,
            canDiscardDraft: thread.canDiscardDraft,
            time: thread.lastActiveAt.map { SidebarTimeLabel.compact($0, now: model.snoozeClock) } ?? "",
            deadline: deadline, projectTitle: project.displayTitle, projectName: project.isScratch ? nil : project.title,
            projectIcon: project.icon, isScratch: project.isScratch,
            provider: model.modelSettings(for: thread, in: project).provider,
            environment: .local, runningTerminals: terminalActivity.runningByThread[link.id] ?? 0,
            runningSubagents: model.runningSubagentCount(of: link.id),
            pullRequest: thread.isDraft == true ? nil : SidebarPullRequestBadge(thread.pullRequestLinks),
            issues: thread.isDraft == true ? nil : SidebarIssueBadge(thread.issueLinks),
            canSnooze: model.canSnooze(ThreadSnoozeTarget(projectID: project.id, threadID: link.id)),
            operationsInProgress: model.operationsInProgress, blocksLeavingThread: model.blocksLeavingThread,
            acceptsAttachments: acceptsAttachments, targeted: targetingAttachmentRow == link.id,
            multilineFolders: folderRowsMultiline, renaming: rename != nil,
            renameFocused: rename != nil && inlineRenameFocused, draggable: source != nil,
            dropPlacement: drop?.placement,
            insertion: drop.flatMap { drop in sidebarThreadDrag.insertion.flatMap { $0.placement == drop.placement ? $0 : nil } })
        return SidebarThreadRow(
            row: row, model: model, renameField: rename.map(inlineRenameField), source: source, drop: drop,
            open: {
                // SidebarThreadRow: a click opens the thread, and the second click of a double-click renames it.
                let link = liveSidebarThread(link)
                if NSApp.currentEvent?.clickCount == 2, link.thread.isDraft != true, !link.thread.archived,
                   model.conversation?.id == link.id {
                    beginInlineRename(link.thread, in: link.project, inHeader: false)
                } else {
                    openThread(link)
                }
            },
            openPullRequest: { openSidebarPullRequest(liveSidebarThread(link)) },
            openLinkedItems: { openSidebarLinkedItems(liveSidebarThread(link)) },
            revealTerminal: { revealSidebarTerminal(liveSidebarThread(link)) },
            snoozeMenu: { snoozeMenuEntries(SnoozeRequest(target: row.target, fromSidebar: true)) },
            receiveDrop: { items in
                let urls = items.compactMap(ComposerAttachmentInput.fileURL(from:))
                if !model.blocksLeavingThread && urls.count == items.count &&
                    urls.allSatisfy({ (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }) {
                    return openDroppedProjects(urls)
                }
                let attachments = ComposerAttachmentInput.readAttachments(from: items)
                guard acceptsAttachments, !attachments.isEmpty,
                      model.attach(attachments, to: ComposerAttachmentTarget(threadID: link.id)) else {
                    return false
                }
                openThread(liveSidebarThread(link))
                return true
            },
            targetDrop: { targeted in
                if targeted && acceptsAttachments { targetingAttachmentRow = link.id }
                else if targetingAttachmentRow == link.id { targetingAttachmentRow = nil }
            }
        ) {
            let link = liveSidebarThread(link)
            threadActions(link.thread, project: link.project, fromSidebar: true)
        }
        .equatable()
    }

    /// A row's pull request badge, as T3 Code's: several open the Linked items list; one opens itself in the right
    /// panel, which opens its thread, or in the browser when pull requests open there.
    private func openSidebarPullRequest(_ link: SidebarThread) {
        guard let badge = SidebarPullRequestBadge(link.thread.pullRequestLinks) else { return }
        guard badge.count == 1 else { return openSidebarLinkedItems(link) }
        guard pullRequestLinksOpenInApp, !Self.requestsExternalLink(NSApp.currentEvent) else {
            openURL(badge.reference.url)
            return
        }
        openThread(link)
        guard model.conversation?.id == link.id else { return }
        openWorkspaceContentLink(badge.reference.url)
    }

    /// A row's issue badge, and its pull request badge for several: the thread with its Linked items list.
    private func openSidebarLinkedItems(_ link: SidebarThread) {
        openThread(link)
        guard model.conversation?.id == link.id else { return }
        rightPanels[link.id, default: .init()].show(.linkedItems)
    }

    /// A row's running terminal (revealThreadTerminal): the thread with its terminal drawer open, else its right
    /// panel's terminal.
    private func revealSidebarTerminal(_ link: SidebarThread) {
        openThread(link)
        guard model.conversation?.id == link.id else { return }
        if let index = openTerminals.firstIndex(where: { $0.id == activeTerminal }) {
            focusedComposer = nil
            openTerminals[index].isOpen = true
        } else if let panel = rightPanels[link.id], let tab = panel.tabs.first(where: { panel.terminals[$0] != nil }) {
            focusedComposer = nil
            rightPanels[link.id]?.show(tab)
        }
    }

    /// The row's thread as the workspace holds it now. A row its last evaluations skipped keeps the one it drew,
    /// so its actions and menu look it up when they run.
    private func liveSidebarThread(_ link: SidebarThread) -> SidebarThread {
        guard let project = model.threadProjects.first(where: { $0.id == link.project.id }),
              let thread = project.conversations.first(where: { $0.id == link.id }) else { return link }
        return SidebarThread(project: project, thread: thread)
    }

    @ViewBuilder
    /// T3 Code's project folder menu: New thread, Copy path, Pin project and Project settings. Renaming,
    /// relinking and removing the project live in Project settings.
    private func projectActions(_ project: Project) -> some View {
        Button("New thread") { startThread(in: project.id) }
            .disabled(model.blocksLeavingThread)
        projectFolderActions(project)
    }

    @ViewBuilder
    private func projectFolderActions(_ project: Project) -> some View {
        if !project.isScratch {
            Button("Copy path") { copyProjectPath(project.id) }
            .accessibilityIdentifier("project-copy-path")
        }
        Button(project.pinned == true ? "Unpin project" : "Pin project") {
            model.setProjectPinned(project.id, pinned: project.pinned != true)
        }
        .accessibilityIdentifier("toggle-project-pin-\(project.id)")
        if !project.isScratch {
            Button("Project settings") { openProjectSettings(project.id) }
                .accessibilityIdentifier("project-settings")
        }
    }

    /// `projectActions` as rows of a T3 menu.
    private func projectMenuEntries(_ project: Project) -> [T3MenuItem] {
        var items = [T3MenuItem.item("New thread", icon: .lucide(.squarePen), disabled: model.blocksLeavingThread) {
            startThread(in: project.id)
        }]
        if !project.isScratch {
            items.append(.item("Copy path", icon: .lucide(.copy), identifier: "project-copy-path") {
                copyProjectPath(project.id)
            })
        }
        items.append(.item(project.pinned == true ? "Unpin project" : "Pin project",
                           icon: .lucide(project.pinned == true ? .pinOff : .pin),
                           identifier: "toggle-project-pin-\(project.id)") {
            model.setProjectPinned(project.id, pinned: project.pinned != true)
        })
        if !project.isScratch {
            items.append(.item("Project settings", icon: .lucide(.settings), identifier: "project-settings") {
                openProjectSettings(project.id)
            })
        }
        return items
    }

    private func openProjectSettings(_ id: UUID) {
        showingSidebarFilters = false
        model.openSettings(.project, projectID: id)
    }

    /// T3 Code's thread action menu (threadActionMenu.logic.ts). The header offers Find in thread and the
    /// sidebar offers the project filter instead.
    @ViewBuilder
    private func threadActions(_ thread: Conversation, project: Project, fromSidebar: Bool = false) -> some View {
        if thread.isDraft == true && !thread.archived {
            draftActions(thread, project: project)
        } else {
            if !fromSidebar {
                Button("Find in thread") {
                    openThread(SidebarThread(project: project, thread: thread))
                    let scope = SidebarMessageSearch.Thread(projectID: project.id, threadID: thread.id)
                    if model.threadFindScope == scope { openFind(in: scope) }
                }
                .accessibilityIdentifier("find-in-thread")
                .disabled(model.blocksLeavingThread && model.conversation?.id != thread.id)
            }
            submittedThreadActions(thread, project: project, fromSidebar: fromSidebar)
        }
    }

    /// T3 Code's draft menu: Copy ▸ Path / Branch, Project settings, then Discard draft.
    @ViewBuilder
    private func draftActions(_ thread: Conversation, project: Project) -> some View {
        threadCopyMenu(thread, project: project)
        if !project.isScratch {
            Button("Project settings") { openProjectSettings(project.id) }
                .accessibilityIdentifier("draft-project-settings")
        }
        Divider()
        Button("Discard draft", systemImage: "trash", role: .destructive) { model.discardDraft(thread.id, in: project.id) }
            .accessibilityIdentifier("discard-draft")
            .disabled(model.operationsInProgress || !thread.canDiscardDraft)
    }

    private var copyBranchReadRequest: CopyBranchReadRequest {
        var paths = Set(model.sidebarThreads.compactMap {
            ThreadCopyTarget(project: $0.project, thread: $0.thread).branchReadPath
        })
        if let project = model.project, let thread = model.conversation {
            if let path = ThreadCopyTarget(project: project, thread: thread).branchReadPath { paths.insert(path) }
            if let previous = project.previousWorktreePath(for: thread) { paths.insert(previous) }
        }
        return CopyBranchReadRequest(paths: paths, revision: model.repositoryRevision)
    }

    /// The thread menu's Copy items, with T3 Code's failure toasts.
    private func copy(_ field: ThreadCopyTarget.Field, from target: ThreadCopyTarget) {
        copyTask?.cancel()
        copyTask = Task {
            do {
                try await target.copy(field, to: workspacePasteboard)
            } catch {
                guard !Task.isCancelled else { return }
                let title = switch field {
                case .path: String(localized: "Failed to copy path")
                case .branch: String(localized: "Failed to copy branch")
                case .id: String(localized: "Failed to copy thread ID")
                }
                model.toasts.error(title, error)
            }
        }
    }

    private func copyThreadReference(_ threadID: UUID, in projectID: UUID) {
        copyTask?.cancel()
        do { try model.copyThreadReference(threadID, in: projectID, to: workspacePasteboard) }
        catch { model.toasts.error(String(localized: "Failed to copy thread"), error) }
    }

    private func copyProjectPath(_ projectID: UUID) {
        copyTask?.cancel()
        do { try model.copyProjectPath(projectID, to: workspacePasteboard) }
        catch { model.toasts.error(String(localized: "Failed to copy path"), error) }
    }

    private func threadCopyMenu(_ thread: Conversation, project: Project) -> some View {
        let target = ThreadCopyTarget(project: project, thread: thread)
        let hasBranch = target.branchReadPath.map { checkoutBranches[$0] != nil } ?? (target.draftBase?.isEmpty == false)
        let prefix = target.isDraft ? "draft-copy" : "thread-copy"
        let hasPath = !target.isDraft || !target.path.isEmpty
        return Menu("Copy") {
            if hasPath {
                Button("Path") { copy(.path, from: target) }
                    .accessibilityIdentifier(prefix + "-path")
            }
            if hasBranch {
                Button("Branch") { copy(.branch, from: target) }
                    .accessibilityIdentifier(prefix + "-branch")
            }
            if !target.isDraft {
                if thread.isDraft != true {
                    Button("Thread") { copyThreadReference(thread.id, in: project.id) }
                    .accessibilityIdentifier("thread-copy-reference")
                }
                Button("Thread ID") { copy(.id, from: target) }
                    .accessibilityIdentifier("thread-copy-id")
            }
        }
        .accessibilityIdentifier(prefix)
        .disabled(target.isDraft && !hasPath && !hasBranch)
    }

    private func turnIntoProject(_ thread: Conversation, project: Project) -> some View {
        Button("Turn into project") {
            if model.convertScratchThread(thread.id, in: project.id) {
                model.toasts.add(.success, title: String(localized: "Project created"), description: thread.title)
            }
        }
        .accessibilityIdentifier("turn-into-project")
        .disabled(model.operationsInProgress)
    }

    @ViewBuilder
    private func submittedThreadActions(_ thread: Conversation, project: Project, fromSidebar: Bool) -> some View {
        if !thread.archived {
            Button(thread.threadShelf == .pinned ? "Unpin thread" : "Pin thread") {
                model.moveConversation(thread.id, in: project.id,
                                       to: thread.threadShelf == .pinned ? .active : .pinned)
            }
            .disabled(model.operationsInProgress)
            Button(thread.threadShelf == .settled ? "Un-settle thread" : "Settle thread") {
                model.moveConversation(thread.id, in: project.id,
                                       to: thread.threadShelf == .settled ? .active : .settled)
            }
            .disabled(model.operationsInProgress)
            threadSnoozeMenu(thread, project: project, fromSidebar: fromSidebar)
        }
        Divider()
        Button("Rename thread") { beginInlineRename(thread, in: project, inHeader: !fromSidebar) }
            .accessibilityIdentifier("rename-thread")
        if fromSidebar && !project.isScratch {
            let included = projectFilter.selection.contains(project.id)
            Button(included ? "Show all projects" : "Filter by \(project.title)") {
                model.updateSidebarScope {
                    if included { $0.clear() }
                    else { $0.selectOnly(project.id) }
                }
            }
            .accessibilityIdentifier("thread-project-scope")
        }
        if project.isScratch {
            turnIntoProject(thread, project: project)
        }
        Divider()
        threadCopyMenu(thread, project: project)
        if !project.isScratch {
            Button("Project settings") { openProjectSettings(project.id) }
                .accessibilityIdentifier("thread-project-settings")
        }
        Divider()
        Button(thread.archived ? "Restore Thread" : "Archive thread") {
            if thread.archived {
                restoreThread(thread.id, in: project.id)
            } else {
                guard archiveConfirmation == nil else { return }
                let request = ArchiveRequest(projectID: project.id, threadID: thread.id, title: thread.displayTitle)
                if model.confirmsThreadArchive {
                    archiveConfirmation = request
                } else {
                    archive(request)
                }
            }
        }
        .accessibilityIdentifier(thread.archived ? "restore-thread" : "archive-thread")
        .disabled(!model.canChangeArchive(for: thread.id))
    }

    private func archive(_ request: ArchiveRequest) {
        do {
            try model.archiveConversation(request.threadID, in: request.projectID, archived: true)
        } catch {
            model.toasts.error(String(localized: "Failed to archive thread"), error)
        }
    }

    private func restoreThread(_ threadID: UUID, in projectID: UUID) {
        do {
            try model.archiveConversation(threadID, in: projectID, archived: false)
        } catch {
            model.toasts.error(String(localized: "Failed to unarchive thread"), error)
        }
    }

    @ViewBuilder
    private func threadSnoozeMenu(_ thread: Conversation, project: Project, fromSidebar: Bool) -> some View {
        let target = ThreadSnoozeTarget(projectID: project.id, threadID: thread.id)
        let request = SnoozeRequest(target: target, fromSidebar: fromSidebar)
        if case let .snoozed(until: deadline) = thread.snoozeStatus(at: model.snoozeClock) {
            Button("Wake thread") { model.wakeThread(target, until: deadline) }
                .accessibilityIdentifier("wake-thread")
        } else {
            Menu("Snooze") { snoozeMenuItems(request) }
                .accessibilityIdentifier("snooze-thread")
                .disabled(!model.canSnooze(target))
        }
    }

    @ViewBuilder
    private func snoozeMenuItems(_ request: SnoozeRequest) -> some View {
        let presets = model.snoozePresets
        ForEach(presets) { preset in
            let time = ThreadSnoozeSchedule.deadlineLabel(preset.shownDeadline, after: model.snoozeClock)
            Button("\(preset.label) (\(time))") {
                if model.snooze(request.target, preset: preset) { finishSnooze(request) }
            }
            .accessibilityIdentifier("snooze-preset-\(preset.id)")
        }
        if !presets.isEmpty { Divider() }
        Button("Custom…") { customSnooze = request }
            .accessibilityIdentifier("open-custom-snooze")
    }

    /// The snooze choices as rows of a T3 menu: each preset with its wake time as the trailing detail.
    private func snoozeMenuEntries(_ request: SnoozeRequest) -> [T3MenuItem] {
        let presets = model.snoozePresets
        var items = presets.map { preset in
            T3MenuItem.item(preset.label, verbatim: true,
                            detail: ThreadSnoozeSchedule.deadlineLabel(preset.shownDeadline, after: model.snoozeClock),
                            identifier: "snooze-preset-\(preset.id)") {
                if model.snooze(request.target, preset: preset) { finishSnooze(request) }
            }
        }
        if !presets.isEmpty { items.append(.separator) }
        items.append(.item("Custom…", identifier: "open-custom-snooze") { customSnooze = request })
        return items
    }

    private func finishSnooze(_ request: SnoozeRequest) {
        guard request.fromSidebar, model.conversation?.id == request.target.threadID else { return }
        let candidates = model.sidebarThreads.filter {
            $0.id == request.target.threadID || ($0.thread.isDraft != true && $0.thread.threadShelf != .settled &&
                $0.thread.snoozeStatus(at: model.snoozeClock)?.isSnoozed != true)
        }
        let pinned = candidates.filter { $0.thread.threadShelf == .pinned }
        let active = candidates.filter { $0.thread.threadShelf == .active }
        let ordered = pinned + (grouped
            ? groupedFolderOrder.flatMap { project in
                active.filter { project.isScratch ? $0.project.isScratch : $0.project.id == project.id }
            }
            : active)
        let index = ordered.firstIndex { $0.id == request.target.threadID }
        let next = index.flatMap { ordered.dropFirst($0 + 1).first }
            ?? ordered.first { $0.id != request.target.threadID }
        model.advanceAfterSidebarSnooze(request.target, next: next.map {
            ThreadSnoozeTarget(projectID: $0.project.id, threadID: $0.id)
        })
    }

    /// The open right panel, sized against the whole detail area like T3 Code's inline panel or sheet.
    private struct RightPanelPlacement {
        let project: Project
        let thread: Conversation
        let panel: WorkspaceRightPanelState
        let layout: WorkspaceLayout
        let areaWidth: CGFloat
        let maximized: Bool

        var overlays: Bool { layout.rightPanelOverlaysChat }
        var width: CGFloat { maximized ? areaWidth : layout.rightPanelWidth }
        /// The chat column gives up this much to a side-by-side panel.
        var chatInset: CGFloat { overlays || maximized ? 0 : layout.rightPanelWidth }
    }

    private func rightPanelPlacement(viewportWidth: CGFloat, area: CGSize) -> RightPanelPlacement? {
        guard utilityPage == nil || showsPanelOnUtilityPage, model.failedStartupDraftProject == nil,
              let project = model.project, let thread = model.conversation,
              let panel = rightPanels[thread.id], panel.isOpen else { return nil }
        let layout = WorkspaceLayout(
            viewportWidth: viewportWidth,
            workspaceSize: area,
            preferredRightPanelWidth: rightPanelWidths[thread.id] ?? WorkspaceLayout.defaultRightPanelWidth,
            rightPanelDrag: rightPanelDrag,
            showingDetails: false
        )
        return RightPanelPlacement(project: project, thread: thread, panel: panel, layout: layout, areaWidth: area.width,
                                   maximized: !layout.rightPanelOverlaysChat && maximizedPanels.contains(thread.id))
    }

    private func detail(viewport: CGSize) -> some View {
        let limits = TerminalDrawerHeight(viewport: viewport.height,
                                          reserved: WorkspaceLayout.headerHeight + terminalDrawerReservedHeight)
        return GeometryReader { area in
            let placement = rightPanelPlacement(viewportWidth: viewport.width, area: area.size)
            ZStack(alignment: .topTrailing) {
                // The chat column: header, conversation and the terminal drawer, beside or under the panel.
                VStack(spacing: 0) {
                    GeometryReader { workspace in
                        if model.failedStartupDraftProject != nil {
                            VStack(spacing: 12) {
                                Text("Couldn’t start a new thread")
                                    .t3Font(.title2, weight: .semibold)
                                    .accessibilityIdentifier("startup-draft-error")
                                Text("The project is still available. Try opening the draft again.")
                                    .foregroundStyle(.secondary)
                                Button("Try again", action: model.retryStartupDraft)
                                    .accessibilityIdentifier("startup-draft-retry")
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if case .scheduledTasks(let task) = utilityPage {
                            ScheduledTasksPageView(
                                workspace: model,
                                selection: Binding(get: { task }, set: { utilityPage = .scheduledTasks(task: $0) }),
                                preferredProject: model.project?.id,
                                leadingInset: sidebarHidden ? WorkspaceLayout.titlebarContentLeft : 20,
                                openThread: { project, thread in
                                    model.selectConversation(thread, in: project)
                                    // Choosing another thread closes the page; the open one needs it closed here.
                                    if model.conversation?.id == thread { utilityPage = nil }
                                })
                        } else if let project = model.project, let thread = model.conversation {
                            threadWorkspace(project, thread, viewportWidth: viewport.width, size: workspace.size,
                                            panelOpen: placement != nil)
                        } else {
                            readyScreen
                                .background(alignment: .top) {
                                    WindowDragArea().frame(height: WorkspaceLayout.headerHeight)
                                }
                        }
                    }
                    terminalDrawer(limits: limits)
                }
                .padding(.trailing, placement?.chatInset ?? 0)
                .allowsHitTesting(placement?.maximized != true)
                .accessibilityHidden(placement?.maximized == true)
                .transformPreference(ComposerWorkspaceAnchor.self) { scope in
                    if placement?.maximized == true || placement?.overlays == true { scope = nil }
                }
                if let placement {
                    if placement.overlays {
                        // RightPanelSheet: the chat dims behind a sheet that closes on an outside click.
                        Button { rightPanels[placement.thread.id]?.isOpen = false } label: {
                            palette.canvas.opacity(0.6).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .accessibilityLabel("Close right panel")
                        .accessibilityIdentifier("right-panel-sheet-backdrop")
                    }
                    rightPanelColumn(placement)
                }
            }
        }
        .background(canvas)
        .coordinateSpace(name: Self.detailSpace)
        .onPreferenceChange(PanelAddButtonFrame.self) { panelAddButtonFrame = $0 }
        .onPreferenceChange(TerminalDrawerReservedHeight.self) { terminalDrawerReservedHeight = $0 }
        .overlayPreferenceValue(RightPanelBounds.self) { bounds in
            GeometryReader { geometry in
                rightTerminalGroups(in: bounds.terminal.map { geometry[$0] })
                if let panel = bounds.panel, let thread = model.conversation, addingPanelSurface == thread.id {
                    let frame = geometry[panel]
                    let anchor = panelAddButtonFrame
                    ZStack(alignment: .topLeading) {
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture { addingPanelSurface = nil }
                            .accessibilityHidden(true)
                        panelSurfaceMenu(thread)
                            .fixedSize()
                            .offset(x: min(anchor?.minX ?? frame.minX + 8, frame.maxX - 168),
                                    y: (anchor?.maxY ?? frame.minY + 40) + 6)
                    }
                }
            }
        }
        .onChange(of: activeTerminal) { _, location in
            guard let thread = model.conversation?.id, let previous = rightPanels[thread]?.location,
                  previous != location else { return }
            closePanelTerminals(in: thread)
        }
    }

    /// The right panel runs the full height of the window, its tab strip level with the chat header, and carries
    /// the window's panel controls at its top right.
    private func rightPanelColumn(_ placement: RightPanelPlacement) -> some View {
        let thread = placement.thread
        let browser = browserPanel(for: thread.id)
        return HStack(spacing: 0) {
            if placement.overlays || placement.maximized {
                Divider().frame(width: WorkspaceLayout.dividerWidth)
            } else {
                WorkspaceDivider(label: "Resize right panel", width: placement.layout.rightPanelWidth,
                                 drag: $rightPanelDrag, expandsToRight: false) { translation in
                    rightPanelWidths[thread.id] = placement.layout.resizedRightPanelWidth(drag: translation)
                }
                .zIndex(1)
            }
            rightPanel(placement.project, thread, panel: placement.panel, browser: browser)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
        }
        .frame(width: placement.width)
        .frame(maxHeight: .infinity)
        .background(placement.overlays ? palette.popover : canvas)
        .shadow(color: .black.opacity(placement.overlays ? (palette.isDark ? 0.5 : 0.15) : 0),
                radius: placement.overlays ? 16 : 0)
        .overlay(alignment: .topTrailing) {
            panelWindowControls(thread, maximizable: !placement.overlays)
        }
    }

    private func threadWorkspace(_ project: Project, _ thread: Conversation, viewportWidth: CGFloat, size: CGSize,
                                 panelOpen: Bool) -> some View {
        let browser = browserPanel(for: thread.id)
        let inlineDetailsOpen = detailsVisibility.isOpen(thread.id, .inline)
        // The column already leaves room for a side-by-side panel, so the layout only places the chat in it.
        let layout = WorkspaceLayout(
            viewportWidth: viewportWidth,
            workspaceSize: size,
            preferredRightPanelWidth: nil,
            rightPanelDrag: 0,
            showingDetails: inlineDetailsOpen,
            miniPlayer: browser.wrappedValue.miniPlayer?.placement,
            chatWidthMode: chatWidthMode
        )
        // ThreadDetailsCard: the card sits beside the chat while it fits, otherwise it opens from the header.
        let presentation: ThreadDetailsVisibility.Presentation = layout.detailsFitInline ? .inline : .popover
        let detailsOpen = detailsVisibility.isOpen(thread.id, presentation)
        return VStack(spacing: 0) {
            header(project, thread, panelOpen: panelOpen)

            conversation(project, thread, layout: layout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .topTrailing) {
                    if detailsOpen {
                        ZStack(alignment: .topTrailing) {
                            if presentation == .popover {
                                // Base UI's outside press: a click anywhere else closes the popover.
                                Color.clear.contentShape(Rectangle())
                                    .onTapGesture { setDetailsOpen(false, for: thread.id, .popover) }
                                    .accessibilityHidden(true)
                            }
                            detailsCard(project, thread, presentation: presentation,
                                        maxHeight: presentation == .inline ? layout.detailsHeight : layout.detailsPopoverHeight)
                        }
                        // The inline card appears in place; the popover scales in from 98% like PopoverPopup.
                        .t3ScaleTransition(from: 0.98, anchor: .topTrailing, enabled: presentation == .popover)
                    }
                }
                .overlayPreferenceValue(BrowserMiniPlayerObstacles.self) { anchors in
                    if let mini = browser.wrappedValue.miniPlayer {
                        GeometryReader { geometry in
                            BrowserMiniPlayer(tab: mini.tab, placement: mini.placement, canvas: geometry.size,
                                              obstacles: anchors.values.map { geometry[$0] }) { placement in
                                browser.wrappedValue.placeMiniPlayer(placement, for: mini.tab.id)
                            } dock: {
                                browser.wrappedValue.dockTab(mini.tab.id)
                            } popOut: {
                                browser.wrappedValue.openWindow(for: mini.tab.id)
                            } close: {
                                browser.wrappedValue.closeMiniPlayer(for: mini.tab.id)
                            }
                            .id(mini.tab.id)
                        }
                    }
                }
        }
        .onChange(of: thread.id) { _, _ in detailsMenu = nil }
        .onChange(of: presentation, initial: true) { _, presentation in
            detailsPresentation = presentation
            // ThreadDetailsCard: a popover flag left set would reopen the popover unasked when the chat narrows again.
            if presentation == .inline { detailsPopovers.removeAll() }
        }
        .background {
            if !model.showingWelcome, let tab = browser.wrappedValue.floatingTab {
                BrowserFloatingWindow(session: tab) {
                    browser.wrappedValue.dockTab(tab.id)
                } dismiss: {
                    browser.wrappedValue.dismissFloatingWindow(for: tab.id)
                }
                .id(tab.id)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
        }
    }

    private func rightPanel(_ project: Project, _ thread: Conversation, panel: WorkspaceRightPanelState,
                            browser: Binding<ThreadBrowserPreview>) -> some View {
        VStack(spacing: 0) {
            WorkspacePanelTabs(panel: panel, select: { tab in
                rightPanels[thread.id]?.show(tab)
            }, close: { tabs in
                requestRightPanelClose(tabs, in: thread.id)
            }, move: { tab, target in
                rightPanels[thread.id]?.move(tab, to: target)
            }, titleForTab: { tab in
                switch tab {
                case .sideChat(let id): return thread.sideChats?.first { $0.id == id }?.title ?? tab.title
                case .thread(let id):
                    return model.panelThread(id).map { ThreadLineage.subagentTitle($0.thread.displayTitle) } ?? tab.title
                default: return tab.title
                }
            }, statusForTab: { tab in
                switch tab {
                case .sideChat(let id):
                    let session = model.sideChatSession(.init(projectID: project.id, parentID: thread.id, id: id))
                    if session?.approval != nil { return .needsApproval }
                    if session?.question != nil { return .needsInput }
                    return session?.phase.isRunning == true ? .running : nil
                case .thread(let id): return PanelTabStatus(model.sidebarTurnStatus(of: id))
                default: return nil
                }
            }, openInMainView: { tab in
                guard case .thread(let id) = tab, let target = model.panelThread(id) else { return }
                model.selectConversation(id, in: target.project.id)
            }, addButton: {
                addPanelSurfaceButton(thread)
            }, trailing: {
                // The window's panel controls sit over this room (panelWindowControls).
                Color.clear.frame(width: 112)
            })
            switch panel.selected {
            case .files:
                filesPanel(project, thread)
            case .browser:
                BrowserPreviewView(preview: browser)
            case .changes:
                if let location = WorkspaceFilesLocation(thread: thread, project: project) {
                    SourceControlView(location: location, model: model, openBranch: {
                        openBranchPicker()
                    }, copyBranch: copyBranch) { path in
                        guard selectedFilesLocation == location else { return }
                        fileLineReveal = nil
                        selectedFiles[location] = path
                        rightPanels[thread.id]?.show(.files)
                    }
                    .id(location)
                }
            case .linkedItems:
                linkedItemsPanel(thread)
            case .pullRequest(let reference):
                let scope = ThreadGitHubScope(project: project, thread: thread)
                PullRequestDetailsView(reader: model.gitHubReader(in: scope), reference: reference,
                                       panel: model.pullRequestPanels.session(for: reference, in: scope),
                                       onClose: { hideRightPanel(thread.id) }) {
                    openInBrowserPanel(reference.url, thread: thread.id)
                }
                .id(reference)
                .id(scope)
            case .terminal(let number):
                if let group = panel.terminals[.terminal(number)] {
                    rightTerminalSurface(group, tab: .terminal(number), thread: thread.id)
                }
            case .sideChat(let id):
                sideChatPanel(.init(projectID: project.id, parentID: thread.id, id: id), parent: thread)
            case .thread(let id):
                threadPanel(id, in: thread)
            case nil:
                panelLauncher(thread)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .transformAnchorPreference(key: RightPanelBounds.self, value: .bounds) { $0.panel = $1 }
    }

    /// The Linked items surface: the thread's pull requests and issues, and linking new ones.
    @ViewBuilder
    private func linkedItemsPanel(_ thread: Conversation) -> some View {
        if let scope = model.gitHubScope, scope.threadID == thread.id {
            let revision = model.threadSelectionRevision
            ThreadLinkedItemsView(workspace: model, scope: scope, reader: model.linkedGitHubReader(in: scope),
                                  pasteboard: workspacePasteboard,
                                  issueSelectionIsCurrent: {
                                      model.gitHubScope == scope && model.threadSelectionRevision == revision
                                  }) { linkingGitHubItem = $0 }
                .id(scope)
                .sheet(item: $linkingGitHubItem) { link in
                    LinkThreadGitHubItemDialog(workspace: model, scope: scope, link: link)
                }
        } else {
            Text("This thread has no linked items.")
                .t3Font(size: 14)
                .foregroundStyle(palette.mutedForeground)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var linkedItemsAvailable: Bool {
        guard let scope = model.gitHubScope else { return false }
        return model.conversation?.archived == false || scope.canReadRepository || model.conversation?.hasGitHubLinks == true
    }

    @ViewBuilder
    private func sideChatPanel(_ scope: SideChatScope, parent: Conversation) -> some View {
        if let child = model.sideChat(scope) {
            Group {
                if let session = model.sideChatSession(scope) {
                    SideChatPane(model: model, session: session, child: child, parentTitle: parent.displayTitle,
                                 pasteboard: workspacePasteboard, focus: $focusedComposer, delete: {
                        deletingSideChat = SideChatDeletion(scope: scope, title: child.displayTitle)
                    }, close: {
                        closeRightPanelTabs([.sideChat(scope.id)], in: scope.parentID)
                    })
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .task(id: scope) { model.loadSideChat(scope) }
            .id(scope.id)
        } else {
            SideChatMissingPane(close: { closeRightPanelTabs([.sideChat(scope.id)], in: scope.parentID) })
        }
    }

    /// A thread in a right panel tab: its conversation, or a note once it no longer exists.
    @ViewBuilder
    private func threadPanel(_ id: UUID, in host: Conversation) -> some View {
        if let (project, child) = model.panelThread(id) {
            Group {
                if let session = model.threadPanelSession(id) {
                    let parent = model.subagentParent(of: id).flatMap { parent -> ThreadPanelPane.Parent? in
                        guard let found = model.panelThread(parent.threadID) else { return nil }
                        return .init(title: found.thread.displayTitle) {
                            model.selectConversation(parent.threadID, in: found.project.id)
                        }
                    }
                    ThreadPanelPane(model: model, session: session, thread: child, project: project, parent: parent,
                                    pasteboard: workspacePasteboard, focus: $focusedComposer) {
                        model.selectConversation(id, in: project.id)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .task(id: "\(host.id)-\(id)") { model.loadThreadPanel(id) }
            .id(id)
        } else {
            ThreadPanelMissingPane()
        }
    }

    /// Opens a subagent's thread where Settings › Chat says, or in the other place for a ⌘-click or a middle click.
    /// The thread the main view shows stays there.
    private func openSideThread(_ id: UUID, in projectID: UUID, from host: UUID, flipped: Bool) {
        let target = SideThreadOpenTarget.resolve(sideThreadOpenTarget, flipped: flipped,
                                                  targetIsCurrent: model.conversation?.id == id)
        switch target {
        case .panel: rightPanels[host, default: .init()].show(.thread(id))
        case .main: model.selectConversation(id, in: projectID)
        }
    }

    private func openWorkspaceContentLink(_ url: URL) {
        guard pullRequestLinksOpenInApp, !Self.requestsExternalLink(NSApp.currentEvent),
              let link = PullRequestPanelLink(url), let scope = model.gitHubScope else {
            openURL(url)
            return
        }
        if utilityPage != nil { showsPanelOnUtilityPage = true }
        if link.destination == .web {
            openInBrowserPanel(url, thread: scope.threadID)
        } else {
            model.pullRequestPanels.session(for: link.reference, in: scope).open(link)
            rightPanels[scope.threadID, default: .init()].show(link.panel)
        }
    }

    /// T3 Code's openFileInPanel for a chat file link: a file inside the open thread's workspace shows in its Files
    /// panel, at the link's line. Anything else is left to the default app.
    private func openWorkspaceFile(_ target: ChatFileLink.Target) -> Bool {
        guard let location = selectedFilesLocation,
              let path = ChatFileLink.workspacePath(of: target.path, in: location.directory),
              (try? WorkspaceFiles(directory: location.directory).fileURL(path)) != nil else { return false }
        if utilityPage != nil { showsPanelOnUtilityPage = true }
        selectedFiles[location] = path
        fileLineReveal = target.line.map { WorkspaceFileLineReveal(target: .init(location: location, path: path), line: $0) }
        rightPanels[location.threadID, default: .init()].show(.files)
        return true
    }

    private var selectedPullRequestDiscovery: ThreadPullRequestDiscoveryRequest? {
        guard !model.showingWelcome, let scope = model.gitHubScope, model.conversation?.isDraft != true else { return nil }
        return model.pullRequestDiscoveryRequest(in: scope)
    }

    private var proactivePullRequestPanelInput: ThreadPullRequestPanelInput? {
        guard !model.showingWelcome, !model.showingSettings, utilityPage == nil,
              let scope = model.gitHubScope, let thread = model.conversation,
              !thread.archived, thread.isDraft != true else { return nil }
        return ThreadPullRequestPanelInput(
            scope: scope, references: thread.pullRequestLinks.map(\.reference),
            enabled: model.workspace.threadPullRequests.proactivePanels, running: model.phase.isRunning
        )
    }

    static func requestsExternalLink(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .otherMouseDown, .otherMouseUp:
            return event.buttonNumber == 2 || !event.modifierFlags.intersection([.command, .control]).isEmpty
        default: return false
        }
    }

    private func openInBrowserPanel(_ url: URL, thread: UUID) {
        browserPanel(for: thread).wrappedValue.addTab(profile: .standard, opening: url)
        rightPanels[thread, default: .init()].show(.browser)
    }

    private func browserPanel(for thread: UUID) -> Binding<ThreadBrowserPreview> {
        Binding {
            browserPanels[thread] ?? ThreadBrowserPreview(searchDefaults: browserDefaults)
        } set: { preview in
            let visibilityChanged = (browserPanels[thread]?.isVisible ?? false) != preview.isVisible
            browserPanels[thread] = preview
            if visibilityChanged {
                if preview.isVisible { rightPanels[thread, default: .init()].show(.browser) }
                else { rightPanels[thread]?.close([.browser]) }
            }
        }
    }

    private var selectedFilesLocation: WorkspaceFilesLocation? {
        guard let project = model.project, let thread = model.conversation else { return nil }
        return WorkspaceFilesLocation(thread: thread, project: project)
    }

    private var paletteFilesLocation: WorkspaceFilesLocation? {
        model.project?.isScratch == false ? selectedFilesLocation : nil
    }

    @ViewBuilder
    private func filesPanel(_ project: Project, _ thread: Conversation) -> some View {
        if let location = WorkspaceFilesLocation(thread: thread, project: project) {
            WorkspaceFilesView(location: location, saves: model.fileSaves, pasteboard: workspacePasteboard,
                               activeLocation: { rightPanels[thread.id]?.visibleTab == .files ? selectedFilesLocation : nil },
                               canAddToComposer: model.canAddFileMention(from: location),
                               addToComposer: { target in
                                   if try model.addFileMention(target) {
                                       focusComposerAfterFileMention(in: target.location.threadID)
                                   }
                               },
                               beginMentionDrag: model.beginFileMentionDrag,
                               selection: Binding(get: { selectedFiles[location] },
                                                  set: {
                                                      fileLineReveal = nil
                                                      selectedFiles[location] = $0
                                                  }), lineReveal: fileLineReveal, projectName: project.displayTitle)
                .id(location)
        } else {
            Text("Files will be available when the worktree is ready.")
                .t3Font(.callout)
                .foregroundStyle(.secondary)
                .padding(12)
                .accessibilityIdentifier("files-pending-worktree")
        }
    }

    @ViewBuilder
    private var readyScreen: some View {
        if let project = model.project {
            VStack(spacing: 12) {
                if let error = model.error {
                    Text(error).foregroundStyle(.red)
                }
                Text(project.displayTitle).t3Font(size: 30, weight: .semibold).lineLimit(1)
                Button("New Thread") { startThread(in: project.id) }
                    .buttonStyle(T3ButtonStyle(kind: .primary))
                    .disabled(model.blocksLeavingThread)
                T3MenuButton(items: { projectMenuEntries(project) }) { _ in
                    HStack(spacing: 6) {
                        Text("Project Actions")
                        LucideIcon(.chevronDown, size: 14).opacity(0.7)
                    }
                }
                .buttonStyle(T3ButtonStyle(kind: .outline))
                .fixedSize()
                .accessibilityIdentifier("project-actions")
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            emptyHome
                .padding(20)
        }
    }

    private var emptyHome: some View {
        let description: LocalizedStringKey = model.canStartScratchThread
            ? "Add a project, or start without one."
            : "Add a project to start your first thread."
        return VStack(spacing: 4) {
            Text("What should we work on?")
                .t3Font(size: 30, weight: .semibold)
                .foregroundStyle(palette.foreground)
                .frame(minHeight: 36)
                .accessibilityAddTraits(.isHeader)
            Text(description)
                .foregroundStyle(emptyStateForeground)
                .frame(minHeight: 20)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { emptyHomeActions }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(spacing: 8) { emptyHomeActions }
            }
            .padding(.top, 20)
            .disabled(model.blocksLeavingThread)
            if let error = model.error {
                Text(error)
                    .foregroundStyle(.red)
                    .padding(.top, 8)
            }
        }
        .t3Font(size: 14)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 448)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, WorkspaceLayout.headerHeight)
    }

    @ViewBuilder
    private var emptyHomeActions: some View {
        Button {
            model.openFolder()
        } label: {
            emptyHomeActionLabel("Add project", icon: "plus")
        }
        .buttonStyle(T3ButtonStyle(kind: .primary))
        .accessibilityIdentifier("empty-open-project")
        if model.canStartScratchThread {
            Button(action: startScratchThread) {
                emptyHomeActionLabel("Start without a project", icon: "bubble.left", muted: true)
            }
            .buttonStyle(T3ButtonStyle(kind: .outline))
            .accessibilityIdentifier("start-without-project")
        }
    }

    private func emptyHomeActionLabel(_ title: LocalizedStringKey, icon: String, muted: Bool = false) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .t3Font(size: 13)
                .foregroundStyle(muted ? palette.mutedForeground : palette.primaryForeground)
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(title)
        }
    }

    /// ChatHeader: the project and thread breadcrumb, then the thread details toggle. While the right panel is
    /// closed the terminal and right panel toggles follow it; an open panel carries them in its own top strip.
    private func header(_ project: Project, _ thread: Conversation, panelOpen: Bool) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { startThread(in: project.id) } label: {
                    HStack(spacing: 6) {
                        ProjectIconView(icon: project.icon, size: 14, fallback: "bubble.left",
                                        projectName: project.isScratch ? nil : project.title)
                            .accessibilityHidden(true)
                        Text(project.displayTitle).lineLimit(1)
                    }
                }
                .buttonStyle(T3TextLinkStyle(color: palette.mutedForeground))
                // The project keeps its width; a long thread title truncates instead, so redraws don't resize it.
                .fixedSize(horizontal: true, vertical: false)
                .help("New thread in \(project.displayTitle)")
                .accessibilityLabel("New thread in \(project.displayTitle)")
                .accessibilityIdentifier("thread-project-new-thread")
                .disabled(model.blocksLeavingThread)
                Text(verbatim: "/")
                    .fontWeight(.regular)
                    .foregroundStyle(palette.sidebarIcon)
                    .accessibilityHidden(true)
                headerTitle(project, thread)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .contextMenu {
                if inlineRename == nil {
                    if thread.isDraft == true && !thread.archived {
                        if !project.isScratch {
                            Button("Project settings") { openProjectSettings(project.id) }
                                .accessibilityIdentifier("header-project-settings")
                        }
                    } else {
                        DeferredMenuContent { threadActions(thread, project: project) }
                    }
                }
            }
            Spacer(minLength: panelOpen ? 16 : 24)
            HStack(spacing: 4) {
                threadDetailsToggle(thread.id)
                if !panelOpen {
                    terminalToggle(thread)
                    rightPanelToggle(thread, open: false)
                }
            }
        }
        .t3Font(size: 14, weight: .medium)
        // A collapsed sidebar leaves the traffic lights and the sidebar toggle over the header.
        .padding(.leading, sidebarHidden ? WorkspaceLayout.titlebarContentLeft : 20)
        .padding(.trailing, 12)
        .frame(height: WorkspaceLayout.headerHeight)
        .background {
            ZStack {
                canvas
                WindowDragArea()
            }
        }
    }

    /// The thread title opens the thread menu, with a chevron that shows on hover; a draft's title is plain text.
    @ViewBuilder
    private func headerTitle(_ project: Project, _ thread: Conversation) -> some View {
        if let rename = inlineRename, rename.inHeader, rename.threadID == thread.id {
            inlineRenameField(rename)
        } else if thread.isDraft == true && !thread.archived {
            Text(thread.displayTitle)
                .lineLimit(1)
                .foregroundStyle(palette.foreground)
                .help(thread.displayTitle)
                .accessibilityIdentifier("conversation-title")
        } else {
            // The menu's label stays the same while the pointer moves; only the overlaid chevron reacts to hover.
            Menu {
                DeferredMenuContent { threadActions(thread, project: project) }
            } label: {
                HStack(spacing: 4) {
                    Text(thread.displayTitle)
                        .lineLimit(1)
                        .foregroundStyle(palette.foreground)
                    Color.clear.frame(width: 14, height: 14)
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .modifier(HoverChevron(color: palette.mutedForeground))
            .help(thread.displayTitle)
            .accessibilityLabel("Thread actions for \(thread.displayTitle)")
            .accessibilityIdentifier("conversation-title")
        }
    }

    /// PanelLayoutControls' thread panel toggle: pressed while the card in its current presentation is open.
    private func threadDetailsToggle(_ thread: UUID) -> some View {
        let open = detailsVisibility.isOpen(thread, detailsPresentation)
        return Button { toggleThreadDetails(thread) } label: {
            LucideIcon(.squareMenu)
        }
        .buttonStyle(T3ToggleButtonStyle(pressed: open))
        .help(shortcutHint("Toggle thread details", .threadPanelToggle))
        .accessibilityLabel("Toggle thread details panel")
        .accessibilityAddTraits(open ? .isSelected : [])
        .accessibilityIdentifier("thread-details")
    }

    private var detailsVisibility: ThreadDetailsVisibility {
        ThreadDetailsVisibility(stored: closedDetailsThreads, openPopovers: detailsPopovers)
    }

    private func setDetailsOpen(_ open: Bool, for thread: UUID, _ presentation: ThreadDetailsVisibility.Presentation) {
        var visibility = detailsVisibility
        visibility.setOpen(thread, presentation, open)
        visibility.retain(Set(model.projects.flatMap { $0.conversations.map(\.id) }))
        let apply = {
            closedDetailsThreads = visibility.stored
            detailsPopovers = visibility.openPopovers
        }
        // Only the popover animates; the inline card appears and leaves in place.
        if presentation == .popover { withAnimation(.easeOut(duration: 0.15), apply) } else { apply() }
    }

    /// useRightPanelActions' toggleThreadPanel: toggles the card in the presentation it has now.
    private func toggleThreadDetails(_ thread: UUID) {
        setDetailsOpen(!detailsVisibility.isOpen(thread, detailsPresentation), for: thread, detailsPresentation)
    }

    private func terminalToggle(_ thread: Conversation) -> some View {
        let available = !thread.workingLocation.needsWorktree
        return Button(action: toggleTerminal) {
            LucideIcon(.panelBottom)
        }
        .buttonStyle(T3ToggleButtonStyle(pressed: terminalIsVisible))
        .help(available ? shortcutHint("Toggle terminal drawer", .terminalToggle)
              : String(localized: "Terminal drawer is unavailable"))
        .accessibilityLabel("Toggle terminal drawer")
        .accessibilityAddTraits(terminalIsVisible ? .isSelected : [])
        .accessibilityIdentifier("toggle-terminal")
        .disabled(!available)
    }

    private func rightPanelToggle(_ thread: Conversation, open: Bool) -> some View {
        Button {
            rightPanels[thread.id, default: .init()].isOpen.toggle()
        } label: {
            LucideIcon(.panelRight)
        }
        .buttonStyle(T3ToggleButtonStyle(pressed: open))
        .help(shortcutHint("Toggle right panel", .rightPanelToggle))
        .accessibilityLabel("Toggle right panel")
        .accessibilityAddTraits(open ? .isSelected : [])
        .accessibilityIdentifier("toggle-right-panel")
    }

    /// WorkspaceTitlebarControls over an open right panel: maximize (beside a side-by-side panel), terminal and
    /// right panel toggles.
    private func panelWindowControls(_ thread: Conversation, maximizable: Bool) -> some View {
        let maximized = maximizedPanels.contains(thread.id)
        return HStack(spacing: 4) {
            if maximizable {
                Button {
                    if maximized { maximizedPanels.remove(thread.id) } else { maximizedPanels.insert(thread.id) }
                } label: {
                    LucideIcon(maximized ? .minimize2 : .maximize2)
                }
                .buttonStyle(T3ToggleButtonStyle(pressed: maximized))
                .help(maximized ? "Restore panel size" : "Maximize panel")
                .accessibilityLabel(maximized ? "Restore panel size" : "Maximize panel")
                .accessibilityIdentifier("toggle-right-panel-maximized")
            }
            terminalToggle(thread)
            rightPanelToggle(thread, open: true)
        }
        .frame(height: WorkspaceLayout.headerHeight)
        .padding(.trailing, 12)
    }

    /// A new thread shows T3 Code's centered draft until its first message goes out. A message waiting on its
    /// worktree has gone out: the transcript shows it while setup runs, and the composer moves under it.
    private func showsDraftLayout(_ thread: Conversation) -> Bool {
        guard !thread.archived, thread.worktreeLaunch == nil else { return false }
        let legacyDraft = (model.phase == .ready || model.isReopeningForSettings) && model.messages.isEmpty
        return thread.isDraft ?? legacyDraft
    }

    private func conversation(_ project: Project, _ thread: Conversation, layout: WorkspaceLayout) -> some View {
        let find = model.activeThreadFind
        let drafting = showsDraftLayout(thread)
        return VStack(spacing: 0) {
            if drafting {
                DraftComposerLayout {
                    draftHeadline(project, thread: thread)
                        .multilineTextAlignment(.center)
                        .reservesRoomAboveTerminal(terminalIsVisible, inset: DraftComposerLayout.bottomInset)
                    composer(project, thread, width: layout.composerWidth, drafting: true)
                        .reservesRoomAboveTerminal(terminalIsVisible)
                }
                .frame(width: layout.composerWidth)
                .padding(.leading, layout.composerLeading)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                // The composer floats over the timeline, which scrolls underneath it.
                transcript(find?.selection, project: project, thread: thread, layout: layout)
                    .overlay(alignment: .bottomLeading) {
                        composer(project, thread, width: layout.composerWidth)
                            .padding(.top, 8)
                            .padding(.bottom, 20)
                            .frame(width: layout.composerWidth)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerOverlayHeight = $0 }
                            .reservesRoomAboveTerminal(terminalIsVisible)
                            .padding(.leading, layout.composerLeading)
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay(alignment: .topTrailing) {
            // ThreadFindBar floats at the timeline's top right.
            if let find {
                GeometryReader { area in
                    transcriptFind(find)
                        .frame(width: min(280, max(0, area.size.width - 24)))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(12)
                }
            }
        }
    }

    private func draftHeadline(_ project: Project, thread: Conversation) -> some View {
        let heading = typography.font(size: 30)
        return VStack(spacing: 8) {
            if canChooseDraftProject(thread.id) {
                if project.isScratch {
                    Text("What should we work on?").font(heading).tracking(-0.75)
                    draftProjectTrigger(project, thread: thread)
                        .t3Font(size: 14, weight: .medium)
                } else {
                    ViewThatFits(in: .horizontal) {
                        // "What should we build in %@?" keeps the project picker where each language puts it.
                        let template = NSLocalizedString("What should we build in %@?", comment: "Draft headline")
                        let parts = template.components(separatedBy: "%@")
                        HStack(spacing: 0) {
                            Text(verbatim: parts.first ?? "").font(heading).tracking(-0.75)
                            draftProjectTrigger(project, thread: thread)
                                .t3Font(size: 30, weight: .medium)
                            Text(verbatim: parts.count > 1 ? parts[1] : "").font(heading).tracking(-0.75)
                        }
                        .fixedSize()
                        VStack(spacing: 8) {
                            Text("What should we build?").font(heading).tracking(-0.75)
                            draftProjectTrigger(project, thread: thread)
                                .t3Font(size: 16, weight: .medium)
                        }
                    }
                    .frame(minHeight: 36)
                    Button("or start without a project") {
                        guard let source = model.draftProjectScope, source.threadID == thread.id else { return }
                        model.switchDraftProject(to: nil, from: source)
                        if model.project?.isScratch == true, let destination = model.draftProjectScope {
                            revealOpenedProject()
                            focusedComposer = nil
                            focusScratchHeadline = destination
                        }
                    }
                    .buttonStyle(T3TextLinkStyle(color: palette.mutedForeground, underline: true))
                    .t3Font(size: 14, weight: .medium)
                    .frame(height: 24)
                    .help(model.keybindings.config.label(for: .chatNewWithoutProject) ?? "")
                    .accessibilityHint(shortcutHint("Start without a project", .chatNewWithoutProject))
                    .accessibilityIdentifier("draft-start-without-project")
                }
            } else {
                Text(project.isScratch ? "What should we work on?" : "What should we build in \(project.title)?")
                    .font(heading)
                    .tracking(-0.75)
            }
        }
        .foregroundStyle(palette.foreground)
        // DraftHeroHeadline's ComboboxPopup: centered under the headline's project name.
        .t3Popup(item: Binding(
            get: { draftProjectPicker },
            set: { if $0 == nil, let session = draftProjectPicker { finishDraftProjectPicker(session, with: nil) } }
        )) { session in
            DraftProjectPicker(model: model) {
                finishDraftProjectPicker(session, with: $0)
            }
            .t3PopupSurface()
            .id(session.id)
        }
    }

    private func draftProjectTrigger(_ project: Project, thread: Conversation) -> some View {
        Button { openDraftProjectPicker(for: thread.id) } label: {
            Text(project.displayTitle).lineLimit(1)
        }
        .buttonStyle(T3TextLinkStyle(color: palette.foreground, underline: true))
        .help(Text(verbatim: project.displayTitle))
        .accessibilityHint(Text("Choose a project"))
        .focusable()
        .focused($focusedDraftProject, equals: thread.id)
        .focusVisibleRing()
        .accessibilityIdentifier("draft-project-trigger")
        .task(id: focusScratchHeadline) {
            guard let request = focusScratchHeadline, project.isScratch, request.threadID == thread.id else { return }
            await Task.yield()
            if !Task.isCancelled && model.draftProjectScope == request {
                focusedDraftProject = thread.id
            }
        }
        .onChange(of: focusedDraftProject) { _, id in
            if id == thread.id { focusScratchHeadline = nil }
        }
    }

    /// ThreadDetailsCard: a 280pt dropdown-glass card with 16pt corners. Inline it sits 12pt inside the chat's
    /// top-right corner; as a popover it hangs 8pt under the header's right end.
    private func detailsCard(_ project: Project, _ thread: Conversation, presentation: ThreadDetailsVisibility.Presentation,
                             maxHeight: CGFloat) -> some View {
        inspector(project, thread, width: WorkspaceLayout.detailsWidth, maxHeight: maxHeight)
            .anchorPreference(key: BrowserMiniPlayerObstacles.self, value: .bounds) { [.details: $0] }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            .background(palette.dropdownGlass, in: RoundedRectangle(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(palette.dropdownBorder).allowsHitTesting(false) }
            .padding(presentation == .inline ? WorkspaceLayout.detailsInset : 8)
            .padding(.trailing, presentation == .inline ? 0 : 4)
    }

    private enum DetailsMenu { case workspace, editor, items, lineageActions }
    private enum DetailsDensity: Hashable { case full, compact, essential }

    /// ThreadDetailsCard's measured heights for one thread and set of items. Lists that scroll on their own
    /// (side chats, lineage, more pull requests) do not count, so asking to see more never hides other rows.
    private struct DetailsHeights: Equatable {
        var key = ""
        var content: [DetailsDensity: CGFloat] = [:]
        var lists: [DetailsDensity: [String: CGFloat]] = [:]

        func fitting(_ density: DetailsDensity) -> CGFloat {
            guard let height = content[density] else { return 0 }
            return height - (lists[density]?.values.reduce(0, +) ?? 0)
        }
    }

    /// threadDetailsCardLayout.ts: full while everything fits, then compact, then essential.
    private func detailsDensity(key: String, height: CGFloat) -> DetailsDensity {
        let heights = detailsHeights.key == key ? detailsHeights : DetailsHeights(key: key)
        let full = heights.fitting(.full)
        if full == 0 || full <= height { return .full }
        let compact = heights.fitting(.compact)
        if compact == 0 || compact <= height { return .compact }
        return .essential
    }

    private func recordDetailsHeight(_ height: CGFloat, key: String, density: DetailsDensity, list: String? = nil) {
        guard density != .essential else { return }
        var heights = detailsHeights.key == key ? detailsHeights : DetailsHeights(key: key)
        if let list { heights.lists[density, default: [:]][list] = height } else { heights.content[density] = height }
        if heights != detailsHeights { detailsHeights = heights }
    }

    /// ThreadDetailsPanel: Run context and Open in, then the branch, its pull requests and issues and Changes,
    /// then Lineage and Side chats, then Usage limits and the context window. The card drops rows as it gets shorter,
    /// and scrolls once nothing more can go.
    private func inspector(_ project: Project, _ thread: Conversation, width: CGFloat, maxHeight: CGFloat) -> some View {
        let items = ThreadDetailsItems(stored: hiddenDetailsItems)
        let key = "\(thread.id):\(items.stored)"
        let density = detailsDensity(key: key, height: maxHeight)
        return DetailsCardHeight(maxHeight: maxHeight) {
            ScrollView(.vertical) {
                detailsContent(project, thread, items: items, density: density, key: key)
                    .frame(width: width, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        recordDetailsHeight(height, key: key, density: density)
                    }
            }
            .scrollIndicators(.automatic)
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: width, alignment: .leading)
        .contextMenu {
            // ThreadDetailsPanel's right-click menu (ThreadDetailsItemsMenuItems).
            Section("Show in thread details") {
                ForEach(ThreadDetailsItem.allCases, id: \.self) { item in
                    Toggle(isOn: Binding(get: { items.shows(item) }, set: { visible in
                        var next = ThreadDetailsItems(stored: hiddenDetailsItems)
                        next.set(item, visible: visible)
                        hiddenDetailsItems = next.stored
                    })) { Text(localized: item.label) }
                }
            }
            Divider()
            Button("Reset to default") { hiddenDetailsItems = "" }
                .disabled(items.isDefault)
        }
        .task(id: DetailsChangesRequest(location: WorkspaceFilesLocation(thread: thread, project: project),
                                        revision: model.repositoryRevision)) {
            await loadDetailsChanges(WorkspaceFilesLocation(thread: thread, project: project))
        }
        // The Git actions read their folder when it shows and again after each turn and checkout change.
        .task(id: GitActionsReadRequest(directory: items.shows(.gitActions)
                                            ? detailsGitActionsContext(project, thread)?.directory : nil,
                                        revision: model.repositoryRevision)) {
            if items.shows(.gitActions), let directory = detailsGitActionsContext(project, thread)?.directory {
                gitActions.refresh(directory)
            }
        }
        // The Usage limits rows read the thread's provider when they appear and after each reply.
        .task(id: items.shows(.usage) ? model.modelSettings(for: thread, in: project).provider : nil) {
            if items.shows(.usage) { model.refreshProviderLimits(automatic: true) }
        }
        .onChange(of: model.phase.isRunning) { _, running in
            if !running, items.shows(.usage) { model.refreshProviderLimits(automatic: true) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Thread details")
        .accessibilityIdentifier("workspace-details")
    }

    @ViewBuilder
    private func detailsContent(_ project: Project, _ thread: Conversation, items: ThreadDetailsItems,
                                density: DetailsDensity, key: String) -> some View {
        let path = thread.workingLocation.directory(in: project)
        let branch = branchDisplay
        let isRepo = branch != nil
        let editor = ExternalEditor.preferred(preferredEditor)
        let changes = detailsChanges?.location == WorkspaceFilesLocation(thread: thread, project: project)
            ? detailsChanges : nil
        let drafting = !thread.archived && thread.isDraft == true
        // GitActionsControl's quietEmptyDraft: a thread with no turns shows no Changes row until there is work.
        let quietChanges = (drafting || model.messages.isEmpty) && (changes?.insertions ?? 0) == 0 &&
            (changes?.deletions ?? 0) == 0
        let lineage = detailsLineage(project, thread)
        let sideChats = thread.sideChats ?? []
        let showEnvironment = density == .full && items.shows(.environment)
        let showOpenIn = density != .essential && items.shows(.openIn) && editor != nil
        let showBranch = isRepo && items.shows(.branch)
        // Without a branch row, linked pull requests still need somewhere to show.
        let showPullRequests = !isRepo && items.shows(.branch) && !thread.pullRequestLinks.isEmpty
        let showChanges = isRepo && items.shows(.changes) && changes != nil && !quietChanges
        let git = detailsGitActions(project, thread, items: items, density: density, drafting: drafting, changes: changes)
        let liveSession = model.hasLiveAgentSession && model.conversation?.id == thread.id
        let showLineage = density == .full && !drafting && items.shows(.lineage) &&
            lineage.renders(liveSession: liveSession, sideChats: sideChats.count)
        let showSideChats = density == .full && !drafting && items.shows(.sideChats) && !sideChats.isEmpty
        // ThreadServersSection: full density only, never for a draft, and only once the thread has a server.
        let watchesServers = density == .full && !drafting && items.shows(.servers)
        let servers = watchesServers ? threadServers.servers[thread.id] ?? [] : []
        let showServers = !servers.isEmpty
        let automations = density == .full && !drafting && items.shows(.automations)
            ? model.automationTasks(boundTo: thread.id) : []
        let showAutomations = !automations.isEmpty
        let limitsProvider = model.modelSettings(for: thread, in: project).provider
        let showUsage = items.shows(.usage) &&
            (limitsProvider.isAgent ? model.hasAgentLimits(limitsProvider) : limitsProvider.limitsSource != nil)
        let contextUsage = items.shows(.context) ? model.contextUsage(of: thread, provider: limitsProvider) : nil
        let workspace = showEnvironment || showOpenIn
        let versionControl = showBranch || showPullRequests || showChanges || git.shown
        VStack(alignment: .leading, spacing: 0) {
            if workspace {
                detailsSection(separated: false) {
                    if showEnvironment { detailsRunContext(project, thread, path: path, isRepo: isRepo) }
                    if showOpenIn, let editor { detailsOpenIn(editor.editor, app: editor.app, path: path) }
                }
            }
            if versionControl {
                detailsSection(separated: density == .full && workspace) {
                    if showBranch, let branch {
                        detailsBranchRow(branch)
                    }
                    if showBranch || showPullRequests {
                        detailsPullRequests(thread, key: key, density: density)
                    }
                    if showBranch { detailsIssues(thread) }
                    if git.shown, let context = git.context {
                        ThreadGitActionsControl(store: gitActions, model: model, context: context, status: git.status,
                                                statusError: git.error)
                    }
                    if showChanges, let changes {
                        Button { rightPanels[thread.id, default: .init()].show(.changes) } label: {
                            DetailsChangesRow(baseLabel: changes.base.map { String(localized: "vs \($0)") }
                                                  ?? String(localized: "Uncommitted"),
                                              insertions: changes.insertions, deletions: changes.deletions)
                        }
                        .buttonStyle(ThreadDetailsRowStyle())
                        .accessibilityIdentifier("details-changes")
                    }
                }
            }
            if showServers {
                detailsSection(separated: workspace || versionControl) {
                    ThreadServersSection(servers: servers, stopping: threadServers.stopping) { server, external in
                        openThreadServer(server, thread: thread.id, external: external)
                    } stop: { server in
                        stopThreadServer(server)
                    }
                    .id(thread.id)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text("Servers"))
                .accessibilityIdentifier("details-servers")
            }
            if showAutomations {
                detailsSection(separated: workspace || versionControl || showServers) {
                    detailsAutomations(automations, key: key, density: density)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text("Automations"))
                .accessibilityIdentifier("details-automations")
            }
            if showLineage {
                detailsSection(separated: workspace || versionControl || showServers || showAutomations) {
                    detailsLineage(lineage, project: project, thread: thread, key: key, density: density,
                                   liveSession: liveSession)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text("Lineage"))
                .accessibilityIdentifier("details-lineage")
            }
            if showSideChats {
                let running = sideChats.filter {
                    model.sideChatSession(.init(projectID: project.id, parentID: thread.id, id: $0.id))?.phase.isRunning == true
                }.count
                detailsSection(separated: workspace || versionControl || showServers || showAutomations || showLineage) {
                    ThreadDetailsHeading(title: running > 0 ? String(localized: "Side chats · \(running) running")
                                                            : String(localized: "Side chats"))
                    let rows = sideChats.map { chat in
                        let scope = SideChatScope(projectID: project.id, parentID: thread.id, id: chat.id)
                        return ThreadLineage.Row(id: chat.id.uuidString, kind: .sideChat, title: chat.title,
                                                 status: model.sideChatSession(scope)?.phase.isRunning == true ? .running : .done,
                                                 threadID: chat.id)
                    }
                    detailsRowList(rows, key: "\(thread.id):side-chats", measure: key, density: density) { row in
                        ThreadLineageRowView(row: row, mark: .glyph(.messagesSquare), hint: String(localized: "Open side chat")) {
                            if let id = row.threadID {
                                model.openSideChat(.init(projectID: project.id, parentID: thread.id, id: id))
                            }
                        }
                        .accessibilityLabel(Text("Open side chat: \(row.title)"))
                        .accessibilityIdentifier("open-side-chat-\(row.id)")
                    }
                }
            }
            if showUsage {
                DetailsUsageLimits(store: model.providerLimits, provider: limitsProvider,
                                   separated: workspace || versionControl || showServers || showAutomations ||
                                       showLineage || showSideChats) {
                    UsageSettingsView.showLimitsNext()
                    model.openSettings(.usage)
                }
                .accessibilityIdentifier("details-usage")
            }
            if let contextUsage {
                DetailsContextWindow(usage: contextUsage,
                                     separated: workspace || versionControl || showServers || showAutomations ||
                                         showLineage || showSideChats || showUsage)
                    .accessibilityIdentifier("details-context")
            }
            if !(workspace || versionControl || showServers || showAutomations || showLineage || showSideChats ||
                 showUsage || contextUsage != nil) {
                // Shown only when every item is hidden, so an emptied card can be filled again.
                Button { detailsMenu = .items } label: {
                    HStack(spacing: 10) {
                        ThreadDetailsIcon(glyph: .slidersHorizontal)
                        Text("Choose what to show").padding(.leading, 2)
                    }
                }
                .buttonStyle(ThreadDetailsRowStyle())
                .t3Popup(isPresented: detailsMenuBinding(.items), placement: T3PopupPlacement(align: .start)) {
                    T3Menu(items: ThreadDetailsItems.menuItems($hiddenDetailsItems), dismiss: { detailsMenu = nil })
                }
                .padding(8)
                .accessibilityIdentifier("details-choose-items")
            }
        }
        // The servers are scanned only while a card that can show them is up.
        .task(id: watchesServers ? thread.id : nil) {
            if watchesServers { await threadServers.watch(thread.id) }
        }
    }

    /// A server row's click: the browser panel, or the user's browser for ⌘-click and middle click.
    private func openThreadServer(_ server: ThreadLocalServer, thread: UUID, external: Bool) {
        if external {
            if !NSWorkspace.shared.open(server.url) {
                model.toasts.add(.error, title: String(localized: "Unable to open in browser"),
                                 description: String(localized: "An error occurred."))
            }
        } else {
            openInBrowserPanel(server.url, thread: thread)
        }
    }

    private func stopThreadServer(_ server: ThreadLocalServer) {
        Task {
            do {
                try await threadServers.stop(server)
            } catch {
                model.toasts.error(String(localized: "Could not stop server"), error)
            }
        }
    }

    private func detailsMenuBinding(_ menu: DetailsMenu) -> Binding<Bool> {
        Binding(get: { detailsMenu == menu }, set: { if !$0, detailsMenu == menu { detailsMenu = nil } })
    }

    /// ThreadAutomationsSection: the scheduled tasks that post into this thread, under a heading whose settings
    /// button opens the Scheduled tasks page, in a list that scrolls past 216pt.
    @ViewBuilder
    private func detailsAutomations(_ tasks: [AutomationTask], key: String, density: DetailsDensity) -> some View {
        ThreadDetailsHeading(title: String(localized: "Automations"), actions: AnyView(
            Button { utilityPage = .scheduledTasks() } label: { LucideIcon(.settings2, size: 14) }
                .buttonStyle(T3IconButtonStyle(size: 24))
                .help(Text("Manage scheduled tasks"))
                .accessibilityLabel(Text("Manage scheduled tasks"))
                .accessibilityIdentifier("details-manage-automations")
        ))
        DetailsCardHeight(maxHeight: 216) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(tasks) { task in
                        ThreadAutomationRow(
                            task: task, status: model.workspace.automationRunStatus(of: task),
                            edit: { utilityPage = .scheduledTasks(task: task.id) },
                            run: task.trigger.isGitHub ? nil : {
                                do { try model.runAutomationNow(task.id) } catch {
                                    model.toasts.error(String(localized: "Could not run automation"), error)
                                }
                            },
                            setEnabled: { enabled in
                                do { try model.setAutomationEnabled(task.id, enabled: enabled) } catch {
                                    model.toasts.error(String(localized: "Could not update automation"), error)
                                }
                            })
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            recordDetailsHeight(height, key: key, density: density, list: "automations")
        }
    }

    /// BranchToolbar's RunContextSelector in the panel: this Mac's name between its icon and the workspace icon.
    /// Before the first message it opens the Workspace choices; afterwards the row is fixed.
    @ViewBuilder
    private func detailsRunContext(_ project: Project, _ thread: Conversation, path: String, isRepo: Bool) -> some View {
        let location = thread.workingLocation
        // T3 Code locks the row once the thread has a message (envLocked).
        let unlocked = model.canChangeWorkspace && isRepo && model.messages.isEmpty
        let workspaceLabel = location.workspaceLabel(unlocked: unlocked)
        let content = Group {
            ThisMacIcon()
                .foregroundStyle(palette.mutedForeground)
                .help(Text(verbatim: ThisMac.name))
            Text(verbatim: ThisMac.name)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            ThreadDetailsIcon(glyph: location.workspaceGlyph)
                .help(Text(verbatim: location.needsWorktree ? workspaceLabel : path))
        }
        Group {
            if unlocked, let scope = model.draftProjectScope {
                ThreadDetailsSelectRow(open: detailsMenu == .workspace, action: { detailsMenu = .workspace }) { content }
                    .t3Popup(isPresented: detailsMenuBinding(.workspace),
                             placement: T3PopupPlacement(align: .start, matchesAnchorWidth: true)) {
                        workspaceMenu(project, thread, scope: scope)
                    }
            } else {
                ThreadDetailsLockedRow { content }
            }
        }
        .contextMenu {
            if !location.needsWorktree {
                Button("Copy full path") {
                    workspacePasteboard.clearContents()
                    workspacePasteboard.setString(path, forType: .string)
                }
                .accessibilityIdentifier("details-copy-full-path")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Run context: \(ThisMac.name), \(workspaceLabel)"))
        .accessibilityIdentifier("details-location")
    }

    private func workspaceMenu(_ project: Project, _ thread: Conversation, scope: DraftProjectScope,
                               composerStyle: T3Menu.Style? = nil) -> some View {
        let location = thread.workingLocation
        let prefix = composerStyle == nil ? "details-workspace" : "composer-workspace"
        let previous = project.previousWorktreePath(for: thread)
        var items: [T3MenuItem] = [
            .label("Workspace"),
            .radio(location.isExistingWorktree ? "Current worktree" : "Current checkout",
                   icon: .lucide(location.isExistingWorktree ? .folderGit : .folder), selected: !location.needsWorktree,
                   identifier: prefix + "-current") {
                if location.needsWorktree { changeWorkspace(.init(scope: scope, choice: .project)) }
            },
            .radio("New worktree", icon: .lucide(.folderGit2), selected: location.needsWorktree,
                   identifier: prefix + "-new-worktree") {
                changeWorkspace(.init(scope: scope, choice: .newWorktree))
            },
        ]
        if let previous {
            items.append(.radio("Previous worktree", subtitle: checkoutBranches[previous],
                                icon: .lucide(.history), selected: false, identifier: prefix + "-previous") {
                changeWorkspace(.init(scope: scope, choice: .existing(path: previous)))
            })
        }
        return T3Menu(items: items, style: composerStyle ?? .menu,
                      width: composerStyle != nil && previous != nil ? 336 : nil,
                      highlighted: composerStyle == .select ? items.firstIndex(where: { $0.mark == .radio(true) }) : nil) {
            if composerStyle == nil { detailsMenu = nil } else { composerWorkspace = nil }
        }
    }

    private func changeWorkspace(_ change: WorkspaceChange, closeTerminals: Bool = false) {
        Task {
            do {
                try await applyWorkspaceChange(change, closeTerminals: closeTerminals)
            } catch {
                if change.scope == model.draftProjectScope { model.error = error.localizedDescription }
            }
        }
    }

    private func applyWorkspaceChange(_ change: WorkspaceChange, closeTerminals: Bool = false) async throws {
        guard change.scope == model.draftProjectScope, model.canChangeWorkspace,
              let thread = model.conversation, change.choice.changes(thread.workingLocation) else { return }
        let hasTerminals = openTerminals.contains { $0.id.thread == thread.id } || rightPanels[thread.id]?.terminals.isEmpty == false
        if hasTerminals && !closeTerminals {
            terminalWorkspaceChange = change
            return
        }
        try await model.changeThreadLocation(change.choice)
        if closeTerminals {
            openTerminals.removeAll { $0.id.thread == thread.id }
            closePanelTerminals(in: thread.id)
        }
    }

    /// OpenInPicker in the panel: opens the folder in the preferred editor; the chevron picks another one.
    private func detailsOpenIn(_ editor: ExternalEditor, app: URL, path: String) -> some View {
        ThreadDetailsSplitRow(menuOpen: detailsMenu == .editor, secondaryLabel: "Choose editor",
                              primaryAction: {
                                  preferredEditor = editor.id
                                  editor.open(path, with: app)
                              }, secondaryAction: { detailsMenu = .editor }) {
            ExternalEditorIcon(app: app)
            Text("Open in \(editor.label)")
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .t3Popup(isPresented: detailsMenuBinding(.editor),
                 placement: T3PopupPlacement(align: .start, matchesAnchorWidth: true)) {
            // Choosing an editor only makes it the preferred one; the row opens it.
            T3Menu(items: ExternalEditor.installed.map { entry in
                .item(entry.editor.label, verbatim: true, icon: .view(AnyView(ExternalEditorIcon(app: entry.app))),
                      identifier: "details-editor-\(entry.editor.id)") {
                    preferredEditor = entry.editor.id
                }
            }, dismiss: { detailsMenu = nil })
        }
        .accessibilityIdentifier("details-open-in")
    }

    /// BranchToolbarBranchSelector in the panel: a select row whose picker opens under it.
    private func detailsBranchRow(_ branch: (branch: String?, label: String?)) -> some View {
        let title = branch.label ?? branch.branch ?? String(localized: "Select ref")
        return ThreadDetailsSelectRow(open: branchPickerInDetails && choosingBranch != nil, action: {
            if openBranchPicker() { branchPickerInDetails = true }
        }) {
            ThreadDetailsIcon(glyph: .gitBranch)
            Text(verbatim: title)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .t3Popup(item: Binding(get: { branchPickerInDetails ? choosingBranch : nil },
                               set: { if $0 == nil { choosingBranch = nil } }),
                 placement: T3PopupPlacement(align: .start, matchesAnchorWidth: true),
                 dismissDisabled: branchPickerApplying) { scope in
            BranchPickerView(scope: scope, model: model, pasteboard: workspacePasteboard,
                             applyingChanged: { branchPickerApplying = $0 }) { choosingBranch = nil }
                .t3PopupSurface()
        }
        .contextMenu {
            if let name = branch.branch {
                Button("Copy branch name") { copyBranch(name) }
                    .accessibilityIdentifier("details-copy-branch")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Branch: \(title)"))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("details-branch")
    }

    /// ThreadDetailsThreadPrRows: the first linked pull request, the others behind Show N more.
    @ViewBuilder
    private func detailsPullRequests(_ thread: Conversation, key: String, density: DetailsDensity) -> some View {
        let links = thread.pullRequestLinks
        let expandedKey = "\(thread.id):pull-requests"
        let expanded = detailsExpanded.contains(expandedKey)
        ForEach(Array(links.prefix(1))) { link in
            detailsPullRequestRow(link)
                .task(id: model.gitHubScope) {
                    if let scope = model.gitHubScope { await model.loadSelectedPullRequestStatuses(in: scope) }
                }
        }
        if links.count > 1 {
            if expanded {
                VStack(spacing: 0) {
                    ForEach(Array(links.dropFirst())) { link in detailsPullRequestRow(link) }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    recordDetailsHeight(height, key: key, density: density, list: "pull-requests")
                }
            }
            ThreadDetailsMoreButton(expanded: expanded, remaining: links.count - 1) {
                if expanded { detailsExpanded.remove(expandedKey) } else { detailsExpanded.insert(expandedKey) }
                if expanded { recordDetailsHeight(0, key: key, density: density, list: "pull-requests") }
            }
            .accessibilityIdentifier("details-more-pull-requests")
        }
    }

    private func detailsPullRequestRow(_ link: ThreadPullRequestLink) -> some View {
        let status = model.pullRequestStatus(for: link)
        let title = status.snapshot?.title ?? link.title
        let watching = model.gitHubScope.map { model.isWatchingPullRequest(link.reference, in: $0) } ?? false
        let badges = ThreadPullRequestBadges(status: status, watching: watching)
        return Button { openWorkspaceContentLink(link.reference.url) } label: {
            HStack(spacing: 6) {
                ThreadDetailsRowLabel(title: "#\(link.reference.number): \(title)", verbatim: true) { badges.stateIcon }
                badges
            }
        }
        .buttonStyle(ThreadDetailsRowStyle())
        .help(title)
        .accessibilityIdentifier("details-pull-request-\(link.reference.number)")
    }

    /// ThreadDetailsIssueRows: the first linked issue as a two-line title over its key, the others behind Show N more.
    @ViewBuilder
    private func detailsIssues(_ thread: Conversation) -> some View {
        let links = thread.issueLinks
        let expandedKey = "\(thread.id):issues"
        let expanded = detailsExpanded.contains(expandedKey)
        ForEach(Array((expanded ? links : Array(links.prefix(1))))) { link in
            VStack(alignment: .leading, spacing: 0) {
                Button { NSWorkspace.shared.open(link.reference.url) } label: {
                    HStack(alignment: .top, spacing: 10) {
                        ThreadDetailsIcon(glyph: .circleDot).padding(.top, 1)
                        Text(verbatim: link.title)
                            .lineLimit(2)
                            .lineSpacing(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .buttonStyle(ThreadDetailsRowStyle(multiline: true))
                .help(link.title)
                .accessibilityLabel(Text("Issue #\(link.reference.number): \(link.title)"))
                .accessibilityIdentifier("details-issue-\(link.reference.number)")
                HStack(spacing: 6) {
                    Text(verbatim: "#\(link.reference.number)").monospacedDigit()
                    ProviderLogoShape(logo: .gitHub).fill(style: FillStyle(eoFill: true)).frame(width: 12, height: 12)
                }
                .t3Font(size: 12)
                .foregroundStyle(palette.mutedForeground)
                .padding(.leading, 36)
                .padding(.trailing, 10)
                .frame(height: 20)
                .accessibilityHidden(true)
            }
            .padding(.bottom, 6)
        }
        if links.count > 1 {
            ThreadDetailsMoreButton(expanded: expanded, remaining: links.count - 1) {
                if expanded { detailsExpanded.remove(expandedKey) } else { detailsExpanded.insert(expandedKey) }
            }
            .accessibilityIdentifier("details-more-issues")
        }
    }

    /// ThreadRelationshipsPanel's input: the thread this one came from, its forks, and its subagents.
    private func detailsLineage(_ project: Project, _ thread: Conversation) -> ThreadLineage {
        ThreadLineage(thread: thread, project: project, projects: model.projects,
                      parentAgent: model.subagentParent(of: thread.id),
                      subagents: model.delegatedTasks(for: thread.id),
                      threadStatus: { conversation in
                          if model.sidebarTurnStatus(of: conversation.id,
                                              automationApproval: conversation.automationRun?.stage == .waitingForApproval) != nil {
                              return .running
                          }
                          return conversation.isDraft == true ? .idle : .done
                      },
                      taskStatus: model.delegationStatus,
                      environmentLabel: model.linkedEnvironmentLabel)
    }

    /// ThreadRelationshipsPanel's Lineage section: the heading with how many subagents are running and, with a live
    /// agent session, the More thread actions menu; the thread a linked environment delegated this one from; the
    /// parent and forks; the subagents at work; then Previous agents, closed until opened.
    @ViewBuilder
    private func detailsLineage(_ lineage: ThreadLineage, project: Project, thread: Conversation, key: String,
                                density: DetailsDensity, liveSession: Bool) -> some View {
        if lineage.showsHeading(liveSession: liveSession) {
            ThreadDetailsHeading(title: lineage.runningCount > 0
                                 ? String(localized: "Lineage · \(lineage.runningCount) running")
                                 : String(localized: "Lineage"),
                                 actions: liveSession ? AnyView(detailsLineageActions) : nil)
        }
        if let origin = lineage.delegatedFrom {
            detailsDelegatedFromRow(origin, thread: thread)
        }
        if !lineage.related.isEmpty {
            detailsRowList(lineage.related, key: "\(thread.id):lineage", measure: key, density: density) { row in
                if row.kind == .parent {
                    detailsMergeBackRow(row)
                } else {
                    detailsLineageRow(row, project: project, thread: thread)
                }
            }
        }
        if !lineage.active.isEmpty {
            detailsRowList(lineage.active, key: "\(thread.id):active-agents", measure: key, density: density) { row in
                detailsLineageRow(row, project: project, thread: thread)
            }
        }
        if !lineage.previous.isEmpty {
            let expandedKey = "\(thread.id):previous-agents"
            let expanded = detailsExpanded.contains(expandedKey)
            ThreadLineageGroupHeader(label: String(localized: "Previous agents"), count: lineage.previous.count,
                                     failed: lineage.previous.filter { $0.status == .failed }.count,
                                     expanded: expanded) {
                if expanded {
                    detailsExpanded.remove(expandedKey)
                    recordDetailsHeight(0, key: key, density: density, list: expandedKey)
                } else {
                    detailsExpanded.insert(expandedKey)
                }
            }
            .accessibilityIdentifier("details-previous-agents")
            if expanded {
                detailsRowList(lineage.previous, key: expandedKey, measure: key, density: density) { row in
                    detailsLineageRow(row, project: project, thread: thread)
                }
            }
        }
    }

    /// The Lineage heading's More thread actions: a 24pt ghost button with a 14pt ellipsis that opens a menu, at
    /// least 240pt wide and aligned to its end, with Disconnect agent session.
    private var detailsLineageActions: some View {
        Button { detailsMenu = .lineageActions } label: {
            LucideIcon(.ellipsis, size: 14)
        }
        .buttonStyle(T3IconButtonStyle(size: 24))
        .disabled(model.isReopeningForSettings || model.isDisconnectingAgentSession)
        .accessibilityLabel(Text("More thread actions"))
        .accessibilityIdentifier("details-lineage-actions")
        .t3Popup(isPresented: detailsMenuBinding(.lineageActions), placement: T3PopupPlacement(align: .end)) {
            T3Menu(items: [
                .item("Disconnect agent session", icon: .view(AnyView(LucideIcon(.unplug, size: 14))),
                      disabled: !model.canDisconnectAgentSession, identifier: "details-disconnect-agent-session") {
                    model.disconnectAgentSession()
                }
            ], minWidth: 240, dismiss: { detailsMenu = nil })
        }
    }

    /// The thread on a linked environment whose agent delegated this one. It opens there once the link confirms
    /// the thread still exists; without the environment linked here it only says where it came from.
    private func detailsDelegatedFromRow(_ row: ThreadLineage.Row, thread: Conversation) -> some View {
        let label = row.environmentLabel
        let hint = label.map { String(localized: "Open parent agent on \($0)") }
            ?? String(localized: "Delegated from a linked environment. Connect to it to open the parent thread.")
        return ThreadLineageRowView(row: row, mark: .glyph(.cornerLeftUp), hint: hint, canOpen: label != nil) {
            guard let origin = thread.delegatedFrom, !openingDelegationParent else { return }
            openingDelegationParent = true
            Task {
                defer { openingDelegationParent = false }
                let link: URL?
                do { link = try await model.delegationParentLink(origin) } catch {
                    if model.conversation?.id == thread.id {
                        model.toasts.add(.error, title: String(localized: "Could not open the parent thread"))
                    }
                    return
                }
                guard model.conversation?.id == thread.id else { return }
                if let link { NSWorkspace.shared.open(link) }
                else { model.toasts.add(.info, title: String(localized: "The parent thread was deleted")) }
            }
        }
        .accessibilityLabel(Text(verbatim: row.title))
        .accessibilityIdentifier("details-delegated-from")
    }

    /// A fork's parent row, split as T3 Code splits its merge target: the row opens the parent in the main view,
    /// and the button beside it merges this conversation back into the parent and opens it.
    private func detailsMergeBackRow(_ row: ThreadLineage.Row) -> some View {
        let finished = model.mergeBackSource != nil
        return ThreadLineageMergeRow(
            row: row, hint: String(localized: "Open parent thread in this chat"),
            canOpen: row.threadID.map(model.canOpenForkLink) ?? false, canMerge: finished,
            mergeLabel: String(localized: "Merge back to \(row.title)"),
            mergeHint: finished ? String(localized: "Merge this conversation back into \(row.title)")
                : String(localized: "Complete a run in this fork before merging it back"),
            open: { if let id = row.threadID { model.openForkLink(id) } },
            merge: model.mergeBack
        )
        .accessibilityIdentifier("details-relation-\(row.id)")
    }

    private func detailsLineageRow(_ row: ThreadLineage.Row, project: Project, thread: Conversation) -> some View {
        let task = row.task
        let remoteProvider = task.flatMap {
            ThreadLineage.remoteProvider(driverKind: $0.remoteSnapshot?.driverKind ?? $0.remoteRequest?.driverKind,
                                         providerInstanceId: $0.remoteSnapshot?.providerInstanceId
                                             ?? $0.remoteRequest?.providerInstanceId)
        }
        let native = row.native
        let mark: ThreadRelationshipIcon.Mark = switch row.kind {
        case .subagent: task.map { .provider($0.model.provider) } ?? native?.provider.map { .provider($0) } ?? .glyph(.bot)
        case .remoteSubagent: remoteProvider.map { .provider($0) } ?? .glyph(.bot)
        case .fork: .glyph(.gitFork)
        default: .glyph(.cornerLeftUp)
        }
        let hint: String = switch row.kind {
        case .parent: String(localized: "Open parent thread in this chat")
        case .parentAgent: String(localized: "Open parent agent in this chat")
        case .fork: String(localized: "Open fork in this chat")
        case .sideChat: String(localized: "Open side chat")
        // A remote child opens in its environment's own app, in the browser.
        case .remoteSubagent, .delegatedFrom:
            row.environmentLabel.map { String(localized: "Open on \($0)") } ?? row.status.label
        case .subagent:
            [task.map(delegatedModelLabel) ?? row.threadID.flatMap(nativeSubagentModelLabel), row.status.label]
                .compactMap { $0 }.joined(separator: " · ")
        }
        let remoteURL = task?.remoteSnapshot?.child?.link.flatMap(ThreadLineage.remoteURL)
        let canOpen = switch row.kind {
        case .parent, .fork: row.threadID.map(model.canOpenForkLink) ?? false
        case .remoteSubagent: remoteURL != nil
        default: row.threadID != nil
        }
        let stoppable = row.kind == .subagent && (task.map {
            $0.startedAt != nil && !$0.status.isTerminal && $0.cancelRequestedAt == nil
        } ?? (native?.isWorking == true && row.threadID.map(model.canStopProviderSubagent) == true))
        let card: (() -> AnyView)? = row.kind != .subagent ? nil : task.map { task in
            { AnyView(subagentHoverCard(row, task: task, project: project, thread: thread)) }
        } ?? row.threadID.map { id in
            { AnyView(nativeSubagentHoverCard(id, title: row.title, status: row.status, project: project, thread: thread)) }
        }
        // A subagent opens where Settings › Chat says; its parent and forks always open in the main view.
        let openSubagent: ((Bool) -> Void)? = row.kind == .subagent && canOpen ? row.threadID.flatMap { id in
            row.projectID.map { projectID in
                { flipped in openSideThread(id, in: projectID, from: thread.id, flipped: flipped) }
            }
        } : nil
        return ThreadLineageRowView(row: row, mark: mark, hint: hint, canOpen: canOpen, open: {
            switch row.kind {
            case .parent, .fork:
                if let id = row.threadID { model.openForkLink(id) }
            case .remoteSubagent:
                if let remoteURL { NSWorkspace.shared.open(remoteURL) }
            case .subagent:
                openSubagent?(SideThreadOpenTarget.flips(NSApp.currentEvent))
            default:
                if let id = row.threadID, let projectID = row.projectID { model.selectConversation(id, in: projectID) }
            }
        }, stop: stoppable ? {
            if let task { model.cancelDelegation(task.id) } else if let id = row.threadID { model.stopProviderSubagent(id) }
        } : nil, hoverCard: card)
        .onMiddleClick(perform: openSubagent.map { open in { open(true) } })
        .accessibilityLabel(Text(verbatim: row.title))
        .accessibilityIdentifier("details-relation-\(row.id)")
    }

    /// SubagentHoverCard for a subagent running here: its model and effort, status and run time, the checkout it
    /// works in when that is not the parent's, and its latest output.
    private func subagentHoverCard(_ row: ThreadLineage.Row, task: DelegatedTask, project: Project,
                                   thread: Conversation) -> SubagentHoverCard {
        let childProject = model.projects.first { $0.id == (row.projectID ?? task.projectID) }
        let child = row.threadID.flatMap { id in childProject?.conversations.first { $0.id == id } }
        let location = child?.workingLocation
        var branch = task.pinnedCheckout?.branch
        if case .newWorktree(let pending, _) = location { branch = branch ?? pending }
        var inWorktree = false
        if case .worktree = location { inWorktree = true }
        let workspace = ThreadLineage.workspaceRows(
            parentProjectID: project.id, parentDirectory: thread.workingLocation.directory(in: project),
            childProject: childProject,
            childDirectory: childProject.flatMap { project in location.map { $0.directory(in: project) } },
            childBranch: branch, childInWorktree: inWorktree)
        let settled = row.status.isSettled
        return SubagentHoverCard(title: row.title, provider: task.model.provider, model: model.modelName(task.model),
                                 effort: task.model.thinkingLevel?.label,
                                 status: SubagentCardStatus(model.delegationStatus(task)),
                                 elapsed: { ThreadLineage.elapsed(task, status: row.status, now: $0) },
                                 workspace: workspace,
                                 snippet: { [model] in
                                     ThreadLineage.snippet(settled: settled, result: task.summary,
                                                           progress: model.delegationProgress(task))
                                 })
    }

    /// The rows of T3 Code's subagent timeline group, in the order the subagents started: the app's delegated tasks
    /// and the agent's own subagents. A click opens each where Settings › Chat says, or a remote one in its app.
    private func subagentTimelineItems(delegated: [DelegatedTask], natives: [Conversation], project: Project,
                                       thread: Conversation) -> [SubagentTimelineItem] {
        var items: [(started: Date, item: SubagentTimelineItem)] = []
        for task in delegated {
            let status = model.delegationStatus(task)
            let remote = task.remoteRequest != nil
            let found = task.childThreadID.flatMap(model.panelThread)
            let title = ThreadLineage.subagentTitle(found?.thread.displayTitle ?? task.title)
            let remoteURL = task.remoteSnapshot?.child?.link.flatMap(ThreadLineage.remoteURL)
            var open: ((Bool) -> Void)?
            if let found {
                open = { flipped in openSideThread(found.thread.id, in: found.project.id, from: thread.id, flipped: flipped) }
            } else if let remoteURL {
                open = { _ in NSWorkspace.shared.open(remoteURL) }
            }
            let provider = remote ? ThreadLineage.remoteProvider(
                driverKind: task.remoteSnapshot?.driverKind ?? task.remoteRequest?.driverKind,
                providerInstanceId: task.remoteSnapshot?.providerInstanceId ?? task.remoteRequest?.providerInstanceId)
                : task.model.provider
            let row = ThreadLineage.Row(id: task.id.uuidString, kind: .subagent, title: title,
                                        status: ThreadLineageStatus(status), threadID: found?.thread.id,
                                        projectID: found?.project.id, task: task)
            items.append((task.createdAt, SubagentTimelineItem(
                id: task.id.uuidString, title: title, provider: provider, status: SubagentCardStatus(status),
                progress: model.delegationProgress(task), result: task.summary, startedAt: task.startedAt,
                completedAt: task.completedAt, environmentLabel: remote ? task.remoteSnapshot?.child?.label : nil,
                open: open,
                hoverCard: remote ? nil : { AnyView(subagentHoverCard(row, task: task, project: project, thread: thread)) })))
        }
        for child in natives {
            guard let record = child.providerSubagent else { continue }
            let status = record.status ?? .interrupted
            let title = ThreadLineage.subagentTitle(child.displayTitle)
            items.append((record.startedAt ?? .distantPast, SubagentTimelineItem(
                id: child.id.uuidString, title: title, provider: record.provider, status: SubagentCardStatus(status),
                progress: model.providerSubagentProgress(child), result: record.result, startedAt: record.startedAt,
                completedAt: record.completedAt,
                open: { flipped in openSideThread(child.id, in: project.id, from: thread.id, flipped: flipped) },
                hoverCard: {
                    AnyView(nativeSubagentHoverCard(child.id, title: title, status: ThreadLineageStatus(status),
                                                    project: project, thread: thread))
                })))
        }
        return items.sorted { $0.started < $1.started }.map(\.item)
    }

    /// SubagentHoverCard for one of the agent's own subagents: the model and effort it reported (else the parent's
    /// model), its status and run time, the checkout it works in when that is not the parent's, and its latest
    /// output.
    private func nativeSubagentHoverCard(_ childID: UUID, title: String, status: ThreadLineageStatus, project: Project,
                                         thread: Conversation) -> SubagentHoverCard {
        let found = model.panelThread(childID)
        let record = found?.thread.providerSubagent
        let childProject = found?.project
        let location = found?.thread.workingLocation
        var branch: String?
        if case .newWorktree(let pending, _) = location { branch = pending }
        var inWorktree = false
        if case .worktree = location { inWorktree = true }
        let workspace = ThreadLineage.workspaceRows(
            parentProjectID: project.id, parentDirectory: thread.workingLocation.directory(in: project),
            childProject: childProject,
            childDirectory: childProject.flatMap { project in location.map { $0.directory(in: project) } },
            childBranch: branch, childInWorktree: inWorktree)
        return SubagentHoverCard(title: title, provider: record?.provider, model: nativeSubagentModelLabel(childID),
                                 effort: record?.effortLabel,
                                 status: SubagentCardStatus(record?.status ?? .interrupted),
                                 elapsed: { ThreadLineage.elapsed(startedAt: record?.startedAt, completedAt: record?.completedAt,
                                                                  settled: status.isSettled, now: $0) },
                                 workspace: workspace,
                                 snippet: { [model] in
                                     let current = model.panelThread(childID)?.thread
                                     return ThreadLineage.snippet(settled: status.isSettled,
                                                                  result: current?.providerSubagent?.result,
                                                                  progress: current.flatMap(model.providerSubagentProgress))
                                 })
    }

    /// The model a provider subagent reported, by its name in the catalog, else the parent's model it started on.
    private func nativeSubagentModelLabel(_ childID: UUID) -> String? {
        guard let (project, child) = model.panelThread(childID), let record = child.providerSubagent else { return nil }
        let settings = model.modelSettings(for: child, in: project)
        guard let reported = record.model, !reported.isEmpty else { return model.modelName(settings) }
        var named = settings
        named.model = reported
        return model.modelName(named)
    }

    private func delegatedModelLabel(_ task: DelegatedTask) -> String {
        task.remoteSnapshot?.executedModel ?? task.remoteSnapshot?.model ?? task.remoteRequest?.model ?? task.model.displayModel
    }

    /// ThreadLineageGroup and ThreadLineageRowList: six rows, then Show N more in pages of twelve, in a list that
    /// scrolls past 216pt.
    private func detailsRowList<Row: Identifiable, Content: View>(
        _ rows: [Row], key listKey: String, measure key: String, density: DetailsDensity,
        @ViewBuilder row: @escaping (Row) -> Content
    ) -> some View {
        let limit = detailsListLimits[listKey] ?? 6
        let hidden = max(0, rows.count - limit)
        return VStack(alignment: .leading, spacing: 0) {
            DetailsCardHeight(maxHeight: 216) {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(rows.prefix(limit)) { item in row(item) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                recordDetailsHeight(height, key: key, density: density, list: listKey)
            }
            if hidden > 0 {
                ThreadLineageShowMore(count: min(hidden, 12)) { detailsListLimits[listKey] = limit + 12 }
            }
        }
    }

    private struct DetailsChangesRequest: Equatable {
        let location: WorkspaceFilesLocation?
        let revision: Int
    }

    private struct DetailsGitActions {
        var context: GitActionsContext?
        var status: GitActionsStatus?
        var error: String?
        var shown = false
    }

    /// The folder Thread details' Git actions run in: the thread's worktree or project folder, once it exists,
    /// in a project that is not a scratch one.
    private func detailsGitActionsContext(_ project: Project, _ thread: Conversation) -> GitActionsContext? {
        guard !project.isScratch, let location = WorkspaceFilesLocation(thread: thread, project: project) else { return nil }
        return GitActionsContext(projectID: project.id, threadID: thread.id, directory: location.directory,
                                 name: project.displayTitle)
    }

    /// GitActionsControl's visibility: "Initialize Git" in a folder that is not a repository; otherwise the split
    /// control, which hides at compact and essential density unless an action is running or just succeeded, and
    /// stays quiet in a draft or a thread without turns until there is something to do.
    private func detailsGitActions(_ project: Project, _ thread: Conversation, items: ThreadDetailsItems,
                                   density: DetailsDensity, drafting: Bool, changes: DetailsChanges?) -> DetailsGitActions {
        guard items.shows(.gitActions), let context = detailsGitActionsContext(project, thread) else { return .init() }
        let directory = context.directory
        let read = gitActions.reads[directory]
        var status = read?.status
        if let branch = status?.refName, model.conversation?.id == thread.id {
            status?.hasOpenPullRequest = model.hasOpenPullRequest(branch: branch)
        }
        if status?.isRepo == false { return .init(context: context, status: status, error: read?.error, shown: true) }
        let running = gitActions.runs[directory] != nil
        let succeeded = gitActions.successes[directory] != nil
        let quick = GitQuickAction.resolve(status, busy: gitActions.isBusy(directory))
        let quiet = (drafting || model.messages.isEmpty) && !running && read?.error == nil && quick.disabled &&
            (changes?.insertions ?? 0) == 0 && (changes?.deletions ?? 0) == 0
        let hidden = quiet || (density != .full && !running && !succeeded)
        return .init(context: context, status: status, error: read?.error, shown: !hidden)
    }

    private struct GitActionsReadRequest: Equatable {
        let directory: String?
        let revision: Int
    }

    /// GitActionsControl's Changes row: the default comparison and its added and removed lines.
    private func loadDetailsChanges(_ location: WorkspaceFilesLocation?) async {
        guard let location else {
            detailsChanges = nil
            return
        }
        do {
            let git = GitWorkspace(path: location.directory)
            let checkout = try await git.changesCheckout()
            let target = try await git.changesTarget(.changes, checkout: checkout, selectedBase: nil)
            let totals = try await git.changesTotals(in: target)
            guard !Task.isCancelled else { return }
            detailsChanges = DetailsChanges(location: location, base: target.baseRef.map(GitBranchRef.displayName),
                                            insertions: totals.insertions, deletions: totals.deletions)
        } catch {
            if !Task.isCancelled { detailsChanges = nil }
        }
    }

    private func detailsSection<Content: View>(separated: Bool = true, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .padding(.bottom, 10)
            .overlay(alignment: .top) {
                if separated { Rectangle().fill(palette.border.opacity(0.65)).frame(height: 1) }
            }
    }

    private var activeTerminal: ThreadTerminalLocation? {
        guard let thread = model.conversation, !thread.workingLocation.needsWorktree,
              let path = model.workingDirectory else { return nil }
        return ThreadTerminalLocation(thread: thread.id, path: path)
    }

    private var terminalIsVisible: Bool {
        openTerminals.contains { $0.id == activeTerminal && $0.isOpen }
    }

    private func toggleTerminal() {
        guard let activeTerminal else { return }
        if !terminalIsVisible { focusedComposer = nil }
        if let index = openTerminals.firstIndex(where: { $0.id == activeTerminal }) {
            openTerminals[index].isOpen.toggle()
        } else {
            openTerminals.append(ThreadTerminalDrawerState(id: activeTerminal, firstPane: nextTerminalNumber(at: activeTerminal)))
        }
    }

    /// Run in terminal for the open thread's replies, where the thread has a folder to run in.
    private var chatCommandRunner: (@MainActor (String) -> Void)? {
        guard activeTerminal != nil else { return nil }
        return { runChatCommand($0) }
    }

    /// T3 Code's Run in terminal for a reply's command: the thread's terminal drawer opens with the keys, and the
    /// command is typed at the prompt of the selected terminal, or of a new one when that one is busy. Once the
    /// command ends, the thread gets its exit code and output as its next message.
    private func runChatCommand(_ command: String) {
        guard let location = activeTerminal else { return }
        focusedComposer = nil
        let pane: Int
        if let index = openTerminals.firstIndex(where: { $0.id == location }) {
            openTerminals[index].isOpen = true
            let active = openTerminals[index].activePane
            if TerminalSessionView.canRunCommand(in: location.thread, pane: active) {
                openTerminals[index].select(active)
            } else {
                openTerminals[index].newTab(allocating: nextTerminalNumber(at: location))
            }
            pane = openTerminals[index].activePane
        } else {
            pane = nextTerminalNumber(at: location)
            openTerminals.append(ThreadTerminalDrawerState(id: location, firstPane: pane))
        }
        TerminalSessionView.runCommand(command, in: location.thread, pane: pane) { [model] result in
            guard let result else { return }
            model.sendTerminalReport(ChatCommand.report(command, result: result), to: location.thread)
        }
    }

    private func nextTerminalNumber(at location: ThreadTerminalLocation) -> Int {
        let drawer = openTerminals.first { $0.id == location }
        return max(drawer?.nextNumber ?? 1, rightPanels[location.thread]?.nextNumber ?? 1)
    }

    private func terminalDrawer(limits: TerminalDrawerHeight) -> some View {
        VStack(spacing: 0) {
            ForEach($openTerminals) { $drawer in
                let location = drawer.id
                let session = drawer.sessionID
                ThreadTerminalDrawer(drawer: $drawer, selected: location == activeTerminal && utilityPage == nil,
                                     limits: limits,
                                     allocateNumber: { nextTerminalNumber(at: location) },
                                     requestClose: { requestTerminalClose(.drawer(session: session, pane: $0)) }) {
                    openTerminals.removeAll { $0.sessionID == session }
                }
            }
        }
    }

    /// RightPanelTabs' + button: 24pt ghost-muted with a 14pt icon and no tooltip.
    private func addPanelSurfaceButton(_ thread: Conversation) -> some View {
        Button {
            rightPanels[thread.id, default: .init()].isOpen = true
            addingPanelSurface = thread.id
        } label: {
            LucideIcon(.plus, size: 14)
        }
        .buttonStyle(T3IconButtonStyle(size: 24, active: addingPanelSurface == thread.id))
        .accessibilityLabel("Add panel surface")
        .accessibilityIdentifier("add-panel-surface")
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: PanelAddButtonFrame.self, value: geometry.frame(in: .named(Self.detailSpace)))
            }
        }
    }

    private func panelSurfaceMenu(_ thread: Conversation) -> some View {
        panelSurfaceActions(thread, identifierPrefix: "add-panel", launcher: false)
            .buttonStyle(T3MenuRowStyle())
            .frame(minWidth: 160)
            .fixedSize()
            .modifier(T3DropdownSurface())
    }

    /// Surfaces that can be added to the right panel, shared by the "+" menu and the empty-panel launcher.
    private func panelSurfaceActions(_ thread: Conversation, identifierPrefix: String, launcher: Bool) -> some View {
        VStack(alignment: .leading, spacing: launcher ? T3PanelLauncherRowStyle.spacing : 0) {
            panelSurfaceButton(.browser, shortcut: "B", prefix: identifierPrefix, launcher: launcher) {
                browserPanel(for: thread.id).wrappedValue.addTab(profile: .standard)
                rightPanels[thread.id, default: .init()].show(.browser)
            }
            Button {
                addingPanelSurface = nil
                addRightTerminal(in: thread.id)
            } label: {
                surfaceLabel("Terminal", glyph: .squareTerminal, shortcut: "T", launcher: launcher)
            }
            .accessibilityIdentifier("\(identifierPrefix)-terminal")
            .disabled(activeTerminal?.thread != thread.id)
            .help(activeTerminal?.thread != thread.id
                  ? Text("Terminal surfaces are only available from a project thread.") : Text(verbatim: ""))
            panelSurfaceButton(.files, shortcut: "F", prefix: identifierPrefix, launcher: launcher) {
                rightPanels[thread.id, default: .init()].show(.files)
            }
            panelSurfaceButton(.changes, shortcut: "D", prefix: identifierPrefix, launcher: launcher) {
                rightPanels[thread.id, default: .init()].show(.changes)
            }
            .disabled(thread.workingLocation.needsWorktree)
            .help(thread.workingLocation.needsWorktree
                  ? Text("Diff is only available for server threads in Git repositories.") : Text(verbatim: ""))
            panelSurfaceButton(.linkedItems, shortcut: "L", prefix: identifierPrefix, launcher: launcher) {
                rightPanels[thread.id, default: .init()].show(.linkedItems)
            }
            .disabled(!linkedItemsAvailable)
            .help(linkedItemsAvailable ? Text(verbatim: "") : Text("This thread has no linked items."))
            Button {
                addingPanelSurface = nil
                model.startSideChat(in: thread.id)
            } label: {
                surfaceLabel("Side chat", glyph: .messagesSquare, shortcut: "S", launcher: launcher)
            }
            .accessibilityIdentifier("\(identifierPrefix)-side-chat")
            .disabled(!model.canStartSideChat)
            .help(model.canStartSideChat ? Text(verbatim: "") : Text("Side chats start after the first message."))
        }
    }

    private func panelSurfaceButton(_ tab: WorkspacePanelTab, shortcut: String, prefix: String, launcher: Bool,
                                    action: @escaping () -> Void) -> some View {
        Button {
            addingPanelSurface = nil
            action()
        } label: {
            surfaceLabel(tab.title, glyph: tab.glyph, shortcut: shortcut, launcher: launcher)
        }
        .accessibilityIdentifier("\(prefix)-\(tab.id)")
    }

    /// The + menu uses menu rows with a trailing letter; the empty panel's launcher uses key caps.
    @ViewBuilder
    private func surfaceLabel(_ title: String, glyph: LucideGlyph, shortcut: String, launcher: Bool) -> some View {
        if launcher {
            T3PanelLauncherRowLabel(title: title, glyph: glyph, shortcut: shortcut)
        } else {
            T3MenuRowLabel(title: title, glyph: glyph, shortcut: shortcut)
        }
    }

    /// Empty right panel: "Open a surface" launcher.
    private func panelLauncher(_ thread: Conversation) -> some View {
        VStack(spacing: 12) {
            Text("Open a surface")
                .t3Font(size: 14, weight: .medium)
                .foregroundStyle(palette.foreground)
            panelSurfaceActions(thread, identifierPrefix: "panel-launcher", launcher: true)
                .buttonStyle(T3PanelLauncherRowStyle())
        }
        .frame(maxWidth: 320)
        .padding(.vertical, 24)
        .padding(.bottom, 52)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }


    private func addRightTerminal(in thread: UUID) {
        guard let location = activeTerminal, location.thread == thread else { return }
        focusedComposer = nil
        let number = nextTerminalNumber(at: location)
        rightPanels[thread, default: .init()].addTerminal(number, at: location)
    }

    /// The right panel's terminal tab: WorkspaceTerminalGroupView draws the terminals and their chrome here.
    private func rightTerminalSurface(_ group: WorkspaceRightPanelState.TerminalGroup,
                                      tab: WorkspacePanelTab, thread: UUID) -> some View {
        Color.clear
            .anchorPreference(key: RightPanelBounds.self, value: .bounds) { .init(terminal: $0) }
    }

    private func rightTerminalGroups(in bounds: CGRect?) -> some View {
        ZStack {
            // Keep the PTY views mounted when the panel or its thread is out of sight.
            ForEach(rightPanels.keys.sorted(), id: \.self) { thread in
                if let panel = rightPanels[thread], let location = panel.location {
                    ForEach(panel.tabs) { tab in
                        if let group = panel.terminals[tab] {
                            let visible = location == activeTerminal && panel.visibleTab == tab
                            WorkspaceTerminalGroupView(group: group, location: location,
                                                       bounds: visible ? bounds : nil, focusRequest: panel.focusRequest,
                                                       select: { rightPanels[thread]?.selectPane($0, in: tab) },
                                                       cycle: { rightPanels[thread]?.cycle(by: $0) ?? false },
                                                       command: { handleRightTerminalCommand($0, pane: $1, tab: tab, thread: thread) },
                                                       hide: { hideRightPanel(thread) })
                        }
                    }
                }
            }
        }
    }

    private func handleRightTerminalCommand(_ command: ThreadTerminal.Command, pane: Int,
                                            tab: WorkspacePanelTab, thread: UUID) {
        guard let location = activeTerminal, location.thread == thread, rightPanels[thread]?.visibleTab == tab,
              rightPanels[thread]?.terminals[tab]?.panes.contains(pane) == true else { return }
        switch command {
        case .new:
            addRightTerminal(in: thread)
        case .split, .splitVertical:
            let number = nextTerminalNumber(at: location)
            rightPanels[thread]?.split(command == .split ? .horizontal : .vertical, allocating: number)
        case .close:
            requestTerminalClose(.rightPane(thread: thread, tab: tab, pane: pane))
        }
    }

    /// terminal.toggle in a right panel terminal: hides the panel and keeps its shells, as ⌥⌘B does.
    private func hideRightPanel(_ thread: UUID) {
        addingPanelSurface = nil
        rightPanels[thread]?.isOpen = false
    }

    private func requestRightPanelClose(_ tabs: [WorkspacePanelTab], in thread: UUID) {
        guard let panel = rightPanels[thread] else { return }
        let targets = tabs.filter { panel.tabs.contains($0) }.map { tab in
            TerminalClose.Tab(tab: tab, panes: panel.terminals[tab]?.panes ?? [])
        }
        requestTerminalClose(.rightTabs(thread: thread, tabs: targets))
    }

    private func requestTerminalClose(_ target: TerminalClose.Target) {
        guard closingTerminals == nil else { return }
        let request = TerminalClose(target: target)
        if confirmTerminalClose && !request.panes.isEmpty {
            closingTerminals = request
        } else {
            closeTerminals(target)
        }
    }

    private func closeTerminals(_ target: TerminalClose.Target) {
        switch target {
        case .drawer(let session, let pane):
            guard let index = openTerminals.firstIndex(where: { $0.sessionID == session }) else { return }
            openTerminals[index].close(pane)
        case .rightPane(let thread, let tab, let pane):
            rightPanels[thread]?.closePane(pane, in: tab)
        case .rightTabs(let thread, let targets):
            var tabs: [WorkspacePanelTab] = []
            for target in targets where rightPanels[thread]?.tabs.contains(target.tab) == true {
                let current = rightPanels[thread]?.terminals[target.tab]?.panes ?? []
                if Set(current).isSubset(of: target.panes) {
                    tabs.append(target.tab)
                } else {
                    for pane in target.panes { rightPanels[thread]?.closePane(pane, in: target.tab) }
                }
            }
            closeRightPanelTabs(tabs, in: thread)
        }
    }

    private func closeRightPanelTabs(_ tabs: [WorkspacePanelTab], in thread: UUID) {
        guard !tabs.isEmpty else { return }
        for case .thread(let id) in tabs {
            if !rightPanels.contains(where: { $0.key != thread && $0.value.tabs.contains(.thread(id)) }) {
                model.releaseThreadPanel(id)
            }
            if focusedComposer == id { focusedComposer = thread }
        }
        for case .sideChat(let id) in tabs {
            if let project = model.projects.first(where: { $0.conversations.contains { $0.id == thread } }) {
                model.closeSideChat(.init(projectID: project.id, parentID: thread, id: id))
                if focusedComposer == id { focusedComposer = thread }
            }
        }
        if tabs.contains(.browser), var browser = browserPanels[thread] {
            for tab in browser.tabs where tab.surface == .panel { browser.closeTab(tab.id) }
            browser.isVisible = false
            browserPanels[thread] = browser
        }
        rightPanels[thread]?.close(tabs)
    }

    private func closePanelTerminals(in thread: UUID) {
        guard let panel = rightPanels[thread] else { return }
        rightPanels[thread]?.close(Array(panel.terminals.keys))
    }

    private func toggleChanges(in thread: UUID) {
        if rightPanels[thread]?.visibleTab == .changes {
            closeRightPanelTabs([.changes], in: thread)
        } else {
            rightPanels[thread, default: .init()].show(.changes)
        }
    }

    private func handleRightPanelKey(_ event: NSEvent, command: KeybindingCommand?, modifiers: NSEvent.ModifierFlags,
                                     in window: NSWindow) -> Bool {
        guard let thread = model.conversation?.id, window.attachedSheet == nil, !model.showingSettings,
              NSApp.modalWindow == nil, !model.showingWelcome, !model.showingCommandPalette,
              model.projectPicker == nil else { return false }
        // Base UI closes the details popover on Escape before anything under it sees the key.
        if modifiers.isEmpty, event.keyCode == kVK_Escape, detailsPresentation == .popover,
           detailsPopovers.contains(thread),
           (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true {
            setDetailsOpen(false, for: thread, .popover)
            return true
        }
        if command == .diffToggle {
            guard model.conversation?.workingLocation.needsWorktree == false, acceptsWorkspaceKeys(in: window),
                  !documentHasFocus(in: window),
                  (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
            let panelComposer: UUID? = switch rightPanels[thread]?.visibleTab {
            case .sideChat(let id)?, .thread(let id)?: id
            default: nil
            }
            if let panelComposer,
               (window.firstResponder as? ComposerTextField.Editor)?.owner?.composerTarget?.threadID == panelComposer {
                return false
            }
            toggleChanges(in: thread)
            return true
        }
        if addingPanelSurface == thread, modifiers.isEmpty {
            switch event.keyCode {
            case UInt16(kVK_Escape):
                addingPanelSurface = nil
                return true
            case UInt16(kVK_ANSI_T) where activeTerminal?.thread == thread:
                addingPanelSurface = nil
                addRightTerminal(in: thread)
                return true
            case UInt16(kVK_ANSI_B):
                addingPanelSurface = nil
                browserPanel(for: thread).wrappedValue.addTab(profile: .standard)
                rightPanels[thread, default: .init()].show(.browser)
                return true
            case UInt16(kVK_ANSI_F):
                addingPanelSurface = nil
                rightPanels[thread, default: .init()].show(.files)
                return true
            case UInt16(kVK_ANSI_D) where model.conversation?.workingLocation.needsWorktree == false:
                addingPanelSurface = nil
                rightPanels[thread, default: .init()].show(.changes)
                return true
            case UInt16(kVK_ANSI_L) where linkedItemsAvailable:
                addingPanelSurface = nil
                rightPanels[thread, default: .init()].show(.linkedItems)
                return true
            case UInt16(kVK_ANSI_S) where model.canStartSideChat:
                addingPanelSurface = nil
                model.startSideChat(in: thread)
                return true
            default: break
            }
        }
        if command == .threadPanelToggle, acceptsWorkspaceKeys(in: window) {
            toggleThreadDetails(thread)
            return true
        }
        if command == .rightPanelToggle {
            addingPanelSurface = nil
            rightPanels[thread, default: .init()].isOpen.toggle()
            return true
        }
        if command == .rightPanelNew, rightPanels[thread]?.isOpen == true, acceptsWorkspaceKeys(in: window) {
            addingPanelSurface = thread
            return true
        }
        return false
    }

    private struct TranscriptHeaderKey: Equatable {
        let threadID: UUID
        let missingMatch: Bool
        let parentThreadID: UUID?
    }

    private struct TranscriptForkSummary: Equatable {
        let id: UUID
        let title: String
        let originMessageID: String?
        let canOpen: Bool
    }

    private struct TranscriptSubagentSummary: Equatable {
        let id: UUID
        let title: String
        let parentMessageID: String?
        let isWorking: Bool
        let status: String?
    }

    private struct TranscriptRowKey: Equatable {
        let threadID: UUID
        let threadArchived: Bool
        let isStreamingReply: Bool
        let runningPrompt: Int
        let selection: ThreadFindSession.Selection?
        let expandedProgress: Set<String>
        let agentProvider: Bool
        let forkOriginMessageID: String?
        let forkOriginCanOpen: Bool
        let forks: [TranscriptForkSummary]
        let delegatedTaskIDs: [UUID]
        let delegatedTaskStates: [String]
        let nativeSubagents: [TranscriptSubagentSummary]
        let notices: [ThreadNotice]
    }

    private struct TranscriptFooterKey: Equatable {
        let threadID: UUID
        let messageCount: Int
        let threadArchived: Bool
        let importedPiSessionID: String?
        let isStreamingReply: Bool
        let isRunning: Bool
        let composerOverlayHeight: CGFloat
        let secretRequestID: UUID?
        let secretSubmitting: Bool
        let secretError: String?
        let pendingToolApprovalID: String?
        let pendingQuestionID: UUID?
        let canSkipCompaction: Bool
        let workingSince: Date?
        let awaitedSubagents: Int
        let backgroundTaskCount: Int
        let unanchoredTaskCount: Int
        let unanchoredNativeCount: Int
        let unanchoredNoticeCount: Int
        let missingForkOrigin: Bool
        let worktreeLaunch: WorktreeLaunchStatus?
    }

    private func transcript(_ selection: ThreadFindSession.Selection?, project: Project, thread: Conversation,
                            layout: WorkspaceLayout) -> some View {
        let messages = model.messages
        let target = selection.flatMap { match in messages.contains { $0.id == match.messageID } ? match : nil }
        let forks = Dictionary(grouping: project.conversations.filter { $0.forkOrigin?.threadID == thread.id }) {
            $0.forkOrigin?.messageID
        }
        let tasks = model.delegatedTasks(for: thread.id)
        let nativeSubagents = model.providerSubagents(of: thread.id)
        let notices = model.threadNotices[thread.id] ?? []
        let tasksByMessage = tasks.isEmpty ? [:] : Dictionary(grouping: tasks, by: \.parentMessageID)
        let nativesByMessage = nativeSubagents.isEmpty ? [:] : Dictionary(grouping: nativeSubagents) {
            $0.providerSubagent?.parentMessageID
        }
        let noticesByMessage = notices.isEmpty ? [:] : Dictionary(grouping: notices, by: \.afterMessageID)
        let messageIDs = (tasks.isEmpty && nativeSubagents.isEmpty && notices.isEmpty) ? Set<String>() : Set(messages.map(\.id))
        // A subagent still has its own thread after a rewind, even when the turn that started it was removed.
        func showsUnanchoredSubagent(_ anchor: String?) -> Bool {
            guard let anchor else { return true }
            return thread.lastRewindID == nil && !messageIDs.contains(anchor)
        }
        let unanchoredTasks = tasks.filter { showsUnanchoredSubagent($0.parentMessageID) }
        let unanchoredNatives = nativeSubagents.filter { showsUnanchoredSubagent($0.providerSubagent?.parentMessageID) }
        let unanchoredNotices = notices.isEmpty ? [] : notices.filter { notice in
            !(notice.afterMessageID.map(messageIDs.contains) ?? false)
        }
        let agentProvider = model.effectiveModel.provider.isAgent
        let runningPrompt: Int = model.phase.isRunning ? (messages.lastIndex { $0.role == .user } ?? -1) : -1
        let parent = model.subagentParent(of: thread.id)
        let missingMatch = selection != nil && target == nil && model.phase != .connecting
        let missingForkOrigin = thread.forkOrigin.map { origin in
            model.phase == .closed && !messages.contains { $0.id == origin.messageID }
        } ?? false
        // The first message stands in the transcript until the agent's history records it.
        let launch = worktreeLaunchStatus(thread, in: project).flatMap { launch in
            messages.contains {
                $0.role == .user && ($0.text == launch.prompt || (launch.launchID != nil && $0.submissionID == launch.launchID))
            } ? nil : launch
        }

        let headerKey = TranscriptHeaderKey(threadID: thread.id, missingMatch: missingMatch, parentThreadID: parent?.threadID)
        let forkSummaries = project.conversations.compactMap { child -> TranscriptForkSummary? in
            guard child.forkOrigin?.threadID == thread.id else { return nil }
            return TranscriptForkSummary(id: child.id, title: child.title, originMessageID: child.forkOrigin?.messageID,
                                         canOpen: model.canOpenForkLink(child.id))
        }
        let subagentSummaries = nativeSubagents.map {
            TranscriptSubagentSummary(id: $0.id, title: $0.title, parentMessageID: $0.providerSubagent?.parentMessageID,
                                      isWorking: $0.providerSubagent?.isWorking == true,
                                      status: $0.providerSubagent?.status?.rawValue)
        }
        let rowKey = TranscriptRowKey(
            threadID: thread.id, threadArchived: thread.archived, isStreamingReply: model.isStreamingReply,
            runningPrompt: runningPrompt, selection: target, expandedProgress: expandedProgress,
            agentProvider: agentProvider, forkOriginMessageID: thread.forkOrigin?.messageID,
            forkOriginCanOpen: thread.forkOrigin.map { model.canOpenForkLink($0.threadID) } ?? false,
            forks: forkSummaries,
            delegatedTaskIDs: tasks.map(\.id),
            delegatedTaskStates: tasks.map { $0.status.rawValue },
            nativeSubagents: subagentSummaries,
            notices: notices
        )
        let secretQuestion = model.pendingAgentQuestion?.request.secret != nil ? model.pendingAgentQuestion : nil
        let footerKey = TranscriptFooterKey(
            threadID: thread.id, messageCount: messages.count, threadArchived: thread.archived, importedPiSessionID: thread.importedPiSessionID,
            isStreamingReply: model.isStreamingReply, isRunning: model.phase.isRunning, composerOverlayHeight: composerOverlayHeight,
            secretRequestID: secretQuestion?.request.scope.requestID,
            secretSubmitting: secretQuestion?.submitting ?? false,
            secretError: secretQuestion?.error,
            pendingToolApprovalID: model.pendingToolApproval?.requestID,
            pendingQuestionID: model.pendingAgentQuestion?.request.scope.requestID,
            canSkipCompaction: model.canSkipCompaction,
            workingSince: model.workingSince(thread.id),
            awaitedSubagents: model.subagentsAwaited(in: thread.id),
            backgroundTaskCount: model.backgroundTasks(of: thread.id).count,
            unanchoredTaskCount: unanchoredTasks.count,
            unanchoredNativeCount: unanchoredNatives.count,
            unanchoredNoticeCount: unanchoredNotices.count,
            missingForkOrigin: missingForkOrigin,
            worktreeLaunch: launch
        )

        return TranscriptScrollView(
            threadID: thread.id,
            messages: messages,
            messagesRevision: model.messagesRevision,
            headerKey: headerKey,
            rowKey: rowKey,
            footerKey: footerKey,
            laneWidth: layout.composerWidth,
            laneLeading: layout.composerLeading,
            horizontalPadding: 0,
            bottomInset: composerOverlayHeight,
            selection: transcriptSelection,
            pasteboard: workspacePasteboard,
            stream: model.stream,
            expandedProgress: expandedProgress,
            foundSelection: target,
            tracksDocumentEnd: selection == nil && imagePreview == nil,
            submissions: model.composerDidSubmit,
            heightCache: transcriptHeightCache,
            accessibilityID: "transcript",
            isPanel: false,
            header: {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 24)
                    if missingMatch {
                        Text("The matching message is no longer available.")
                            .t3Font(size: 14)
                            .foregroundStyle(palette.mutedForeground)
                            .padding(.bottom, 16)
                    }
                    if let parent {
                        Button {
                            model.selectConversation(parent.threadID, in: parent.projectID)
                        } label: {
                            Label("Open parent thread", systemImage: "arrow.up.left")
                                .t3Font(size: 12)
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 12)
                    }
                }
            },
            rowContent: { index, message in
                let isMatch: Bool = message.id == target?.messageID
                let endsTurn: Bool = index == messages.count - 1 ? !model.isStreamingReply
                    : messages[index + 1].role == .user
                let source: TranscriptRowInputs.ForkLink? = thread.forkOrigin.flatMap { origin in
                    origin.messageID == message.id
                        ? TranscriptRowInputs.ForkLink(threadID: origin.threadID, title: "",
                                                       canOpen: model.canOpenForkLink(origin.threadID))
                        : nil
                }
                let compacting: Bool = index == runningPrompt
                let forkLinks: [TranscriptRowInputs.ForkLink] = (forks[message.id] ?? []).map {
                    .init(threadID: $0.id, title: $0.title, canOpen: model.canOpenForkLink($0.id))
                }
                let rowSelection: ThreadFindSession.Selection? = isMatch ? target : nil
                let handoffs: [TranscriptHandoffRow.Content] = (message.handoffs ?? []).map {
                    TranscriptHandoffRow.Content($0, providerName: model.providerTitle, modelName: model.modelName)
                }
                let inputs = TranscriptRowInputs(
                    message: message, index: index, endsTurn: endsTurn, selection: rowSelection,
                    progressExpanded: expandedProgress.contains(message.id),
                    threadID: thread.id, threadArchived: thread.archived, source: source,
                    forks: forkLinks, agentProvider: agentProvider, handoffs: handoffs,
                    colorScheme: colorScheme, themes: t3Themes, typography: typography)
                    .compacting(compacting)
                VStack(alignment: .leading, spacing: 0) {
                    // Reads only `row`: a row whose inputs did not change is not built again.
                    TranscriptMessageRow(inputs: inputs) { row in
                        transcriptRowContent(row)
                    }
                    .equatable()
                    let delegated = tasksByMessage[message.id] ?? []
                    let natives = nativesByMessage[message.id] ?? []
                    if !delegated.isEmpty || !natives.isEmpty {
                        SubagentTimelineView(items: subagentTimelineItems(delegated: delegated, natives: natives,
                                                                          project: project, thread: thread))
                    }
                    ForEach(noticesByMessage[message.id] ?? []) { notice in
                        noticeRow(notice.notice)
                    }
                }
            },
            footer: {
                VStack(alignment: .leading, spacing: 0) {
                    if !unanchoredTasks.isEmpty || !unanchoredNatives.isEmpty {
                        SubagentTimelineView(items: subagentTimelineItems(delegated: unanchoredTasks, natives: unanchoredNatives,
                                                                          project: project, thread: thread))
                    }
                    ForEach(unanchoredNotices) { notice in
                        noticeRow(notice.notice)
                    }
                    if let origin = thread.forkOrigin, missingForkOrigin {
                        forkHistoryLink("Open source conversation", threadID: origin.threadID, source: true,
                                        canOpen: model.canOpenForkLink(origin.threadID))
                    }
                    if let launch {
                        worktreeLaunchPrompt(launch)
                        if !model.phase.isRunning {
                            WorktreeLaunchStatusView(
                                status: launch,
                                retry: { model.retryWorktree(threadID: thread.id, launchID: launch.launchID) },
                                workLocally: { model.interruptWorktree(.workLocally, threadID: thread.id, launchID: launch.launchID) },
                                cancel: { model.interruptWorktree(.cancel, threadID: thread.id, launchID: launch.launchID) },
                                dismiss: model.dismissUnconfirmedWorktreePrompt
                            )
                        }
                    }
                    if model.isStreamingReply {
                        TranscriptStreamReader(stream: model.stream) { stream in
                            messageRow(stream.partial, role: .assistant)
                                .environment(\.transcriptSelectionRow, .init(owner: transcriptSelection, index: messages.count))
                                .accessibilityIdentifier("streaming-reply")
                                .padding(.bottom, 8)
                        }
                    }
                    // T3 Code shows a secret card in the timeline; the composer stays below it.
                    if let question = model.pendingAgentQuestion, let secret = question.request.secret {
                        SecretRequestCard(request: secret, submitting: question.submitting, error: question.error,
                                          save: { model.saveSecret($0, for: question.request.scope) },
                                          decline: { model.respond(to: question.request.scope, with: .decline) })
                            .id(question.request.scope.requestID)
                            .padding(.bottom, 12)
                    }
                    if model.phase.isRunning {
                        workingRow
                    }
                    if !thread.archived && thread.importedPiSessionID == nil {
                        // QueuedRunsControl: queued follow-ups wait at the end of the timeline.
                        QueuedMessagesView(model: model, threadID: thread.id, focusComposer: { focusedComposer = thread.id },
                                           previewFocus: $focusedAttachmentOpener, openPreview: openImagePreview,
                                           openFilePreview: openFilePreview)
                            .id(thread.id)
                    }
                    Color.clear.frame(height: max(1, composerOverlayHeight + 16))
                }
            }
        )
        .overlay(alignment: .top) {
            LinearGradient(colors: [canvas, canvas.opacity(0)], startPoint: .top, endPoint: .bottom)
                .frame(height: 24)
                .allowsHitTesting(false)
        }
        .environment(\.chatVisualizationDirectory, WorkspaceFilesLocation(thread: thread, project: project)?.directory)
        .environment(\.chatWidgetDirectory, model.historyDirectory(project: project.id, thread: thread.id))
        .environment(\.runChatCommand, chatCommandRunner)
        .accessibilityIdentifier("transcript")
        // Not set while the body runs: the fork buttons sit in the rows' own hosting cells, and a change there while
        // this graph updates makes AttributeGraph abort (forking set `forkRequest` and crashed the app).
        .onChange(of: model.canForkResponses, initial: true) { _, enabled in
            transcriptActionAvailability.setEnabled(enabled)
        }
        .onChange(of: model.canEditSentMessages, initial: true) { _, enabled in
            transcriptActionAvailability.setRewindEnabled(enabled)
        }
        .onChange(of: model.sentMessageRewindBlockedByDraft, initial: true) { _, blocked in
            transcriptActionAvailability.setRewindBlockedByDraft(blocked)
        }
        .onChange(of: model.messagesRevision, initial: true) { _, revision in
            transcriptActionAvailability.setRewindableMessages(model.editableSentMessageIDs)
            if let sentMessageRewind, sentMessageRewind.messagesRevision != revision {
                self.sentMessageRewind = nil
            }
        }
    }

    /// The open thread's first message while its worktree or local thread is set up.
    private func worktreeLaunchStatus(_ thread: Conversation, in project: Project) -> WorktreeLaunchStatus? {
        guard let launch = thread.worktreeLaunch else { return nil }
        return WorktreeLaunchStatus(
            launch: launch, location: thread.workingLocation, projectPath: project.path,
            checkedOutBranch: branchDisplay?.branch, attachments: thread.composerAttachments ?? [],
            context: .init(preparing: model.preparingWorktree, ready: model.phase == .ready, archived: thread.archived,
                           canRetry: model.canRetryWorktree, canWorkLocally: model.canWorkLocally,
                           canCancel: model.canInterruptWorktree)
        )
    }

    /// The first message in the bubble it keeps once the agent records it, dimmed until it goes out, and marked when
    /// setup stopped before it could.
    private func worktreeLaunchPrompt(_ launch: WorktreeLaunchStatus) -> some View {
        let running = model.phase.isRunning
        return messageRow(launch.prompt, role: .user, attachments: launch.attachments)
            .opacity(launch.sent || running ? 1 : 0.6)
            .overlay(alignment: .bottomTrailing) {
                // In the row the copy button shows in on hover, left of it.
                if launch.unsent && !running {
                    HStack(spacing: 4) {
                        LucideIcon(.circleAlert, size: 12)
                        Text("Not sent")
                    }
                    .t3Font(size: 12)
                    .foregroundStyle(launch.kind == .failed ? palette.destructiveForeground : palette.mutedForeground)
                    .frame(height: 24)
                    .padding(.trailing, 40)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("worktree-launch-unsent")
                }
            }
            .padding(.bottom, 16)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("worktree-launch-prompt")
    }

    private func transcriptFind(_ find: ThreadFindSession) -> some View {
        let noMatches = if case .matches(let matches, _) = find.status { matches.isEmpty } else { false }
        return HStack(spacing: 4) {
            TextField("Find in thread", text: Binding(get: { model.activeThreadFind?.query ?? "" }, set: { text in
                if model.activeThreadFind?.thread == find.thread { model.threadFind?.editQuery(String(text.prefix(200))) }
            }))
            .textFieldStyle(.plain)
            .t3Font(size: 14)
            .focused($findFocused)
            .accessibilityIdentifier("thread-find-query")
            if let label = find.status.label {
                Text(label)
                    .t3Font(size: 12)
                    .monospacedDigit()
                    .foregroundStyle(noMatches ? palette.destructiveForeground : palette.mutedForeground)
                    .frame(minWidth: 40, alignment: .trailing)
                    .fixedSize()
                    .accessibilityIdentifier("thread-find-match-count")
            }
            if find.status == .failed {
                Button("Retry") { model.threadFind?.refresh() }
                    .buttonStyle(T3TextLinkStyle(color: palette.mutedForeground))
                    .t3Font(size: 12)
                    .accessibilityIdentifier("thread-find-retry")
            }
            findBarButton("chevron.up", label: "Previous match", id: "thread-find-previous") {
                model.threadFind?.step(backward: true)
            }
            .disabled(!find.canStep)
            findBarButton("chevron.down", label: "Next match", id: "thread-find-next") {
                model.threadFind?.step(backward: false)
            }
            .disabled(!find.canStep)
            findBarButton("xmark", label: "Close find", id: "thread-find-close", action: closeFind)
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 36)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .background(palette.dropdownGlass, in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(palette.dropdownBorder).allowsHitTesting(false) }
        .task(id: find.focusRequest) {
            await Task.yield()
            guard !Task.isCancelled, model.activeThreadFind?.focusRequest == find.focusRequest,
                  !model.showingSettings, !model.showingCommandPalette else { return }
            findFocused = true
        }
    }

    private func findBarButton(_ symbol: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).t3Font(size: 12, weight: .medium)
        }
        .buttonStyle(T3RoundGhostButtonStyle())
        .accessibilityLabel(Text(localized: label))
        .accessibilityIdentifier(id)
    }

    /// TimelineSystemDivider: a centered pill on a hairline that opens the fork or its source.
    private func forkHistoryLink(_ help: LocalizedStringKey, threadID: UUID, source: Bool, canOpen: Bool) -> some View {
        HStack(spacing: 8) {
            Rectangle().fill(palette.border.opacity(0.7)).frame(height: 1)
            Button { model.openForkLink(threadID) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch").t3Font(size: 11)
                    Text(source ? "Forked from conversation" : "Conversation fork")
                }
                .t3Font(size: 11, weight: .medium)
                .foregroundStyle(palette.mutedForeground)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .overlay { Capsule().strokeBorder(palette.border.opacity(0.7)) }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityIdentifier(source ? "open-source-conversation" : "open-fork-\(threadID)")
            .disabled(!canOpen)
            .fixedSize()
            Rectangle().fill(palette.border.opacity(0.7)).frame(height: 1)
        }
        .padding(.vertical, 8)
    }

    private func previewImages(for owner: ChatAttachment.Owner) -> [ChatImagePreview.ImageItem] {
        guard model.conversation?.id == owner.threadID, !model.showingWelcome else { return [] }
        switch owner {
        case .composer(let target):
            guard target == model.attachmentTarget(for: target.threadID) else { return [] }
            return model.composerAttachments.compactMap(ChatImagePreview.ImageItem.init)
        case .queued(_, let message):
            let attachments = model.queuedMessages.first { $0.id == message }?.attachments ?? []
            return attachments.compactMap(ChatImagePreview.ImageItem.init)
        case .sent(_, let message):
            let attachments = model.messages.first { $0.id == message }?.attachments ?? []
            return attachments.compactMap(ChatImagePreview.ImageItem.init)
        }
    }

    private func openImagePreview(_ opener: ChatAttachment.Opener) {
        let selection = ChatImagePreview(opener)
        guard selection.index(in: previewImages(for: opener.owner)) != nil else { return }
        previewOpenerFocusVisible = FocusVisibility.shared.fromKeyboard
        imagePreview = selection
    }

    private func navigateImagePreview(_ direction: Int) {
        guard let selection = imagePreview else { return }
        let images = previewImages(for: selection.opener.owner)
        guard images.count > 1, let index = selection.index(in: images) else { return }
        let next = (index + direction + images.count) % images.count
        imagePreview?.selectedID = images[next].id
    }

    private func closeImagePreview() {
        guard let selection = imagePreview else { return }
        imagePreview = nil
        Task { @MainActor in
            guard imagePreview == nil, previewImages(for: selection.opener.owner).contains(where: {
                $0.id == selection.opener.attachmentID
            }) else { return }
            FocusVisibility.shared.fromKeyboard = previewOpenerFocusVisible
            focusedAttachmentOpener = selection.opener
        }
    }

    private func filePreviewContent(for opener: ChatAttachment.Opener) -> FilePreviewContent? {
        guard model.conversation?.id == opener.owner.threadID, !model.showingWelcome else { return nil }
        let attachment: ComposerAttachment?
        switch opener.owner {
        case .composer(let target):
            guard model.attachmentTarget(for: target.threadID) == target else { return nil }
            attachment = model.composerAttachments.first { $0.id == opener.attachmentID }
        case .queued(_, let messageID):
            attachment = model.queuedMessages.first { $0.id == messageID }?
                .attachments?.first { $0.id == opener.attachmentID }
        case .sent(let threadID, let messageID):
            return model.sentTextFile(threadID: threadID, messageID: messageID, attachmentID: opener.attachmentID)
                .map { FilePreviewContent(name: $0.name) }
        }
        guard let attachment, let payload = attachment.payload, payload.mimeType == "text/plain" else { return nil }
        return FilePreviewContent(name: attachment.name, payload: payload)
    }

    private func openFilePreview(_ opener: ChatAttachment.Opener) {
        guard filePreviewContent(for: opener) != nil else { return }
        previewOpenerFocusVisible = FocusVisibility.shared.fromKeyboard
        filePreview = opener
    }

    private func closeFilePreview() {
        guard let opener = filePreview else { return }
        let revision = model.threadSelectionRevision
        filePreview = nil
        Task { @MainActor in
            guard filePreview == nil, revision == model.threadSelectionRevision,
                  filePreviewContent(for: opener) != nil else { return }
            FocusVisibility.shared.fromKeyboard = previewOpenerFocusVisible
            focusedAttachmentOpener = opener
        }
    }

    private func filePreviewDialog(_ opener: ChatAttachment.Opener, content: FilePreviewContent) -> some View {
        let revision = model.threadSelectionRevision
        let origin: String
        var remove: (() -> Void)?
        var load: (() async -> ComposerAttachment.Payload?)?
        switch opener.owner {
        case .composer(let target):
            origin = target.queueEditID == nil ? String(localized: "Draft") : String(localized: "Queue Edit")
            if model.canEditAttachments {
                remove = {
                    guard filePreview == opener, revision == model.threadSelectionRevision,
                          filePreviewContent(for: opener) == content else { return }
                    model.removeAttachment(opener.attachmentID, in: target)
                    guard filePreviewContent(for: opener) == nil else { return }
                    filePreview = nil
                    Task { @MainActor in
                        guard revision == model.threadSelectionRevision, model.conversation?.id == target.threadID,
                              model.attachmentTarget(for: target.threadID) == target else { return }
                        focusedComposer = target.threadID
                    }
                }
            }
        case .queued:
            origin = String(localized: "Queued")
        case .sent(let threadID, let messageID):
            origin = String(localized: "Sent")
            load = { await model.readSentFile(threadID: threadID, messageID: messageID, attachmentID: opener.attachmentID) }
        }
        return ChatFilePreview(name: content.name, origin: origin, localText: content.payload?.text, load: load,
                               remove: remove, save: { saveFile(opener, fromPreview: true) }, close: closeFilePreview,
                               pasteboard: workspacePasteboard)
    }

    private func sentFileCard(_ file: SentAttachment, owner: ChatAttachment.Owner) -> some View {
        let opener = ChatAttachment.Opener(owner: owner, attachmentID: file.id)
        let label = Label(file.name, systemImage: "doc.text").lineLimit(1).truncationMode(.middle)
        return HStack {
            if file.hasText == true {
                ChatAttachmentPreviewButton(opener: opener, name: file.name, identifier: "sent-attachment-\(file.id)",
                                            focus: $focusedAttachmentOpener, open: openFilePreview) { label }
                Button { saveFile(opener, fromPreview: false) } label: {
                    Image(systemName: "arrow.down.to.line")
                }
                .focusable()
                .focused($focusedFileDownload, equals: opener)
                .focusVisibleRing()
                .help("Download \(file.name)")
                .accessibilityLabel("Download \(file.name)")
                .accessibilityIdentifier("download-sent-attachment-\(file.id)")
            } else {
                label.accessibilityIdentifier("sent-attachment-\(file.id)")
                Text("Attachment unavailable").foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
        .t3Font(.callout)
    }

    private func saveFile(_ opener: ChatAttachment.Opener, fromPreview: Bool) {
        guard fileSaveRequest == nil, let content = filePreviewContent(for: opener),
              !fromPreview || filePreview == opener else { return }
        if !fromPreview { focusedFileDownload = opener }
        fileSaveRequest = .init(opener: opener, content: content, fromPreview: fromPreview,
                                threadRevision: model.threadSelectionRevision)
    }

    private var fileSavePanelRequest: ChatFileSavePanel.Request? {
        guard let request = fileSaveRequest else { return nil }
        func isCurrent() -> Bool {
            fileSaveRequest?.id == request.id && request.threadRevision == model.threadSelectionRevision &&
                filePreviewContent(for: request.opener) == request.content &&
                (!request.fromPreview || filePreview == request.opener)
        }
        guard isCurrent() else { return nil }
        return ChatFileSavePanel.Request(id: request.id, name: request.content.name, load: {
            if case .sent(let threadID, let messageID) = request.opener.owner {
                return await model.readSentFile(threadID: threadID, messageID: messageID,
                                                attachmentID: request.opener.attachmentID)
            }
            return request.content.payload
        }, isCurrent: isCurrent, finish: { error in
            fileSaveRequest = nil
            if !request.fromPreview { focusedFileDownload = request.opener }
            if let error {
                model.toasts.add(.error, title: String(localized: "Could not download \(request.content.name)"),
                                 description: error)
            }
        })
    }

    struct MessageMeta {
        let message: ChatMessage
        let threadArchived: Bool
        let agentProvider: Bool
    }

    private func workingLabel(activity: String) -> String {
        if model.pendingToolApproval != nil { return String(localized: "Waiting for approval…") }
        if model.pendingAgentQuestion != nil { return String(localized: "Waiting for answers…") }
        if model.canSkipCompaction { return String(localized: "Compacting conversation…") }
        if !activity.isEmpty { return String(localized: "Running \(activity)…") }
        let provider = model.effectiveModel.provider
        return provider.isAgent ? String(localized: "\(provider.label) is responding…") : String(localized: "Pi is responding…")
    }

    /// WorkingTimelineRow: "Working for 12s" (or "Compacting for …") over a hairline, without a spinner.
    private var workingRow: some View {
        let since = model.conversation.flatMap { model.workingSince($0.id) }
        let awaited = model.conversation.map { model.subagentsAwaited(in: $0.id) } ?? 0
        let background = model.conversation.map { model.backgroundTasks(of: $0.id) } ?? []
        return TranscriptStreamReader(stream: model.stream) { stream in
            // Read here, in the reader's body, so a new activity updates the row.
            let activity = stream.activity
            // While background shells run, the row also offers their Details and Stop, so a long-running command
            // can be inspected and ended without ending the turn itself.
            let showsBackgroundActions = !background.isEmpty && model.pendingToolApproval == nil &&
                model.pendingAgentQuestion == nil
            // The row's size is fixed and its text lies over it: the time changes every second and the activity with
            // every tool, and text that took part in the row's size would have the transcript laid out again each time.
            Color.clear
                .frame(height: 24)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .trailing) {
                    if showsBackgroundActions, let thread = model.conversation {
                        HStack(spacing: 6) {
                            Button {
                                guard let project = model.project else { return }
                                backgroundWorkDetails = BackgroundWorkDetailsRequest(threadID: thread.id,
                                                                                       projectID: project.id)
                            } label: {
                                Text("Details")
                            }
                            .buttonStyle(T3ChipButtonStyle(height: 20, horizontalPadding: 4,
                                                           foreground: palette.secondaryLabel))
                            .accessibilityIdentifier("transcript-working-background-details")
                            Button {
                                model.stopBackgroundWork(of: thread.id)
                            } label: {
                                if model.isStoppingBackgroundWork(of: thread.id) { Text("Stopping…") } else { Text("Stop") }
                            }
                            .buttonStyle(T3ChipButtonStyle(height: 20, horizontalPadding: 4,
                                                           foreground: palette.secondaryLabel))
                            .disabled(!model.canStopBackgroundWork(of: thread.id))
                            .accessibilityIdentifier("transcript-working-background-stop")
                        }
                        .padding(.trailing, 4)
                    }
                }
                .overlay(alignment: .leading) {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Group {
                                if model.pendingToolApproval != nil || model.pendingAgentQuestion != nil {
                                    Text(workingLabel(activity: activity))
                                } else if let since {
                                    let elapsed = Self.elapsedLabel(context.date.timeIntervalSince(since))
                                    model.canSkipCompaction ? Text("Compacting for \(elapsed)") : Text("Working for \(elapsed)")
                                } else {
                                    model.canSkipCompaction ? Text("Compacting conversation…") : Text("Working...")
                                }
                            }
                            .fixedSize()
                            if model.pendingToolApproval == nil && model.pendingAgentQuestion == nil {
                                // T3 Code says what the turn waits on while its subagents work, and which background
                                // commands run.
                                Group {
                                    if awaited == 1 {
                                        Text("Waiting on a subagent")
                                    } else if awaited > 1 {
                                        Text("Waiting on \(awaited) subagents")
                                    } else if !background.isEmpty {
                                        Text(verbatim: Self.backgroundWorkTitle(subagents: [], tasks: background))
                                            .accessibilityIdentifier("transcript-working-background")
                                    } else if !activity.isEmpty {
                                        Text(verbatim: activity)
                                    }
                                }
                                .foregroundStyle(palette.mutedForeground.opacity(0.7))
                                .lineLimit(1)
                            }
                        }
                        .t3Font(size: 14)
                        .monospacedDigit()
                        .foregroundStyle(palette.mutedForeground)
                        .padding(.leading, 4)
                        .padding(.trailing, showsBackgroundActions ? 104 : 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 8)
                .overlay(alignment: .bottom) { Rectangle().fill(palette.border.opacity(0.6)).frame(height: 1) }
        }
        .accessibilityIdentifier("transcript-working")
    }

    /// formatWorkingTimerNow: 12s, 3m 05s, 1h 02m.
    static func elapsedLabel(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        let minutes = seconds / 60
        if minutes == 0 { return String(localized: "\(seconds)s") }
        let hours = minutes / 60
        if hours == 0 { return String(localized: "\(minutes)m \(String(format: "%02d", seconds % 60))s") }
        return String(localized: "\(hours)h \(String(format: "%02d", minutes % 60))m")
    }

    private func messageRow(_ source: String, role: ChatMessage.Role, attachments: [SentAttachment] = [],
                            attachmentOwner: ChatAttachment.Owner? = nil,
                            selection: ThreadFindSession.Selection? = nil,
                            automationTaskID: UUID? = nil, allowsSentMessageRewind: Bool = false,
                            meta: MessageMeta? = nil) -> some View {
        let text = TranscriptText.displaySource(source, role: role, format: .markdownBlocks)
        let images = role == .user ? attachments.filter { $0.hasImage == true } : []
        let files = attachments.filter { role != .user || $0.hasImage != true }
        let textView = Group {
            if let selection {
                FoundTranscriptText(rendered: TranscriptText.rendered(source, role: role), selection: selection)
                if role == .assistant {
                    ForEach(ChatVisualization.references(in: text), id: \.line) { match in
                        ChatVisualizationPreview(reference: match.reference)
                    }
                    let images = ChatMarkdownBlock.imageReferences(in: text)
                    ForEach(images.indices, id: \.self) { index in
                        ChatMarkdownImagePreview(reference: images[index])
                    }
                }
            } else if role == .assistant {
                ChatMarkdownView(text: text)
            } else {
                let spacing = typography.bodyLineSpacing
                SelectableTranscriptText(TranscriptText.rendered(source, role: role), color: palette.foreground, spacing: spacing)
                    .padding(.vertical, spacing / 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // TimelineUserMessageRow puts sent files above the text, and images outside the bubble.
        let body = VStack(alignment: .leading, spacing: 8) {
            ForEach(files) { attachment in
                if let attachmentOwner, attachment.mimeType == "text/plain" {
                    sentFileCard(attachment, owner: attachmentOwner)
                } else {
                    Label(attachment.name, systemImage: attachment.hasImage == true ? "photo" : "doc.text")
                        .t3Font(.callout)
                        .accessibilityIdentifier("sent-attachment-\(attachment.id)")
                }
            }
            if !text.isEmpty {
                if role == .user && selection == nil {
                    CollapsibleUserText { textView }
                } else {
                    textView
                }
            }
        }
        return Group {
            if role == .user {
                TranscriptHoverRow(alignment: .trailing, spacing: 4) {
                    VStack(alignment: .trailing, spacing: 4) {
                        if !images.isEmpty, let attachmentOwner, case .sent(let threadID, let messageID) = attachmentOwner {
                            UserBubbleWidthLayout {
                                SentImageCollage(images: images) { attachment in
                                    ChatAttachmentPreviewButton(opener: .init(owner: attachmentOwner, attachmentID: attachment.id),
                                                                name: attachment.name, identifier: "sent-attachment-\(attachment.id)",
                                                                focus: $focusedAttachmentOpener, open: openImagePreview) {
                                        SentImageTile {
                                            await model.readSentImage(threadID: threadID, messageID: messageID,
                                                                      attachmentID: attachment.id)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        if !text.isEmpty || !files.isEmpty {
                            UserBubbleWidthLayout {
                                body
                                    .padding(12)
                                    .background(palette.userBubble, in: RoundedRectangle(cornerRadius: 16))
                            }
                        }
                    }
                } actions: {
                    HStack(spacing: 8) {
                        if let automationTaskID {
                            OpenAutomationLink { utilityPage = .scheduledTasks(task: automationTaskID) }
                                .accessibilityIdentifier("open-automation-\(automationTaskID)")
                        }
                        HStack(spacing: 2) {
                            if allowsSentMessageRewind, case let .sent(threadID, messageID) = attachmentOwner {
                                SentMessageRewindButtons(availability: transcriptActionAvailability, messageID: messageID) { resend in
                                    guard sentMessageRewind == nil, model.canEditSentMessages,
                                          let scope = model.draftProjectScope, scope.threadID == threadID else { return }
                                    sentMessageRewind = .init(scope: scope, messageID: messageID,
                                                               messagesRevision: model.messagesRevision, resend: resend)
                                }
                            }
                            CopyMessageButton(pasteboard: workspacePasteboard) { text }
                            if case .sent(_, let messageID) = attachmentOwner, let prompt = PromptLink.ShareablePrompt(text) {
                                CopyMessageButton(pasteboard: workspacePasteboard, title: "Copy prompt link", symbol: "link") {
                                    prompt.url?.absoluteString
                                }
                                .accessibilityIdentifier("copy-prompt-link-\(messageID)")
                            }
                        }
                    }
                    .padding(.trailing, 4)
                    .frame(height: 24)
                }
            } else if let meta {
                TranscriptHoverRow(alignment: .leading, spacing: 6) {
                    body
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } actions: {
                    assistantMeta(meta, text: TranscriptText.displaySource(source, role: role))
                }
            } else {
                body
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// TimelineAssistantRows' footer: the reply's state, then copy and fork.
    private func assistantMeta(_ meta: MessageMeta, text: String) -> some View {
        let message = meta.message
        return HStack(spacing: 8) {
            if let incomplete = message.incompleteReply {
                let agent = meta.agentProvider
                Text(verbatim: incomplete == .interrupted ? "interrupted" : "truncated")
                    .t3Font(size: 10, design: .monospaced)
                    .foregroundStyle(palette.mutedForeground)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .overlay { Capsule().strokeBorder(palette.border.opacity(0.7)) }
                    // Codex, Claude and GitHub Copilot keep their own session; only Pi rebuilds requests from this history.
                    .help(agent ? Text("This reply was interrupted.")
                          : incomplete == .interrupted
                          ? Text("Pi skips this interrupted reply in future model requests.")
                          : Text("This reply reached a token limit. Pi may skip it when continuing."))
            }
            CopyMessageButton(pasteboard: workspacePasteboard) { text }
            if message.canFork == true && !meta.threadArchived {
                ForkResponseButton(availability: transcriptActionAvailability, messageID: message.id) {
                    model.forkResponse(message.id)
                }
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 24)
    }

    /// T3 Code limits the menu to the room above the composer: below the header, with the menu's own margins.
    private var composerMenuMaxHeight: CGFloat {
        guard composerCardTop.isFinite else { return .infinity }
        return max(0, composerCardTop - WorkspaceLayout.headerHeight - 24 - ComposerShoulder.overlap)
    }

    /// The banners attached above the composer card (T3 Code's ComposerBannerStack): the background work still running
    /// after the turn, an extension's status text and the fresh session `/clear` armed.
    @ViewBuilder
    private func composerBanners(_ thread: Conversation) -> some View {
        let subagents = model.backgroundSubagents(of: thread.id)
        let tasks = model.phase.isRunning ? [] : model.backgroundTasks(of: thread.id)
        if !subagents.isEmpty || !tasks.isEmpty {
            ComposerBanner(icon: .glyph(subagents.isEmpty ? .terminal : .bot),
                           title: Self.backgroundWorkTitle(subagents: subagents, tasks: tasks),
                           description: Self.backgroundWorkDescription(subagents: subagents, tasks: tasks,
                                                                       progress: model.providerSubagentProgress),
                           actions: AnyView(backgroundWorkActions(thread, subagents: subagents, tasks: tasks)))
                .padding(.horizontal, ComposerShoulder.inset)
                .accessibilityIdentifier("composer-background-work")
        }
        if !model.extensionStatuses.isEmpty {
            ComposerBanner(icon: .text("▸"),
                           title: "Pi · " + model.extensionStatuses.map(\.text).joined(separator: " · "))
                .padding(.horizontal, ComposerShoulder.inset)
                .accessibilityIdentifier("composer-extension-status")
        }
        if model.freshSessionArmed && model.pendingToolApproval == nil {
            ComposerBanner(icon: .glyph(.eraser), title: String(localized: "Your next message starts a fresh session"),
                           description: String(localized: "The agent won't see earlier messages in this thread."),
                           dismissLabel: String(localized: "Keep the current session"),
                           dismiss: { model.disarmFreshSession() })
                .padding(.horizontal, ComposerShoulder.inset)
                .accessibilityIdentifier("composer-fresh-session")
        }
    }

    /// The background work banner's actions, as T3 Code's: how long its one item has run, Details, and Stop.
    /// While a turn runs the working row offers the same Details and Stop instead of this banner.
    @ViewBuilder
    private func backgroundWorkActions(_ thread: Conversation, subagents: [Conversation],
                                       tasks: [AgentBackgroundTask]) -> some View {
        let start = subagents.count + tasks.count == 1
            ? subagents.first?.providerSubagent?.startedAt ?? tasks.first?.startedAt : nil
        if let start {
            TimelineView(.periodic(from: start, by: 1)) { context in
                Text(verbatim: Self.elapsedLabel(max(1, context.date.timeIntervalSince(start))))
                    .monospacedDigit()
            }
            .accessibilityIdentifier("background-work-elapsed")
        }
        Button {
            guard let project = model.project else { return }
            backgroundWorkDetails = BackgroundWorkDetailsRequest(threadID: thread.id, projectID: project.id)
        } label: {
            Text("Details")
        }
        .buttonStyle(T3ChipButtonStyle(height: 20, horizontalPadding: 4, foreground: palette.secondaryLabel))
        .accessibilityIdentifier("background-work-details-button")
        Button {
            model.stopBackgroundWork(of: thread.id)
        } label: {
            if model.isStoppingBackgroundWork(of: thread.id) { Text("Stopping…") } else { Text("Stop") }
        }
        .buttonStyle(T3ChipButtonStyle(height: 20, horizontalPadding: 4, foreground: palette.secondaryLabel))
        .disabled(!model.canStopBackgroundWork(of: thread.id))
        .accessibilityIdentifier("background-work-stop")
    }

    /// T3 Code's background work banner description: what its one subagent is doing, else the latest of several
    /// subagents' progress after its name, else every item's name.
    static func backgroundWorkDescription(subagents: [Conversation], tasks: [AgentBackgroundTask],
                                          progress: (Conversation) -> String?) -> String? {
        func activity(_ subagent: Conversation) -> String? {
            let line = progress(subagent)?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return line?.isEmpty == false ? line : nil
        }
        if subagents.count + tasks.count == 1 { return subagents.first.flatMap(activity) }
        if let latest = subagents.last(where: { activity($0) != nil }), let line = activity(latest) {
            return "\(BackgroundWorkDetailsCard.subagentTitle(latest)): \(line)"
        }
        let names = subagents.map(BackgroundWorkDetailsCard.subagentTitle) + tasks.map { task in
            let label = task.label.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            return label.isEmpty ? BackgroundWorkDetailsCard.taskTitle(task) : label
        }
        return names.joined(separator: ", ")
    }

    /// T3 Code's background work title (backgroundWorkSummary): "Running · {label}" for one command or monitor and
    /// "Running {groups}" for more, such as "Running 2 commands and 1 monitor". A subagent is waited on, so with one
    /// the title reads "Waiting · {label}" or "Waiting on {groups}".
    static func backgroundWorkTitle(subagents: [Conversation], tasks: [AgentBackgroundTask]) -> String {
        let commands = tasks.filter { $0.kind == .command }
        let monitors = tasks.filter { $0.kind == .monitor }
        let waiting = !subagents.isEmpty
        if subagents.count + tasks.count == 1 {
            if let only = subagents.first {
                let label = ThreadLineage.subagentTitle(only.displayTitle).trimmingCharacters(in: .whitespaces)
                return label.isEmpty ? String(localized: "Waiting on a subagent") : String(localized: "Waiting · \(label)")
            }
            guard let only = tasks.first else { return "" }
            let label = only.label.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            if !label.isEmpty { return String(localized: "Running · \(label)") }
            return only.kind == .monitor ? String(localized: "Running a monitor") : String(localized: "Running a command")
        }
        var groups: [String] = []
        if !subagents.isEmpty {
            groups.append(subagents.count == 1 ? String(localized: "1 subagent") : String(localized: "\(subagents.count) subagents"))
        }
        if !commands.isEmpty {
            groups.append(commands.count == 1 ? String(localized: "1 command") : String(localized: "\(commands.count) commands"))
        }
        if !monitors.isEmpty {
            groups.append(monitors.count == 1 ? String(localized: "1 monitor") : String(localized: "\(monitors.count) monitors"))
        }
        guard let last = groups.last else { return "" }
        let listed = groups.count == 1 ? last
            : String(localized: "\(groups.dropLast().joined(separator: ", ")) and \(last)")
        return waiting ? String(localized: "Waiting on \(listed)") : String(localized: "Running \(listed)")
    }

    /// A line Pi added to the turn, as T3 Code's work log shows a system notice.
    /// A transcript message's row from its inputs alone: the message, or the compaction a `/compact` message stands for,
    /// then the handoff its turn started with, the compactions its turn finished, and the links to the fork's source
    /// and the forks made from it.
    @ViewBuilder
    private func transcriptRowContent(_ row: TranscriptRowInputs) -> some View {
        let message = row.message
        let isMatch = row.selection != nil
        VStack(alignment: .leading, spacing: 0) {
            if let widget = message.widget {
                // A widget the agent showed with show_widget, as Claude Desktop shows it in the conversation.
                ChatWidgetPreview(widget: widget)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("transcript-message-\(message.id)")
            } else if !TranscriptCompactionRow.replacesMessage(message) {
                // T3 Code shows a `/compact` message as its compaction, and a turn's compactions
                // after its message.
                messageRow(message.text, role: message.role, attachments: message.attachments ?? [],
                           attachmentOwner: .sent(thread: row.threadID, message: message.id),
                           selection: row.selection,
                           automationTaskID: message.role == .user ? message.automationTaskID : nil,
                           allowsSentMessageRewind: !row.threadArchived,
                           meta: message.role == .assistant && row.endsTurn
                               ? .init(message: message, threadArchived: row.threadArchived,
                                       agentProvider: row.agentProvider)
                               : nil)
                    .environment(\.transcriptSelectionRow, .init(owner: transcriptSelection, index: row.index))
                    .modifier(TranscriptProgressDisclosure(id: message.isProgress == true && !isMatch ? message.id : nil,
                                                           expanded: $expandedProgress))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("transcript-message-\(message.id)")
                    .accessibilityAddTraits(isMatch ? .isSelected : [])
            }
            // T3 Code's handoff turn item sits at the start of the turn, ahead of what the turn did.
            ForEach(Array(row.handoffs.enumerated()), id: \.offset) { offset, handoff in
                TranscriptHandoffRow(content: handoff)
                    .padding(.top, offset == 0 && !TranscriptCompactionRow.replacesMessage(message) ? 8 : 0)
                    .accessibilityIdentifier("transcript-handoff-\(message.id)-\(offset)")
            }
            let compactions = TranscriptCompactionRow.lines(for: message, active: row.compacting)
            ForEach(Array(compactions.enumerated()), id: \.offset) { offset, line in
                TranscriptCompactionRow(text: line)
                    .padding(.top, offset == 0 && row.handoffs.isEmpty && !TranscriptCompactionRow.replacesMessage(message)
                             ? 8 : 0)
                    .accessibilityIdentifier("transcript-compaction-\(message.id)-\(offset)")
            }
            if let source = row.source {
                forkHistoryLink("Open source conversation", threadID: source.threadID, source: true,
                                canOpen: source.canOpen)
                    .padding(.bottom, 8)
            }
            ForEach(row.forks, id: \.threadID) { child in
                forkHistoryLink("Open fork", threadID: child.threadID, source: false, canOpen: child.canOpen)
                    .help(child.title)
                    .padding(.bottom, 8)
            }
        }
        .padding(.bottom, message.role == .user || row.endsTurn ? 16 : 8)
    }

    private func noticeRow(_ notice: PiNotice) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Group {
                switch (notice.code, notice.level) {
                case (.secretSaved, _): LucideIcon(.check, size: 14).foregroundStyle(palette.mutedForeground)
                case (.secretDeclined, _), (.secretEnded, _):
                    LucideIcon(.minus, size: 14).foregroundStyle(palette.mutedForeground)
                case (_, .info): LucideIcon(.info, size: 14).foregroundStyle(palette.mutedForeground)
                case (_, .warning): LucideIcon(.triangleAlert, size: 14).foregroundStyle(palette.warning)
                case (_, .error): LucideIcon(.circleAlert, size: 14).foregroundStyle(palette.destructive)
                }
            }
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
            .accessibilityHidden(true)
            // A row of the lazy stack: SelectableTranscriptText says why this is not a selectable `Text`. A text
            // view reports no baseline, so the first line's is given here for the icon to sit on.
            SelectableTranscriptText(AttributedString(notice.message), color: palette.mutedForeground, size: 13)
                .fixedSize(horizontal: false, vertical: true)
                .alignmentGuide(.firstTextBaseline) { _ in typography.interfaceNSFont(size: 13).ascender }
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: notice.message))
        .accessibilityIdentifier("transcript-notice")
    }

    @ViewBuilder
    private func composerError(for threadID: UUID) -> some View {
        if let notice = model.errorNotice, notice.threadID == threadID {
            let canReconnect = model.phase == .closed && !model.canRetryWorktree
            if !notice.isDismissed || canReconnect {
                HStack {
                    if !notice.isDismissed {
                        Text(notice.message).foregroundStyle(.red)
                            .accessibilityIdentifier("composer-error")
                    }
                    Spacer()
                    if canReconnect {
                        Button("Reconnect", action: model.connect)
                            .accessibilityIdentifier("reconnect-thread")
                    }
                    if !notice.isDismissed {
                        Button("Dismiss error", systemImage: "xmark") { model.dismissError(notice) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Dismiss error")
                            .accessibilityLabel("Dismiss error")
                            .accessibilityIdentifier("dismiss-composer-error")
                    }
                }
                .t3Font(.callout)
            }
        }
    }

    /// The context strip under the composer belongs to a new thread, as in T3 Code; a started thread keeps only
    /// the composer. While the first message waits on its worktree the composer stays, locked, and its Stop cancels
    /// setup; the transcript shows the message and how setup goes.
    private func composer(_ project: Project, _ thread: Conversation, width: CGFloat, drafting: Bool = false) -> some View {
        let canCompose = !thread.archived && thread.importedPiSessionID == nil && thread.providerSubagent?.nativeID == nil
        let question = model.pendingAgentQuestion
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                if let saveError = model.composerSaveError {
                    HStack {
                        Text("Draft not saved. \(saveError)").foregroundStyle(.red)
                        Spacer()
                        Button("Retry Saving") { model.savePendingComposer() }
                            .accessibilityIdentifier("retry-saving-draft")
                    }
                    .t3Font(.callout)
                }
                composerError(for: thread.id)
                snoozeConversationStatus(thread, project: project)
                if thread.importedPiSessionID != nil {
                    Text("Read-only Pi transcript. The original account is unknown, so replies are unavailable here.")
                        .t3Font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("imported-pi-transcript")
                }
                if thread.archived {
                    Button("Restore Thread") {
                        restoreThread(thread.id, in: project.id)
                    }
                    .accessibilityIdentifier("restore-open-thread")
                } else if let native = thread.providerSubagent, native.nativeID != nil {
                    // T3 Code's SubagentComposerStatusBar: the parent's agent drives this thread.
                    let settings = model.modelSettings(for: thread, in: project)
                    let parent = model.subagentParent(of: thread.id)
                    ThreadPanelReadOnlyBar(provider: native.provider ?? settings.provider,
                                           model: {
                                               var named = settings
                                               if let reported = native.model, !reported.isEmpty { named.model = reported }
                                               return model.modelName(named)
                                           }(),
                                           effort: native.effortLabel,
                                           openParent: parent.map { parent in
                                               { model.selectConversation(parent.threadID, in: parent.projectID) }
                                           })
                } else if canCompose {
                    if let approval = model.pendingToolApproval, let directory = model.workingDirectory {
                        ToolApprovalCard(approval: approval, directory: directory) {
                            model.respond(to: approval.requestID, with: $0)
                        }
                    }
                    if let approval = model.automationApproval, let directory = model.workingDirectory {
                        ToolApprovalCard(approval: approval, directory: directory) {
                            model.decideAutomation(approval, decision: $0)
                        }
                    }
                    if let failure = thread.automationRun?.failure {
                        SettingsMessage(failure)
                    }
                    if let question, question.request.secret == nil {
                        AgentQuestionCard(request: question.request, submitting: question.submitting, error: question.error,
                                          respond: { model.respond(to: question.request.scope, with: $0) }, stop: model.cancel)
                            .id(question.request.scope.requestID)
                    } else {
                        // The Limits and Stash tabs ride on the card's top edge, or on the limits panel's while it is
                        // open. The limits panel stays in the layout above the card; the stash menu opens over it all.
                        let showsStash = model.draftProjectScope != nil && !model.stashedPrompts.isEmpty
                        let limitsProvider = model.modelSettings(for: thread, in: project).provider
                        let showsLimits = limitsProvider.isAgent ? model.hasAgentLimits(limitsProvider) : limitsProvider.limitsSource != nil
                        let limitsOpen = showsLimits && showingComposerLimits
                        VStack(spacing: -ComposerShoulder.overlap) {
                            if showsStash || showsLimits {
                                HStack(spacing: 6) {
                                    if showsLimits {
                                        ComposerLimitsBadge(store: model.providerLimits, provider: limitsProvider,
                                                            open: limitsOpen) {
                                            showingComposerLimits.toggle()
                                        }
                                    }
                                    if showsStash {
                                        ComposerStashBadge(count: model.stashedPrompts.count, menuOpen: showingComposerStash) {
                                            showingComposerStash.toggle()
                                        }
                                    }
                                }
                                .padding(.trailing, ComposerShoulder.inset * (limitsOpen ? 2 : 1))
                                .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                            if limitsOpen {
                                ComposerLimitsPanel(store: model.providerLimits, provider: limitsProvider,
                                                    refresh: { model.refreshProviderLimits(automatic: false) })
                                    .padding(.horizontal, ComposerShoulder.inset)
                                    .zIndex(0.5)
                                    .task(id: limitsProvider) { model.refreshProviderLimits(automatic: true) }
                                    .onChange(of: model.phase.isRunning) { _, running in
                                        // A finished reply spent some of the allowance.
                                        if !running { model.refreshProviderLimits(automatic: true) }
                                    }
                            }
                            composerBanners(thread)
                            inputCard(threadID: thread.id, width: width)
                                .overlay(alignment: .top) {
                                    // An open `@` or `/` menu hides the stash menu, as in T3 Code.
                                    ComposerTopMenu(menu: composerMenu, maxHeight: composerMenuMaxHeight) {
                                        if showingComposerStash, let scope = model.draftProjectScope {
                                            ComposerStashView(entries: model.stashedPrompts, canRestore: model.canMoveStashedPrompt,
                                                              restore: { restoreStashedPrompt($0, to: scope) },
                                                              delete: { id in
                                                                  if model.deleteStashedPrompt(id), model.stashedPrompts.isEmpty {
                                                                      showingComposerStash = false
                                                                  }
                                                              },
                                                              close: { showingComposerStash = false })
                                        }
                                    }
                                    .padding(.horizontal, ComposerShoulder.inset)
                                    .alignmentGuide(.top) { $0[.bottom] - ComposerShoulder.overlap }
                                }
                                .zIndex(1)
                                .background {
                                    // How much room the window leaves above the card for the `@` and `/` menu.
                                    GeometryReader { proxy in
                                        Color.clear
                                            .onAppear { composerCardTop = proxy.frame(in: .global).minY }
                                            .onChange(of: proxy.frame(in: .global).minY) { _, top in composerCardTop = top }
                                    }
                                }
                        }
                    }
                }
            }
            if drafting {
                composerContextStrip(project, thread, width: width, showsPermissions: canCompose && question == nil)
            }
        }
        .frame(maxWidth: .infinity)
        .anchorPreference(key: BrowserMiniPlayerObstacles.self, value: .bounds) { [.composer: $0] }
    }

    private func composerContextStrip(_ project: Project, _ thread: Conversation, width: CGFloat,
                                      showsPermissions: Bool) -> some View {
        let branch = branchDisplay
        let compact = width < 576
        let branchButton = branch.map {
            ThreadBranchButton(branch: $0.branch, label: $0.label,
                               identifier: "composer-branch", open: { openBranchPicker() }, copy: copyBranch)
                // BranchToolbarBranchSelector: above the trigger, lined up with its trailing edge.
                .t3Popup(item: Binding(get: { branchPickerInStrip ? choosingBranch : nil },
                                       set: { if $0 == nil { choosingBranch = nil } }),
                         placement: T3PopupPlacement(side: .top, align: .end),
                         dismissDisabled: branchPickerApplying) { scope in
                    BranchPickerView(scope: scope, model: model, pasteboard: workspacePasteboard,
                                     applyingChanged: { branchPickerApplying = $0 }) { choosingBranch = nil }
                        .t3PopupSurface()
                }
        }
        return HStack(spacing: 4) {
            composerWorkspaceControl(project, thread, isRepo: branch != nil, compact: compact)
            if compact { branchButton }
            Spacer(minLength: 0)
            Group {
                if model.phase == .connecting && thread.worktreeLaunch == nil && !model.isReopeningForSettings {
                    Text("Opening thread…")
                }
                if model.phase == .stopping { Text("Stopping…") }
                if model.phase == .stopTimedOut { Text("The agent hasn’t confirmed. Try Stop again.") }
            }
            if !compact { branchButton }
            if showsPermissions && model.effectiveModel.supportsTools {
                let provider = model.effectiveModel.provider
                let permission = model.composerPermission
                let delegated = permission.source == .delegated
                Button {
                    if delegated { showingPermissions.toggle() }
                    else { model.openComposerPermissionSettings() }
                } label: {
                    HStack(spacing: 6) {
                        LucideIcon(permission.mode.t3Glyph, size: 12)
                        Text(verbatim: permission.label).lineLimit(1)
                    }
                    .t3Font(size: 12)
                }
                .buttonStyle(T3ChipButtonStyle(height: 24, horizontalPadding: 7, foreground: stripForeground,
                                               active: showingPermissions))
                .help(Text("Permissions: \(permission.label). \(permission.mode.summary)"))
                .accessibilityLabel(Text("Permissions: \(permission.label)"))
                .disabled(permission.source == .automation || (delegated && model.operationsInProgress))
                .accessibilityIdentifier("tool-permissions")
                // ComposerContextPermissions: a menu popup above the trigger, at its trailing edge.
                .t3Popup(isPresented: $showingPermissions, placement: T3PopupPlacement(side: .top, align: .end)) {
                    ComposerPermissionsPopover(selection: permission.mode, title: permission.source.title,
                                                modes: model.offeredThreadPermissions(by: provider)) {
                        model.setDelegatedPermission($0)
                        showingPermissions = false
                    }
                    .padding(4)
                    .t3PopupSurface()
                }
            }
        }
        .t3Font(size: 12)
        .foregroundStyle(stripForeground)
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .frame(minHeight: 32)
    }

    private var stripForeground: Color {
        palette.isDark ? palette.mutedForeground : palette.foreground.opacity(0.7)
    }

    @ViewBuilder
    private func composerWorkspaceControl(_ project: Project, _ thread: Conversation, isRepo: Bool, compact: Bool) -> some View {
        let location = thread.workingLocation
        let unlocked = model.canChangeWorkspace && model.messages.isEmpty
        let title = isRepo ? location.workspaceLabel(unlocked: unlocked) : location.label
        let label = HStack(spacing: 6) {
            LucideIcon(location.workspaceGlyph, size: 12)
            Text(verbatim: title).lineLimit(1)
        }
        .t3Font(size: 12)
        if unlocked && (isRepo || location != .project), let scope = model.draftProjectScope {
            Button {
                if isRepo { composerWorkspace = scope } else { choosingWorkspace = true }
            } label: { label }
            .buttonStyle(T3ChipButtonStyle(height: 24, horizontalPadding: 8, foreground: stripForeground,
                                           active: composerWorkspace == scope))
            .accessibilityLabel(Text("Thread workspace, \(title)"))
            .accessibilityIdentifier("choose-workspace")
            .contextMenu {
                Button("Thread workspace") { if model.draftProjectScope == scope { choosingWorkspace = true } }
                    .accessibilityIdentifier("configure-workspace")
            }
            .preference(key: ComposerWorkspaceAnchor.self, value: isRepo ? scope : nil)
            .t3Popup(isPresented: Binding(get: { isRepo && composerWorkspace == scope },
                                          set: { if !$0 { composerWorkspace = nil } }),
                     placement: T3PopupPlacement(side: compact ? .top : .bottom, align: .start,
                                                 matchesAnchorWidth: !compact)) {
                workspaceMenu(project, thread, scope: scope, composerStyle: compact ? .menu : .select)
            }
            .onDisappear { if composerWorkspace == scope { composerWorkspace = nil } }
        } else {
            label
                .foregroundStyle(stripForeground)
                .padding(.horizontal, 8)
        }
    }

    @ViewBuilder
    private func snoozeConversationStatus(_ thread: Conversation, project: Project) -> some View {
        let target = ThreadSnoozeTarget(projectID: project.id, threadID: thread.id)
        switch thread.snoozeStatus(at: model.snoozeClock) {
        case let .snoozed(until: deadline):
            HStack {
                Label("Snoozed until \(ThreadSnoozeSchedule.deadlineLabel(deadline, after: model.snoozeClock))",
                      systemImage: "clock")
                    .accessibilityIdentifier("open-thread-snooze-status")
                Spacer()
                Button("Wake now") { model.wakeThread(target, until: deadline) }
                    .accessibilityIdentifier("wake-open-thread")
            }
            .t3Font(.callout)
        case let .woke(at: deadline):
            HStack {
                Label("Woke from snooze", systemImage: "clock")
                    .accessibilityIdentifier("open-thread-woke-status")
                Spacer()
                Button("Dismiss") { model.dismissWoke(target, at: deadline) }
                    .accessibilityIdentifier("dismiss-open-thread-woke")
            }
            .t3Font(.callout)
        case nil:
            EmptyView()
        }
    }

    private func handleComposerStashShortcut() -> Bool {
        guard let scope = model.draftProjectScope, model.conversation?.worktreeLaunch == nil else { return false }
        if model.canMoveStashedPrompt {
            if model.hasStashablePrompt || model.isImportingComposerAttachments {
                if model.stashCurrentPrompt() { showingComposerStash = false }
                return true
            }
            let entries = model.stashedPrompts
            if entries.count == 1, let entry = entries.first {
                restoreStashedPrompt(entry.id, to: scope)
                return true
            }
        }
        showingComposerStash.toggle()
        return true
    }

    private func restoreStashedPrompt(_ id: UUID, to scope: DraftProjectScope) {
        if model.restoreStashedPrompt(id, to: scope) { showingComposerStash = false }
    }

    private func focusComposerAfterFileMention(in threadID: UUID) {
        showingComposerStash = false
        composerFileMentionRevision = model.composerRevision
        focusedComposer = threadID
    }

    private func inputCard(threadID: UUID, width: CGFloat) -> some View {
        let target = model.attachmentTarget(for: threadID)
        func ownsComposer() -> Bool {
            model.conversation?.id == threadID && model.attachmentTarget(for: threadID) == target
        }
        let drop = AttachmentDropDestination(canDrop: model.canEditAttachments, perform: { items in
            let attachments = ComposerAttachmentInput.readAttachments(from: items)
            return !attachments.isEmpty && ownsComposer() && model.canEditAttachments && model.attach(attachments, to: target)
        }, isTargeted: { targetingComposerDrop = $0 && model.canEditAttachments },
            fileMentionDrop: .init(accepts: { id in
                rightPanels[threadID]?.visibleTab == .files && model.canDropFileMention(id, in: target)
            }, receive: { id in
                guard model.dropFileMention(id, in: target) else { return false }
                focusComposerAfterFileMention(in: threadID)
                return true
            }))
        return ComposerAttachmentsView(model: model, threadID: threadID, previewFocus: $focusedAttachmentOpener,
                                       openPreview: openImagePreview, openFilePreview: openFilePreview) {
            ComposerTextField(target: target, placeholder: model.conversation?.worktreeLaunch != nil && !model.phase.isRunning
                                  ? String(localized: "You can type once setup finishes")
                                  : String(localized: "Ask anything..."), text: Binding(
                get: { ownsComposer() ? model.draft : "" },
                set: {
                    guard ownsComposer() else { return }
                    showingComposerStash = false
                    model.editDraft($0, in: threadID)
                }
            ), pasteboard: workspacePasteboard, drop: drop,
               fileMentionRevision: composerFileMentionRevision == model.composerRevision
                   ? composerFileMentionRevision : nil,
               sendShortcut: sendShortcut, isFollowingUp: { isFollowingUp }, submit: { submission in
                guard ownsComposer(), !model.showingSettings, !model.showingCommandPalette,
                      !model.showingWelcome, model.activeThreadFind == nil, model.pendingAgentQuestion == nil else { return }
                if model.editingQueuedMessageID != nil {
                    model.updateQueuedMessage()
                } else if isFollowingUp {
                    let action = submission == .alternate ? followUpBehavior.alternate : followUpBehavior
                    model.queueDraft(steering: action == .steer && model.canSteer)
                } else {
                    model.send()
                }
            }, commandMenu: composerMenu, commandMenuContext: composerMenuContext()) { text, inlineLength in
                model.foldPastedText(text, inlineLength: inlineLength, in: target) { attachment in
                    let size = ByteCountFormatter.string(fromByteCount: Int64(text.utf8.count), countStyle: .binary)
                    model.toasts.add(.info, title: String(localized: "Large paste attached as \(attachment.name)"),
                                     description: String(localized: "\(size) · Use \("⌘⇧V") to keep a large paste inline."))
                }
            }
                .id(target)
                .focused($focusedComposer, equals: threadID)
                .focusedValue(\.editingComposer, true)
                .task(id: target) {
                    await Task.yield()
                    if !Task.isCancelled && model.conversation?.id == threadID &&
                        focusedDraftProject != threadID && focusScratchHeadline?.threadID != threadID &&
                        !model.showingWelcome && model.projectPicker == nil && draftProjectPicker == nil &&
                        !terminalIsVisible && rightPanels[threadID]?.visibleTerminal == nil &&
                        !model.showingSettings && !model.showingCommandPalette && model.activeThreadFind == nil {
                        focusedComposer = threadID
                    }
                }
                .accessibilityIdentifier("composer")
                .disabled(model.conversation?.worktreeLaunch != nil || model.conversation?.composerSubmission != nil)
        } controls: {
            // T3 keeps the model name on one line and truncates it rather than stacking the controls.
            HStack(spacing: 8) {
                composerModelButton
                composerActions(width: width).fixedSize()
            }
        }
        .id(target)
        .background {
            RoundedRectangle(cornerRadius: 16)
                .fill(palette.composerFill)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                .shadow(color: .black.opacity(palette.isDark ? 0 : 0.05), radius: 1, y: 1)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(targetingComposerDrop ? accent : palette.composerBorder)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .top) {
            if palette.isDark {
                // inset 0 1px rgba(255,255,255,.03)
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(LinearGradient(stops: [.init(color: .white.opacity(0.03), location: 0),
                                                         .init(color: .clear, location: 0.02)],
                                                 startPoint: .top, endPoint: .bottom))
                    .padding(1)
                    .allowsHitTesting(false)
            }
        }
        .background { drop.accessibilityHidden(true) }
        .onPasteCommand(of: ComposerAttachmentInput.contentTypes) { providers in
            model.pasteAttachments(providers, to: target)
        }
    }

    private func openComposerModelPicker() {
        guard model.canChooseComposerModel, let scope = model.draftProjectScope else { return }
        composerModelPicker = ComposerModelPresentation(scope: scope, providers: model.composerModelProviders())
    }

    /// What the composer's `@` and `/` menu can offer in the open thread: its files, `/model`, and `/side` and
    /// `/btw` once it has a first message (T3 Code's ChatView `sideChatDisabledReason`).
    private func composerMenuContext() -> ComposerCommandMenu.Context {
        guard let project = model.project, let thread = model.conversation else { return .init() }
        let started = model.messages.contains { $0.role == .user }
        let worktreePending = thread.worktreeLaunch != nil || thread.workingLocation.needsWorktree || model.preparingWorktree
        return .init(location: WorkspaceFilesLocation(thread: thread, project: project),
                     sideChat: .init(available: started && !thread.archived && thread.importedPiSessionID == nil
                                         && thread.providerSubagent?.nativeID == nil,
                                     disabledReason: worktreePending
                                         ? String(localized: "Available once the thread's worktree is set up.") : nil),
                     canChooseModel: model.canChooseComposerModel,
                     openModelPicker: openComposerModelPicker,
                     piCommands: model.piCommands(in: model.workingDirectory),
                     canClear: model.canClearContext,
                     armFreshSession: { [model] in model.armFreshSession() },
                     threads: model.composerThreadCandidates(excluding: thread.id),
                     mentionThread: { [model] in model.composerThreadMention($0) },
                     pullRequests: model.composerPullRequestSource)
    }

    private var composerModelButton: some View {
        let settings = model.effectiveModel
        let provider = settings.provider
        let accountName = model.providerTitle(provider)
        let fullName = model.modelName(settings)
        let shortName = ComposerModelName.short(fullName, provider: provider)
        let current = (try? settings.validated()) ?? settings
        // As T3 Code's trigger: the level it runs at (or Thinking on or off), a lightning bolt for a faster speed,
        // Ultracode's icon while it is on, and the context window.
        let effort = model.effort(for: current)
        let options = model.modelOptions(for: current)
        let level = effort.isChoosable ? effort.selected.label : options.thinking.map { thinking in
            thinking.isOn ? String(localized: "\(thinking.label) On") : String(localized: "\(thinking.label) Off")
        }
        let mark = options.speed?.selected.mark
        let speedNote = mark.map { $0 == .ultrafast ? String(localized: "Ultrafast mode on") : String(localized: "Fast mode on") }
        let ultracode = options.ultracode?.isOn == true
        let contextWindow = options.all.first { $0.id == "contextWindow" }?.valueLabel
        let title = ([accountName, fullName, level, speedNote, ultracode ? String(localized: "Ultracode") : nil, contextWindow] as [String?])
            .compactMap { $0 }.joined(separator: " ")
        return Button {
            if composerModelPicker != nil { return closeComposerModelPicker() }
            openComposerModelPicker()
        } label: {
            HStack(spacing: 6) {
                ProviderLogoMark(provider: settings.provider)
                    .frame(width: 14, height: 14)
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
                HStack(spacing: 4) {
                    Text(verbatim: accountName)
                        .t3Font(size: 12)
                        .frame(maxWidth: 80, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                    Text(verbatim: shortName)
                        .foregroundStyle(palette.foreground.opacity(0.8))
                        .layoutPriority(1)
                    if let level {
                        Text(verbatim: level)
                    }
                    if let mark { SpeedMark(mark: mark) }
                    if ultracode { LucideIcon(.workflow, size: 12) }
                    if let contextWindow {
                        Text(verbatim: contextWindow).t3Font(size: 12, weight: .medium)
                    }
                }
                .lineLimit(1)
                .truncationMode(.tail)
            }
            .t3Font(size: 14, weight: .medium)
        }
        .accessibilityLabel("Choose model, \(title)")
        .accessibilityIdentifier("active-model")
        .buttonStyle(T3ChipButtonStyle(active: composerModelPicker != nil))
        .disabled(!model.canChooseComposerModel)
        .anchorPreference(key: ComposerModelAnchor.self, value: .bounds) { $0 }
    }

    private func composerModelOverlay(_ picker: ComposerModelPresentation, anchoredAt anchor: Anchor<CGRect>) -> some View {
        GeometryReader { geometry in
            let box = geometry[anchor]
            let width = min(ComposerModelPicker.width, max(0, geometry.size.width - 16))
            let height = min(ComposerModelPicker.height, max(0, geometry.size.height - 8))
            // Above the trigger and aligned to its end; a short window slides it down over the trigger.
            let x = min(max(width / 2 + 8, box.maxX - width / 2), geometry.size.width - width / 2 - 8)
            let y = max(height / 2 + 4, box.minY - 4 - height / 2)
            let current = (try? model.effectiveModel.validated()) ?? model.effectiveModel
            Color.clear.contentShape(Rectangle())
                .onTapGesture { closeComposerModelPicker() }
                .accessibilityHidden(true)
            let permission = model.composerPermission
            ComposerModelPicker(
                providers: picker.providers, favorites: model.favoriteModels, current: current,
                currentName: model.effectiveModelName, effort: model.effort(for: current),
                options: model.modelOptions(for: current), disabled: !model.canChooseComposerModel,
                permission: current.supportsTools ? permission : nil,
                delegatedPermissionModes: permission.source == .delegated ? model.offeredThreadPermissions(by: current.provider) : [],
                permissionDisabled: permission.source == .automation || (permission.source == .delegated && model.operationsInProgress),
                choose: { option in
                    if model.chooseComposerModel(option, in: picker.scope) { refreshComposerModelPicker() }
                }, chooseLevel: { level in
                    if model.chooseComposerThinkingLevel(level, in: picker.scope) { refreshComposerModelPicker() }
                }, chooseOption: { id, value in
                    if model.chooseComposerModelOption(id, value, in: picker.scope) { refreshComposerModelPicker() }
                }, toggleFavorite: { model.toggleFavoriteModel($0) },
                setDelegatedPermission: { model.setDelegatedPermission($0) },
                openPermissionSettings: {
                    composerModelPicker = nil
                    model.openComposerPermissionSettings()
                }, openSetup: { provider in
                    composerModelPicker = nil
                    model.openSettings(.model, provider: provider)
                }, close: closeComposerModelPicker)
            .frame(width: width, height: height)
            .position(x: x, y: min(y, geometry.size.height - height / 2 - 4))
        }
    }

    private func refreshComposerModelPicker() {
        composerModelPicker?.providers = model.composerModelProviders()
    }

    private func closeComposerModelPicker() {
        guard let picker = composerModelPicker else { return }
        composerModelPicker = nil
        if model.draftProjectScope == picker.scope { focusedComposer = picker.scope.threadID }
    }

    private var isFollowingUp: Bool {
        model.phase == .running && model.sideChatCommand == nil && model.editingQueuedMessageID == nil
    }

    /// Under a new thread the branch picker opens from the composer strip's branch chip; elsewhere it is a sheet.
    private var branchPickerInStrip: Bool {
        guard let thread = model.conversation else { return false }
        return showsDraftLayout(thread) && branchDisplay != nil
    }

    private var composerHasDraft: Bool {
        !model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.composerAttachments.isEmpty
    }

    /// ComposerPrimaryActions: one 32pt round button. While a turn runs it steers or queues the typed message
    /// (⌘ swaps the two), and Stop replaces it when nothing is typed. A paused queue offers Resume thread. In a Claude
    /// thread that sat idle past its prompt cache, Compact before sending sits beside Send.
    private func composerActions(width: CGFloat) -> some View {
        HStack(spacing: 6) {
            if let thread = model.conversation, let project = model.project, let launch = thread.worktreeLaunch,
               !model.phase.isRunning {
                // While setup runs Stop cancels it and puts the message back in the composer; once setup stopped,
                // the transcript's card offers what to do and Send waits.
                if worktreeLaunchStatus(thread, in: project)?.kind == .progress {
                    Button {
                        model.interruptWorktree(.cancel, threadID: thread.id, launchID: launch.id)
                    } label: {
                        RoundedRectangle(cornerRadius: 1.5).frame(width: 8, height: 8)
                    }
                    .buttonStyle(T3StopButtonStyle(size: 32))
                    .help("Cancel setup and return to draft")
                    .accessibilityLabel("Cancel setup")
                    .accessibilityIdentifier("worktree-launch-cancel")
                    .disabled(!model.canInterruptWorktree)
                } else {
                    Button(action: model.send) {
                        T3SendGlyph()
                    }
                    .buttonStyle(T3SendButtonStyle())
                    .help("Submit message")
                    .accessibilityLabel("Submit message")
                    .accessibilityIdentifier("send-message")
                    .disabled(true)
                }
            } else if model.editingQueuedMessageID != nil {
                Button(action: model.updateQueuedMessage) {
                    Image(systemName: "checkmark").t3Font(size: 13, weight: .semibold)
                }
                .buttonStyle(T3SendButtonStyle())
                .help("Update queued message")
                .accessibilityLabel("Update queued message")
                .accessibilityIdentifier("queue-update")
                .disabled(!model.canUpdateQueuedMessage)
            } else if isFollowingUp {
                if composerHasDraft {
                    let primary = model.canSteer ? followUpBehavior : .queue
                    let action = commandHeld && model.canSteer ? primary.alternate : primary
                    Button {
                        let flags = NSApp.currentEvent?.modifierFlags ?? []
                        let chosen = flags.contains(.command) && model.canSteer ? primary.alternate : primary
                        model.queueDraft(steering: chosen == .steer && model.canSteer)
                    } label: {
                        LucideIcon(action == .steer ? .cornerUpRight : .listPlus)
                    }
                    .buttonStyle(T3SendButtonStyle())
                    .help(model.canSteer
                          ? (primary == .steer ? Text("Click to steer, ⌘-click to queue")
                             : Text("Click to queue, ⌘-click to steer"))
                          : Text("Queue message"))
                    .accessibilityLabel(action == .steer ? "Steer message" : "Queue message")
                    .accessibilityIdentifier(action == .steer ? "steer-message" : "queue-message")
                    .disabled(!model.canQueueDraft)
                }
            } else if !model.phase.isRunning || model.sideChatCommand != nil {
                if model.queuePaused && model.canStartQueuedMessage && !model.queuedMessages.isEmpty && !composerHasDraft {
                    Button(action: model.resumeQueuedMessages) {
                        Image(systemName: "play.fill").t3Font(size: 12)
                    }
                    .buttonStyle(T3SendButtonStyle())
                    .help("Resume thread")
                    .accessibilityLabel("Resume thread")
                    .accessibilityIdentifier("resume-queue")
                } else {
                    // T3 Code reads the idle time once a minute.
                    TimelineView(.everyMinute) { context in
                        let tokens = model.compactBeforeSendTokens(at: context.date)
                        let compacts = tokens != nil && !model.keepsFullHistory
                        HStack(spacing: 8) {
                            if let tokens { compactBeforeSendToggle(tokens: tokens, showsLabel: width > 480) }
                            Button(action: model.send) {
                                T3SendGlyph()
                            }
                            .buttonStyle(T3SendButtonStyle())
                            .help(compacts ? Text("Compact and send") : Text("Submit message"))
                            .accessibilityLabel(compacts ? Text("Compact and send") : Text("Submit message"))
                            .accessibilityIdentifier("send-message")
                            .disabled(!model.canSend)
                        }
                    }
                }
            }
            if model.phase.isRunning && (!isFollowingUp || !composerHasDraft || !model.phase.canStop) {
                Button(action: model.cancel) {
                    RoundedRectangle(cornerRadius: 1.5).frame(width: 8, height: 8)
                }
                .buttonStyle(T3StopButtonStyle(size: 32))
                .help(model.phase == .stopping ? Text("Stopping…") : Text("Interrupt"))
                .accessibilityLabel("Stop generation")
                .accessibilityIdentifier("stop-message")
                .disabled(!model.phase.canStop)
            }
        }
        .t3Font(size: 12)
        .background { CommandKeyMonitor(held: $commandHeld).frame(width: 0, height: 0).accessibilityHidden(true) }
    }

    /// T3 Code's compact toggle beside Send: pressed, the next message compacts the thread's history first; Keep sends
    /// it with the full history. The word drops on a composer 480pt or narrower.
    private func compactBeforeSendToggle(tokens: Int, showsLabel: Bool) -> some View {
        let keep = model.keepsFullHistory
        let count = ThreadContextUsage.compact(tokens)
        return Button(action: model.toggleKeepFullHistory) {
            HStack(spacing: 6) {
                LucideIcon(.minimize2, size: 16).foregroundStyle(palette.mutedForeground)
                if showsLabel { keep ? Text("Keep") : Text("Compact") }
                Text(verbatim: count).foregroundStyle(palette.mutedForeground)
            }
            .t3Font(size: 14, weight: .medium)
            .monospacedDigit()
        }
        .buttonStyle(T3ChipButtonStyle(foreground: palette.foreground.opacity(0.8), active: !keep))
        .help((keep ? Text("Next send keeps all \(count) tokens.") : Text("Next send compacts \(count) tokens first."))
              + Text(verbatim: "\n") + (keep ? Text("Click to compact first") : Text("Click to keep full history")))
        .accessibilityLabel(Text("Compact \(count) tokens of history before sending"))
        .accessibilityAddTraits(keep ? [] : .isSelected)
        .accessibilityIdentifier("compact-before-send")
    }

    private func newThread(inCurrentProject: Bool) {
        guard model.canOpenCommandPalette else { return }
        if let project = paletteContents().newThreadProject(inCurrentProject: inCurrentProject,
                                                            sidebarScope: projectFilter.selection, grouped: grouped),
           inCurrentProject || !model.newThreadReusesOpenDraft(in: project) {
            startThread(in: project.id)
        } else {
            presentCommandPalette(startingAt: .init(choosingProject: true))
        }
    }

    private func paletteContents(includeSettings: Bool = false) -> CommandPaletteContents {
        let settingsProject = model.projects.first { $0.id == model.project?.id }
        var contents = CommandPaletteContents(
            projects: filteredProjects.filter { !$0.isScratch },
            availableProjects: orderedProjects.filter { !$0.isScratch && $0.folderIsAvailable },
            preferredProject: model.project?.id, threads: model.paletteThreads, activeThread: model.conversation?.id,
            canStartScratchThread: model.canStartScratchThread, findThread: model.threadFindScope,
            findBrowserTab: paletteBrowserTab?.id,
            settingsProject: settingsProject,
            defaultProject: model.defaultNewThreadProjectID,
            activeScratchProject: model.project.flatMap { $0.isScratch ? $0 : nil },
            sidebarProjectGroups: orderedProjects
        )
        contents.keybindings = model.keybindings.config
        if includeSettings {
            contents.settings = SettingsSearch.availableResults(SettingsSearchAvailability(
                model: model, project: settingsProject,
                browser: BrowserSearchSettings.load(from: browserDefaults)
            ))
        }
        return contents
    }

    private var paletteBrowserTab: BrowserPreviewSession? {
        guard let thread = model.conversation?.id, rightPanels[thread]?.visibleTab == .browser,
              let tab = browserPanels[thread]?.selectedTab, tab.surface == .panel else { return nil }
        return tab
    }

    private func handleNewThreadKey(_ command: KeybindingCommand?, in window: NSWindow) -> Bool {
        guard [.chatNew, .chatNewLocal, .chatNewWithoutProject].contains(command), acceptsWorkspaceKeys(in: window),
              !model.blocksLeavingThread,
              (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
        switch command {
        case .chatNew?:
            return openNewThread(in: window)
        case .chatNewLocal?:
            return openNewThread(in: window, local: true)
        case .chatNewWithoutProject? where model.canStartScratchThread:
            startScratchThread()
            return true
        default:
            return false
        }
    }

    /// What is true in the workspace for keybindings' `when` clauses.
    private func keybindingContext(in window: NSWindow) -> KeybindingContext {
        let panel = model.conversation.flatMap { rightPanels[$0.id] }
        return KeybindingContext(
            terminalFocus: ThreadTerminal.hasFocus(in: window),
            terminalOpen: terminalIsVisible,
            previewFocus: documentHasFocus(in: window),
            previewOpen: panel?.visibleTab == .browser,
            composerFocus: window.firstResponder is ComposerTextField.Editor,
            turnRunning: model.phase.isRunning,
            rightPanelOpen: panel?.isOpen == true,
            modelPickerOpen: composerModelPicker != nil)
    }

    @discardableResult
    private func openNewThread(in window: NSWindow, local: Bool = false) -> Bool {
        let contents = paletteContents()
        if let project = contents.newThreadProject(inCurrentProject: local) {
            startThread(in: project.id)
            return true
        }
        return openCommandPalette(in: window, startingAt: .init(choosingProject: true))
    }

    private func acceptsWorkspaceCommands(in window: NSWindow) -> Bool {
        window === NSApp.mainWindow && acceptsWorkspaceKeys(in: window)
    }

    private func acceptsWorkspaceKeys(in window: NSWindow, allowsTerminalFocus: Bool = false) -> Bool {
        !model.showingWelcome && !model.showingSettings && !model.showingCommandPalette &&
            !model.showingQuitSaveFailure && model.projectPicker == nil && draftProjectPicker == nil &&
            composerModelPicker == nil && !showingSidebarFilters &&
            window.attachedSheet == nil && NSApp.modalWindow == nil &&
            (allowsTerminalFocus || !ThreadTerminal.hasFocus(in: window)) &&
            !choosingWorkspace && choosingBranch == nil && terminalWorkspaceChange == nil &&
            inlineRename == nil && archiveConfirmation == nil && sentMessageRewind == nil &&
            closingTerminals == nil && customSnooze == nil
    }

    private func navigateSidebar(_ shortcut: SidebarThreadShortcut, shelves: SidebarShelves, in window: NSWindow) -> Bool {
        let allowsTerminalFocus: Bool
        if case .number = shortcut { allowsTerminalFocus = true } else { allowsTerminalFocus = false }
        guard acceptsWorkspaceKeys(in: window, allowsTerminalFocus: allowsTerminalFocus),
              !showingComposerStash,
              customSnooze == nil, model.promptLinkReview == nil,
              !model.blocksLeavingThread, model.editingQueuedMessageID == nil,
              (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
        let rows = shelves.drafts + shelves.pinned + shelves.active + shelves.folderRows
            + visibleSnoozedRows(shelves.snoozed).map(\.link) + (settledExpanded ? shelves.settled : [])
        let selected = model.selectedSidebarThreadID
        let current = rows.firstIndex { $0.id == selected && $0.project.id == model.project?.id }
        guard let index = shortcut.targetIndex(count: rows.count, current: current, hasSelection: selected != nil)
        else { return false }
        let target = rows[index]
        model.selectConversation(target.id, in: target.project.id)
        return true
    }

    private func navigate(_ direction: WorkspaceModel.NavigationDirection, in window: NSWindow) -> Bool {
        guard acceptsWorkspaceKeys(in: window), !(window.firstResponder is NSTextView),
              (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true,
              !documentHasFocus(in: window) else { return false }
        model.navigate(direction)
        return true
    }

    private func documentHasFocus(in window: NSWindow) -> Bool {
        var focusedView = window.firstResponder as? NSView
        while let view = focusedView {
            if view is WKWebView || view is PDFView { return true }
            focusedView = view.superview
        }
        return false
    }

    private func handleFindKey(_ event: NSEvent, command: KeybindingCommand?, in window: NSWindow) -> Bool {
        guard acceptsWorkspaceKeys(in: window) else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        let editor = window.firstResponder as? NSTextView
        guard (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
        let editingOtherField = editor?.isFieldEditor == true && !(editor is ComposerTextField.Editor)
        if editingOtherField, !findFocused { return false }
        guard !documentHasFocus(in: window) else { return false }

        if command == .chatFind {
            guard let scope = model.threadFindScope else { return false }
            if editingOtherField, let editor {
                editor.selectAll(nil)
            } else {
                openFind(in: scope, window: window)
            }
            return true
        }
        guard model.activeThreadFind != nil else { return false }
        switch Int(event.keyCode) {
        case kVK_Escape where modifiers.isEmpty:
            closeFind()
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            guard editingOtherField, modifiers.isEmpty || modifiers == .shift else { return false }
            model.threadFind?.step(backward: modifiers == .shift)
            return true
        default:
            return false
        }
    }

    private func loadFindMatches(_ request: ThreadFindSession.Request) async {
        do {
            try await Task.sleep(for: .milliseconds(120))
            let matches = try await SidebarMessageSearch.occurrences(in: model.root, thread: request.thread,
                                                                     term: request.term)
            guard !Task.isCancelled, model.activeThreadFind?.request == request else { return }
            model.threadFind?.receive(matches, for: request)
        } catch {
            guard !Task.isCancelled, model.activeThreadFind?.request == request else { return }
            model.threadFind?.fail(request)
        }
    }

    private func openFind(in scope: SidebarMessageSearch.Thread, term: TranscriptSearchTerm? = nil,
                          occurrence: TranscriptOccurrence? = nil, window: NSWindow? = nil) {
        guard model.threadFindScope == scope else { return }
        let selection = ComposerTextField.FindSelection(window: window ?? NSApp.keyWindow, model: model)
        if model.activeThreadFind == nil || selection != nil { findSelection = selection }
        if model.threadFind?.thread == scope, term == nil {
            model.threadFind?.refocus()
        } else {
            model.threadFind = ThreadFindSession(thread: scope, term: term, occurrence: occurrence)
        }
    }

    private func closeFind() {
        findFocused = false
        model.threadFind = nil
        if model.conversation?.archived == false {
            findSelection?.restoreOnFocus(in: model)
            focusCurrentComposer()
        }
        findSelection = nil
    }

    @discardableResult
    private func openCommandPalette(in eventWindow: NSWindow? = nil, startingAt session: CommandPaletteSession = .init()) -> Bool {
        guard model.canOpenCommandPalette, let window = eventWindow ?? NSApp.keyWindow,
              eventWindow != nil || window === NSApp.mainWindow,
              acceptsWorkspaceKeys(in: window),
              (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
        presentCommandPalette(startingAt: session)
        return true
    }

    private func presentCommandPalette(startingAt session: CommandPaletteSession) {
        if findFocused {
            paletteReturnFocus = .threadFind
        } else {
            paletteReturnFocus = focusedComposer.map(PaletteReturnFocus.composer)
        }
        paletteStart = session
        model.showingCommandPalette = true
    }

    private func finishCommandPalette() {
        let action = paletteAction
        let previousFocus = paletteReturnFocus
        paletteAction = nil
        paletteReturnFocus = nil
        guard let action else {
            switch previousFocus {
            case .composer(let id) where model.conversation?.id == id: focusedComposer = id
            case .threadFind: model.threadFind?.refocus()
            default: break
            }
            return
        }
        guard model.canOpenCommandPalette else { return }
        switch action {
        case .chooseProject, .searchWorkspace:
            break
        case .openWorkspaceFile(let destination):
            let target = destination.target
            guard paletteFilesLocation == target.location else { return }
            do {
                _ = try WorkspaceFiles(directory: target.location.directory).fileURL(target.path, checkout: destination.checkout)
                selectedFiles[target.location] = target.path
                fileLineReveal = destination.line.map { WorkspaceFileLineReveal(target: target, line: $0) }
                rightPanels[target.location.threadID, default: .init()].show(.files)
            } catch {
                model.toasts.error(String(localized: "Unable to open file"), error)
            }
        case .newThread(let id):
            startThread(in: id)
        case .newScratchThread:
            startScratchThread()
        case .addProject:
            model.openFolder()
        case .home:
            model.showHome()
        case .findInCurrentThread(let scope):
            openFind(in: scope)
        case .findInBrowser(let id):
            if let tab = paletteBrowserTab, tab.id == id { tab.openFind() }
        case .settings:
            model.openSettings()
        case .projectSettings(let id):
            openProjectSettings(id)
        case .openSetting(let page, let anchor, let projectID, let keybinding):
            guard projectID == nil || model.projects.contains(where: { $0.id == projectID }) else { return }
            model.openSettings(page, anchor: anchor, projectID: projectID, focusDestination: true, keybinding: keybinding)
        case .openProject(let id):
            guard filteredProjects.contains(where: { $0.id == id }) else { return }
            model.selectProjectFromPalette(id)
            if model.project?.id == id {
                model.threadFind = nil
                revealOpenedProject()
                focusCurrentComposer()
            }
        case .openThread(let id, let project):
            guard let target = model.paletteThreads.first(where: { $0.id == id && $0.project.id == project }) else { return }
            openThread(target)
            if model.conversation?.id == id { focusCurrentComposer() }
        case .openMessage(let id, let project, let occurrence, let term):
            guard let target = model.paletteThreads.first(where: { $0.id == id && $0.project.id == project }) else { return }
            openThread(target, occurrence: occurrence, term: term)
        }
    }

    private func focusCurrentComposer() {
        focusedComposer = model.conversation?.id
    }

    private var branchDisplay: (branch: String?, label: String?)? {
        guard let scope = model.branchPickerScope else { return nil }
        if case let .newWorktree(_, base) = scope.location, !base.isEmpty {
            let branch = GitBranchRef.displayName(base)
            let useRemote = model.conversation?.worktreeStartsFromRemote == true
            let label = useRemote && base.hasPrefix("refs/heads/")
                ? String(localized: "From \(branch) (remote)") : String(localized: "From \(branch)")
            return (branch, label)
        }
        guard let loadedBranch, loadedBranch.scope == scope else { return nil }
        if scope.location.awaitsDefaultBase { return (nil, String(localized: "Select ref")) }
        return (loadedBranch.branch, nil)
    }

    @discardableResult
    private func openBranchPicker() -> Bool {
        guard let scope = model.branchPickerScope, !model.showingWelcome, !model.showingSettings,
              !model.showingCommandPalette, model.projectPicker == nil, choosingBranch == nil,
              !choosingWorkspace, terminalWorkspaceChange == nil,
              inlineRename == nil, !model.showingQuitSaveFailure else { return false }
        restoreBranchComposerFocus = focusedComposer == scope.threadID
        choosingBranch = scope
        return true
    }

    private func copyBranch(_ branch: String) {
        if !BranchPickerView.copyBranch(branch, to: workspacePasteboard) {
            model.toasts.add(.error, title: String(localized: "Failed to copy branch name"),
                             description: String(localized: "Failed to copy branch name to the clipboard."))
        }
    }

    private func startThread(in projectID: UUID) {
        guard !model.blocksLeavingThread, let project = model.threadProjects.first(where: { $0.id == projectID }) else { return }
        if project.isScratch {
            startScratchThread()
            return
        }
        guard project.folderIsAvailable else {
            model.error = String(localized: "The project folder is no longer available.")
            return
        }
        model.addConversation(in: projectID)
        guard model.project?.id == projectID, model.editingQueuedMessageID == nil else { return }
        focusCurrentComposer()
    }

    private func openThread(_ item: SidebarThread, occurrence: TranscriptOccurrence? = nil,
                            term: TranscriptSearchTerm? = nil) {
        model.selectConversation(item.id, in: item.project.id)
        guard model.project?.id == item.project.id, model.conversation?.id == item.id else { return }
        utilityPage = nil
        if let term { openFind(in: .init(projectID: item.project.id, threadID: item.id), term: term, occurrence: occurrence) }
        model.setSidebarFolderCollapsed(false, for: item.project.id)
        if !item.thread.archived, item.thread.threadShelf == .settled { settledExpanded = true }
    }

    /// T3 Code's home route starts a draft in the most recently updated project; only a workspace without
    /// projects shows the empty home.
    private func openHomeDraft() {
        let recent = model.threadProjects.filter { !$0.isScratch && $0.folderIsAvailable }
            .max { ($0.lastActivity) < ($1.lastActivity) }
        if let recent {
            startThread(in: recent.id)
        } else {
            model.showHome()
        }
    }

    private func startScratchThread() {
        guard model.openNewScratchDraft() else { return }
        focusCurrentComposer()
    }

    private func canChooseDraftProject(_ threadID: UUID) -> Bool {
        model.canSwitchDraftProject && !openTerminals.contains { $0.id.thread == threadID } &&
            rightPanels[threadID]?.terminals.isEmpty != false
    }

    private func openDraftProjectPicker(for threadID: UUID) {
        guard canChooseDraftProject(threadID), let scope = model.draftProjectScope, scope.threadID == threadID,
              draftProjectPicker == nil, model.projectPicker == nil else { return }
        draftProjectPicker = DraftProjectPickerPresentation(scope: scope, restoreComposerFocus: focusedComposer == threadID)
    }

    private func finishDraftProjectPicker(_ session: DraftProjectPickerPresentation,
                                          with destination: DraftProjectPicker.Destination?) {
        guard draftProjectPicker?.id == session.id else { return }
        draftProjectPicker = nil
        guard model.draftProjectScope == session.scope else { return }
        if let destination, canChooseDraftProject(session.scope.threadID) {
            switch destination {
            case .addProject:
                model.openFolder(draftOrigin: session.scope)
                if model.projectPicker?.draftOrigin == session.scope {
                    focusAfterPicker = session.scope
                    return
                }
            case .project(let id):
                model.switchDraftProject(to: id, from: session.scope)
            case .noProject:
                model.switchDraftProject(to: nil, from: session.scope)
            }
            if model.project?.id != session.scope.projectID { revealOpenedProject() }
        }
        if session.restoreComposerFocus { focusedComposer = model.conversation?.id }
    }

    private func beginInlineRename(_ thread: Conversation, in project: Project, inHeader: Bool) {
        title = thread.title
        inlineRename = InlineRename(threadID: thread.id, projectID: project.id, inHeader: inHeader, original: thread.title)
    }

    /// Return and losing focus commit; an empty title is rejected with T3 Code's warning and the old title stays.
    private func commitInlineRename() {
        guard let rename = inlineRename else { return }
        inlineRename = nil
        let updated = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !updated.isEmpty else {
            model.toasts.add(.warning, title: String(localized: "Thread title cannot be empty"))
            return
        }
        guard updated != rename.original else { return }
        model.renameConversation(rename.threadID, in: rename.projectID, title: updated)
    }

    private func inlineRenameField(_ rename: InlineRename) -> InlineRenameField {
        InlineRenameField(text: $title, focus: $inlineRenameFocused, commit: commitInlineRename,
                          cancel: { inlineRename = nil }, blur: { if inlineRename == rename { commitInlineRename() } })
    }

}

private struct DraftComposerLayout: Layout {
    static let bottomInset: CGFloat = 20

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let lane = ProposedViewSize(width: bounds.width, height: nil)
        let headline = subviews[0]
        let composer = subviews[1]
        let composerHeight = composer.sizeThatFits(lane).height
        let freeHeight = max(0, bounds.height - composerHeight - Self.bottomInset)
        let headlineSize = headline.sizeThatFits(ProposedViewSize(width: bounds.width, height: freeHeight))
        let spacing = min(16, max(0, freeHeight - headlineSize.height))
        let composerTop = bounds.minY + max(freeHeight / 2, headlineSize.height + spacing)
        headline.place(at: CGPoint(x: bounds.midX, y: composerTop - spacing), anchor: .bottom,
                       proposal: ProposedViewSize(headlineSize))
        composer.place(at: CGPoint(x: bounds.midX, y: composerTop), anchor: .top, proposal: lane)
    }
}

/// Follows the ⌘ key so the composer's steer/queue button can show the action a ⌘-click would take.
private struct CommandKeyMonitor: NSViewRepresentable {
    @Binding var held: Bool

    final class Coordinator {
        var monitor: Any?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let binding = $held
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            let held = event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
            if binding.wrappedValue != held { binding.wrappedValue = held }
            return event
        }
        return NSView()
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }
}

/// The right panel's + button in the detail area, so its menu can open under it like T3 Code's.
private struct PanelAddButtonFrame: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) { value = nextValue() ?? value }
}

private struct TerminalDrawerReservedHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value += nextValue()
    }
}

private extension View {
    func reservesRoomAboveTerminal(_ terminalVisible: Bool, inset: CGFloat = 0) -> some View {
        fixedSize(horizontal: false, vertical: terminalVisible)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: TerminalDrawerReservedHeight.self, value: geometry.size.height + inset)
                }
            }
    }
}

private struct WorkspaceDivider: View {
    let label: String
    let width: CGFloat
    let drag: GestureState<CGFloat>
    var expandsToRight = true
    var color: Color?
    let onResize: (CGFloat) -> Void

    var body: some View {
        Group {
            if let color {
                color
            } else {
                Divider()
            }
        }
            .frame(width: WorkspaceLayout.dividerWidth)
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        (hovering ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .updating(drag) { value, translation, _ in translation = value.translation.width }
                            .onEnded { onResize($0.translation.width) }
                    )
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(localized: label))
                    .accessibilityValue("\(Int(width)) points")
                    .accessibilityAdjustableAction { direction in
                        let step: CGFloat = expandsToRight ? 16 : -16
                        switch direction {
                        case .increment: onResize(step)
                        case .decrement: onResize(-step)
                        @unknown default: break
                        }
                    }
            }
    }
}

private struct SidebarFolderActionGlyph: View {
    let hovering: Bool
    @Environment(\.isFocused) private var focused

    var body: some View {
        LucideIcon(.squarePen, size: 14)
            .opacity(hovering || focused ? 1 : 0)
    }
}

/// The action buttons observe availability directly, so a connection change does not rebuild transcript rows.
/// Set it from `onChange` because invalidating the buttons in other hosting cells during a view update aborts the app.
@MainActor @Observable
private final class TranscriptActionAvailability {
    private(set) var enabled = false
    private(set) var rewindEnabled = false
    private(set) var rewindBlockedByDraft = false
    private(set) var rewindableMessages: Set<String> = []

    func setEnabled(_ value: Bool) {
        if enabled != value { enabled = value }
    }

    func setRewindEnabled(_ value: Bool) {
        if rewindEnabled != value { rewindEnabled = value }
    }

    func setRewindBlockedByDraft(_ value: Bool) {
        if rewindBlockedByDraft != value { rewindBlockedByDraft = value }
    }

    func setRewindableMessages(_ ids: Set<String>) {
        if rewindableMessages != ids { rewindableMessages = ids }
    }
}

private struct ForkResponseButton: View {
    let availability: TranscriptActionAvailability
    let messageID: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.triangle.branch").t3Font(size: 11)
        }
        .buttonStyle(T3IconButtonStyle(size: 24))
        .help("Fork from this response")
        .accessibilityLabel("Fork from this response")
        .accessibilityIdentifier("fork-from-response-\(messageID)")
        .disabled(!availability.enabled)
    }
}

private struct SentMessageRewindButtons: View {
    let availability: TranscriptActionAvailability
    let messageID: String
    let action: (Bool) -> Void

    var body: some View {
        if availability.rewindableMessages.contains(messageID) {
            button(Text("Edit from here"), symbol: "square.and.pencil", identifier: "edit-sent-message", resend: false)
            button(Text("Run again"), symbol: "arrow.clockwise", identifier: "run-sent-message", resend: true)
        }
    }

    private func button(_ title: Text, symbol: String, identifier: String, resend: Bool) -> some View {
        let draftHelp = Text("Stash or clear the current draft to rewind this message.")
        return Button {
            action(resend)
        } label: {
            Image(systemName: symbol).t3Font(size: 11)
        }
        .buttonStyle(T3IconButtonStyle(size: 24))
        .disabled(!availability.rewindEnabled)
        .help(availability.rewindBlockedByDraft ? draftHelp : title)
        .accessibilityLabel(title)
        .accessibilityHint(availability.rewindBlockedByDraft ? draftHelp : Text(verbatim: ""))
        .accessibilityIdentifier("\(identifier)-\(messageID)")
    }
}

/// Message row whose action strip fades in on hover and keeps its layout space while hidden.
private struct TranscriptHoverRow<Content: View, Actions: View>: View {
    let alignment: HorizontalAlignment
    let spacing: CGFloat
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions
    @State private var hovering = false

    var body: some View {
        VStack(alignment: alignment, spacing: spacing) {
            content
            actions
                .opacity(hovering ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: hovering)
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// GitActionsControl's Changes row: FileDiff, "Changes", "vs {ref}" or "Uncommitted", then +added −removed in
/// monospaced digits.
private struct DetailsChangesRow: View {
    let baseLabel: String
    let insertions: Int
    let deletions: Int
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 10) {
            ThreadDetailsIcon(glyph: .fileDiff).frame(width: 16)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Changes").fixedSize()
                Text(verbatim: baseLabel).fontWeight(.regular).foregroundStyle(palette.mutedForeground)
                    .lineLimit(1).truncationMode(.tail).help(baseLabel)
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    Text(verbatim: "+\(insertions)")
                        .foregroundStyle(insertions > 0 ? palette.success : palette.mutedForeground)
                    Text(verbatim: "-\(deletions)")
                        .foregroundStyle(deletions > 0 ? palette.destructiveForeground : palette.mutedForeground)
                }
                .t3Font(size: 13, weight: .medium, design: .monospaced)
                .monospacedDigit()
                .fixedSize()
            }
        }
    }
}

/// ChatHeader's title chevron: hidden until the pointer is over the title. It keeps its own hover state so
/// hovering never redraws the title menu or the rest of the workspace.
private struct HoverChevron: ViewModifier {
    let color: Color
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .trailing) {
                Image(systemName: "chevron.down")
                    .t3Font(size: 10, weight: .semibold)
                    .foregroundStyle(color)
                    .frame(width: 14, height: 14)
                    .opacity(hovering ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onContinuousHover { phase in
                if case .active = phase { if !hovering { hovering = true } } else if hovering { hovering = false }
            }
    }
}

/// MessageCopyButton: copies, then shows a primary check for a second.
private struct CopyMessageButton: View {
    let pasteboard: NSPasteboard
    var title: LocalizedStringKey = "Copy message"
    var symbol = "doc.on.doc"
    let text: () -> String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var copied = false

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        Button {
            guard !copied, let text = text() else { return }
            pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else { return }
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1))
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : symbol)
                .t3Font(size: 11, weight: copied ? .semibold : .regular)
        }
        .buttonStyle(T3IconButtonStyle(size: 24, foreground: copied ? palette.primary : nil))
        .help(copied ? Text("Copied") : Text(title))
        .accessibilityLabel(Text(title))
    }
}

/// TimelineUserMessageRow folds a message taller than 352pt to 176pt with a fade and a Show full message toggle.
private struct CollapsibleUserText<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var height: CGFloat = 0
    @State private var expanded = false

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let collapsible = height >= 352
        let folded = collapsible && !expanded
        VStack(alignment: .trailing, spacing: 6) {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                .frame(maxHeight: folded ? 176 : nil, alignment: .top)
                .clipped()
                .mask {
                    VStack(spacing: 0) {
                        Color.black
                        if folded {
                            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 28)
                        }
                    }
                }
            if collapsible {
                Button(expanded ? "Show less" : "Show full message") { expanded.toggle() }
                    .buttonStyle(T3TextLinkStyle(color: palette.mutedForeground))
                    .t3Font(size: 12, weight: .medium)
                    .accessibilityIdentifier("toggle-full-message")
            }
        }
    }
}

/// Proposes up to 80% of the lane width to a user bubble or single-image collage and aligns it trailing, so
/// resizing the window lays the row out without invalidating `TranscriptMessageRow`.
private struct UserBubbleWidthLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let limit = proposal.width.map { max(0, $0 * 0.8) }
        let fitted = subview.sizeThatFits(ProposedViewSize(width: limit, height: proposal.height))
        return CGSize(width: proposal.width ?? fitted.width, height: fitted.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        let limit = max(0, bounds.width * 0.8)
        let fitted = subview.sizeThatFits(ProposedViewSize(width: limit, height: bounds.height))
        let width = min(limit, fitted.width)
        subview.place(at: CGPoint(x: bounds.maxX - width, y: bounds.minY), anchor: .topLeading,
                      proposal: ProposedViewSize(width: width, height: fitted.height))
    }
}

/// The images of a sent message, outside its bubble: one image 192pt tall, two side by side in 320pt,
/// three as a large image beside two, four or more in two columns, 1pt apart.
private struct SentImageCollage<Tile: View>: View {
    let images: [SentAttachment]
    @ViewBuilder let tile: (SentAttachment) -> Tile
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            switch images.count {
            case 1:
                tile(images[0])
                    .frame(height: 192)
                    .frame(minWidth: 96, maxWidth: .infinity)
            case 2:
                HStack(spacing: 1) {
                    ForEach(images) { tile($0).frame(width: 159.5, height: 192).clipped() }
                }
            case 3:
                HStack(spacing: 1) {
                    tile(images[0]).frame(width: 191.5, height: 193).clipped()
                    VStack(spacing: 1) {
                        ForEach(images.dropFirst()) { tile($0).frame(width: 127.5, height: 96).clipped() }
                    }
                }
            default:
                LazyVGrid(columns: [GridItem(.fixed(159.5), spacing: 1), GridItem(.fixed(159.5), spacing: 1)], spacing: 1) {
                    ForEach(images) { tile($0).frame(width: 159.5, height: 96).clipped() }
                }
                .frame(width: 320)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.09))
                .allowsHitTesting(false)
        }
    }
}

private struct SentImageTile: View {
    let load: () async -> ComposerAttachment.Payload?
    @State private var raster: NSImage?

    var body: some View {
        Group {
            if let raster {
                Image(nsImage: raster).resizable().scaledToFill()
            } else {
                ZStack {
                    Rectangle().fill(.quaternary)
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
        }
        .contentShape(Rectangle())
        .task {
            guard let payload = await load(), !Task.isCancelled else { return }
            raster = ComposerAttachment.preview(payload, maximumSize: 640)
        }
    }
}
