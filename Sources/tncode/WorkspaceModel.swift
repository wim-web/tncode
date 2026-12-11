import AppKit
import Combine
import Foundation

@MainActor
final class WorkspaceModel: ObservableObject {
    enum SidebarCommand { case newThread, newScratchThread, commandPalette }
    let sidebarCommand = PassthroughSubject<SidebarCommand, Never>()
    let composerDidSubmit = PassthroughSubject<UUID, Never>()

    enum NavigationDirection: Hashable {
        case back, forward

        var opposite: Self { self == .back ? .forward : .back }
    }

    private enum NavigationChange {
        case visit, replace, traverse(NavigationDirection)
    }

    private enum NavigationDestination: Equatable {
        case home
        case thread(projectID: UUID, threadID: UUID)

        init?(in workspace: Workspace) {
            guard let project = workspace.activeProject else {
                self = .home
                return
            }
            guard let threadID = project.selectedConversation else { return nil }
            self = .thread(projectID: project.id, threadID: threadID)
        }

        func isAvailable(in workspace: Workspace) -> Bool {
            switch self {
            case .home: true
            case let .thread(projectID, threadID):
                workspace.projects.first { $0.id == projectID && $0.detached != true }?
                    .conversations.contains { $0.id == threadID && !$0.archived } == true
            }
        }
    }

    enum Phase: Equatable {
        case closed, connecting, ready, running, stopping, stopTimedOut

        var canStop: Bool { self == .running || self == .stopTimedOut }
        var isRunning: Bool { canStop || self == .stopping }
    }

    struct ErrorNotice {
        let id = UUID()
        let threadID: UUID?
        let message: String
        var isDismissed = false
    }

    private struct QueueEdit {
        let id: UUID
        let sessionID = UUID()
        var text: String
        var attachments: [ComposerAttachment]?
    }

    /// What views read from the composer's text while it is open: whether it is empty (`hasDraftContent`) or blank
    /// (the send, queue and steer buttons) and whether it is a `/side` command (`sideChatCommand`).
    private struct ComposerTextFacts: Equatable {
        let isEmpty: Bool
        let isBlank: Bool
        let startsSideChat: Bool

        init(_ text: String) {
            isEmpty = text.isEmpty
            isBlank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            startsSideChat = SideChat.command(in: text) != nil
        }
    }

    private struct QueueDelivery {
        var paused = true
        var mode = PiInputMode.waiting
        var inFlight: Set<UUID> = []
        var skipAfterTurn: UUID?
    }

    private struct SnoozeUndo {
        let deadlines: [ThreadSnoozeTarget: Date]
        let expiresAt: Date
    }

    private struct ForkRequest {
        let destination: PendingConversationHistory
        let child: Conversation
    }

    private struct RewindOpening {
        let scope: DraftProjectScope
        let historyIDs: [String]
        let composerRevision: Int
        let attachments: [ComposerAttachment]
        let model: ModelSettings
        let resend: Bool
    }

    struct PendingAgentQuestion {
        let request: AgentQuestionRequest
        var submitting = false
        var error: String?
    }

    enum BackgroundTurnStatus: Equatable {
        case working, pendingApproval, awaitingInput
    }

    private struct ThreadKey: Hashable {
        let projectID: UUID
        let threadID: UUID
    }

    private struct ThreadTitleRequest {
        let id: UUID
        let originalTitle: String
        let model: ModelSettings
        let runtimePreferences: AgentRuntime
        let task: Task<Void, Never>
    }

    /// A turn left running when its thread was switched away from. Pi finishes it on its own; opening the
    /// thread again before then picks the turn up where it is.
    private final class ParkedTurn {
        let thread: ThreadKey
        var worker: any PiConnection
        let model: ModelSettings?
        var permission: ToolPermission
        var permissionSource: ToolPermissionResolution.Source?
        let turnID: UUID
        var phase: Phase
        var messages: [ChatMessage]
        var partial: String
        var activity: String
        var approval: ToolApproval?
        var question: PendingAgentQuestion?
        var queueDelivery: QueueDelivery
        var supportsImages: Bool
        var error: String?

        init(thread: ThreadKey, worker: any PiConnection, model: ModelSettings?, permission: ToolPermission, turnID: UUID, phase: Phase,
             messages: [ChatMessage], partial: String, activity: String, approval: ToolApproval?,
             question: PendingAgentQuestion?, queueDelivery: QueueDelivery, supportsImages: Bool) {
            self.thread = thread
            self.worker = worker
            self.model = model
            self.permission = permission
            self.turnID = turnID
            self.phase = phase
            self.messages = messages
            self.partial = partial
            self.activity = activity
            self.approval = approval
            self.question = question
            self.queueDelivery = queueDelivery
            self.supportsImages = supportsImages
        }

        var status: BackgroundTurnStatus {
            if approval != nil { return .pendingApproval }
            return question != nil ? .awaitingInput : .working
        }
    }

    /// An agent with no turn running, kept after its thread was left because it still runs background commands or
    /// subagents, which would end with its process. T3 Code keeps a thread's session when another thread opens; here
    /// the agent closes once that work ends. Opening the thread, or a turn that starts in it, takes the agent over.
    private final class LingeringAgent {
        let thread: ThreadKey
        let worker: any PiConnection
        let model: ModelSettings?
        let permission: ToolPermission
        var messages: [ChatMessage]
        let supportsImages: Bool

        init(thread: ThreadKey, worker: any PiConnection, model: ModelSettings?, permission: ToolPermission,
             messages: [ChatMessage], supportsImages: Bool) {
            self.thread = thread
            self.worker = worker
            self.model = model
            self.permission = permission
            self.messages = messages
            self.supportsImages = supportsImages
        }
    }

    /// Composer edits publish changes to the controls that depend on the text.
    @SelectivelyPublished private(set) var workspace = Workspace()
    @Published private(set) var phase: Phase = .closed
    @Published private(set) var messages: [ChatMessage] = [] {
        // Anything else put here is the worker's history or a reset.
        didSet {
            showsTranscriptSnapshot = false
            messagesRevision &+= 1
        }
    }
    /// Monotonically increases whenever `messages` is reassigned, letting the native transcript view detect
    /// unchanged message lists in O(1) without comparing every message's text.
    private(set) var messagesRevision: UInt64 = 0
    /// `messages` is the thread's saved `TranscriptSnapshot`, shown while its worker opens the thread.
    private var showsTranscriptSnapshot = false
    /// The streaming reply and the running tool change with every chunk, so only the views that show them observe
    /// `stream`. Everything else reads `isStreamingReply`.
    let stream = TranscriptStream()
    var partial: String { stream.partial }
    var activity: String { stream.activity }
    /// Whether `partial` holds a reply. It changes when a reply starts and ends, not with each chunk.
    @Published private(set) var isStreamingReply = false
    @Published private(set) var pendingToolApproval: ToolApproval?
    @Published private(set) var pendingAgentQuestion: PendingAgentQuestion?
    /// Pi's commands and skills for the composer's `/` and `$` menus, from the last session opened in each folder.
    @Published private(set) var piCommandsByDirectory: [String: [PiCommand]] = [:]
    /// Lines Pi added to turns while the app was open: extension notifications and the app's own notices.
    @Published private(set) var threadNotices: [UUID: [ThreadNotice]] = [:]
    /// Status text the open thread's extensions publish, shown above the composer as in T3 Code.
    @Published private(set) var extensionStatuses: [ExtensionStatus] = []
    /// Each thread's latest context reading and compaction, on the provider that reported them, for Thread details'
    /// context window. Saved with the workspace (context-usage.json) as T3 Code keeps them with the thread.
    @Published private(set) var threadContextRecords: [UUID: ThreadContextRecord] = [:]
    /// The context windows each agent reported by model id while the app runs, which threads it opens later read
    /// from their first reading (T3 Code's reportedContextWindows, per provider instance).
    private var reportedContextWindows: [Provider: [String: Int]] = [:]
    private var contextUsageSave: Task<Void, Never>?
    /// Claude threads waiting to compact shortly before their prompt cache expires, one timer each, as T3 Code's
    /// IdleCompactionService keeps them: in memory, so quitting drops the ones still waiting.
    private var idleCompactionTimers: [UUID: Task<Void, Never>] = [:]
    /// Background threads whose worker starts for a compaction before the cache expires.
    private var idleCompactionStarts: Set<UUID> = []
    /// Background threads whose worker starts to send their next queued message, by the message it sends.
    private var queueBackgroundStarts: [UUID: UUID] = [:]
    /// Threads whose running turn is an idle compaction: T3 Code's silent run, which the sidebar does not show as work
    /// and which leaves no Done behind unless it fails.
    @Published private(set) var silentCompactionThreads: Set<UUID> = []
    /// Threads whose next message keeps its full history instead of compacting first (the composer's Keep).
    @Published private(set) var keepFullHistoryThreads: Set<UUID> = []
    /// Threads whose next message starts a fresh Pi context, armed with `/clear`.
    @Published private(set) var freshSessionThreads: Set<UUID> = []
    @Published private(set) var gitMutationInProgress = false
    @Published private(set) var preparingWorktree = false
    @Published private(set) var repositoryRevision = 0
    @Published var changesIgnoreWhitespaceOverride: Bool?
    @Published private(set) var composerSaveError: String?
    @Published private(set) var supportsImageInput = false
    /// Pi reopens the thread on a newly chosen model, effort or permission mode.
    @Published private var reopeningForSettings = false
    /// A send made while Pi reopens on new settings, delivered once it is ready.
    private var sendsAfterReopening = false
    @Published var showingQuitSaveFailure = false
    @Published private(set) var quitFileSaveError: String?
    @Published private(set) var snoozeClock: Date
    @Published private(set) var snoozeUndoCount = 0
    @Published private(set) var sideChatToOpen: SideChatOpenRequest?
    @Published private var sideChatSessions: [SideChatScope: SideChatSession] = [:]
    /// Threads open in a right panel tab beside the main view, by thread.
    @Published private var threadPanelSessions: [UUID: ThreadPanelSession] = [:]
    /// Threads a paired device shows (RemoteAccess), by thread: kept current the way the panel's sessions are.
    private var remoteThreadSessions: [UUID: ThreadPanelSession] = [:]
    /// Messages sent from a panel's composer, waiting for their thread's background worker to open.
    private var threadPanelPrompts: [UUID: String] = [:]
    /// The conversations of the agents' own subagents (provider-subagents.mjs) while the app runs, by child thread;
    /// each is saved as its thread's transcript snapshot.
    private var subagentTranscripts: [UUID: [ChatMessage]] = [:]
    /// What each working provider subagent is doing now, by child thread.
    private var subagentActivity: [UUID: String] = [:]
    /// The provider subagents at work now: each child thread's parent, by child thread. Published for the sidebar's
    /// Waiting status and subagent count.
    @Published private var workingSubagentThreads: [UUID: UUID] = [:]
    /// Each working provider subagent's latest line of progress, by child thread.
    @Published private(set) var liveSubagentProgress: [UUID: String] = [:]
    /// The background shells each thread's agent runs now (T3 Code's pending background tasks), by thread.
    @Published private(set) var agentBackgroundTasks: [UUID: [AgentBackgroundTask]] = [:]
    /// T3 Code's Stop on background work in a thread: what it asked to stop, until that goes or `retryAt` passes, when
    /// Stop can be pressed again.
    private struct BackgroundWorkStop {
        let threadID: UUID
        let ids: Set<String>
        let retryAt: Date
    }
    @Published private var backgroundWorkStop: BackgroundWorkStop?
    private var backgroundWorkStopExpiry: Task<Void, Never>?
    /// The provider subagents their parent's agent can stop now (Claude Code's stop_task), by child thread.
    @Published private(set) var stoppableSubagents: Set<UUID> = []
    let fileSaves = WorkspaceFileSaves()
    private let now: () -> Date
    private var snoozeTimer: Timer?
    /// Removes secret card files a day after they were written, as T3 Code sweeps its own every hour.
    private var secretSweepTimer: Timer?
    private(set) var nextSnoozeUpdate: Date?
    private var snoozeUndo: SnoozeUndo?
    private var composerDirty = false
    /// All pending edits are already visible in their composers and need only a disk write.
    private var unsavedIsTypedDraft = false
    private var worktreeTask: Task<Void, Never>?
    private var projectCloneTask: Task<Void, Error>?
    private var composerSave: Task<Void, Never>?
    private var composerCredential: (account: String, key: String?)?
    private var composerDraftGenerations: [UUID: UUID] = [:]
    @Published private var pendingAttachmentImports: [ComposerAttachmentTarget: Int] = [:]
    private(set) var threadSelectionRevision = 0
    private var selectedDraftListing: OpenDraftListing?
    lazy var gitHubIssueSessions = GitHubIssueSessions { [weak self] in
        guard let store = self?.store else { throw WorkspaceError("Could not open the workspace.") }
        return store
    }
    lazy var pullRequestPanels = PullRequestPanelSessions(root: root)
    private var navigationHistory: [NavigationDirection: [NavigationDestination]] = [:]
    private var promotedDraftLinks: [UUID: UUID] = [:]
    private var fileMentionDrag: FileMentionDrag?

    private struct FileMentionDrag {
        let id = UUID()
        let file: WorkspaceFileTarget
        let scope: DraftProjectScope
        let composer: ComposerAttachmentTarget
    }

    private(set) var composerRevision = 0
    /// Quiet for a typed character, as `workspace` is.
    @SelectivelyPublished private var queueEdit: QueueEdit? = nil {
        didSet {
            if oldValue?.sessionID != queueEdit?.sessionID {
                fileMentionDrag = nil
                composerRevision += 1
            }
        }
    }
    @Published private var queueDelivery = QueueDelivery()
    @Published private var forkRequest: ForkRequest?
    @Published private var rewindRequest: UUID?
    private var rewindPreparation: CheckedContinuation<Void, Error>?
    private var sendsRewindPreparation = false
    private var rewindOpening: RewindOpening?

    var draft: String {
        get { queueEdit?.text ?? conversation?.composerText ?? "" }
        set {
            guard let id = conversation?.id else { return }
            editDraft(newValue, in: id)
        }
    }

    @discardableResult
    func editDraft(_ text: String, in threadID: UUID, preserveDraftOnCredentialMatch: Bool = false) -> Bool {
        guard canUseQueue, let conversation, conversation.id == threadID, text != draft,
              let p = selectedProjectIndex,
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == threadID }) else { return false }
        var text = text
        if !text.isEmpty {
            do {
                let account = ((try? effectiveModel.validated()) ?? effectiveModel).account
                if composerCredential?.account != account {
                    composerCredential = (account, try credentialSecret(account))
                }
                if let key = composerCredential?.key, !key.isEmpty, text.contains(key) {
                    error = String(localized: "Enter your API key in Settings › Providers.")
                    guard !preserveDraftOnCredentialMatch else { return false }
                    text = ""
                }
            } catch {
                self.error = error.localizedDescription
                return false
            }
        }
        composerRevision += 1
        // The field already shows what was typed, so the views hear of it only when a fact they show changes.
        if ComposerTextFacts(text) != ComposerTextFacts(draft) { objectWillChange.send() }
        if queueEdit != nil {
            _queueEdit.quiet?.text = text
            return true
        }
        _workspace.quiet.projects[p].conversations[t].composerText = text.isEmpty ? nil : text
        for session in sideChatSessions.values where session.scope.parentID == threadID {
            session.emptySlash = nil
        }
        if let sideChats = workspace.projects[p].conversations[t].sideChats,
           sideChats.contains(where: { $0.sourceDraft != nil }) {
            workspace.projects[p].conversations[t].sideChats = sideChats.map {
                var child = $0
                child.sourceDraft = nil
                return child
            }
        }
        scheduleComposerSave(typedDraft: true)
        return true
    }

    /// A typed draft can save quietly when the views already show its changes.
    private func scheduleComposerSave(typedDraft: Bool = false) {
        unsavedIsTypedDraft = typedDraft && (!composerDirty || unsavedIsTypedDraft)
        composerDirty = true
        composerSave?.cancel()
        composerSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) }
            catch { return }
            self?.saveScheduledComposer()
        }
    }

    /// A pause in typing writes the draft without rebuilding the window in the middle of the next word.
    private func saveScheduledComposer() {
        guard composerDirty, unsavedIsTypedDraft, failedStartupDraftProject == nil, let store else {
            savePendingComposer()
            return
        }
        var saved = workspace
        saved.removeAutomationsOfMissingThreads()
        guard saved.automationTasks?.count == workspace.automationTasks?.count else {
            savePendingComposer()
            return
        }
        do {
            try store.save(saved)
            composerSave = nil
            composerDirty = false
            composerCredential = nil
            if composerSaveError != nil { composerSaveError = nil }
        } catch {
            composerSaveError = error.localizedDescription
        }
    }

    func canAddFileMention(from location: WorkspaceFilesLocation) -> Bool {
        guard canUseQueue, pendingAgentQuestion == nil, let conversation, let project else { return false }
        return WorkspaceFilesLocation(thread: conversation, project: project) == location
    }

    func addFileMention(_ target: WorkspaceFileTarget) throws -> Bool {
        guard canAddFileMention(from: target.location) else {
            throw WorkspaceError("The chat isn’t ready to accept input right now.")
        }
        let mention = try target.composerMention()
        return editDraft(WorkspaceFileMention.append(mention, to: draft), in: target.location.threadID,
                         preserveDraftOnCredentialMatch: true)
    }

    func beginFileMentionDrag(_ file: WorkspaceFileTarget) -> NSItemProvider? {
        guard canAddFileMention(from: file.location), let scope = draftProjectScope else { return nil }
        let drag = FileMentionDrag(file: file, scope: scope, composer: attachmentTarget(for: scope.threadID))
        fileMentionDrag = drag
        return WorkspaceFileMentionDrag.itemProvider(drag.id)
    }

    func canDropFileMention(_ id: UUID, in composer: ComposerAttachmentTarget) -> Bool {
        guard let drag = fileMentionDrag, drag.id == id, drag.scope == draftProjectScope,
              drag.composer == composer, composer == attachmentTarget(for: composer.threadID) else { return false }
        return canAddFileMention(from: drag.file.location)
    }

    func dropFileMention(_ id: UUID, in composer: ComposerAttachmentTarget) -> Bool {
        guard canDropFileMention(id, in: composer), let drag = fileMentionDrag else { return false }
        fileMentionDrag = nil
        do {
            return try addFileMention(drag.file)
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func savePendingComposer() -> Bool {
        guard composerDirty else { return true }
        do {
            try persist(workspace)
            return true
        } catch {
            composerSaveError = error.localizedDescription
            return false
        }
    }

    func savePendingEditsForQuit() -> Bool {
        let composerSaved = savePendingComposer()
        quitFileSaveError = fileSaves.flushAll()
        return composerSaved && quitFileSaveError == nil
    }

    var editingQueuedMessageID: UUID? { queueEdit?.id }
    func attachmentTarget(for threadID: UUID) -> ComposerAttachmentTarget {
        .init(threadID: threadID, queueEditID: conversation?.id == threadID ? queueEdit?.sessionID : nil,
              draftGeneration: composerDraftGenerations[threadID])
    }

    func isCurrentAttachmentTarget(_ target: ComposerAttachmentTarget) -> Bool {
        switch target.destination {
        case .thread(let id, _):
            return conversation?.id == id && target == attachmentTarget(for: id)
        case .sideChat(let scope):
            return target == sideChatAttachmentTarget(scope)
        }
    }

    func canReceiveAttachments(in target: ComposerAttachmentTarget) -> Bool {
        guard isCurrentAttachmentTarget(target) else { return false }
        switch target.destination {
        case .thread: return canEditAttachments
        case .sideChat(let scope): return sideChat(scope)?.submissionID == nil
        }
    }

    func attachments(in target: ComposerAttachmentTarget) -> [ComposerAttachment] {
        guard isCurrentAttachmentTarget(target) else { return [] }
        switch target.destination {
        case .thread: return composerAttachments
        case .sideChat(let scope): return sideChat(scope)?.attachments ?? []
        }
    }

    func attachmentSendError(in target: ComposerAttachmentTarget) -> String? {
        switch target.destination {
        case .thread: return attachmentSendError(for: attachments(in: target))
        case .sideChat(let scope):
            guard let session = activeSideChatSession(scope) else { return nil }
            return attachmentSendError(for: attachments(in: target),
                                       supportsImages: !(session.phase == .ready || session.phase.isRunning) || session.supportsImages)
        }
    }

    @discardableResult
    func receiveAttachments(_ items: [NSPasteboardItem], in target: ComposerAttachmentTarget) -> Bool {
        guard canReceiveAttachments(in: target) else { return false }
        let inputs = ComposerAttachmentInput.readAttachments(from: items)
        return !inputs.isEmpty && attach(inputs, to: target)
    }

    func reportAttachmentError(_ message: String, in target: ComposerAttachmentTarget) {
        switch target.destination {
        case .thread: error = message
        case .sideChat(let scope): sideChatSessions[scope]?.error = message
        }
    }

    var composerAttachments: [ComposerAttachment] {
        if let queueEdit { return queueEdit.attachments ?? [] }
        return conversation?.composerAttachments ?? []
    }

    func readSentImage(threadID: UUID, messageID: String, attachmentID: UUID) async -> ComposerAttachment.Payload? {
        await readSentAttachment(.readSentImage, threadID: threadID, messageID: messageID, attachmentID: attachmentID)
    }

    func readSentFile(threadID: UUID, messageID: String, attachmentID: UUID) async -> ComposerAttachment.Payload? {
        guard sentTextFile(threadID: threadID, messageID: messageID, attachmentID: attachmentID) != nil else { return nil }
        let payload = await readSentAttachment(.readSentFile, threadID: threadID, messageID: messageID, attachmentID: attachmentID)
        return payload?.text == nil ? nil : payload
    }

    private func sendSentAttachmentReads(to worker: any PiConnection) {
        let reads = sentAttachmentReadsAfterOpening
        sentAttachmentReadsAfterOpening.removeAll()
        for read in reads where sentAttachmentRequests[read.requestID] != nil {
            do {
                try worker.send(read)
            } catch {
                sentAttachmentRequests.removeValue(forKey: read.requestID)?.resume(returning: nil)
            }
        }
    }

    func sentTextFile(threadID: UUID, messageID: String, attachmentID: UUID) -> SentAttachment? {
        guard conversation?.id == threadID else { return nil }
        return messages.first { $0.id == messageID && $0.role == .user }?
            .attachments?.first { $0.id == attachmentID && $0.hasText == true }
    }

    private func readSentAttachment(_ kind: ReadSentAttachment.Kind, threadID: UUID,
                                    messageID: String, attachmentID: UUID,
                                    timeout: Duration? = nil) async -> ComposerAttachment.Payload? {
        guard let process, conversation?.id == threadID, !Task.isCancelled else { return nil }
        let request = ReadSentAttachment(type: kind, requestID: UUID(), messageID: messageID, attachmentID: attachmentID)
        let revision = threadSelectionRevision
        let timeoutTask = timeout.map { duration in
            Task { [weak self] in
                do { try await Task.sleep(for: duration) } catch { return }
                self?.sentAttachmentRequests.removeValue(forKey: request.requestID)?.resume(returning: nil)
            }
        }
        defer { timeoutTask?.cancel() }
        let payload: ComposerAttachment.Payload? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                sentAttachmentRequests[request.requestID] = continuation
                // A worker answers once it has opened the thread; a snapshot shows the transcript before that.
                if phase == .connecting {
                    sentAttachmentReadsAfterOpening.append(request)
                    return
                }
                do {
                    try process.send(request)
                } catch {
                    sentAttachmentRequests.removeValue(forKey: request.requestID)?.resume(returning: nil)
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.sentAttachmentRequests.removeValue(forKey: request.requestID)?.resume(returning: nil)
            }
        }
        return revision == threadSelectionRevision && !Task.isCancelled ? payload : nil
    }

    var canEditAttachments: Bool { canUseQueue }
    var attachmentSendError: String? { attachmentSendError(for: composerAttachments) }

    var stashedPrompts: [StashedPrompt] { workspace.stashedPrompts ?? [] }
    var canMoveStashedPrompt: Bool { canUseQueue && queueEdit == nil && pendingAgentQuestion == nil }
    var hasStashablePrompt: Bool { !StashedPrompt.trimmed(draft).isEmpty || !composerAttachments.isEmpty }
    var isImportingComposerAttachments: Bool {
        guard let id = conversation?.id else { return false }
        return pendingAttachmentImports[attachmentTarget(for: id)] != nil
    }

    /// Moves the composer's prompt to the stash. What stops it shows as T3 Code's stash toasts.
    @discardableResult
    func stashCurrentPrompt() -> Bool {
        guard canMoveStashedPrompt, let thread = conversation else { return false }
        guard !isImportingComposerAttachments else {
            toasts.add(.error, title: String(localized: "Wait for file uploads before stashing this prompt"))
            return false
        }
        guard hasStashablePrompt else { return false }
        let attachments = thread.composerAttachments ?? []
        guard attachments.allSatisfy({ $0.payload != nil }) else {
            toasts.add(.error, title: String(localized: "Attach dropped files again or remove them before stashing"))
            return false
        }
        // Never discard a stashed prompt to make room; the composer stays as it is.
        let limit = StashedPrompt.maxCount
        guard stashedPrompts.count < limit else {
            toasts.add(.warning, title: String(localized: "Stash is full"),
                       description: String(localized: "The stash holds \(limit) prompts. Restore or delete one to make room; the composer was left as-is."),
                       hideCopyButton: true)
            return false
        }
        let prompt = StashedPrompt(prompt: StashedPrompt.trimmed(draft), attachments: attachments)
        return saveStash([prompt] + stashedPrompts, threadID: thread.id, text: "", attachments: [])
    }

    @discardableResult
    func restoreStashedPrompt(_ id: UUID, to scope: DraftProjectScope) -> Bool {
        guard canMoveStashedPrompt, draftProjectScope == scope, let thread = conversation,
              let entry = stashedPrompts.first(where: { $0.id == id }),
              attachmentImportsFinished() else { return false }

        var attachments = thread.composerAttachments ?? []
        for attachment in entry.attachments where !attachments.contains(attachment) {
            if attachments.contains(where: { $0.id == attachment.id }) {
                attachments.append(ComposerAttachment(name: attachment.name, payload: attachment.payload))
            } else {
                attachments.append(attachment)
            }
        }
        guard attachments.count <= ComposerAttachment.maxCount,
              attachments.reduce(0, { $0 + ($1.payload?.data.count ?? 0) }) <= ComposerAttachment.maxTotalBytes else {
            error = String(localized: "This prompt is still in the stash. Remove some composer attachments and try again.")
            return false
        }
        let text = entry.appending(to: draft)
        do {
            let key = try credentialSecret(((try? effectiveModel.validated()) ?? effectiveModel).account)
            if let key, !key.isEmpty {
                if entry.prompt.contains(key) || entry.attachments.contains(where: { $0.name.contains(key) }) {
                    throw WorkspaceError("Remove the API key before restoring this prompt.")
                }
                for attachment in entry.attachments {
                    try Self.validateAttachment(attachment.payload, key: key, alongside: [])
                }
            }
        } catch {
            self.error = error.localizedDescription
            return false
        }
        return saveStash(stashedPrompts.filter { $0.id != id }, threadID: thread.id, text: text, attachments: attachments)
    }

    @discardableResult
    func deleteStashedPrompt(_ id: UUID) -> Bool {
        guard stashedPrompts.contains(where: { $0.id == id }) else { return false }
        let entries = stashedPrompts.filter { $0.id != id }
        error = nil
        return save { $0.stashedPrompts = entries.isEmpty ? nil : entries }
    }

    private func saveStash(_ entries: [StashedPrompt], threadID: UUID, text: String,
                           attachments: [ComposerAttachment]) -> Bool {
        guard let p = selectedProjectIndex,
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == threadID }) else { return false }
        error = nil
        guard save({ workspace in
            workspace.stashedPrompts = entries.isEmpty ? nil : entries
            workspace.projects[p].conversations[t].composerText = text.isEmpty ? nil : text
            workspace.projects[p].conversations[t].composerAttachments = attachments.isEmpty ? nil : attachments
        }) else { return false }
        composerDraftGenerations[threadID] = UUID()
        return true
    }

    private func attachmentImportsFinished() -> Bool {
        guard !isImportingComposerAttachments else {
            error = String(localized: "Wait for attachments to finish pasting, then try again.")
            return false
        }
        return true
    }

    private func attachmentSendError(for attachments: [ComposerAttachment]) -> String? {
        attachmentSendError(for: attachments, supportsImages: !(phase == .ready || phase.isRunning) || supportsImageInput)
    }

    /// Why `attachments` cannot go out on a model that takes images or not, or nil.
    private func attachmentSendError(for attachments: [ComposerAttachment], supportsImages: Bool) -> String? {
        if attachments.contains(where: { $0.payload == nil }) {
            return String(localized: "Attach the unavailable files again or remove them to send.")
        }
        if !supportsImages && attachments.contains(where: { $0.payload?.isImage == true }) {
            return String(localized: "This model does not support image input. Choose an image-capable model or remove the images.")
        }
        return nil
    }

    // Return false to let the field editor replace its selection using AppKit.
    func foldPastedText(_ text: String, inlineLength: Int, in target: ComposerAttachmentTarget) -> Bool {
        guard canReceiveAttachments(in: target) else { return true }
        guard !text.isEmpty else { return false }
        if inlineLength <= ComposerAttachmentInput.inlinePasteUTF16Limit {
            let bytes = text.utf8.count
            let attachments = attachments(in: target)
            guard bytes >= ComposerAttachmentInput.pastedTextThreshold, bytes <= ComposerAttachment.maxTextBytes,
                  attachments.count < ComposerAttachment.maxCount, !text.utf8.contains(0),
                  attachments.reduce(bytes, { $0 + ($1.payload?.data.count ?? 0) }) <= ComposerAttachment.maxTotalBytes else {
                return false
            }
        }
        if attach([.pastedText(text)], to: target), let attachment = attachments(in: target).last {
            let size = ByteCountFormatter.string(fromByteCount: Int64(text.utf8.count), countStyle: .binary)
            toasts.add(.info, title: String(localized: "Large paste attached as \(attachment.name)"),
                       description: String(localized: "\(size) · Use \("⌘⇧V") to keep a large paste inline."))
        }
        return true
    }

    @discardableResult
    func attach(_ inputs: [ComposerAttachmentInput], to target: ComposerAttachmentTarget,
                replacing attachmentID: UUID? = nil) -> Bool {
        editAttachments(in: target) { attachments, settings in
            let key = try credentialSecret(((try? settings.validated()) ?? settings).account)
            let replacement = attachmentID.flatMap { id in attachments.firstIndex { $0.id == id } }
            guard attachmentID == nil || replacement != nil else { return }
            for input in inputs {
                guard replacement != nil || attachments.count < ComposerAttachment.maxCount else {
                    throw WorkspaceError(String(localized: "Attach up to \(ComposerAttachment.maxCount) files per message."))
                }
                let name = input.name(among: attachments)
                if let key, !key.isEmpty, name.contains(key) {
                    throw WorkspaceError("Enter your API key in Settings › Providers.")
                }
                let payload: ComposerAttachment.Payload?
                do {
                    payload = try input.load()
                } catch {
                    reportAttachmentError("\(name): \(error.localizedDescription)", in: target)
                    guard replacement == nil, input.keepsUnavailableFile(after: error) else { continue }
                    payload = nil
                }
                try Self.validateAttachment(payload, key: key, alongside: attachments.filter { $0.id != attachmentID })
                let storedName = input.nameForStorage(name, payload: payload)
                if storedName != name, let key, !key.isEmpty, storedName.contains(key) {
                    throw WorkspaceError("Enter your API key in Settings › Providers.")
                }
                let attachment = ComposerAttachment(id: attachmentID ?? UUID(), name: storedName, payload: payload)
                if let replacement {
                    attachments[replacement] = attachment
                    return
                }
                attachments.append(attachment)
            }
        }
    }

    func pasteAttachments(_ providers: [NSItemProvider], to target: ComposerAttachmentTarget) {
        guard canReceiveAttachments(in: target), !providers.isEmpty else { return }
        pendingAttachmentImports[target, default: 0] += 1
        let inputs = Array(providers.prefix(ComposerAttachment.maxCount + 1))
        Task {
            defer {
                let remaining = pendingAttachmentImports[target, default: 1] - 1
                pendingAttachmentImports[target] = remaining == 0 ? nil : remaining
            }
            var items: [ComposerAttachmentInput] = []
            for provider in inputs {
                let loaded = await withCheckedContinuation { continuation in
                    _ = provider.loadTransferable(type: ComposerAttachmentInput.self) { result in
                        continuation.resume(returning: result)
                    }
                }
                if case .success(let item) = loaded { items.append(item) }
            }
            if case .sideChat = target.destination, !canReceiveAttachments(in: target) { return }
            let attached = !items.isEmpty && attach(items, to: target)
            switch target.destination {
            case .thread:
                guard conversation?.id == target.threadID, error == nil else { return }
            case .sideChat(let scope):
                guard activeSideChatSession(scope)?.error == nil else { return }
            }
            if items.count < inputs.count {
                reportAttachmentError(String(localized: "Some pasted files or images could not be read."), in: target)
            } else if !attached && !items.isEmpty {
                reportAttachmentError(String(localized: "The attachment target is no longer editable."), in: target)
            }
        }
    }

    func removeAttachment(_ id: UUID, in target: ComposerAttachmentTarget) {
        _ = editAttachments(in: target) { attachments, _ in attachments.removeAll { $0.id == id } }
    }

    private static func validateAttachment(_ payload: ComposerAttachment.Payload?, key: String?,
                                           alongside attachments: [ComposerAttachment]) throws {
        guard let payload else { return }
        let total = attachments.reduce(payload.data.count) { $0 + ($1.payload?.data.count ?? 0) }
        guard total <= ComposerAttachment.maxTotalBytes else { throw WorkspaceError("Attachments must total 20 MB or less.") }
        if let key, !key.isEmpty, !payload.isImage, String(decoding: payload.data, as: UTF8.self).contains(key) {
            throw WorkspaceError("Enter your API key in Settings › Providers.")
        }
    }

    private func editAttachments(in target: ComposerAttachmentTarget,
                                 _ edit: (inout [ComposerAttachment], ModelSettings) throws -> Void) -> Bool {
        if case .sideChat(let scope) = target.destination {
            guard canReceiveAttachments(in: target), let child = sideChat(scope),
                  let session = activeSideChatSession(scope) else { return false }
            let original = child.attachments ?? []
            var attachments = original
            if session.phase != .closed { session.error = nil }
            do { try edit(&attachments, child.model) }
            catch { session.error = error.localizedDescription }
            guard attachments != original else { return false }
            do {
                try saveSideChat(scope) { $0.attachments = attachments.isEmpty ? nil : attachments }
                return true
            } catch {
                session.error = error.localizedDescription
                return false
            }
        }
        guard let p = workspace.projects.firstIndex(where: {
            $0.detached != true && $0.conversations.contains { $0.id == target.threadID }
        }), let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == target.threadID }) else { return false }
        let project = workspace.projects[p]
        let thread = project.conversations[t]
        guard target.draftGeneration == composerDraftGenerations[thread.id],
              !thread.archived, thread.importedPiSessionID == nil,
              thread.worktreeLaunch == nil, thread.composerSubmission == nil else { return false }
        if let id = target.queueEditID {
            guard conversation?.id == thread.id, queueEdit?.sessionID == id else { return false }
        }
        let original = target.queueEditID == nil ? thread.composerAttachments ?? [] : queueEdit?.attachments ?? []
        var attachments = original
        error = nil
        do { try edit(&attachments, modelSettings(for: thread, in: project)) }
        catch { self.error = error.localizedDescription }
        guard attachments != original else { return false }
        let updated = attachments.isEmpty ? nil : attachments
        if target.queueEditID != nil {
            queueEdit?.attachments = updated
        } else {
            workspace.projects[p].conversations[t].composerAttachments = updated
            composerDirty = true
            unsavedIsTypedDraft = false
            savePendingComposer()
        }
        return true
    }
    var queuedMessages: [QueuedMessage] {
        guard let queue = conversation?.queuedMessages, !queue.isEmpty else { return [] }
        let recorded = Set(messages.compactMap(\.queuedID))
        return queue.filter {
            !recorded.contains($0.id) && !queueDelivery.inFlight.contains($0.id)
        }
    }
    var queuePaused: Bool { queueDelivery.paused }
    var canEditQueue: Bool { canUseQueue && phase != .connecting && !hasPendingHistoryChange }
    var canStartEditingQueuedMessage: Bool { canEditQueue && queueEdit == nil && pendingAgentQuestion == nil }
    var canSteer: Bool { phase == .running && queueDelivery.mode == .steer && pendingAgentQuestion == nil }
    var canSkipCompaction: Bool { phase == .running && queueDelivery.mode == .compacting }
    var canStartQueuedMessage: Bool { phase == .ready && !operationsInProgress && canUseQueue }
    var canQueueDraft: Bool {
        sideChatCommand == nil && canUseQueue && queueEdit == nil && hasPrompt && attachmentSendError == nil &&
            (phase == .running || (canStartQueuedMessage && !queuedMessages.isEmpty))
    }
    var canUpdateQueuedMessage: Bool {
        queueEdit != nil && sideChatCommand == nil && hasPrompt && attachmentSendError == nil
    }
    private var canUseQueue: Bool {
        conversation?.archived == false && conversation?.importedPiSessionID == nil &&
            conversation?.worktreeLaunch == nil && conversation?.composerSubmission == nil
    }
    private var promptText: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasPrompt: Bool { !promptText.isEmpty || !composerAttachments.isEmpty }

    func searchMessages(_ search: SidebarMessageSearch) async throws -> [UUID: SidebarMessageSearch.Match] {
        guard let root = store?.root else { return [:] }
        return try await search.matches(in: root)
    }

    @Published private(set) var errorNotice: ErrorNotice?
    /// T3 Code's toasts for this window, drawn over the workspace and Settings.
    let toasts = ToastCenter()
    /// The failure toasts of Merge back and Disconnect agent session, closed when the action is tried again.
    private var mergeBackFailureToast: UUID?
    private var disconnectFailureToast: UUID?
    @Published var threadLinkError: String?
    @Published var promptLinkReview: PromptLinkReview?
    private var lastOpenedPromptLink: PromptLinkReview?
    @Published private(set) var startupFailure: WorkspaceStoreError?
    @Published private(set) var failedStartupDraftProject: UUID?
    @Published var settingsRequest: SettingsRequest?
    @Published private(set) var showingWelcome = false
    @Published var showArchive = false
    @Published var projectPicker: ProjectPickerRequest?
    @Published var showingCommandPalette = false
    @Published var threadFind: ThreadFindSession?

    var error: String? {
        get { errorNotice?.message }
        set { errorNotice = newValue.map { ErrorNotice(threadID: conversation?.id, message: $0) } }
    }

    func dismissError(_ notice: ErrorNotice) {
        guard let threadID = notice.threadID, threadID == conversation?.id,
              errorNotice?.id == notice.id, errorNotice?.isDismissed == false else { return }
        errorNotice?.isDismissed = true
    }

    let root: URL
    private var store: WorkspaceStore?
    private let vault: KeyVault
    let piLogins: PiSavedLogins
    /// Subscription limits of the signed-in Pi accounts, for Usage › Limits and the composer's limits panel.
    let providerLimits: ProviderLimitsStore
    /// The app's own updates from GitHub releases (the sidebar's update button and Settings › About).
    let appUpdater: AppUpdater
    /// keybindings.json, merged with the default keybindings (Settings › Keybindings).
    let keybindings: KeybindingStore
    /// Finds the `tailscale` command for remote access. A verification run with its own workspace is given none, so
    /// it never changes the user's Tailscale.
    var findRemoteTailscale: @MainActor () -> TailscaleCLI? = {
        TailscaleCLI(searchPath: LoginShellEnvironment.available["PATH"])
    }
    private var loadedRemoteAccess: RemoteAccess?
    /// Settings › Remote access. Made when first asked for, so a model that never is starts no server.
    var remoteAccess: RemoteAccess {
        if let loadedRemoteAccess { return loadedRemoteAccess }
        let access = RemoteAccess(root: root, model: self, findTailscale: findRemoteTailscale)
        loadedRemoteAccess = access
        return access
    }
    private var keybindingChanges: AnyCancellable?
    private let readCredential: (String) throws -> String?
    private let credentialExists: (String) throws -> Bool
    /// Starts Pi's helper: (config, working folder, the thread it works for).
    private let makeProcess: (URL, String, UUID?) throws -> any PiConnection
    /// Starts a helper for the agents that run on their own program: (script, working folder, the thread it works for).
    private let makeAgentProcess: (String, String, UUID?) throws -> any PiConnection
    private let makeGitHubReader: (String) -> GitHubReader
    private let makeGhq: () async -> GhqClient?
    private var process: (any PiConnection)?
    private var connectedModel: ModelSettings?
    private var connectedPermission: ToolPermission?
    private var connectedPermissionSource: ToolPermissionResolution.Source?
    /// The thread `process` was opened for.
    private var connectedThread: ThreadKey?
    private var threadTitleRequests: [ThreadKey: ThreadTitleRequest] = [:]
    /// Turns that keep running in Pi after their thread was left, by thread.
    private var parkedTurns: [UUID: ParkedTurn] = [:]
    /// Idle agents kept for their background work after their thread was left, by thread.
    private var lingeringAgents: [UUID: LingeringAgent] = [:]
    private var activeIssueCreations: Set<GitHubRepository> = []
    private var pullRequestCalls: [UUID: (PullRequestToolRequest, Task<Void, Never>)] = [:]
    private var delegationCalls: [UUID: (DelegationToolRequest, Task<Void, Never>)] = [:]
    private var delegationJobs: [UUID: Task<Void, Never>] = [:]
    private var delegationBackgroundStarts: Set<UUID> = []
    private var delegationStopTimers: [UUID: Task<Void, Never>] = [:]
    private var recoveredDelegation = false
    var remoteDelegationClient: (any RemoteDelegationClient)? {
        didSet { if recoveredDelegation { resumeRemoteDelegations() } }
    }
    private var appToolApprovals: [String: CheckedContinuation<Bool, Never>] = [:]
    private var pullRequestWatchLoop: Task<Void, Never>?
    private var pullRequestPoll: (task: Task<Void, Never>, checksAllThreads: Bool)?
    private var automationCalls: [UUID: (AutomationToolRequest, Task<Void, Never>)] = [:]
    private var automationLoop: Task<Void, Never>?
    private var automationGitHubPoll: Task<Void, Never>?
    private var nextAutomationPoll: Date?
    @Published private(set) var automationErrors: [UUID: String] = [:]
    /// A request to show the Scheduled tasks page. The workspace view opens the page and clears it.
    @Published var scheduledTasksRequest: ScheduledTasksRequest?
    @Published private var pullRequestStatuses: [GitHubPullRequestReference: (status: ThreadPullRequestStatus, checkedAt: Date)] = [:]
    @Published private var discoveredBranchLinks: (checkout: ThreadPullRequestDiscoveryRequest.Checkout, links: [ThreadPullRequestLink])?
    private var pullRequestStackReads: (checkout: ThreadPullRequestDiscoveryRequest.Checkout, results: [GitHubPullRequestReference: StackRead])?
    /// The selected checkout's branch lookup, shared by the views that ask for it at once.
    private var branchPullRequestLookup: (checkout: ThreadPullRequestDiscoveryRequest.Checkout, task: Task<GitHubPullRequestDetails?, Never>)?
    private var startingPullRequestWatches: [PullRequestWatchTarget: UUID] = [:]
    /// Errors from parked turns, shown when their thread is opened again.
    private var parkedErrors: [UUID: String] = [:]
    /// Threads with a turn running in the background, for the sidebar.
    @Published private(set) var backgroundTurns: [UUID: BackgroundTurnStatus] = [:]
    /// Whether the user can see the workspace window. T3 Code counts a visit to the open thread only while its window
    /// is visible and focused, so a turn that ends while the user is in another app still shows Done.
    private(set) var workspaceViewed = true
    /// When each thread's running turn started, for the sidebar's working time.
    private var turnStartTimes: [UUID: Date] = [:]
    private var modelCatalog: [Provider: [String: String]] = [:]
    /// Effort levels Pi reports for each model, by instance.
    private var modelThinkingLevels: [Provider: [String: [ModelSettings.ThinkingLevel]]] = [:]
    private var pendingThreadLink: (worker: any PiConnection, result: CheckedContinuation<Bool, Error>)?
    private var sentAttachmentRequests: [UUID: CheckedContinuation<ComposerAttachment.Payload?, Never>] = [:]
    /// Reads of sent attachments asked for while the worker opens the thread, sent once it is ready.
    private var sentAttachmentReadsAfterOpening: [ReadSentAttachment] = []
    private var activeTurnID: UUID?
    private var stopTimeout: Task<Void, Never>?
    /// A Disconnect agent session that waits for the open thread's turn to end before the agent's process closes.
    private struct AgentSessionDisconnect {
        let turnID: UUID
        /// Codex's turn ends interrupted, as Stop ends it, and the queue goes on; any other agent's turn fails.
        let interrupts: Bool
        /// Whether the queue was paused before the disconnect held it.
        let queuePaused: Bool
    }
    @Published private var agentSessionDisconnect: AgentSessionDisconnect?
    private var agentSessionDisconnectTimeout: Task<Void, Never>?
    /// What Codex, Claude and GitHub Copilot's programs reported (agent-status.mjs), for Settings › Providers and
    /// the model pickers, as T3 Code's provider status checks.
    @Published private(set) var agentStatuses: [Provider: AgentStatus] = [:]
    private var agentStatusCheck: (any PiConnection)?
    private var lastAgentCheckAt: Date?
    /// The providers the bundled Pi can use (pi-catalog.mjs), for Settings › Providers' Add provider and the pickers.
    @Published private(set) var piCatalog = PiCatalog.current
    private let makeCatalogHelper: @MainActor () throws -> PiJSONProcess<PiCatalogEvent>
    private var piCatalogCheck: PiJSONProcess<PiCatalogEvent>?

    init(root: URL, keychainService: String, now: @escaping () -> Date = Date.init,
         piAgentDirectory: URL = PiHistoryDiscovery.localAgentDirectory,
         credentialExists: ((String) throws -> Bool)? = nil,
         readCredential: ((String) throws -> String?)? = nil,
         makeProcess: ((URL, String) throws -> any PiConnection)? = nil,
         makeAgentProcess: ((String, String) throws -> any PiConnection)? = nil,
         providerLimits: ProviderLimitsStore? = nil,
         makeCatalogHelper: (@MainActor () throws -> PiJSONProcess<PiCatalogEvent>)? = nil,
         appBuild: AppBuild? = nil,
         makeGitHubReader: @escaping (String) -> GitHubReader = { GitHubReader(directory: $0) },
         makeGhq: @escaping () async -> GhqClient? = { await GhqClient.standard() }) {
        self.root = root
        self.now = now
        snoozeClock = now()
        let vault = KeyVault(service: keychainService)
        self.vault = vault
        let logins = PiSavedLogins(directory: piAgentDirectory)
        self.piLogins = logins
        self.providerLimits = providerLimits ?? ProviderLimitsStore(loginDirectory: logins.directory, now: now)
        appUpdater = AppUpdater(build: appBuild, directory: root.appendingPathComponent("updates", isDirectory: true))
        let readKey = readCredential ?? vault.read
        let keyExists = credentialExists ?? vault.exists
        self.readCredential = { account in
            // Pi's sign-ins live in Pi's folder; Codex, Claude and GitHub Copilot sign in with their own CLI.
            if account.hasPrefix("pi:") || Provider(rawValue: account)?.isAgent == true { return nil }
            return try readKey(account)
        }
        self.credentialExists = { account in
            if account.hasPrefix("pi:") { return logins.profiles().contains { $0.account == account } }
            return try keyExists(account)
        }
        self.makeProcess = makeProcess.map { make in { config, cwd, _ in try make(config, cwd) } }
            ?? { try PiProcess(config: $0, cwd: $1, loginDirectory: logins.directory, thread: $2) }
        self.makeAgentProcess = makeAgentProcess.map { make in { script, cwd, _ in try make(script, cwd) } }
            ?? { try PiProcess(agentScript: $0, cwd: $1, thread: $2) }
        self.makeGitHubReader = makeGitHubReader
        self.makeGhq = makeGhq
        // Pi reads nothing for its catalog; it runs on the workspace's own Pi folder, never the user's.
        self.makeCatalogHelper = makeCatalogHelper ?? {
            try PiJSONProcess(config: root.appendingPathComponent("pi-config", isDirectory: true),
                              cwd: FileManager.default.homeDirectoryForCurrentUser.path, script: "pi-catalog.mjs")
        }
        keybindings = KeybindingStore(root: root)
        openWorkspace()
        // Shortcut hints across the window follow changed keybindings.
        keybindingChanges = keybindings.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        appUpdater.toasts = toasts
    }

    deinit {
        for request in threadTitleRequests.values { request.task.cancel() }
        for job in delegationJobs.values { job.cancel() }
        for timer in delegationStopTimers.values { timer.cancel() }
        automationLoop?.cancel()
        automationGitHubPoll?.cancel()
        pullRequestWatchLoop?.cancel()
        snoozeTimer?.invalidate()
        secretSweepTimer?.invalidate()
    }

    /// Where secret cards write their values, beside the workspace's other private data.
    var secretFiles: SecretFiles { SecretFiles(directory: root.appendingPathComponent("secrets", isDirectory: true)) }

    private func startSecretSweep() {
        guard secretSweepTimer == nil else { return }
        secretFiles.sweep(now: now())
        let timer = Timer(timeInterval: 60 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.secretFiles.sweep(now: self.now())
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        secretSweepTimer = timer
    }

    func openWorkspace(restoringPrevious: Bool = false) {
        guard store == nil else { return }
        do {
            let store = try WorkspaceStore(root: root)
            workspace = try store.load(restoringPrevious: restoringPrevious, initialModel: .chatGPT)
            if workspace.settleStaleProviderSubagents() { try? store.save(workspace) }
            selectedDraftListing = OpenDraftListing(conversation)
            workspace.model = withSavedLogin(workspace.model)
            try? store.recoverHistory(in: workspace)
            self.store = store
            if let catalog = store.loadPiCatalog() { usePiCatalog(catalog) }
            listSetUpPiProviders()
            refreshPiCatalog()
            threadContextRecords = store.loadContextUsage()
            recoverInterruptedAutomations()
            refreshSnoozes()
            startSecretSweep()
            showingWelcome = workspace.projects.isEmpty && workspace.welcomeCompleted != true
            startupFailure = nil
        } catch {
            startupFailure = error as? WorkspaceStoreError ?? .access(root, error)
        }
    }

    var threadProjects: [Project] { workspace.projects.filter { $0.detached != true } }
    var projects: [Project] { threadProjects.filter { !$0.isScratch } }
    private var scratchSidebarProject: Project? { workspace.projects.first { $0.isScratch && $0.detached != true } }
    var sidebarProjectGroups: [Project] {
        let scratchID = scratchSidebarProject?.id
        return SidebarProjectFilter.orderedProjects(threadProjects.filter { !$0.isScratch || $0.id == scratchID })
    }

    func sidebarGroupID(for project: Project) -> UUID {
        project.isScratch ? scratchSidebarProject?.id ?? project.id : project.id
    }

    var defaultNewThreadProjectID: UUID? {
        let projects = threadProjects
        let last = projects.first { $0.id == workspace.lastUsedProject } ?? projects.first
        return last.map(sidebarGroupID)
    }

    var project: Project? { workspace.activeProject }

    private var piLimitsProviders: [Provider] {
        let signedIn = Set(piLogins.profiles().map(\.provider))
        return Provider.legacyPiInstances.filter {
            $0.limitsSource != nil && signedIn.contains($0) && workspace.preferences(for: $0).isEnabled
        }
    }

    func hasAgentLimits(_ provider: Provider) -> Bool {
        guard let status = agentStatuses[provider] else { return false }
        return workspace.preferences(for: provider).isEnabled && status.installed &&
            status.auth == .authenticated && status.supportsLimits == true
    }

    var limitsProviders: [Provider] { workspace.agentProviders.filter(hasAgentLimits) + piLimitsProviders }

    func refreshProviderLimits(automatic: Bool, reuseWithin: TimeInterval = ProviderLimitsStore.automaticInterval) {
        if !automatic {
            checkAgents()
        } else if let lastAgentCheckAt,
                  now().timeIntervalSince(lastAgentCheckAt) >= ProviderLimitsStore.agentRecheckInterval {
            checkAgents(onlyMissingLimits: true)
        }
        let agents = workspace.agentProviders.filter(hasAgentLimits).map(agentProbe)
        providerLimits.refresh(piLimitsProviders, agents: agents, automatic: automatic, reuseWithin: reuseWithin)
    }

    /// The sidebar's poll: a reading older than the poll interval, which follows the latest activity, is read again.
    func pollProviderLimits() {
        refreshProviderLimits(automatic: true,
                              reuseWithin: ProviderLimitsStore.pollInterval(lastActivity: limitsActivity, now: now()))
    }

    /// Now while a reply runs in any thread, otherwise the latest prompt sent in any thread.
    var limitsActivity: Date? {
        if phase.isRunning || backgroundTurns.values.contains(.working) { return now() }
        return workspace.projects.flatMap(\.conversations).compactMap(\.lastActiveAt).max()
    }

    private func refreshLimitsIfRequested() {
        if providerLimits.refreshing || providerLimits.checkedAt != nil { refreshProviderLimits(automatic: true) }
    }

    var effectiveModel: ModelSettings { workspace.effectiveModel(selectable: selectableModel) }

    /// A thread's model, with a choice on a turned-off provider replaced as `selectableModel` does.
    func modelSettings(for thread: Conversation?, in project: Project) -> ModelSettings {
        workspace.modelSettings(for: thread, in: project, selectable: selectableModel)
    }

    var threadTitleSettings: ThreadTitleSettings { workspace.threadTitles ?? .init() }
    var commitWritingSettings: CommitWritingSettings { workspace.commitWriting ?? CommitWritingSettings() }
    var pullRequestGuideSettings: PullRequestGuideSettings { workspace.pullRequestGuide ?? PullRequestGuideSettings() }
    private var agentGuideRuns: [GitHubPullRequestReference: Task<Void, Never>] = [:]
    @Published private(set) var pullRequestGuides: [GitHubPullRequestReference: PullRequestGuideState] = [:]
    var conversation: Conversation? {
        guard let project else { return nil }
        return project.conversations.first { $0.id == project.selectedConversation }
    }
    var threadFindScope: SidebarMessageSearch.Thread? {
        guard let project, let thread = conversation, thread.isDraft != true || thread.archived else { return nil }
        return .init(projectID: project.id, threadID: thread.id)
    }
    var activeThreadFind: ThreadFindSession? {
        guard threadFind?.thread == threadFindScope else { return nil }
        return threadFind
    }
    var workingDirectory: String? {
        guard let project, let conversation else { return nil }
        return conversation.workingLocation.directory(in: project)
    }
    var gitHubScope: ThreadGitHubScope? {
        guard let project, let conversation else { return nil }
        return ThreadGitHubScope(project: project, thread: conversation)
    }
    private var hasPendingHistoryChange: Bool { forkRequest != nil || rewindRequest != nil }
    var operationsInProgress: Bool { phase.isRunning || blocksLeavingThread }
    /// What keeps the open thread from being left. A running turn does not: it carries on in the background,
    /// as T3 Code lets you switch threads while one works.
    var blocksLeavingThread: Bool { gitMutationInProgress || preparingWorktree || hasPendingHistoryChange }

    /// The sidebar status of a thread whose turn is running, open or in the background.
    func turnStatus(of threadID: UUID, automationApproval: Bool = false) -> BackgroundTurnStatus? {
        if let status = backgroundTurns[threadID] { return status }
        // A provider's own subagent works in its parent's turn, not one of its own.
        if workingSubagentThreads[threadID] != nil { return .working }
        if conversation?.id != threadID || !phase.isRunning { return automationApproval ? .pendingApproval : nil }
        if pendingToolApproval != nil { return .pendingApproval }
        return pendingAgentQuestion != nil ? .awaitingInput : .working
    }

    /// When the thread's running turn started, open or in the background.
    func workingSince(_ threadID: UUID) -> Date? {
        if workingSubagentThreads[threadID] != nil { return panelThread(threadID)?.thread.providerSubagent?.startedAt }
        return turnStatus(of: threadID) == nil ? nil : turnStartTimes[threadID]
    }

    /// Clears the unsent message a thread keeps while another thread is open, as T3 Code's Discard draft does from
    /// a sidebar row.
    func discardUnsentMessage(_ id: UUID, in projectID: UUID) {
        guard conversation?.id != id,
              let p = workspace.projects.firstIndex(where: { $0.id == projectID && $0.detached != true }),
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == id }),
              workspace.projects[p].conversations[t].isDraft != true,
              workspace.projects[p].conversations[t].composerSubmission == nil else { return }
        _ = save(navigation: .replace) {
            $0.projects[p].conversations[t].composerText = nil
            $0.projects[p].conversations[t].composerAttachments = nil
        }
    }
    var showingSettings: Bool { settingsRequest != nil }
    var canOpenModelSettings: Bool { startupFailure == nil }

    func openSettings(_ page: SettingsPage = .general, anchor: SettingsAnchor? = nil, projectID: UUID? = nil,
                      focusDestination: Bool = false, keybinding: KeybindingCommand? = nil,
                      provider: Provider? = nil) {
        guard settingsRequest == nil else { return }
        // Settings opens for all projects, like T3 Code; only the Projects page starts on the current one.
        let project = projects.first { $0.id == (projectID ?? (page == .project ? self.project?.id : nil)) }
        guard page != .project || project != nil else { return }
        settingsRequest = SettingsRequest(page: page, anchor: anchor, projectID: project?.id,
                                          focusDestination: focusDestination, keybinding: keybinding,
                                          provider: provider)
    }

    func openSettingsLink(_ url: URL) -> Bool {
        guard SettingsDeepLink.handles(url) else { return false }
        do {
            guard let link = SettingsDeepLink(url: url) else { throw WorkspaceError("This settings link is invalid.") }
            let projectID = link.projectID
            if let projectID, !projects.contains(where: { $0.id == projectID }) {
                throw WorkspaceError("The linked project is unavailable in this workspace.")
            }
            if link.page == .usage && startupFailure != nil {
                throw WorkspaceError("Finish opening the workspace and try the Usage link again.")
            }
            if let settingsRequest {
                settingsRequest.navigate(to: link.page, anchor: link.anchor, projectID: projectID)
            } else {
                openSettings(link.page, anchor: link.anchor, projectID: projectID)
            }
            threadLinkError = nil
        } catch {
            threadLinkError = error.localizedDescription
        }
        return true
    }

    var canOpenCommandPalette: Bool {
        store != nil && !showingWelcome && !blocksLeavingThread &&
            !showingSettings && !showingQuitSaveFailure && projectPicker == nil
    }
    var canStartScratchThread: Bool { store != nil }
    var canChangeWorkspace: Bool {
        project?.isScratch == false && canChangeWorkingDirectory
    }
    var canSwitchDraftProject: Bool {
        conversation?.canDiscardDraft == true && canChangeWorkingDirectory
    }
    var draftProjectScope: DraftProjectScope? {
        guard let project, let conversation else { return nil }
        return DraftProjectScope(projectID: project.id, threadID: conversation.id, revision: threadSelectionRevision)
    }
    private var canChangeWorkingDirectory: Bool {
        guard !operationsInProgress,
              let conversation, !conversation.archived, conversation.importedPiSessionID == nil,
              conversation.composerSubmission == nil else { return false }
        if let launch = conversation.worktreeLaunch, launch.stage != .createCheckout || !launch.canInterrupt {
            return false
        }
        return threadHasNoSavedHistory
    }

    private var threadHasNoSavedHistory: Bool {
        guard let store, let project, let conversation else { return false }
        return !store.hasSavedHistory(project: project.id, conversation: conversation.id)
    }
    var canSend: Bool {
        if sideChatCommand != nil { return canStartSideChat && queueEdit == nil && pendingAgentQuestion == nil }
        return (phase == .ready || isReopeningForSettings) && !operationsInProgress && canUseQueue && queueEdit == nil &&
            hasPrompt && attachmentSendError == nil
    }

    /// Pi is restarting for a model, effort or permission change. T3 Code switches these in place, so the
    /// thread keeps its controls and shows no loading state meanwhile.
    var isReopeningForSettings: Bool { phase == .connecting && reopeningForSettings }
    var canRetryWorktree: Bool {
        guard !operationsInProgress, let conversation, !conversation.archived,
              let launch = conversation.worktreeLaunch else { return false }
        return !launch.awaitingHistory
    }
    var canInterruptWorktree: Bool {
        !phase.isRunning && (!gitMutationInProgress || worktreeTask != nil) &&
        conversation?.archived == false && conversation?.worktreeLaunch?.canInterrupt == true
    }
    var canWorkLocally: Bool {
        canInterruptWorktree && conversation?.workingLocation != .project
    }

    func start() {
        startAutomationLoop()
        startPullRequestWatchLoop()
        recoverDelegation()
        defer { drainPendingDelegationDeliveries() }
        guard !showingWelcome, process == nil, failedStartupDraftProject == nil else { return }
        if let conversation, project?.isScratch == true || conversation.importedPiSessionID != nil ||
            conversation.forkOrigin != nil || conversation.hasDraftContent ||
            conversation.composerSubmission != nil || conversation.worktreeLaunch != nil ||
            !(conversation.sideChats ?? []).isEmpty ||
            (conversation.isDraft == true && conversation.workingLocation != .project) ||
            !(conversation.queuedMessages ?? []).isEmpty {
            showArchive = conversation.archived
            connect()
            return
        }
        let recent = projects.max { lhs, rhs in
            if lhs.lastActivity == rhs.lastActivity { return rhs.id == workspace.selectedProject && lhs.id != rhs.id }
            return lhs.lastActivity < rhs.lastActivity
        }
        if let recent { prepareStartupDraft(in: recent.id) }
    }

    func retryStartupDraft() {
        if let target = failedStartupDraftProject { prepareStartupDraft(in: target) }
    }

    private func prepareStartupDraft(in projectID: UUID) {
        guard !operationsInProgress,
              let index = workspace.projects.firstIndex(where: { $0.id == projectID && $0.detached != true }) else { return }
        do {
            let start = workspace.newThreadWorkspace(for: workspace.projects[index])
            try openProjectDraft(at: index, navigation: .replace) { $0.selectDraft(startingIn: start) }
        } catch {
            failedStartupDraftProject = projectID
        }
    }

    var canOpenWelcome: Bool {
        store != nil && !operationsInProgress && !showingCommandPalette && projectPicker == nil
    }

    func openWelcome() {
        guard canOpenWelcome, !showingSettings else { return }
        showingWelcome = true
    }

    func finishWelcome() {
        guard workspace.welcomeCompleted == true || save({ $0.welcomeCompleted = true }) else { return }
        showingWelcome = false
    }

    // MARK: Composer menus and Pi's resources

    /// Pi's commands and skills for a folder, from the last session opened there.
    func piCommands(in directory: String?) -> [PiCommand] {
        directory.flatMap { piCommandsByDirectory[$0] } ?? []
    }

    /// The threads the `@` menu may offer: started, unarchived threads other than this one.
    func composerThreadCandidates(excluding threadID: UUID?) -> [ComposerThreadMention] {
        threadProjects.flatMap { project in
            project.conversations.compactMap { thread in
                // A provider's own subagent keeps only its transcript snapshot, which read_thread cannot open.
                guard thread.id != threadID, !thread.archived, thread.isDraft != true,
                      thread.importedPiSessionID == nil, thread.providerSubagent?.nativeID == nil else { return nil }
                return ComposerThreadMention(id: thread.id, projectID: project.id, title: thread.title,
                                             lastActive: thread.lastActiveAt)
            }
        }
    }

    /// The Markdown link the `@` menu inserts for a thread.
    func composerThreadMention(_ thread: ComposerThreadMention) -> String? {
        guard let workspaceID = try? linkWorkspaceID() else { return nil }
        let link = ThreadLink(workspaceID: workspaceID, root: root, projectID: thread.projectID, threadID: thread.id)
        return ComposerThreadMention.text(title: thread.title, link: link.text)
    }

    private func readableThread(_ threadID: UUID, in projectID: UUID) -> PiThreadContext? {
        guard let store, let project = threadProjects.first(where: { $0.id == projectID }),
              let thread = project.conversations.first(where: { $0.id == threadID }),
              thread.isDraft != true, thread.importedPiSessionID == nil, thread.providerSubagent?.nativeID == nil
        else { return nil }
        return PiThreadContext(threadID: thread.id, title: thread.title,
                               sessionDir: store.history(project: project.id, conversation: thread.id).path)
    }

    /// The threads a message mentions with `@`, which go along so Pi can read them.
    private func threadContexts(in text: String) -> [PiThreadContext] {
        guard text.contains("\(ThreadLink.scheme)://thread/") else { return [] }
        // Any edition's scheme; ThreadLink keeps only this edition's links.
        let links = text.matches(of: #/\]\(([A-Za-z][A-Za-z0-9+.\-]*://thread/[^\s)]+)\)/#)
            .compactMap { ThreadLink(text: String($0.output.1)) }
        var seen = Set<UUID>()
        return links.compactMap { link in
            guard seen.insert(link.threadID).inserted else { return nil }
            return readableThread(link.threadID, in: link.projectID)
        }
    }

    /// Every thread read_thread (tncode's MCP server) may open, so a mention from an earlier message still reads after
    /// a reopen.
    private func readableThreads(excluding threadID: UUID) -> [PiThreadContext] {
        threadProjects.flatMap { project in
            project.conversations.compactMap { thread in
                thread.id == threadID ? nil : readableThread(thread.id, in: project.id)
            }
        }
    }

    private func addNotice(_ notice: PiNotice, to threadID: UUID, after messageID: String?) {
        guard !notice.message.isEmpty else { return }
        threadNotices[threadID, default: []].append(ThreadNotice(notice: notice, afterMessageID: messageID))
    }

    /// The thread's context window for its details card, as T3 Code derives it: the newer of its agent's latest
    /// reading and latest finished compaction, while the thread still runs on that agent's provider. A fork that has
    /// no reading of its own yet reads its parent's from the fork point, while it runs on the parent's provider.
    func contextUsage(of thread: Conversation, provider: Provider) -> ThreadContextUsage? {
        let own = threadContextRecords[thread.id].flatMap { $0.provider == provider ? $0 : nil }
        var reading = own?.reading
        if reading == nil, let source = thread.forkOrigin?.sourceContext, source.provider == provider {
            reading = source.reading
        }
        return ThreadContextRecord.usage(reading: reading, compaction: own?.compaction)
    }

    /// A reading from the thread's agent, or nil when its session started over without its context, as a fresh
    /// session starts T3 Code's thread on a new provider thread with no usage.
    private func recordContextUsage(_ usage: ThreadContextUsage?, of threadID: UUID?, provider: Provider?) {
        guard let threadID else { return }
        guard let provider, let usage else { return setContextRecord(nil, for: threadID) }
        var record = contextRecord(of: threadID, on: provider)
        record.reading = .init(usage: usage, at: record.nextTime(after: now()))
        setContextRecord(record, for: threadID)
    }

    private func recordContextCompaction(afterTokens: Int?, of threadID: UUID?, provider: Provider?) {
        guard let threadID, let provider else { return }
        var record = contextRecord(of: threadID, on: provider)
        record.compaction = .init(afterTokens: afterTokens, at: record.nextTime(after: now()))
        setContextRecord(record, for: threadID)
    }

    private func recordContextWindow(model: String, tokens: Int, provider: Provider?) {
        guard let provider, !model.isEmpty, tokens > 0 else { return }
        reportedContextWindows[provider, default: [:]][model] = tokens
    }

    /// The thread's record on `provider`: a reading or compaction from another provider starts it again.
    private func contextRecord(of threadID: UUID, on provider: Provider) -> ThreadContextRecord {
        threadContextRecords[threadID].flatMap { $0.provider == provider ? $0 : nil } ?? ThreadContextRecord(provider: provider)
    }

    private func setContextRecord(_ record: ThreadContextRecord?, for threadID: UUID) {
        guard threadContextRecords[threadID] != record else { return }
        threadContextRecords[threadID] = record
        contextUsageSave?.cancel()
        contextUsageSave = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            self?.saveContextUsage()
        }
    }

    /// Saves the records of the threads the workspace still has. Streaming readings come in bursts, so saving waits
    /// for a second without one; quitting saves at once.
    private func saveContextUsage() {
        contextUsageSave?.cancel()
        contextUsageSave = nil
        let threads = Set(workspace.projects.flatMap(\.conversations).map(\.id))
        try? store?.saveContextUsage(threadContextRecords.filter { threads.contains($0.key) })
    }

    /// The parent's reading at a fork point: what T3 Code hands a fork from a finished run, here the parent's latest
    /// reading when the fork starts from its latest reply. A running turn's reading has gone past that reply.
    private func forkSourceContext(of source: Conversation, at messageID: String) -> ThreadContextRecord? {
        guard !phase.isRunning, messages.last(where: { $0.role == .assistant })?.id == messageID,
              let record = threadContextRecords[source.id], let reading = record.reading else { return nil }
        return ThreadContextRecord(provider: record.provider, reading: reading)
    }

    /// A thread's history folder, which keeps the widgets its agent showed (ChatWidget).
    func historyDirectory(project: UUID, thread: UUID) -> URL? {
        store?.history(project: project, conversation: thread)
    }

    /// A side chat's history folder, which keeps the widgets its agent showed (ChatWidget).
    func sideChatHistoryDirectory(_ scope: SideChatScope) -> URL? {
        store?.sideChatFolder(scope)
    }

    /// `/clear` (T3 Code's fresh session): the thread has messages and no approval or question waits.
    var canClearContext: Bool {
        guard let conversation, !conversation.archived, conversation.importedPiSessionID == nil else { return false }
        return messages.contains { $0.role == .user } && pendingToolApproval == nil && pendingAgentQuestion == nil
    }

    var freshSessionArmed: Bool { conversation.map { freshSessionThreads.contains($0.id) } ?? false }

    func armFreshSession() {
        guard canClearContext, let id = conversation?.id else { return }
        freshSessionThreads.insert(id)
    }

    func disarmFreshSession() {
        if let id = conversation?.id { freshSessionThreads.remove(id) }
    }

    /// A draft of just `/clear` arms a fresh session instead of sending, as T3 Code's send does.
    private func armFreshSessionFromDraft() -> Bool {
        guard let conversation, conversation.composerAttachments?.isEmpty != false,
              draft.trimmingCharacters(in: .whitespacesAndNewlines) == "/clear", canClearContext else { return false }
        do {
            try saveThread(conversation.id) { $0.composerText = nil }
        } catch {
            self.error = error.localizedDescription
            return true
        }
        armFreshSession()
        return true
    }

    /// Where the `#` menu reads pull requests: the thread's checkout through the GitHub CLI, linked ones first
    /// (useComposerMenuItems.ts).
    var composerPullRequestSource: ComposerPullRequestSource {
        guard let scope = gitHubScope, scope.canReadRepository, project?.isScratch != true else { return .unavailable }
        let reader = makeGitHubReader(scope.directory)
        let linked = conversation?.pullRequestLinks ?? []
        return .repository(key: scope.directory) { query in
            let repository = try await reader.repository()
            let linkedHere = linked.filter { $0.reference.repository == repository }
            let digits = !query.isEmpty && query.allSatisfy { $0.isASCII && $0.isNumber }
            let page = try await reader.list(GitHubListQuery(.pullRequests, .all, text: digits ? "" : query))
            var found = page.items.compactMap { item -> ComposerPullRequest? in
                guard let reference = GitHubPullRequestReference(repository: repository, number: item.number) else { return nil }
                return ComposerPullRequest(number: item.number, title: item.title, url: reference.url,
                                           state: item.state, isDraft: item.isDraft == true)
            }
            if digits {
                found = found.filter { String($0.number).hasPrefix(query) }
                if let number = Int(query), !found.contains(where: { $0.number == number }),
                   let details = try? await reader.pullRequestDetails(for: number, in: repository) {
                    let pullRequest = details.pullRequest
                    found.insert(ComposerPullRequest(number: pullRequest.number, title: pullRequest.title,
                                                     url: details.reference.url, state: pullRequest.state,
                                                     isDraft: pullRequest.isDraft), at: 0)
                }
            }
            // Pull requests linked to the thread come first.
            let linkedNumbers = Set(linkedHere.map(\.reference.number))
            return found.filter { linkedNumbers.contains($0.number) } + found.filter { !linkedNumbers.contains($0.number) }
        }
    }

    func shutdown(keepingQueue: Bool = false) {
        shutdown(keepingQueue: keepingQueue, keepingRewind: false)
    }

    private func shutdown(keepingQueue: Bool = false, keepingRewind: Bool) {
        if !keepingRewind {
            rewindRequest = nil
            rewindOpening = nil
        }
        completeRewindPreparation(throwing: CancellationError())
        if let thread = connectedThread?.threadID, process != nil {
            settleProviderSubagents(of: thread)
            setBackgroundTasks([], of: thread)
        }
        cancelPullRequestCalls(for: connectedThread?.threadID)
        cancelDelegationCalls(for: connectedThread?.threadID)
        cancelAutomationCalls(for: connectedThread?.threadID)
        stopTimeout?.cancel()
        stopTimeout = nil
        endAgentSessionDisconnect()
        rejectPendingThreadLink()
        process?.close()
        process = nil
        connectedModel = nil
        connectedPermission = nil
        connectedPermissionSource = nil
        connectedThread = nil
        let requests = sentAttachmentRequests
        sentAttachmentRequests.removeAll()
        sentAttachmentReadsAfterOpening.removeAll()
        for continuation in requests.values { continuation.resume(returning: nil) }
        if forkRequest != nil {
            forkRequest = nil
            try? store?.recoverHistory(in: workspace)
        }
        activeTurnID = nil
        pendingToolApproval = nil
        pendingAgentQuestion = nil
        extensionStatuses = []
        queueDelivery = QueueDelivery(paused: !keepingQueue || queueDelivery.paused,
                                      skipAfterTurn: keepingQueue ? queueDelivery.skipAfterTurn : nil)
        if !keepingQueue { queueEdit = nil }
        supportsImageInput = false
        reopeningForSettings = false
        sendsAfterReopening = false
        phase = .closed
    }

    @discardableResult
    func terminate() -> Bool {
        guard savePendingEditsForQuit() else { return false }
        cancelThreadTitleRequests()
        for job in delegationJobs.values { job.cancel() }
        for timer in delegationStopTimers.values { timer.cancel() }
        for (_, call) in delegationCalls { call.1.cancel() }
        worktreeTask?.cancel()
        worktreeTask = nil
        preparingWorktree = false
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        nextSnoozeUpdate = nil
        pullRequestWatchLoop?.cancel()
        pullRequestWatchLoop = nil
        pullRequestPoll?.task.cancel()
        startingPullRequestWatches.removeAll()
        automationLoop?.cancel()
        automationLoop = nil
        automationGitHubPoll?.cancel()
        automationGitHubPoll = nil
        for id in pullRequestCalls.keys { cancelPullRequestCall(id) }
        for id in automationCalls.keys { cancelAutomationCall(id) }
        for run in agentGuideRuns.values { run.cancel() }
        loadedRemoteAccess?.terminate()
        shutdown()
        // A message still waiting for its thread's worker goes back to that thread's composer.
        for id in Array(threadPanelPrompts.keys) { restoreThreadPanelPrompt(id) }
        threadPanelSessions.removeAll()
        remoteThreadSessions.removeAll()
        for turn in parkedTurns.values { turn.worker.close() }
        parkedTurns.removeAll()
        for agent in lingeringAgents.values { agent.worker.close() }
        lingeringAgents.removeAll()
        backgroundTurns.removeAll()
        for session in sideChatSessions.values { session.disconnect() }
        sideChatSessions.removeAll()
        agentStatusCheck?.close()
        agentStatusCheck = nil
        providerLimits.cancel()
        if contextUsageSave != nil { saveContextUsage() }
        return true
    }

    func cancelProjectCloneForQuit() -> Task<Void, Error>? {
        projectCloneTask?.cancel()
        return projectCloneTask
    }

    @discardableResult
    private func save(navigation: NavigationChange = .visit, _ edit: (inout Workspace) -> Void) -> Bool {
        var updated = workspace
        edit(&updated)
        do {
            try persist(updated, navigation: navigation)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// `save` for a thread action T3 Code reports in a toast: a failure shows there, under `title`.
    @discardableResult
    private func save(failure title: String, _ edit: (inout Workspace) -> Void) -> Bool {
        var updated = workspace
        edit(&updated)
        do {
            try persist(updated)
            return true
        } catch {
            toasts.error(title, error)
            return false
        }
    }

    private func persist(_ state: Workspace, navigation: NavigationChange = .visit) throws {
        var updated = state
        guard let store else { throw WorkspaceError("Could not open the workspace.") }
        if queueEdit != nil, updated.selectedProject != workspace.selectedProject ||
            updated.activeProject?.selectedConversation != conversation?.id {
            throw WorkspaceError("Update or cancel the queued message edit before switching threads.")
        }
        if updated.selectedProject != workspace.selectedProject, let visited = updated.activeProject ?? workspace.activeProject {
            updated.lastUsedProject = visited.id
        }
        updated.removeAutomationsOfMissingThreads()
        updated.pinNewThreadModels(leaving: workspace)
        try store.save(updated)
        if updated.threadTitles != workspace.threadTitles { cancelThreadTitleRequests() }
        composerSave?.cancel()
        composerSave = nil
        composerDirty = false
        composerSaveError = nil
        composerCredential = nil
        let previousScope = gitHubScope
        let previousDraft = draft
        let previousThreadID = conversation?.id
        let nextThreadID = updated.activeProject?.selectedConversation
        if updated.selectedProject != workspace.selectedProject || nextThreadID != previousThreadID {
            let alreadyAttached = workspace.projects.contains { $0.id == updated.selectedProject && $0.detached != true }
            let nextThread = updated.activeProject?.conversations.first { $0.id == nextThreadID }
            selectedDraftListing = OpenDraftListing(nextThread, newlyAttached: !alreadyAttached)
        }
        recordNavigation(to: updated, change: navigation)
        if let target = failedStartupDraftProject,
           updated.selectedProject != workspace.selectedProject ||
           updated.activeProject?.selectedConversation != project?.selectedConversation ||
           !updated.projects.contains(where: { $0.id == target && $0.detached != true }) {
            failedStartupDraftProject = nil
        }
        workspace = updated
        cancelInvalidThreadTitleRequests()
        if previousThreadID != conversation?.id {
            for session in Array(sideChatSessions.values) where session.scope.parentID == previousThreadID {
                releaseSideChat(session)
            }
        }
        if gitHubScope != previousScope || !draft.utf8.elementsEqual(previousDraft.utf8) { composerRevision += 1 }
        if gitHubScope != previousScope { threadSelectionRevision += 1 }
        refreshSnoozes()
        startPullRequestWatchLoop()
    }

    func updateAddProjectBaseDirectory(_ input: String) throws {
        let path = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.utf8.contains(0) else { throw WorkspaceError("Enter a folder path.") }
        let preference = path.isEmpty ? nil : path
        guard preference != workspace.addProjectBaseDirectory else { return }
        var updated = workspace
        updated.addProjectBaseDirectory = preference
        try persist(updated)
    }

    var defaultWorktreesDirectory: URL { WorkspaceStore.defaultWorktreesDirectory(in: root) }

    func updateWorktreesDirectory(_ input: String) throws {
        let path = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.utf8.contains(0) else { throw WorktreeDirectory.invalid }
        let preference = path.isEmpty ? nil : path
        guard preference != workspace.worktreesDirectory else { return }
        var updated = workspace
        updated.worktreesDirectory = preference
        try persist(updated)
    }

    var confirmsThreadArchive: Bool { workspace.confirmThreadArchive ?? false }

    func updateArchiveConfirmation(_ enabled: Bool) throws {
        guard enabled != confirmsThreadArchive else { return }
        var updated = workspace
        updated.confirmThreadArchive = enabled ? true : nil
        try persist(updated)
    }

    func updateNewWorktreesStartFromRemote(_ enabled: Bool) throws {
        guard workspace.startNewWorktreesFromRemote != enabled else { return }
        var updated = workspace
        updated.newWorktreesStartFromRemote = enabled ? nil : false
        try persist(updated)
    }

    func restoreDeviceWorkspaceDefaults() throws {
        var updated = workspace
        guard updated.resetDeviceDefaults() else { return }
        try persist(updated)
        reopenForNewThreadModel()
    }

    func openFolder(relinking id: UUID? = nil, startThread: Bool = false, draftOrigin: DraftProjectScope? = nil) {
        guard !blocksLeavingThread, draftOrigin == nil ||
              (id == nil && !startThread && draftOrigin == draftProjectScope && canSwitchDraftProject) else { return }
        let initialPath = if let id {
            projects.first(where: { $0.id == id })?.path ?? ""
        } else {
            ProjectFolder.addProjectInitialPath(workspace.addProjectBaseDirectory)
        }
        projectPicker = ProjectPickerRequest(relinking: id, startThread: startThread,
                                             initialPath: initialPath, draftOrigin: draftOrigin)
    }

    /// ghq's repositories for Add project, or nil when ghq is not installed.
    func ghqCatalog() async throws -> GhqCatalog? {
        guard let ghq = await makeGhq() else { return nil }
        return try await ghq.catalog()
    }

    func openProject(_ source: ProjectSource, request: ProjectPickerRequest) async throws {
        try checkDraftProjectRequest(request)
        switch source {
        case .localFolder(let url):
            try openProject(url, request: request)
        case .ghq(let remote):
            try checkCanOpenProject()
            if let review = request.promptLink { try requirePromptLinkReview(review) }
            guard request.relinking == nil else {
                throw WorkspaceError("Choose a local folder to relink this project.")
            }
            guard let ghq = await makeGhq() else { throw GhqClient.Failure.notInstalled }
            try checkDraftProjectRequest(request)
            try await runGitMutation {
                let clone = Task {
                    let folder = try await ghq.get(remote)
                    try registerCreatedRepository(folder, request: request)
                }
                projectCloneTask = clone
                defer { projectCloneTask = nil }
                try await withTaskCancellationHandler {
                    try await clone.value
                } onCancel: {
                    clone.cancel()
                }
            }
        }
    }

    private func registerCreatedRepository(_ folder: URL, request: ProjectPickerRequest) throws {
        do {
            try registerProject(ProjectFolder.existing(at: folder), request: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WorkspaceError(String(localized: """
                The repository is ready at \(folder.path). \(error.localizedDescription)
                After resolving the error, choose it again in Add project.
                """))
        }
    }

    func openProject(_ url: URL, request: ProjectPickerRequest? = nil) throws {
        try checkCanOpenProject()
        let folder = try ProjectFolder.existing(at: url)
        try registerProject(folder, request: request)
    }

    func registerDiscoveredPiProjects(_ candidates: [PiHistoryDiscovery.Candidate]) throws {
        try checkCanOpenProject()
        var registered = Set<PiHistoryDiscovery.FolderID>()
        var detached: [PiHistoryDiscovery.FolderID: Int] = [:]
        for (index, project) in workspace.projects.enumerated() {
            guard let folder = PiHistoryDiscovery.FolderID(project.path) else { continue }
            if project.detached == true {
                if detached[folder] == nil { detached[folder] = index }
            } else {
                registered.insert(folder)
            }
        }
        var updated = workspace
        for candidate in candidates where registered.insert(candidate.id).inserted {
            let folder = try candidate.checkedFolder()
            if let index = detached[candidate.id] {
                updated.projects[index].detached = false
            } else {
                updated.projects.append(newProject(path: folder.path, title: candidate.title, createdAt: now()))
            }
        }
        try persist(updated)
    }

    func openDiscoveredPiProject(_ candidate: PiHistoryDiscovery.Candidate) throws {
        try checkCanOpenProject()
        let folder = try candidate.checkedFolder()
        var updated = workspace
        let index: Int
        if let existing = updated.projects.firstIndex(where: { PiHistoryDiscovery.FolderID($0.path) == candidate.id }) {
            index = existing
            updated.projects[index].detached = false
        } else {
            index = updated.projects.count
            updated.projects.append(newProject(path: folder.path, title: candidate.title, createdAt: now()))
        }
        let previous = project
        if !updated.projects[index].conversations.contains(where: { $0.id == updated.projects[index].selectedConversation }) {
            updated.projects[index].openSavedDraft(startingIn: updated.newThreadWorkspace(for: updated.projects[index]))
        }
        updated.selectedProject = updated.projects[index].id
        updated.welcomeCompleted = true
        try persist(updated)
        showingWelcome = false
        if previous?.id != project?.id || previous?.selectedConversation != conversation?.id ||
            process == nil || failedStartupDraftProject != nil {
            failedStartupDraftProject = nil
            showArchive = conversation?.archived == true
            connect()
        }
    }

    func openDiscoveredPiSession(_ session: PiHistoryDiscovery.Session,
                                 in candidate: PiHistoryDiscovery.Candidate) async throws {
        try checkCanOpenProject()
        let threadID = UUID()
        let snapshot: Data?
        if workspace.projects.contains(where: { project in
            PiHistoryDiscovery.FolderID(project.path) == candidate.id &&
                project.conversations.contains { $0.importedPiSessionID == session.id }
        }) {
            snapshot = nil
        } else {
            let read = Task.detached(priority: .userInitiated) {
                try PiHistoryDiscovery.importHistory(session, from: candidate, threadID: threadID)
            }
            snapshot = try await withTaskCancellationHandler {
                try await read.value
            } onCancel: {
                read.cancel()
            }
        }
        try Task.checkCancellation()
        guard showingWelcome, let store else { throw CancellationError() }
        try checkCanOpenProject()
        let folder = try candidate.checkedFolder()

        var updated = workspace
        let index = updated.projects.firstIndex { PiHistoryDiscovery.FolderID($0.path) == candidate.id }
            ?? updated.projects.count
        if index == updated.projects.count {
            updated.projects.append(newProject(path: folder.path, title: candidate.title, createdAt: now()))
        }
        let existing = updated.projects[index].conversations.first { $0.importedPiSessionID == session.id }
        let projectID = updated.projects[index].id
        updated.projects[index].detached = false
        updated.projects[index].selectedConversation = existing?.id ?? threadID
        updated.selectedProject = projectID
        updated.welcomeCompleted = true
        let pending = existing == nil ? PendingConversationHistory(projectID: projectID, threadID: threadID) : nil
        defer {
            if pending != nil { try? store.recoverHistory(in: workspace) }
        }
        if let pending {
            guard let snapshot else { throw WorkspaceError("The selected project changed. Try opening the session again.") }
            try store.prepareHistory(pending, in: workspace)
            try store.writeImportedHistory(snapshot, to: pending)
            updated.projects[index].conversations.insert(
                Conversation(id: threadID, title: session.title, lastActiveAt: session.modified,
                             isDraft: false, importedPiSessionID: session.id), at: 0
            )
        }
        try persist(updated)
        showingWelcome = false
        failedStartupDraftProject = nil
        showArchive = existing?.archived == true
        connect()
    }

    func openDroppedProjects(_ urls: [URL]) throws -> Bool {
        try checkCanOpenProject()
        var opened = false
        for url in urls {
            guard let folder = try? ProjectFolder.existing(at: url) else { continue }
            try registerProject(folder)
            opened = true
        }
        return opened
    }

    private func checkCanOpenProject() throws {
        guard !blocksLeavingThread else {
            throw WorkspaceError("Wait for the current operation before switching projects.")
        }
        guard store != nil else {
            throw WorkspaceError(error ?? "Could not open the workspace.")
        }
    }

    private func registerProject(_ folder: URL, request: ProjectPickerRequest? = nil) throws {
        try checkDraftProjectRequest(request)
        let promptLink = request?.promptLink
        if let promptLink { try validatePromptLinkReview(promptLink) }
        if promptLink?.link.pullRequest != nil {
            guard !workspace.projects.contains(where: { $0.path == folder.path }) else {
                throw WorkspaceError("That folder already belongs to a project.")
            }
            var updated = workspace
            updated.projects.append(newProject(path: folder.path, title: folder.lastPathComponent, createdAt: Date()))
            try persist(updated)
            return
        }
        let relinking = request?.relinking
        let startThread = request?.startThread == true
        let existing = workspace.projects.firstIndex { $0.path == folder.path }
        let index: Int?
        if let relinking {
            index = workspace.projects.firstIndex { $0.id == relinking }
            guard let index, existing == nil || existing == index else {
                throw WorkspaceError("That folder already belongs to another project.")
            }
        } else {
            index = existing
        }
        let previous = project
        guard save({
            $0.welcomeCompleted = true
            if let index {
                if $0.projects[index].isScratch {
                    $0.projects[index].kind = nil
                    $0.projects[index].title = $0.projects[index].conversations.first?.title ?? folder.lastPathComponent
                    $0.projects[index].inSidebarScope = nil
                    $0.projects[index].pinned = nil
                    $0.projects[index].sidebarFolderCollapsed = nil
                }
                $0.projects[index].path = folder.path
                $0.projects[index].detached = false
                $0.selectedProject = $0.projects[index].id
                let start = $0.newThreadWorkspace(for: $0.projects[index])
                if let promptLink {
                    let draft = linkedPromptDraft(promptLink.link, in: $0.projects[index], startingIn: start)
                    $0.projects[index].selectDraft(seed: draft)
                } else if request?.draftOrigin != nil {
                    $0.projects[index].openLatestThreadOrDraft(startingIn: start)
                } else if startThread || $0.projects[index].selectedConversation == nil ||
                    (relinking == nil && previous?.id != $0.selectedProject) {
                    $0.projects[index].selectDraft(startingIn: start)
                }
            } else {
                var project = newProject(path: folder.path, title: folder.lastPathComponent, createdAt: Date())
                let start = $0.newThreadWorkspace(for: project)
                if let promptLink {
                    project.selectDraft(seed: linkedPromptDraft(promptLink.link, in: project, startingIn: start))
                } else {
                    project.selectDraft(startingIn: start)
                }
                $0.projects.append(project)
                $0.selectedProject = project.id
            }
        }) else { throw WorkspaceError(error ?? "Could not save the project.") }
        if let promptLink { lastOpenedPromptLink = promptLink }
        showingWelcome = false
        if previous?.id != project?.id || previous?.path != project?.path ||
            previous?.selectedConversation != project?.selectedConversation || process == nil || failedStartupDraftProject != nil {
            failedStartupDraftProject = nil
            showArchive = conversation?.archived == true
            connect()
        }
    }

    private func checkDraftProjectRequest(_ request: ProjectPickerRequest?) throws {
        guard let request, let origin = request.draftOrigin else { return }
        guard projectPicker?.id == request.id, draftProjectScope == origin else { throw CancellationError() }
        try Task.checkCancellation()
    }

    func selectProject(_ id: UUID) {
        guard !blocksLeavingThread, workspace.selectedProject != id || failedStartupDraftProject != nil,
              projects.contains(where: { $0.id == id }) else { return }
        guard save({ $0.selectedProject = id }) else { return }
        failedStartupDraftProject = nil
        connect()
    }

    func selectProjectFromPalette(_ id: UUID) {
        guard !blocksLeavingThread, let project = projects.first(where: { $0.id == id }) else { return }
        let latest = SidebarThread.matching(in: [project], archived: false).first {
            $0.thread.threadShelf != .settled && $0.thread.isDraft != true &&
                $0.thread.snoozeStatus(at: snoozeClock)?.isSnoozed != true
        }
        if let latest {
            selectConversation(latest.id, in: id)
            if conversation?.id == latest.id { showArchive = false }
        } else {
            addConversation(in: id)
        }
    }

    func showHome() {
        guard !blocksLeavingThread, workspace.selectedProject != nil || failedStartupDraftProject != nil,
              save({ $0.selectedProject = nil }) else { return }
        failedStartupDraftProject = nil
        error = nil
        showArchive = false
        connect()
    }

    func canNavigate(_ direction: NavigationDirection) -> Bool {
        !blocksLeavingThread && navigationTarget(direction) != nil
    }

    @discardableResult
    func navigate(_ direction: NavigationDirection) -> Bool {
        guard !blocksLeavingThread, let target = navigationTarget(direction) else { return false }
        let change = NavigationChange.traverse(direction)
        do {
            switch target {
            case .home:
                guard save(navigation: change, { $0.selectedProject = nil }) else { return false }
            case let .thread(projectID, threadID):
                guard let index = workspace.projects.firstIndex(where: { $0.id == projectID }) else { return false }
                try persistSelection(threadID, at: index, navigation: change)
            }
        } catch {
            self.error = error.localizedDescription
            return false
        }
        error = nil
        showArchive = false
        connect()
        return true
    }

    private func navigationTarget(_ direction: NavigationDirection) -> NavigationDestination? {
        let current = NavigationDestination(in: workspace)
        return navigationHistory[direction]?.last { $0 != current && $0.isAvailable(in: workspace) }
    }

    private func recordNavigation(to updated: Workspace, change: NavigationChange) {
        let previous = NavigationDestination(in: workspace)
        let next = NavigationDestination(in: updated)
        guard previous != next else { return }
        let returnDirection: NavigationDirection
        switch change {
        case .replace:
            return
        case .visit:
            if next?.isAvailable(in: updated) == true { navigationHistory[.forward] = nil }
            returnDirection = .back
        case let .traverse(direction):
            if let next, let index = navigationHistory[direction]?.lastIndex(of: next) {
                navigationHistory[direction]?.removeSubrange(index...)
            }
            returnDirection = direction.opposite
        }
        if let previous, previous.isAvailable(in: updated), navigationHistory[returnDirection]?.last != previous {
            navigationHistory[returnDirection, default: []].append(previous)
        }
    }

    func requestCommandPalette() {
        guard canOpenCommandPalette else { return }
        sidebarCommand.send(.commandPalette)
    }

    func removeProject(_ id: UUID) {
        guard !operationsInProgress, !parkedTurns.values.contains(where: { $0.thread.projectID == id }),
              let index = workspace.projects.firstIndex(where: { $0.id == id && !$0.isScratch }) else { return }
        let selected = workspace.selectedProject == id
        let wasStartupTarget = failedStartupDraftProject == id
        guard save({
            $0.projects[index].detached = true
            if selected { $0.selectedProject = $0.projects.first { $0.detached != true && !$0.isScratch }?.id }
        }) else { return }
        if selected || wasStartupTarget {
            connect()
        }
        // A removed project's agents go with it, their background work included.
        for agent in lingeringAgents.values where agent.thread.projectID == id { closeLingeringAgent(agent.thread.threadID) }
    }

    @discardableResult
    func renameProject(_ id: UUID, title: String) -> Bool {
        guard let index = workspace.projects.firstIndex(where: { $0.id == id && $0.detached != true }) else { return false }
        return save(failure: String(localized: "Failed to rename project")) { $0.projects[index].title = title }
    }

    func setProjectIcon(_ icon: ProjectIcon?, for id: UUID) throws {
        guard let index = workspace.projects.firstIndex(where: { $0.id == id && $0.detached != true && !$0.isScratch }) else {
            throw WorkspaceError("This project is no longer open.")
        }
        guard workspace.projects[index].icon != icon else { return }
        var updated = workspace
        updated.projects[index].icon = icon
        try persist(updated)
    }

    func copyProjectPath(_ id: UUID, to pasteboard: NSPasteboard) throws {
        guard let project = projects.first(where: { $0.id == id }), project.folderIsAvailable else {
            throw WorkspaceError("The project folder is no longer available.")
        }
        pasteboard.clearContents()
        guard pasteboard.setString(project.path, forType: .string) else {
            throw WorkspaceError("Couldn’t copy the project path to the clipboard.")
        }
    }

    var sidebarProjectFilter: SidebarProjectFilter {
        SidebarProjectFilter(selection: Set(sidebarProjectGroups.filter { $0.inSidebarScope == true }.map(\.id)))
    }

    func openDraftListing(for thread: Conversation) -> OpenDraftListing? {
        guard let selectedDraftListing, selectedDraftListing.applies(to: thread) else { return nil }
        return selectedDraftListing
    }

    private func isListedInSidebar(_ row: SidebarThread) -> Bool {
        openDraftListing(for: row.thread)?.listed ?? row.isListedByDefault
    }

    var selectedSidebarThreadID: UUID? {
        guard let project, let conversation, isListedInSidebar(SidebarThread(project: project, thread: conversation))
        else { return nil }
        return conversation.id
    }

    var sidebarThreads: [SidebarThread] { scopedThreads.filter(isListedInSidebar) }
    var paletteThreads: [SidebarThread] { scopedThreads.filter(\.isListedByDefault) }

    private var scopedThreads: [SidebarThread] {
        let filter = sidebarProjectFilter
        let includesScratch = scratchSidebarProject.map { filter.selection.contains($0.id) } ?? false
        let scope = filter.selection.isEmpty ? threadProjects : threadProjects.filter {
            $0.isScratch ? includesScratch : filter.selection.contains($0.id)
        }
        return SidebarThread.matching(in: scope, archived: showArchive)
    }

    func updateSidebarScope(_ edit: (inout SidebarProjectFilter) -> Void) {
        var filter = sidebarProjectFilter
        edit(&filter)
        guard filter.selection.isSubset(of: sidebarProjectGroups.map(\.id)) else { return }
        let includesScratch = scratchSidebarProject.map { filter.selection.contains($0.id) } ?? false
        let included = Set(threadProjects.filter { $0.isScratch ? includesScratch : filter.selection.contains($0.id) }.map(\.id))
        guard included != Set(workspace.projects.filter { $0.inSidebarScope == true }.map(\.id)) else { return }
        save { workspace in
            for index in workspace.projects.indices {
                workspace.projects[index].inSidebarScope = included.contains(workspace.projects[index].id) ? true : nil
            }
        }
    }

    // MARK: Project groups

    var projectGroups: [ProjectGroup] { workspace.projectGroups ?? [] }

    /// The group's projects as the sidebar lists them, with threads without a project as one entry.
    func projectGroupMembers(_ group: ProjectGroup) -> [Project] {
        group.members(in: sidebarProjectGroups)
    }

    /// The group the sidebar shows: the first whose projects are exactly the filter's selection.
    var activeProjectGroup: ProjectGroup? {
        let selection = sidebarProjectFilter.selection
        guard !selection.isEmpty else { return nil }
        return projectGroups.first { Set(projectGroupMembers($0).map(\.id)) == selection }
    }

    func showProjectGroup(_ id: UUID) {
        guard let group = projectGroups.first(where: { $0.id == id }) else { return }
        let members = Set(projectGroupMembers(group).map(\.id))
        guard !members.isEmpty else { return }
        updateSidebarScope { $0.select(members) }
    }

    /// Makes a group of the given sidebar projects under a name no other group has, and returns its id.
    @discardableResult
    func createProjectGroup(with sidebarIDs: Set<UUID> = []) -> UUID? {
        let base = String(localized: "New group")
        let names = Set(projectGroups.map(\.name))
        let name = names.contains(base)
            ? (2...).lazy.map { "\(base) \($0)" }.first { !names.contains($0) } ?? base
            : base
        let scratchID = scratchSidebarProject?.id
        let group = ProjectGroup(
            id: UUID(), name: name,
            projectIDs: sidebarProjectGroups.filter { !$0.isScratch && sidebarIDs.contains($0.id) }.map(\.id),
            includesScratch: scratchID.map(sidebarIDs.contains) == true ? true : nil)
        return save { $0.projectGroups = ($0.projectGroups ?? []) + [group] } ? group.id : nil
    }

    /// Keeps the old name when the new one is blank.
    func renameProjectGroup(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = projectGroups.firstIndex(where: { $0.id == id }),
              projectGroups[index].name != name else { return }
        save { $0.projectGroups?[index].name = name }
    }

    /// Adds a sidebar project to the group or takes it out. While the sidebar shows the group, it follows the edit.
    func setProjectGroupMember(_ id: UUID, project sidebarID: UUID, included: Bool) {
        guard let index = projectGroups.firstIndex(where: { $0.id == id }),
              let project = sidebarProjectGroups.first(where: { $0.id == sidebarID }),
              projectGroups[index].contains(project) != included else { return }
        let shown = activeProjectGroup?.id == id
        var group = projectGroups[index]
        if project.isScratch {
            group.includesScratch = included ? true : nil
        } else if included {
            group.projectIDs.append(project.id)
        } else {
            group.projectIDs.removeAll { $0 == project.id }
        }
        let members = Set(projectGroupMembers(group).map(\.id))
        let includesScratch = scratchSidebarProject.map { members.contains($0.id) } ?? false
        save { workspace in
            workspace.projectGroups?[index] = group
            guard shown else { return }
            for item in workspace.projects.indices {
                let member = workspace.projects[item]
                let inScope = member.detached != true && (member.isScratch ? includesScratch : members.contains(member.id))
                workspace.projects[item].inSidebarScope = inScope ? true : nil
            }
        }
    }

    /// The sidebar keeps showing the group's projects; only the name for them goes.
    func deleteProjectGroup(_ id: UUID) {
        guard projectGroups.contains(where: { $0.id == id }) else { return }
        save { workspace in
            workspace.projectGroups?.removeAll { $0.id == id }
            if workspace.projectGroups?.isEmpty == true { workspace.projectGroups = nil }
        }
    }

    /// Opens or closes a heading of the grouped sidebar; `nil` is the heading for projects in no group.
    func setProjectGroupCollapsed(_ id: UUID?, collapsed: Bool) {
        let value: Bool? = collapsed ? true : nil
        if let id {
            guard let index = projectGroups.firstIndex(where: { $0.id == id }),
                  projectGroups[index].sidebarCollapsed != value else { return }
            save { $0.projectGroups?[index].sidebarCollapsed = value }
        } else {
            guard workspace.ungroupedProjectsCollapsed != value else { return }
            save { $0.ungroupedProjectsCollapsed = value }
        }
    }

    func setSidebarFolderCollapsed(_ collapsed: Bool, for id: UUID) {
        setSidebarGroupFlag(\.sidebarFolderCollapsed, for: id, to: collapsed ? true : nil)
    }

    func setProjectPinned(_ id: UUID, pinned: Bool) {
        setSidebarGroupFlag(\.pinned, for: id, to: pinned)
    }

    private func setSidebarGroupFlag(_ flag: WritableKeyPath<Project, Bool?>, for id: UUID, to value: Bool?) {
        guard let target = threadProjects.first(where: { $0.id == id }), target[keyPath: flag] != value else { return }
        save { workspace in
            for index in workspace.projects.indices {
                let member = workspace.projects[index]
                if member.id == id || (member.isScratch && target.isScratch && member.detached != true) {
                    workspace.projects[index][keyPath: flag] = value
                }
            }
        }
    }

    func addConversation(in requestedProject: UUID? = nil) {
        addConversation(in: requestedProject, navigation: .visit)
    }

    func newThreadReusesOpenDraft(in target: Project) -> Bool {
        guard failedStartupDraftProject == nil, let open = openThreadKey,
              conversation?.canReuseForNewThread == true else { return false }
        if target.isScratch { return reusableScratchDraft == open }
        guard target.id == open.projectID else { return false }
        var preview = target
        preview.selectNewThreadDraft(viewedThread: open.threadID, startingIn: workspace.newThreadWorkspace(for: target))
        return preview.selectedConversation == open.threadID
    }

    private func addConversation(in requestedProject: UUID?, navigation: NavigationChange) {
        guard !blocksLeavingThread else { return }
        let projectID = requestedProject ?? project?.id ?? projects.first?.id
        if projectID == nil || threadProjects.contains(where: { $0.id == projectID && $0.isScratch }) {
            startScratchThread()
            return
        }
        guard let index = workspace.projects.firstIndex(where: { $0.id == projectID && $0.detached != true }) else {
            openFolder(startThread: true)
            return
        }
        do {
            let viewedThread = conversation?.id
            let start = workspace.newThreadWorkspace(for: workspace.projects[index])
            try openProjectDraft(at: index, navigation: navigation) {
                $0.selectNewThreadDraft(viewedThread: viewedThread, startingIn: start)
            }
        } catch { self.error = error.localizedDescription }
    }

    private func openProjectDraft(at index: Int, navigation: NavigationChange, select: (inout Project) -> Void) throws {
        var updated = workspace
        updated.selectedProject = updated.projects[index].id
        select(&updated.projects[index])
        if updated.selectedProject == workspace.selectedProject,
           updated.projects[index].selectedConversation == conversation?.id,
           process != nil, failedStartupDraftProject == nil {
            showArchive = false
            return
        }
        try persist(updated, navigation: navigation)
        failedStartupDraftProject = nil
        showArchive = false
        connect()
    }

    func startScratchThread() {
        guard !blocksLeavingThread, store != nil else { return }
        do {
            let thread = Conversation(id: UUID(), title: "New thread", isDraft: true)
            try openScratchDraft(thread, updating: { _ in })
        } catch {
            self.error = error.localizedDescription
        }
    }

    private var reusableScratchDraft: ThreadKey? {
        if let stored = threadProjects.last(where: \.isScratch), stored.folderIsAvailable,
           let empty = stored.conversations.first(where: \.canReuseForNewThread) {
            return ThreadKey(projectID: stored.id, threadID: empty.id)
        }
        if let project, project.isScratch, project.folderIsAvailable, conversation?.canReuseForNewThread == true {
            return openThreadKey
        }
        return nil
    }

    @discardableResult
    func openNewScratchDraft() -> Bool {
        guard !blocksLeavingThread else { return false }
        if let target = reusableScratchDraft {
            selectConversation(target.threadID, in: target.projectID)
            guard openThreadKey == target else { return false }
            showArchive = false
            return true
        }
        let previous = conversation?.id
        startScratchThread()
        return project?.isScratch == true && conversation?.id != previous
    }

    private func makeScratchProject(for thread: Conversation, store: WorkspaceStore) throws -> Project {
        var scratch = try store.makeScratchProject(for: thread)
        if let group = scratchSidebarProject {
            scratch.inSidebarScope = group.inSidebarScope
            scratch.pinned = group.pinned
            scratch.sidebarFolderCollapsed = group.sidebarFolderCollapsed
        }
        return scratch
    }

    private func openScratchDraft(_ thread: Conversation, updating edit: (inout Workspace) -> Void) throws {
        guard let store else { throw WorkspaceError("Could not open the workspace.") }
        let scratch = try makeScratchProject(for: thread, store: store)
        var updated = workspace
        edit(&updated)
        updated.projects.append(scratch)
        updated.selectedProject = scratch.id
        do {
            try persist(updated)
        } catch {
            store.discardEmptyScratchFolder(scratch)
            throw error
        }
        showArchive = false
        connect()
    }

    func convertScratchThread(_ id: UUID, in projectID: UUID) -> Bool {
        guard !operationsInProgress, parkedTurns[id] == nil,
              let index = workspace.projects.firstIndex(where: { $0.id == projectID && $0.isScratch }),
              let thread = workspace.projects[index].conversations.first(where: { $0.id == id }) else { return false }
        let path = workspace.projects[index].path
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let failure = String(localized: "Could not turn thread into a project")
        guard folder.resolvingSymlinksInPath().path == path,
              (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            toasts.add(.error, title: failure,
                       description: String(localized: "The thread’s workspace folder is no longer available."))
            return false
        }
        return save(failure: failure) {
            $0.projects[index].kind = nil
            $0.projects[index].title = thread.title
            $0.projects[index].inSidebarScope = nil
            $0.projects[index].pinned = nil
            $0.projects[index].sidebarFolderCollapsed = nil
        }
    }

    func switchDraftProject(to projectID: UUID?, from scope: DraftProjectScope? = nil) {
        guard canSwitchDraftProject, let store, let source = selectedProjectIndex, let project,
              var thread = conversation, project.id != projectID,
              scope == nil || scope == draftProjectScope else { return }
        let target = workspace.projects.firstIndex { $0.id == projectID && !$0.isScratch && $0.detached != true }
        guard projectID == nil ? !project.isScratch : target != nil else { return }
        if let target, (try? ProjectFolder.existing(at: URL(fileURLWithPath: workspace.projects[target].path))) == nil {
            error = String(localized: "The project folder is no longer available.")
            return
        }
        if !thread.hasDraftContent, let target {
            guard save({
                $0.projects[target].openSavedDraft(startingIn: $0.newThreadWorkspace(for: $0.projects[target]))
                $0.selectedProject = $0.projects[target].id
            }) else { return }
            showArchive = false
            connect()
            return
        }
        if !thread.hasDraftContent {
            startScratchThread()
            return
        }

        do {
            if project.isScratch, try !FileManager.default.contentsOfDirectory(atPath: project.path).isEmpty {
                throw WorkspaceError("Turn this thread into a project to keep its scratch files.")
            }
            // A moved draft starts where new threads in its new project start.
            (target.map { workspace.newThreadWorkspace(for: workspace.projects[$0]) } ?? .local).apply(to: &thread)
            let scratch = target == nil ? try makeScratchProject(for: thread, store: store) : nil
            guard save({
                if let target {
                    $0.projects[target].conversations.insert(thread, at: 0)
                    $0.projects[target].selectedConversation = thread.id
                    $0.selectedProject = $0.projects[target].id
                } else if let scratch {
                    $0.projects.append(scratch)
                    $0.selectedProject = scratch.id
                }
                if project.isScratch {
                    $0.projects.remove(at: source)
                } else {
                    $0.projects[source].conversations.removeAll { $0.id == thread.id }
                    $0.projects[source].selectedConversation = $0.projects[source].conversations.first { !$0.archived }?.id
                }
            }) else {
                if let scratch { store.discardEmptyScratchFolder(scratch) }
                return
            }
            store.discardEmptyScratchFolder(project)
            showArchive = false
            connect()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func selectConversation(_ id: UUID, in projectID: UUID) {
        guard !blocksLeavingThread,
              let index = workspace.projects.firstIndex(where: { $0.id == projectID && $0.detached != true }),
              workspace.projects[index].conversations.contains(where: { $0.id == id }),
              project?.id != projectID || conversation?.id != id || failedStartupDraftProject != nil else { return }
        do {
            try persistSelection(id, at: index)
            connect()
        } catch { self.error = error.localizedDescription }
    }

    private func persistSelection(_ id: UUID, at projectIndex: Int, navigation: NavigationChange = .visit) throws {
        var updated = workspace
        updated.selectedProject = updated.projects[projectIndex].id
        updated.projects[projectIndex].selectedConversation = id
        if let index = updated.projects[projectIndex].conversations.firstIndex(where: { $0.id == id }),
           case .woke = updated.projects[projectIndex].conversations[index].snoozeStatus(at: now()) {
            updated.projects[projectIndex].conversations[index].snoozedUntil = nil
        }
        try persist(updated, navigation: navigation)
        failedStartupDraftProject = nil
    }

    func copyThreadReference(_ id: UUID, in projectID: UUID, to pasteboard: NSPasteboard) throws {
        guard let thread = threadProjects.first(where: { $0.id == projectID })?.conversations.first(where: { $0.id == id }),
              thread.isDraft != true else {
            throw WorkspaceError("This thread doesn’t have a link.")
        }
        let workspaceID = try linkWorkspaceID()
        let link = ThreadLink(workspaceID: workspaceID, root: root, projectID: projectID, threadID: id)
        try ThreadReference(link: link, title: thread.title).copy(to: pasteboard)
    }

    func copyDraftLink(_ id: UUID, in projectID: UUID, to pasteboard: NSPasteboard) throws {
        guard threadProjects.first(where: { $0.id == projectID })?.conversations.contains(where: {
            $0.id == id && $0.isDraft == true && !$0.archived
        }) == true else { throw WorkspaceError("This draft doesn’t have a link.") }
        let workspaceID = try linkWorkspaceID()
        try DraftLink(workspaceID: workspaceID, root: root, draftID: id).copy(to: pasteboard)
    }

    private func linkWorkspaceID() throws -> UUID {
        if let id = workspace.threadLinkID { return id }
        let id = UUID()
        var updated = workspace
        updated.threadLinkID = id
        try persist(updated)
        return id
    }

    func openPromptLink(_ url: URL) -> Bool {
        guard PromptLink.handles(url) else { return false }
        do {
            let link = try PromptLink(url: url)
            guard store != nil else { throw WorkspaceError("Finish opening the workspace and try the prompt link again.") }
            if let review = promptLinkReview {
                guard review.link == link else {
                    throw WorkspaceError("Finish reviewing the current prompt and open the other link again.")
                }
            } else {
                promptLinkReview = PromptLinkReview(link: link, alreadyOpened: lastOpenedPromptLink?.link == link)
            }
            threadLinkError = nil
        } catch {
            threadLinkError = error.localizedDescription
        }
        return true
    }

    func matchingPromptLinkProjects(for review: PromptLinkReview) async throws -> [PromptLinkProject] {
        try validatePromptLinkReview(review)
        return try await matchingGitHubProjects(for: review) { try validatePromptLinkReview(review) }
    }

    func matchingGitHubProjects(for review: PromptLinkReview, validate: () throws -> Void) async throws -> [PromptLinkProject] {
        guard let repository = review.link.repository else { return [] }
        var matches: [PromptLinkProject] = []
        for project in projects.sorted(by: { $0.lastActivity > $1.lastActivity }) {
            try Task.checkCancellation()
            guard let candidate = PromptLinkProject(project, review: review) else { continue }
            if (try? await makeGitHubReader(candidate.path).repository(matching: repository, scope: .promptLink)) != nil,
               projects.contains(where: candidate.matches) {
                matches.append(candidate)
            }
            try validate()
        }
        return matches
    }

    func promptLinkCloneRequest(for review: PromptLinkReview) throws -> (ProjectPickerRequest, GhqRemote) {
        try requirePromptLinkReview(review)
        guard let repository = review.link.repository,
              let remote = try GhqRemote.parse("https://github.com/\(repository.slug).git") else {
            throw WorkspaceError("This link has no repository.")
        }
        let request = ProjectPickerRequest(relinking: nil, startThread: review.link.pullRequest == nil,
                                           initialPath: ProjectFolder.addProjectInitialPath(workspace.addProjectBaseDirectory),
                                           promptLink: review)
        return (request, remote)
    }

    func openPromptLinkDraft(_ review: PromptLinkReview, in candidate: PromptLinkProject) async throws {
        try requirePromptLinkReview(review)
        guard review.link.pullRequest == nil else {
            throw WorkspaceError("Confirm the pull request checkout to open its draft.")
        }
        let changed = WorkspaceError("The linked project changed. Find the registered project again.")
        guard let repository = review.link.repository, candidate.reviewID == review.id,
              projects.contains(where: candidate.matches) else { throw changed }
        do {
            _ = try await makeGitHubReader(candidate.path).repository(matching: repository, scope: .promptLink)
        } catch {
            try Task.checkCancellation()
            throw changed
        }
        try requirePromptLinkReview(review)
        guard let index = workspace.projects.firstIndex(where: candidate.matches) else { throw changed }
        var updated = workspace
        let draft = linkedPromptDraft(review.link, in: updated.projects[index],
                                      startingIn: updated.newThreadWorkspace(for: updated.projects[index]))
        updated.projects[index].selectDraft(seed: draft)
        updated.selectedProject = candidate.id
        updated.welcomeCompleted = true
        try persist(updated)
        lastOpenedPromptLink = review
        failedStartupDraftProject = nil
        showArchive = false
        showingWelcome = false
        connect()
    }

    func openPromptLinkDraft(_ review: PromptLinkReview) throws {
        try requirePromptLinkReview(review)
        var draft = linkedPromptDraft(review.link, in: nil, startingIn: .local)
        if let reference = review.link.pullRequest {
            draft.composerText = [draft.composerText, reference.url.absoluteString].compactMap { $0 }.joined(separator: "\n\n")
        }
        try openScratchDraft(draft, updating: { $0.welcomeCompleted = true })
        lastOpenedPromptLink = review
        showingWelcome = false
    }

    private func validatePromptLinkReview(_ review: PromptLinkReview) throws {
        try Task.checkCancellation()
        guard promptLinkReview?.id == review.id, lastOpenedPromptLink?.id != review.id,
              queueEdit == nil, pendingThreadLink == nil else {
            throw WorkspaceError("Finish the current operation and open the prompt link again.")
        }
    }

    private func requirePromptLinkReview(_ review: PromptLinkReview) throws {
        try checkCanOpenProject()
        try validatePromptLinkReview(review)
    }

    private func linkedPromptDraft(_ link: PromptLink, in project: Project?,
                                   startingIn start: NewThreadWorkspace) -> Conversation {
        var draft = start.newDraft()
        draft.composerText = link.prompt.isEmpty ? nil : link.prompt
        if let hint = link.modelHint {
            let inherited = workspace.newThreadModel(in: project)
            let profiles = [inherited, workspace.model].filter { $0.provider.rawValue == hint.provider }
            let options = composerModelOptions(profiles: profiles, includeCatalog: hint.model != nil)
            if let match = options.first(where: {
                $0.unavailableReason == nil && (hint.model == nil || $0.settings.model == hint.model)
            }), match.id != inherited.identity {
                draft.modelSelection = match.settings
            }
        }
        return draft
    }

    func resolvePullRequestPromptLink(_ review: PromptLinkReview) async throws -> PullRequestPromptLinkTarget {
        try validatePromptLinkReview(review)
        let reference = try pullRequestReference(for: review)
        if let thread = try linkedPullRequestThread(for: reference) { return .thread(thread) }
        guard let project = try await matchingPromptLinkProjects(for: review).first else {
            return .missingProject
        }
        let checkout = try await pullRequestPromptCheckout(for: reference, project: project)
        return .checkout(checkout)
    }

    func openPullRequestPromptLinkThread(_ review: PromptLinkReview, target: PullRequestPromptLinkTarget.Thread,
                                         replaceDraft: Bool) async throws {
        try requirePromptLinkReview(review)
        guard let store else { throw WorkspaceError("Could not open the workspace.") }
        let reference = try pullRequestReference(for: review)
        let revision = composerRevision
        func resolve() throws -> (Int, Conversation) {
            guard promptLinkReview?.id == review.id, composerRevision == revision,
                  try linkedPullRequestThread(for: reference) == target,
                  let p = workspace.projects.firstIndex(where: { $0.id == target.projectID }),
                  let thread = workspace.projects[p].conversations.first(where: { $0.id == target.threadID }) else {
                throw WorkspaceError("The linked thread or its draft changed. Refresh the link before opening it.")
            }
            return (p, thread)
        }
        func select(_ p: Int, _ thread: Conversation) throws {
            var updated = workspace
            if !review.link.prompt.isEmpty, replaceDraft || !target.needsReplacement(for: review.link.prompt),
               let t = updated.projects[p].conversations.firstIndex(where: { $0.id == thread.id }) {
                updated.projects[p].conversations[t].composerText = review.link.prompt
            }
            updated.projects[p].selectedConversation = thread.id
            updated.selectedProject = target.projectID
            updated.welcomeCompleted = true
            try persist(updated)
            lastOpenedPromptLink = review
        }
        if project?.id == target.projectID, conversation?.id == target.threadID, phase != .closed {
            if phase == .connecting, let process {
                guard try await waitForOpeningThread(process) else { throw CancellationError() }
                try requirePromptLinkReview(review)
            }
            let (p, thread) = try resolve()
            guard thread.isDraft == true || !messages.isEmpty else {
                throw WorkspaceError("The linked thread’s history is missing.")
            }
            try select(p, thread)
            finishOpeningThreadLink()
            return
        }
        guard try await stageThreadLink(store: store, resolve: resolve, select: select) else {
            throw WorkspaceError("The current thread changed. Open the link again.")
        }
    }

    /// A returned checkout needs fresh confirmation because the pull request moved.
    func preparePullRequestPromptLink(_ review: PromptLinkReview, target: PullRequestPromptLinkTarget.Checkout)
        async throws -> PullRequestPromptLinkTarget.Checkout? {
        try requirePromptLinkReview(review)
        let reference = try pullRequestReference(for: review)
        let project = target.project
        guard target.details.reference == reference, project.reviewID == review.id, store != nil,
              projects.contains(where: project.matches) else {
            throw WorkspaceError("The selected project changed. Refresh the link before checking out.")
        }
        return try await runGitMutation {
            let result = try await preparePullRequestWorktree(target) {
                try validatePromptLinkReview(review)
                guard try linkedPullRequestThread(for: reference) == nil else {
                    throw WorkspaceError("A thread is already linked to this pull request. Refresh the link to open it.")
                }
            }
            guard case let .ready(checkout, current) = result else { return result.changedTarget }

            let draft = Conversation(id: checkout.owner, title: "New thread", location: .worktree(path: checkout.path, base: checkout.head),
                                 isDraft: true, composerText: review.link.prompt.isEmpty ? nil : review.link.prompt,
                                 linkedPullRequests: [.init(current.details, source: .manual, at: now())])
            var updated = workspace
            let index = try pullRequestProjectIndex(current.project)
            clearPendingPullRequestCheckout(checkout, in: &updated.projects[index])
            updated.projects[index].selectDraft(seed: draft)
            updated.selectedProject = project.id
            try finishPullRequestPromptLink(review, with: updated, watchingNewLinksIn: index)
            return nil
        }
    }

    func preparePullRequestWorktree(
        _ target: PullRequestPromptLinkTarget.Checkout,
        validate: () throws -> Void
    ) async throws -> PullRequestWorktreePreparation {
        guard let store else { throw WorkspaceError("Could not open the workspace.") }
        let reference = target.details.reference
        let project = target.project
        let current = try await pullRequestPromptCheckout(for: reference, project: project)
        guard current.root == target.root else {
            throw WorkspaceError("The selected Git checkout changed. Refresh the link before checking out.")
        }
        if current.details.headOID != target.details.headOID || current.details.headRef != target.details.headRef {
            return .changed(current)
        }
        try validate()
        let git = GitWorkspace(path: current.root)
        try await git.fetchPullRequestCommit(current.details.headOID, from: reference)
        _ = try await makeGitHubReader(project.path).repository(matching: reference.repository, scope: .promptLink)
        guard current.root == (try await GitWorkspace(path: project.path).repositoryRoot()) else {
            throw WorkspaceError("The selected Git checkout changed. Refresh the link before checking out.")
        }
        try validate()
        let checkout = try await pendingPullRequestCheckout(current, store: store, git: git)
        try validate()
        _ = try await git.createWorktree(checkout, requireClean: true)
        try validate()
        return .ready(checkout, current)
    }

    func clearPendingPullRequestCheckout(_ checkout: GitWorkspace.PendingCheckout, in project: inout Project) {
        let pending = project.pendingPullRequestCheckouts?.filter { $0.checkout.owner != checkout.owner }
        project.pendingPullRequestCheckouts = pending?.isEmpty == false ? pending : nil
    }

    private func pullRequestReference(for review: PromptLinkReview) throws -> GitHubPullRequestReference {
        guard let reference = review.link.pullRequest else { throw WorkspaceError("This link has no pull request.") }
        return reference
    }

    private func linkedPullRequestThread(for reference: GitHubPullRequestReference) throws -> PullRequestPromptLinkTarget.Thread? {
        let linked = projects.flatMap { project in
            project.conversations.filter { !$0.archived && $0.pullRequestLinks.contains { $0.reference == reference } }
                .map { (project, $0) }
        }.max { ($0.1.lastActiveAt ?? .distantPast) < ($1.1.lastActiveAt ?? .distantPast) }
        guard let (project, thread) = linked else { return nil }
        let directory = thread.workingLocation.directory(in: project)
        guard !thread.workingLocation.needsWorktree, thread.worktreeLaunch == nil, thread.composerSubmission == nil,
              let folder = try? ProjectFolder.existing(at: URL(fileURLWithPath: directory, isDirectory: true)) else {
            throw WorkspaceError("The linked thread’s checkout or composer is unavailable.")
        }
        return .init(projectID: project.id, threadID: thread.id, title: thread.title,
                     directory: folder.path, composerText: thread.composerText)
    }

    private func pullRequestPromptCheckout(for reference: GitHubPullRequestReference, project: PromptLinkProject)
        async throws -> PullRequestPromptLinkTarget.Checkout {
        _ = try pullRequestProjectIndex(project)
        let git = GitWorkspace(path: project.path)
        let root = try await git.repositoryRoot()
        let details = try await makeGitHubReader(project.path).pullRequestDetails(
            for: reference.number, in: reference.repository, scope: .promptLink)
        guard root == (try await git.repositoryRoot()),
              details.headOID.wholeMatch(of: #/[0-9a-f]{40}/#) != nil, !details.headRef.isEmpty,
              !details.headRef.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw WorkspaceError("GitHub didn’t provide a valid head for this checkout.")
        }
        _ = try pullRequestProjectIndex(project)
        try Task.checkCancellation()
        return .init(project: project, root: root, details: details)
    }

    func pullRequestProjectIndex(_ project: PromptLinkProject) throws -> Int {
        guard let index = workspace.projects.firstIndex(where: project.matches) else { throw WorkspaceError("The selected project’s folder is unavailable.") }
        return index
    }

    private func pendingPullRequestCheckout(_ target: PullRequestPromptLinkTarget.Checkout,
                                            store: WorkspaceStore, git: GitWorkspace) async throws -> GitWorkspace.PendingCheckout {
        let reference = target.details.reference
        let head = target.details.headOID
        let index = try pullRequestProjectIndex(target.project)
        var pending = workspace.projects[index].pendingPullRequestCheckouts ?? []
        if let old = pending.first(where: { $0.reference == reference }) {
            let path = GitWorkspace.canonicalCheckoutPath(old.checkout.path)
            let isInUse = workspace.projects.contains { project in
                GitWorkspace.canonicalCheckoutPath(project.path) == path || project.conversations.contains { thread in
                    GitWorkspace.canonicalCheckoutPath(thread.workingLocation.directory(in: project)) == path
                }
            }
            guard !isInUse else {
                throw WorkspaceError(String(localized: "The earlier pull request checkout at \(path) belongs to another thread or project."))
            }
            if old.checkout.head == head { return old.checkout }
            try await git.discardPendingCheckout(old.checkout, attached: false)
            guard try await !git.worktrees().contains(where: { $0.path == old.checkout.path }) else {
                throw WorkspaceError(String(localized: "The earlier worktree at \(old.checkout.path) could not be safely removed. Review it before retrying."))
            }
            pending.removeAll { $0.reference == reference }
        }

        let id = UUID()
        let targetPath = try store.worktree(project: target.project.id, conversation: id, directory: workspace.worktreesDirectory)
        let branch = "pi/pr-\(reference.number)-\(id.uuidString.lowercased())"
        let checkout = try await git.pinWorktree(at: targetPath.path, branch: branch, base: head, owner: id)
        guard checkout.head == head else { throw WorkspaceError("The local commit differs from the reviewed pull request head.") }
        try Task.checkCancellation()
        var updated = workspace
        pending.append(.init(reference: reference, checkout: checkout))
        updated.projects[try pullRequestProjectIndex(target.project)].pendingPullRequestCheckouts = pending
        try persist(updated)
        return checkout
    }

    private func finishPullRequestPromptLink(_ review: PromptLinkReview, with state: Workspace,
                                             watchingNewLinksIn project: Int) throws {
        var updated = state
        updated.welcomeCompleted = true
        let starts = markNewPullRequestWatches(in: &updated, project: project, thread: 0)
        try persist(updated)
        startPendingPullRequestWatches(starts.links, in: starts.key)
        lastOpenedPromptLink = review
        showingWelcome = false
        showArchive = false
        failedStartupDraftProject = nil
        connect()
    }

    func requirePullRequestThreadNavigation() throws {
        try checkCanOpenProject()
        guard queueEdit == nil, pendingThreadLink == nil, promptLinkReview == nil else {
            throw WorkspaceError("Finish the current operation and try the pull request action again.")
        }
    }

    func pullRequestDraftHasNoHistory(_ scope: ThreadGitHubScope) -> Bool {
        guard let store else { return false }
        return !store.hasSavedHistory(project: scope.projectID, conversation: scope.threadID)
    }

    func validatePullRequestRepository(_ repository: GitHubRepository, in project: PromptLinkProject) async throws {
        _ = try await makeGitHubReader(project.path).repository(matching: repository, scope: .promptLink)
    }

    func canAddPullRequestContext(to scope: DraftProjectScope?) -> Bool {
        store != nil && scope != nil && scope == draftProjectScope && canUseQueue && pendingAgentQuestion == nil &&
            queueEdit == nil && pendingThreadLink == nil && promptLinkReview == nil && !blocksLeavingThread
    }

    func applyPullRequestComposerText(_ text: String, to scope: DraftProjectScope) throws {
        guard canAddPullRequestContext(to: scope),
              draft == text || editDraft(text, in: scope.threadID, preserveDraftOnCredentialMatch: true),
              savePendingComposer() else {
            throw WorkspaceError(composerSaveError ?? "The chat isn’t ready to accept input right now.")
        }
        revealPullRequestThread()
    }

    func savePullRequestThreadState(_ state: Workspace, selectingThread: Bool,
                                    watchingNewLinksIn target: (project: Int, thread: Int)? = nil) throws {
        var updated = state
        let starts = target.map { markNewPullRequestWatches(in: &updated, project: $0.project, thread: $0.thread) }
        let oldScope = gitHubScope
        try persist(updated)
        if let starts { startPendingPullRequestWatches(starts.links, in: starts.key) }
        if selectingThread {
            let reconnect = gitHubScope != oldScope || phase == .closed || failedStartupDraftProject != nil
            finishOpeningThreadLink()
            if reconnect { connect() }
            if gitHubScope == oldScope { revealPullRequestThread() }
        }
    }

    private func revealPullRequestThread() {
        threadSelectionRevision += 1
        objectWillChange.send()
    }

    @discardableResult
    func openThreadLink(_ text: String) async -> Bool {
        rejectPendingThreadLink()
        do {
            guard let link = WorkspaceLink(text: text) else { throw WorkspaceError("Enter a tncode thread link or draft link.") }
            guard let store else { throw WorkspaceError("Finish opening the workspace and try the thread link again.") }
            switch link {
            case let .draft(draft): return try await openDraftLink(draft, store: store)
            case let .thread(thread): return try await openSubmittedThreadLink(thread, store: store)
            }
        } catch {
            threadLinkError = error.localizedDescription
            return false
        }
    }

    private func openDraftLink(_ link: DraftLink, store: WorkspaceStore) async throws -> Bool {
        guard let workspaceID = workspace.threadLinkID,
              link.workspace == ThreadLink.workspaceScope(id: workspaceID, root: root) else {
            throw WorkspaceError("This draft link belongs to a different tncode workspace.")
        }
        if let projectID = promotedDraftLinks[link.draftID] {
            let promoted = ThreadLink(workspaceID: workspaceID, root: root, projectID: projectID, threadID: link.draftID)
            return try await openSubmittedThreadLink(promoted, store: store)
        }
        guard let index = workspace.projects.firstIndex(where: { project in
            project.detached != true && project.conversations.contains { $0.id == link.draftID }
        }), let thread = workspace.projects[index].conversations.first(where: {
            $0.id == link.draftID && $0.isDraft == true && !$0.archived
        }) else { throw WorkspaceError("The linked draft is unavailable.") }
        let project = workspace.projects[index]
        try requireLinkedCheckout(thread.workingLocation.directory(in: project), target: String(localized: "draft"))
        let isSelected = self.project?.id == project.id && conversation?.id == thread.id
        if !isSelected || phase == .closed {
            try requireLinkNavigation()
            if !isSelected { try persistSelection(thread.id, at: index) }
            connect()
        }
        finishOpeningThreadLink()
        return true
    }

    private func openSubmittedThreadLink(_ link: ThreadLink, store: WorkspaceStore) async throws -> Bool {
        let (index, thread) = try linkedThread(link)
        let project = workspace.projects[index]
        if self.project?.id == project.id, conversation?.id == thread.id, phase != .closed {
            if phase == .connecting, let process {
                return try await waitForOpeningThread(process)
            }
            finishOpeningThreadLink()
            return true
        }
        return try await stageThreadLink(store: store, resolve: { try self.linkedThread(link) }) { index, thread in
            try self.persistSelection(thread.id, at: index)
        }
    }

    private func waitForOpeningThread(_ worker: any PiConnection) async throws -> Bool {
        try await withCheckedThrowingContinuation { pendingThreadLink = (worker, $0) }
    }

    private func stageThreadLink(store: WorkspaceStore, resolve: @escaping () throws -> (Int, Conversation),
                                 select: @escaping (Int, Conversation) throws -> Void) async throws -> Bool {
        let (index, thread) = try resolve()
        let project = workspace.projects[index]
        let command = try linkedOpenCommand(project: project, thread: thread, store: store)
        if command.requireHistory {
            try WorkspaceHistory.checkThread(in: root, projectID: project.id, threadID: thread.id)
        }
        // A thread whose agent was kept for its background work has it open already: opening the thread takes it over.
        if lingeringAgents[thread.id]?.thread == ThreadKey(projectID: project.id, threadID: thread.id) {
            try select(index, thread)
            connect()
            finishOpeningThreadLink()
            return true
        }
        func selectWhenReady() throws {
            let (index, thread) = try resolve()
            let current = try linkedOpenCommand(project: workspace.projects[index], thread: thread, store: store)
            guard current == command else { throw WorkspaceError("The linked thread changed. Open the link again.") }
            try select(index, thread)
        }
        let worker = try conversationWorker(store, command: command)
        return try await withCheckedThrowingContinuation { result in
            pendingThreadLink = (worker, result)
            worker.onClose = { [weak self, weak worker] in
                guard let self, let worker, self.pendingThreadLink?.worker === worker else { return }
                self.rejectPendingThreadLink(String(localized: "The Pi helper exited while opening the linked thread."))
            }
            worker.onEvent = { [weak self, weak worker] event in
                guard let self, let worker else { return }
                self.receiveOpeningThreadLink(event, command: command, worker: worker, select: selectWhenReady)
            }
            do { try worker.send(command) }
            catch { rejectPendingThreadLink(error.localizedDescription) }
        }
    }

    private func receiveOpeningThreadLink(_ event: PiEvent, command: OpenConversation, worker: any PiConnection,
                                          select: () throws -> Void) {
        guard let pending = pendingThreadLink, pending.worker === worker else { return }
        do {
            switch event {
            case let .credential(id, read):
                guard let config = command.config else { throw WorkspaceError("The Pi transcript cannot access model credentials.") }
                try replyToCredential(id, read: read, account: config.account, worker: worker)
            case let .modelCatalog(catalog, levels):
                applyPiCatalog(catalog, levels)
            case .ready:
                try select()
                pendingThreadLink = nil
                resetConnection()
                error = nil
                attach(worker, command: command)
                receive(event, from: worker, account: command.config?.account)
                finishOpeningThreadLink()
                pending.result.resume(returning: true)
            case let .fatal(message):
                rejectPendingThreadLink(message)
            default: break
            }
        } catch { rejectPendingThreadLink(error.localizedDescription) }
    }

    private func rejectPendingThreadLink(_ message: String? = nil) {
        guard let pending = pendingThreadLink else { return }
        pendingThreadLink = nil
        if pending.worker !== process { pending.worker.close() }
        if let message { pending.result.resume(throwing: WorkspaceError(message)) }
        else { pending.result.resume(returning: false) }
    }

    private func finishOpeningThreadLink() {
        failedStartupDraftProject = nil
        threadLinkError = nil
        showingWelcome = false
        showArchive = false
    }

    func openThreadLink(from pasteboard: NSPasteboard) async {
        await openThreadLink(pasteboard.string(forType: .string) ?? "")
    }

    private func linkedThread(_ link: ThreadLink) throws -> (Int, Conversation) {
        guard let workspaceID = workspace.threadLinkID,
              link.workspace == ThreadLink.workspaceScope(id: workspaceID, root: root) else {
            throw WorkspaceError("This thread link belongs to a different tncode workspace.")
        }
        guard let index = workspace.projects.firstIndex(where: { $0.id == link.projectID && $0.detached != true }),
              let thread = workspace.projects[index].conversations.first(where: { $0.id == link.threadID }),
              thread.isDraft != true else { throw WorkspaceError("The linked thread is unavailable.") }
        guard !thread.archived else { throw WorkspaceError("The linked thread is archived. Restore it from the archive and try again.") }
        return (index, thread)
    }

    private func linkedOpenCommand(project: Project, thread: Conversation, store: WorkspaceStore) throws -> OpenConversation {
        try requireLinkNavigation()
        guard !thread.workingLocation.needsWorktree, thread.worktreeLaunch == nil else {
            throw WorkspaceError("The linked thread’s checkout is unavailable.")
        }
        if thread.importedPiSessionID == nil {
            try requireLinkedCheckout(thread.workingLocation.directory(in: project), target: String(localized: "thread"))
        }
        var command = try openCommand(project: project, thread: thread, store: store)
        command.requireHistory = thread.isDraft != true
        return command
    }

    private func requireLinkNavigation() throws {
        guard !operationsInProgress, queueEdit == nil else {
            throw WorkspaceError("Finish the current operation or queued message edit and try the thread link again.")
        }
    }

    private func requireLinkedCheckout(_ directory: String, target: String) throws {
        var isDirectory: ObjCBool = false
        guard directory.hasPrefix("/"), !directory.utf8.contains(0),
              FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw WorkspaceError(String(localized: "The linked \(target)’s checkout is unavailable."))
        }
    }

    func canOpenForkLink(_ id: UUID) -> Bool {
        !operationsInProgress && project?.conversations.contains { $0.id == id } == true
    }

    func gitHubReader(in scope: ThreadGitHubScope) -> GitHubReader {
        makeGitHubReader(scope.directory)
    }

    func gitHubReader(directory: String) -> GitHubReader {
        makeGitHubReader(directory)
    }

    func linkedGitHubReader(in scope: ThreadGitHubScope) -> GitHubReader {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: scope.directory, isDirectory: &isDirectory)
        return makeGitHubReader(exists && isDirectory.boolValue ? scope.directory : FileManager.default.temporaryDirectory.path)
    }

    func gitHubRepository(in scope: ThreadGitHubScope) async throws -> GitHubRepository {
        guard scope == gitHubScope, scope.canReadRepository else {
            throw WorkspaceError("Reopen Linked items for the current thread.")
        }
        let revision = threadSelectionRevision
        let repository = try await gitHubReader(in: scope).repository()
        _ = try linkedItemsThread(in: scope, revision: revision)
        return repository
    }

    func linkPullRequest(_ input: String, in scope: ThreadGitHubScope, repository: GitHubRepository?) async throws {
        guard scope == gitHubScope, conversation?.archived == false else {
            throw WorkspaceError("Reopen Linked items for the current thread.")
        }
        guard let target = ThreadPullRequestLinkInput(input) else {
            throw WorkspaceError("Enter a GitHub pull request URL or a positive number such as #42.")
        }
        let revision = threadSelectionRevision
        let details: GitHubPullRequestDetails
        do {
            switch target {
            case .url(let reference):
                details = try await linkedGitHubReader(in: scope).linkedPullRequestDetails(for: reference)
            case .number(let number):
                guard scope.canReadRepository, let repository else {
                    throw WorkspaceError("Enter the full GitHub pull request URL when the checkout repository is unavailable.")
                }
                details = try await gitHubReader(in: scope).pullRequestDetails(for: number, in: repository)
            }
        } catch GitHubReader.ReadError.repositoryChanged {
            throw WorkspaceError("The checkout’s GitHub repository changed. Reopen Link pull request to use the current checkout.")
        }
        let conversation = try linkedItemsThread(in: scope, revision: revision)
        guard !conversation.archived else { throw WorkspaceError("Reopen Linked items for the current thread.") }
        guard !conversation.pullRequestLinks.contains(where: { $0.id == details.reference }) else { return }
        try savePullRequestThread(.init(projectID: scope.projectID, threadID: scope.threadID),
                                  navigation: .visit, watchNewLinks: true) {
            $0.setPullRequestLink(details, source: .manual, at: now())
        }
    }

    func updateThreadPullRequestPreferences(_ preferences: ThreadPullRequestPreferences) throws {
        var updated = workspace
        updated.threadPullRequestPreferences = preferences == .defaults ? nil : preferences
        try persist(updated, navigation: .replace)
    }

    func unlinkPullRequest(_ reference: GitHubPullRequestReference, in scope: ThreadGitHubScope) throws {
        guard scope == gitHubScope, let conversation, !conversation.archived else {
            throw WorkspaceError("Reopen Linked items for the current thread.")
        }
        let dismiss = branchLinks(in: scope).contains { $0.reference == reference }
        let key = ThreadKey(projectID: scope.projectID, threadID: scope.threadID)
        try removePullRequest(reference, from: key, unlink: true, dismiss: dismiss)
    }

    func linkIssue(_ input: String, in scope: ThreadGitHubScope, repository: GitHubRepository) async throws {
        guard scope == gitHubScope, scope.canReadRepository, let conversation else {
            throw WorkspaceError("Reopen Linked items for the current thread.")
        }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = GitHubIssueReference(url: text)
        let number = text.wholeMatch(of: #/#?([0-9]+)/#).flatMap { Int($0.1) }
        guard let reference = url ?? number.flatMap({
            GitHubIssueReference(repository: repository, number: $0)
        }) else {
            throw WorkspaceError("Enter a GitHub issue URL or a positive number such as #42.")
        }
        guard reference.repository == repository else {
            throw WorkspaceError(String(localized: "This thread’s checkout uses \(repository.slug). Enter an issue from that repository."))
        }
        try requireUnlinkedIssue(reference, in: conversation)
        let revision = threadSelectionRevision
        let details: GitHubIssueDetails
        do {
            details = try await gitHubReader(in: scope).issueDetails(for: reference.number, in: repository)
        } catch GitHubReader.ReadError.repositoryChanged {
            throw WorkspaceError("The checkout’s GitHub repository changed. Reopen Link issue to use the current checkout.")
        }
        try requireUnlinkedIssue(reference, in: linkedItemsThread(in: scope, revision: revision))
        try saveThread(scope.threadID) { thread in
            thread.linkedIssues = thread.issueLinks + [ThreadIssueLink(reference: details.reference, title: details.title)]
        }
    }

    func unlinkIssue(_ reference: GitHubIssueReference, in scope: ThreadGitHubScope) throws {
        guard scope == gitHubScope, let conversation else {
            throw WorkspaceError("Reopen Linked items for the current thread.")
        }
        let remaining = conversation.issueLinks.filter { $0.id != reference }
        guard remaining.count != conversation.issueLinks.count else { return }
        try saveThread(scope.threadID) { $0.linkedIssues = remaining.isEmpty ? nil : remaining }
    }

    private func linkedItemsThread(in scope: ThreadGitHubScope, revision: Int) throws -> Conversation {
        try Task.checkCancellation()
        guard scope == gitHubScope, revision == threadSelectionRevision, let conversation else {
            throw WorkspaceError("The selected thread or checkout changed. Reopen Linked items and try again.")
        }
        return conversation
    }

    private func requireUnlinkedIssue(_ reference: GitHubIssueReference, in thread: Conversation) throws {
        guard !thread.issueLinks.contains(where: { $0.id == reference }) else {
            throw WorkspaceError("This issue is already linked to this thread.")
        }
    }

    func openForkLink(_ id: UUID) {
        guard canOpenForkLink(id), let project else { return }
        selectConversation(id, in: project.id)
        if conversation?.id == id { showArchive = conversation?.archived == true }
    }

    /// What Merge back takes from the open fork: its messages since the fork point through its latest finished
    /// turn. Nil while a turn runs or before one finished (T3 Code's finished run).
    var mergeBackSource: MergeBack.Source? {
        guard let thread = conversation, let origin = thread.forkOrigin else { return nil }
        return MergeBack.source(in: messages, after: origin.messageID,
                                running: phase.isRunning || turnStatus(of: thread.id) != nil)
    }

    /// T3 Code's thread.merge_back from the open fork, which is not a git merge: its conversation since the fork
    /// point waits for the parent's next turn, and the parent opens. A refusal shows T3 Code's toast, which
    /// replaces the one from the previous attempt.
    func mergeBack() {
        if let toast = mergeBackFailureToast { toasts.close(toast) }
        mergeBackFailureToast = nil
        do {
            openForkLink(try queueMergeBack())
        } catch {
            mergeBackFailureToast = toasts.add(.error, title: String(localized: "Could not merge back"))
        }
    }

    /// Adds the pending merge-back to the parent, after T3 Code's checks, and supersedes the parent's earlier
    /// pending one from this fork. Returns the parent.
    func queueMergeBack() throws -> UUID {
        guard let fork = conversation, let origin = fork.forkOrigin, let p = selectedProjectIndex else {
            throw WorkspaceError("This thread is not a fork of the target thread.")
        }
        let project = workspace.projects[p]
        guard let t = project.conversations.firstIndex(where: { $0.id == origin.threadID }),
              !project.conversations[t].archived else {
            throw WorkspaceError("The target thread is archived or deleted.")
        }
        let target = project.conversations[t]
        // Its turn, open or in the background, and every turn waiting to start in it.
        if turnStatus(of: target.id) != nil || parkedTurns[target.id] != nil || threadPanelPrompts[target.id] != nil
            || !(target.queuedMessages ?? []).isEmpty || !(target.pullRequestWakes ?? []).isEmpty
            || target.automationRun?.stage.isQueued == true
            || pendingDelegationDelivery(ThreadKey(projectID: project.id, threadID: target.id)) != nil {
            throw WorkspaceError("Finish or stop the target thread's active work and clear its queue before merging back.")
        }
        let transfers = target.contextTransfers ?? []
        if transfers.contains(where: { $0.status == .pending && $0.sourceThreadID != fork.id }) {
            throw WorkspaceError(
                "The target thread already has pending context from another side chat or fork. Send a message there first.")
        }
        guard let source = mergeBackSource else {
            throw WorkspaceError("Complete a run in this fork before merging it back")
        }
        let id = UUID()
        let date = now()
        var updated = workspace
        updated.projects[p].conversations[t].contextTransfers = transfers.map { transfer in
            guard transfer.status == .pending, transfer.sourceThreadID == fork.id else { return transfer }
            var superseded = transfer
            superseded.status = .superseded
            superseded.error = "Superseded by merge-back transfer \(id.uuidString)."
            superseded.context = nil
            superseded.updatedAt = date
            return superseded
        } + [ContextTransfer(id: id, type: .mergeBack, sourceThreadID: fork.id, targetThreadID: target.id,
                             sourcePoint: .init(threadID: fork.id, messageID: source.endMessageID),
                             basePoint: .init(threadID: target.id, messageID: origin.messageID), status: .pending,
                             context: MergeBack.context(forkID: fork.id, items: source.items),
                             createdAt: date, updatedAt: date)]
        try persist(updated, navigation: .replace)
        return target.id
    }

    /// The merge-back `key`'s next turn takes. T3 Code hands it to the target's next run; a run that starts a fresh
    /// session or opens with a slash command leaves it for the one after.
    private func pendingMergeBack(for key: ThreadKey, text: String, freshContext: Bool)
        -> (id: UUID, handoff: PiContextHandoff)? {
        guard !freshContext, !MergeBack.isSlashCommand(text),
              let thread = workspace.projects.first(where: { $0.id == key.projectID })?
                  .conversations.first(where: { $0.id == key.threadID }),
              let transfer = thread.contextTransfers?.last(where: { $0.status == .pending }),
              let context = transfer.context else { return nil }
        return (transfer.id, PiContextHandoff(context: context,
                                              thread: readableThread(transfer.sourceThreadID, in: key.projectID)))
    }

    /// Sends a turn's prompt with the merge-back context the turn takes, then marks that merge-back consumed.
    private func sendPrompt(_ prompt: SendPrompt, to worker: any PiConnection, in key: ThreadKey?) throws {
        var prompt = prompt
        prompt.responseStreaming = workspace.responseStreaming(forProject: key?.projectID ?? project?.id)
        let mergeBack = key.flatMap {
            pendingMergeBack(for: $0, text: prompt.text, freshContext: prompt.freshContext == true)
        }
        prompt.contextHandoff = mergeBack?.handoff
        try worker.send(prompt)
        guard let key, let mergeBack else { return }
        let date = now()
        try? savePullRequestThread(key) { thread in
            guard let index = thread.contextTransfers?.firstIndex(where: { $0.id == mergeBack.id }) else { return }
            thread.contextTransfers?[index].status = .consumed
            thread.contextTransfers?[index].context = nil
            thread.contextTransfers?[index].updatedAt = date
            thread.contextTransfers?[index].consumedAt = date
        }
    }

    /// True when finished assistant replies in the open thread can currently be forked. A running turn does not hold
    /// the fork, as T3 Code forks from a finished run while a later one runs (canForkWhileSourceRunning): the fork ends
    /// at a reply that has finished, and opening it leaves the turn running in the background. What keeps the thread
    /// from being left does, as do a disconnect waiting for the turn to end and a queued message being edited, which
    /// only the open thread holds.
    var canForkResponses: Bool {
        (phase == .ready || phase.isRunning) && !blocksLeavingThread && agentSessionDisconnect == nil && canUseQueue
            && queueEdit == nil && conversation?.workingLocation.needsWorktree == false
    }

    func canForkResponse(_ message: ChatMessage) -> Bool {
        message.canFork == true && canForkResponses
    }

    var sentMessageRewindBlockedByDraft: Bool {
        !draft.isEmpty || !composerAttachments.isEmpty
    }

    var canEditSentMessages: Bool {
        canForkResponses && hasLiveAgentSession && rewindOpening == nil && sentMessageRewindIsIdle
    }

    var editableSentMessageIDs: Set<String> {
        guard conversation?.importedPiSessionID == nil else { return [] }
        return Set(messages.indices.lazy.filter { self.isRewindPoint($0) }.map { self.messages[$0].id })
    }

    private var sentMessageRewindIsIdle: Bool {
        guard phase == .ready, let thread = conversation, pendingThreadLink == nil,
              pendingToolApproval == nil, pendingAgentQuestion == nil, !isImportingComposerAttachments,
              !sentMessageRewindBlockedByDraft, thread.providerSubagent == nil, thread.automationRun == nil,
              !isPendingDelegationThread(thread.id), !hasBackgroundWork(thread.id), parkedTurns[thread.id] == nil,
              lingeringAgents[thread.id] == nil, queueDelivery.inFlight.isEmpty,
              !gitMutationInProgress, !preparingWorktree, queueEdit == nil, agentSessionDisconnect == nil,
              workspace.delegatedTasks?.contains(where: {
                  $0.parentThreadID == thread.id && (!$0.status.isTerminal || $0.needsDelivery)
              }) != true else { return false }
        return !sideChatSessions.values.contains {
            $0.scope.parentID == thread.id && ($0.phase == .connecting || $0.phase.isRunning)
        }
    }

    private func isRewindPoint(_ index: Int) -> Bool {
        let message = messages[index]
        guard message.role == .user, message.idleCompaction == nil, message.automationTaskID == nil else { return false }
        if index == messages.startIndex { return true }
        let previous = messages[index - 1]
        return previous.isReply && previous.canFork == true && previous.incompleteReply == nil
    }

    @discardableResult
    func rewindSentMessage(_ messageID: String, in threadID: UUID, resend: Bool) async -> Bool {
        guard canEditSentMessages, let scope = draftProjectScope, scope.threadID == threadID,
              let worker = process, let store, let location = conversation?.workingLocation,
              let index = messages.firstIndex(where: { $0.id == messageID }), isRewindPoint(index) else { return false }

        let request = PrepareRewind(requestID: UUID(), threadID: threadID, messageID: messageID)
        let originalMessages = messagesRevision
        let originalComposer = composerRevision
        let model = effectiveModel
        let message = messages[index]
        let retained = Array(messages.prefix(index))
        let discardedIDs = Set(messages[index...].map { $0.id })
        let recordedQueueIDs = Set(messages.compactMap { $0.queuedID })
        func inputStillMatches() -> Bool {
            !Task.isCancelled && rewindRequest == request.requestID && draftProjectScope == scope &&
                messagesRevision == originalMessages && composerRevision == originalComposer &&
                effectiveModel == model && conversation?.workingLocation == location && canUseQueue &&
                sentMessageRewindIsIdle
        }

        error = nil
        rewindRequest = request.requestID
        defer {
            if rewindRequest == request.requestID {
                rewindRequest = nil
                continueAfterFork(reopening: true)
            }
        }

        let attachments: [ComposerAttachment]
        do {
            guard let restored = try await rewindAttachments(of: message, threadID: threadID, model: model,
                                                              whileCurrent: inputStillMatches),
                  process === worker, inputStillMatches() else { return false }
            attachments = restored
        } catch {
            if inputStillMatches() { self.error = error.localizedDescription }
            return false
        }

        var failure: Error?
        do {
            try await prepareRewind(request, using: worker)
        } catch {
            failure = error
        }

        // Stop routing events before closing stdin. An idle worker can still finish writing its session on exit.
        if process === worker {
            process = nil
            worker.onEvent = nil
            worker.onClose = nil
        }
        await worker.closeForRewind()
        defer { store.discardStagedRewind(project: scope.projectID, thread: threadID, request: request.requestID) }
        guard rewindRequest == request.requestID else { return false }
        let canInstall = inputStillMatches()
        shutdown(keepingRewind: true)

        var opening: RewindOpening?
        if canInstall && failure == nil {
            do {
                try installRewind(request, for: scope, message: message, attachments: attachments, retained: retained,
                                  discardedIDs: discardedIDs, recordedQueueIDs: recordedQueueIDs, store: store)
                opening = RewindOpening(scope: scope, historyIDs: retained.map { $0.id }, composerRevision: composerRevision,
                                        attachments: attachments, model: model, resend: resend)
            } catch {
                failure = error
            }
        }
        rewindRequest = nil
        if draftProjectScope == scope { connect(keepingThread: true, rewind: opening) }
        else { connect() }
        if let failure, error == nil, !(failure is CancellationError), draftProjectScope == scope {
            error = failure.localizedDescription
        }
        return opening != nil
    }

    private func rewindAttachments(of message: ChatMessage, threadID: UUID,
                                   model: ModelSettings, whileCurrent isCurrent: () -> Bool) async throws -> [ComposerAttachment]? {
        let sent = message.attachments ?? []
        let key = try credentialSecret(((try? model.validated()) ?? model).account)
        if let key, !key.isEmpty, message.text.contains(key) || sent.contains(where: { $0.name.contains(key) }) {
            throw WorkspaceError("Enter your API key in Settings › Providers.")
        }
        guard sent.count <= ComposerAttachment.maxCount else {
            throw WorkspaceError("Could not restore this message’s attachments.")
        }
        var restored: [ComposerAttachment] = []
        for attachment in sent {
            let kind: ReadSentAttachment.Kind = attachment.mimeType.hasPrefix("image/") ? .readSentImage : .readSentFile
            let payload = await readSentAttachment(kind, threadID: threadID, messageID: message.id,
                                                   attachmentID: attachment.id, timeout: .seconds(10))
            guard isCurrent() else { return nil }
            guard let payload, payload.mimeType == attachment.mimeType else {
                throw WorkspaceError("Could not restore this message’s attachments.")
            }
            try Self.validateAttachment(payload, key: key, alongside: restored)
            restored.append(.init(id: attachment.id, name: attachment.name, payload: payload))
        }
        return restored
    }

    private func prepareRewind(_ request: PrepareRewind, using worker: any PiConnection) async throws {
        sendsRewindPreparation = true
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, self.rewindRequest == request.requestID else { return }
            self.completeRewindPreparation(throwing: WorkspaceError("The agent did not prepare the rewound history."))
        }
        defer {
            sendsRewindPreparation = false
            timeout.cancel()
        }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                rewindPreparation = continuation
                do {
                    try worker.send(request)
                } catch {
                    completeRewindPreparation(throwing: error)
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                guard let self, self.rewindRequest == request.requestID else { return }
                self.completeRewindPreparation(throwing: CancellationError())
            }
        }
    }

    private func completeRewindPreparation(throwing error: Error?) {
        let continuation = rewindPreparation
        rewindPreparation = nil
        if let error { continuation?.resume(throwing: error) }
        else { continuation?.resume() }
    }

    private func installRewind(_ request: PrepareRewind, for scope: DraftProjectScope, message: ChatMessage,
                               attachments: [ComposerAttachment], retained: [ChatMessage], discardedIDs: Set<String>,
                               recordedQueueIDs: Set<UUID>, store: WorkspaceStore) throws {
        guard let p = selectedProjectIndex,
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == scope.threadID }) else {
            throw CancellationError()
        }
        var updated = workspace
        var thread = updated.projects[p].conversations[t]
        thread.lastRewindID = request.requestID
        thread.composerText = message.text.isEmpty ? nil : message.text
        thread.composerAttachments = attachments.isEmpty ? nil : attachments
        thread.unseenTurnEnd = nil
        let retainedIDs = Set(retained.map { $0.id })
        if let origin = thread.forkOrigin, !retainedIDs.contains(origin.messageID) { thread.forkOrigin = nil }
        thread.queuedMessages?.removeAll { recordedQueueIDs.contains($0.id) }
        thread.pullRequestWakes?.removeAll { recordedQueueIDs.contains($0.id) }
        if case var .automatic(tracking) = thread.titleHistory {
            tracking.recentMessageIDs.removeAll { discardedIDs.contains($0) }
            tracking.messageCount = min(tracking.messageCount, retained.filter { $0.role == .user }.count)
            thread.titleHistory = .automatic(tracking)
        }
        updated.projects[p].conversations[t] = thread

        func wasDiscarded(_ point: ContextTransfer.Point) -> Bool {
            point.threadID == scope.threadID && discardedIDs.contains(point.messageID)
        }
        for i in updated.projects[p].conversations.indices {
            updated.projects[p].conversations[i].contextTransfers?.removeAll {
                wasDiscarded($0.basePoint) || wasDiscarded($0.sourcePoint)
            }
        }

        try store.installRewind(project: scope.projectID, thread: scope.threadID, request: request.requestID) {
            try persist(updated, navigation: .replace)
        }

        let threadID = scope.threadID
        let key = ThreadKey(projectID: scope.projectID, threadID: threadID)
        threadTitleRequests.removeValue(forKey: key)?.task.cancel()
        cancelIdleCompaction(threadID)
        freshSessionThreads.remove(threadID)
        keepFullHistoryThreads.remove(threadID)
        setContextRecord(nil, for: threadID)
        threadNotices[threadID]?.removeAll { $0.afterMessageID.map(discardedIDs.contains) == true }
        composerDraftGenerations[threadID] = UUID()
        fileMentionDrag = nil
        composerRevision += 1
        messages = retained
        setPartial("")
        stream.setActivity("")
        saveTranscriptSnapshot(retained, of: key)
        syncThreadPanel(threadID, history: retained)
    }

    func forkResponse(_ messageID: String) {
        guard let message = messages.first(where: { $0.id == messageID }), canForkResponse(message),
              let project, let source = conversation, let store, let process else { return }
        let destination = PendingConversationHistory(projectID: project.id, threadID: UUID())
        let child = Conversation(id: destination.threadID, title: source.title + " fork",
                                 lastActiveAt: Date(), location: source.location, isDraft: false,
                                 forkOrigin: .init(threadID: source.id, messageID: messageID,
                                                   sourceContext: forkSourceContext(of: source, at: messageID)),
                                 modelSelection: source.modelSelection, historyModel: connectedModel)
        do {
            try store.prepareHistory(destination, in: workspace)
            error = nil
            forkRequest = ForkRequest(destination: destination, child: child)
            try process.send(ForkConversation(threadID: child.id, messageID: messageID))
        } catch {
            forkRequest = nil
            try? store.recoverHistory(in: workspace)
            self.error = String(localized: "Could not create the conversation fork. \(error.localizedDescription)")
        }
    }

    private func finishFork(_ threadID: UUID, failure: String?) {
        guard let request = forkRequest, request.child.id == threadID, let store else { return }
        forkRequest = nil
        do {
            if let failure { throw WorkspaceError(failure) }
            guard let index = selectedProjectIndex, project?.id == request.destination.projectID,
                  conversation?.id == request.child.forkOrigin?.threadID,
                  try store.forkHasHistory(request.destination) else {
                throw WorkspaceError("The fork history was not saved. Try again.")
            }
            // What the fork held back starts before the fork opens, and runs on in the background.
            continueAfterFork(reopening: false)
            var updated = workspace
            updated.projects[index].conversations.insert(request.child, at: 0)
            updated.projects[index].selectedConversation = threadID
            try persist(updated)
        } catch {
            try? store.recoverHistory(in: workspace)
            self.error = error.localizedDescription
            continueAfterFork(reopening: true)
            return
        }
        try? store.recoverHistory(in: workspace)
        showArchive = false
        connect()
    }

    /// Starts on the open thread what a fork being written held back, as the end of a turn does, since a turn may end
    /// while its thread forks: the next queued message, a scheduled run, a delegated task's report and a pull request
    /// wake. On a newly chosen model the thread first reopens on it, when it stays open (`reopening`).
    private func continueAfterFork(reopening: Bool) {
        guard phase == .ready, let process, let connectedThread, connectedThread == openThreadKey else { return }
        guard connectedModel == (try? effectiveModel.validated()) else {
            if reopening { connect(keepingThread: true, reopeningForSettings: true) }
            return
        }
        drainQueue()
        if phase == .ready { _ = deliverSelectedAutomation(connectedThread, worker: process) }
        drainDelegationDelivery(connectedThread)
        if error == nil { drainPullRequestWakes(connectedThread) }
    }

    func discardDraft(_ id: UUID, in projectID: UUID) {
        guard !operationsInProgress, parkedTurns[id] == nil, let store,
              let p = workspace.projects.firstIndex(where: { $0.id == projectID && $0.detached != true }),
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == id && $0.canDiscardDraft })
        else { return }
        let project = workspace.projects[p]
        let isOpen = conversation?.id == id
        guard save({
            $0.projects[p].conversations.remove(at: t)
            if $0.projects[p].conversations.isEmpty && project.isScratch {
                $0.projects.remove(at: p)
                if $0.selectedProject == projectID {
                    $0.selectedProject = $0.projects.first { $0.detached != true }?.id
                }
            } else if project.selectedConversation == id {
                if isOpen {
                    $0.projects[p].selectDraft(startingIn: $0.newThreadWorkspace(for: $0.projects[p]))
                } else {
                    $0.projects[p].selectedConversation = $0.projects[p].conversations.first { !$0.archived }?.id
                }
            }
        }) else { return }
        if project.isScratch && project.conversations.count == 1 { store.discardEmptyScratchFolder(project) }
        if isOpen {
            showArchive = conversation?.archived == true
            connect()
        }
    }

    func renameConversation(_ id: UUID, in projectID: UUID, title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let p = workspace.projects.firstIndex(where: { $0.id == projectID }),
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == id }) else { return }
        save(failure: String(localized: "Failed to rename thread")) {
            $0.projects[p].conversations[t].title = title
            $0.projects[p].conversations[t].titleHistory = .manual
        }
    }

    func canChangeArchive(for id: UUID) -> Bool {
        parkedTurns[id] == nil && !isPendingDelegationThread(id) && (conversation?.id != id || (!operationsInProgress && queueEdit == nil))
    }

    func archiveConversation(_ id: UUID, in projectID: UUID, archived: Bool) throws {
        guard canChangeArchive(for: id) else { return }
        guard let p = workspace.projects.firstIndex(where: { $0.id == projectID && $0.detached != true }) else {
            if archived { return }
            throw WorkspaceError("This project is no longer open. Reopen it and try again.")
        }
        guard let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == id }) else {
            if archived { return }
            throw WorkspaceError("This thread is no longer available.")
        }
        guard workspace.projects[p].conversations[t].archived != archived else { return }
        let isOpen = project?.id == projectID && conversation?.id == id
        if archived && isOpen && workspace.projects[p].isScratch {
            let thread = Conversation(id: UUID(), title: "New thread", isDraft: true)
            try openScratchDraft(thread, updating: {
                $0.projects[p].conversations[t].archived = true
                $0.projects[p].conversations[t].clearPendingPullRequestWatches()
            })
            closeLingeringAgent(id)
            return
        }
        var updated = workspace
        updated.projects[p].conversations[t].archived = archived
        if archived { updated.projects[p].conversations[t].clearPendingPullRequestWatches() }
        if archived && isOpen { updated.projects[p].selectDraft(startingIn: updated.newThreadWorkspace(for: updated.projects[p])) }
        try persist(updated)
        if isOpen {
            showArchive = false
            if archived { connect() }
        }
        // An archived thread's agent goes with it, its background work included, once the thread has been left.
        if archived { closeLingeringAgent(id) }
    }

    func moveConversation(_ id: UUID, in projectID: UUID, to shelf: ThreadShelf) {
        guard !operationsInProgress,
              let project = workspace.projects.firstIndex(where: { $0.id == projectID }),
              let thread = workspace.projects[project].conversations.firstIndex(where: { $0.id == id }),
              !workspace.projects[project].conversations[thread].archived else { return }
        var changed = workspace.projects[project].conversations[thread]
        guard changed.threadShelf != shelf else { return }
        changeSidebarShelf(of: &changed, to: shelf)
        if shelf == .pinned {
            changed.sidebarPinOrder = SidebarThreadOrder.firstPin(among: threadProjects.flatMap(\.conversations))
        }
        save { $0.projects[project].conversations[thread] = changed }
    }

    private func changeSidebarShelf(of thread: inout Conversation, to shelf: ThreadShelf) {
        if thread.threadShelf == .settled && shelf != .settled {
            thread.sidebarAnchorAt = now()
        }
        thread.shelf = shelf
        if shelf != .pinned { thread.sidebarPinOrder = nil }
        if shelf == .settled {
            thread.sidebarActiveOrder = nil
            thread.clearPendingPullRequestWatches()
        }
        if shelf != .active { thread.snoozedUntil = nil }
    }

    func sidebarDragOrigin(for row: SidebarThread) -> SidebarThreadDragOrigin? {
        guard !operationsInProgress, !showArchive, !showingWelcome, !showingSettings,
              row.thread.isDraft != true, row.thread.worktreeLaunch == nil, row.thread.composerSubmission == nil else {
            return nil
        }
        return SidebarThreadDragOrigin(projectID: row.project.id, threadID: row.id,
                                       section: SidebarThreadSection(row.thread, at: snoozeClock),
                                       snoozedUntil: row.thread.snoozedUntil,
                                       projectScope: sidebarProjectFilter.selection)
    }

    func sidebarDragOrigin(threadID: UUID, in projectID: UUID) -> SidebarThreadDragOrigin? {
        let selection = sidebarProjectFilter.selection
        guard let project = threadProjects.first(where: { $0.id == projectID }),
              selection.isEmpty || selection.contains(sidebarGroupID(for: project)),
              let thread = project.conversations.first(where: { $0.id == threadID }),
              !thread.archived else { return nil }
        return sidebarDragOrigin(for: SidebarThread(project: project, thread: thread))
    }

    func sidebarDropOrder(_ origin: SidebarThreadDragOrigin, at placement: SidebarThreadPlacement,
                          settledExpanded: Bool) -> [UUID]? {
        let rows = sidebarThreads
        guard let source = rows.first(where: { $0.id == origin.threadID && $0.project.id == origin.projectID }),
              sidebarDragOrigin(for: source) == origin else { return nil }
        switch origin.section {
        case .settled:
            guard settledExpanded else { return nil }
        case .snoozed:
            guard workspace.snoozedShelfExpanded == true || conversation?.id == source.id else { return nil }
        case .pinned, .active:
            break
        }
        let shelf = rows.filter { SidebarThreadSection($0.thread, at: snoozeClock) == placement.shelf.section }
        if case let .row(id) = placement.slot,
           !shelf.contains(where: { $0.id == id && $0.thread.isDraft != true }) { return nil }
        let visible = SidebarThreadOrder.arrange(shelf, on: placement.shelf).map(\.id)
        return placement.order(moving: source.id, from: origin.section, among: visible)
    }

    func dropSidebarThread(_ origin: SidebarThreadDragOrigin, at placement: SidebarThreadPlacement,
                           settledExpanded: Bool) -> Bool {
        guard let order = sidebarDropOrder(origin, at: placement, settledExpanded: settledExpanded) else { return false }
        let keys = SidebarThreadOrder.assignments(for: order, moving: origin.threadID,
                                                  on: placement.shelf, threads: workspace.projects.flatMap(\.conversations))
        return save { workspace in
            for p in workspace.projects.indices {
                for t in workspace.projects[p].conversations.indices {
                    let id = workspace.projects[p].conversations[t].id
                    guard let key = keys[id] else { continue }
                    if id == origin.threadID && origin.section != placement.shelf.section {
                        changeSidebarShelf(of: &workspace.projects[p].conversations[t], to: placement.shelf.threadShelf)
                        if origin.section == .snoozed { workspace.projects[p].conversations[t].snoozedUntil = nil }
                    }
                    switch placement.shelf {
                    case .pinned: workspace.projects[p].conversations[t].sidebarPinOrder = key
                    case .active: workspace.projects[p].conversations[t].sidebarActiveOrder = key
                    }
                }
            }
        }
    }

    var snoozePresets: [ThreadSnoozeSchedule.Preset] {
        ThreadSnoozeSchedule.presets(at: now(), options: workspace.effectiveSnoozeOptions)
    }

    var snoozeOptionsTime: Date { now() }

    func updateSnoozeOptions(_ options: [ThreadSnoozeSchedule.Option]) throws {
        guard options.count <= ThreadSnoozeSchedule.maximumOptions, options.allSatisfy(\.isValid) else {
            throw WorkspaceError("Choose valid snooze options.")
        }
        guard options != workspace.effectiveSnoozeOptions else { return }
        var updated = workspace
        updated.snoozeOptions = options == ThreadSnoozeSchedule.defaultOptions ? nil : options
        try persist(updated)
    }

    var initialCustomSnoozeDate: Date { now().addingTimeInterval(3600) }

    func setSnoozedShelfExpanded(_ expanded: Bool) {
        save { $0.snoozedShelfExpanded = expanded }
    }

    func canSnooze(_ target: ThreadSnoozeTarget) -> Bool {
        guard let (p, t) = snoozeIndices(target) else { return false }
        let thread = workspace.projects[p].conversations[t]
        guard thread.isDraft != true, !thread.archived, thread.worktreeLaunch == nil,
              thread.composerSubmission == nil, thread.snoozeStatus(at: now())?.isSnoozed != true else { return false }
        if target.projectID == project?.id, target.threadID == conversation?.id {
            return pendingToolApproval == nil && queueDelivery.inFlight.isEmpty &&
                (queueDelivery.paused || queuedMessages.isEmpty)
        }
        return true
    }

    @discardableResult
    func snooze(_ target: ThreadSnoozeTarget, preset: ThreadSnoozeSchedule.Preset) -> Bool {
        let current = now()
        let deadline = preset.deadline(at: current)
        guard ThreadSnoozeSchedule.isFuture(deadline, after: current) else {
            toasts.add(.warning, title: String(localized: "Could not snooze thread"),
                       description: String(localized: "That snooze time has passed. Choose another time."))
            return false
        }
        do {
            try snooze(target, until: deadline)
            return true
        } catch {
            toasts.error(String(localized: "Failed to snooze thread"), error)
            return false
        }
    }

    func snooze(_ target: ThreadSnoozeTarget, date: String, time: String) throws {
        guard let deadline = ThreadSnoozeSchedule.deadline(date: date, time: time, after: now()) else {
            throw WorkspaceError("Choose a valid date and time in the future.")
        }
        try snooze(target, until: deadline)
    }

    func snooze(_ target: ThreadSnoozeTarget, amount: String, unit: ThreadSnoozeSchedule.Unit) throws {
        guard let deadline = ThreadSnoozeSchedule.deadline(amount: amount, unit: unit, after: now()) else {
            throw WorkspaceError("Enter a positive duration.")
        }
        try snooze(target, until: deadline)
    }

    private func snooze(_ target: ThreadSnoozeTarget, until deadline: Date) throws {
        let current = now()
        guard ThreadSnoozeSchedule.isFuture(deadline, after: current), canSnooze(target),
              let (p, t) = snoozeIndices(target) else {
            throw WorkspaceError("This thread can no longer be snoozed at that time.")
        }
        var updated = workspace
        updated.projects[p].conversations[t].snoozedUntil = deadline
        try persist(updated)
        var deadlines = snoozeUndo?.deadlines ?? [:]
        deadlines[target] = deadline
        snoozeUndo = SnoozeUndo(deadlines: deadlines, expiresAt: now().addingTimeInterval(5))
        refreshSnoozes()
    }

    func advanceAfterSidebarSnooze(_ target: ThreadSnoozeTarget, next: ThreadSnoozeTarget?) {
        guard project?.id == target.projectID, conversation?.id == target.threadID,
              canChangeArchive(for: target.threadID),
              conversation?.snoozeStatus(at: now())?.isSnoozed == true else { return }
        if let next {
            selectConversation(next.threadID, in: next.projectID)
        } else {
            addConversation(in: target.projectID)
        }
    }

    func wakeThread(_ target: ThreadSnoozeTarget, until deadline: Date) {
        guard let (p, t) = snoozeIndices(target),
              workspace.projects[p].conversations[t].snoozeStatus(at: now()) == .snoozed(until: deadline) else { return }
        save(failure: String(localized: "Failed to wake thread")) { $0.projects[p].conversations[t].snoozedUntil = nil }
    }

    func dismissWoke(_ target: ThreadSnoozeTarget, at deadline: Date) {
        guard let (p, t) = snoozeIndices(target),
              workspace.projects[p].conversations[t].snoozeStatus(at: now()) == .woke(at: deadline) else { return }
        save { $0.projects[p].conversations[t].snoozedUntil = nil }
    }

    func undoSnooze() {
        refreshSnoozes()
        guard let notice = snoozeUndo else { return }
        save { updated in
            for target in notice.deadlines.keys {
                guard let (p, t) = snoozeIndices(target) else { continue }
                updated.projects[p].conversations[t].snoozedUntil = nil
            }
        }
    }

    func refreshSnoozes() {
        let current = now()
        if let notice = snoozeUndo {
            let valid = notice.deadlines.filter { target, deadline in
                guard let (p, t) = snoozeIndices(target) else { return false }
                return workspace.projects[p].conversations[t].snoozeStatus(at: current) == .snoozed(until: deadline)
            }
            snoozeUndo = notice.expiresAt > current && !valid.isEmpty
                ? SnoozeUndo(deadlines: valid, expiresAt: notice.expiresAt) : nil
        }
        let undoCount = snoozeUndo?.deadlines.count ?? 0
        if snoozeUndoCount != undoCount { snoozeUndoCount = undoCount }

        let nextWake = threadProjects.lazy.flatMap(\.conversations).compactMap { thread -> Date? in
            guard case let .snoozed(until: deadline) = thread.snoozeStatus(at: current) else { return nil }
            return deadline
        }.min()
        if snoozeClock != current { snoozeClock = current }
        let nextUpdate = [nextWake, snoozeUndo?.expiresAt].compactMap { $0 }.min()
        if nextSnoozeUpdate == nextUpdate, snoozeTimer?.isValid == true { return }
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        nextSnoozeUpdate = nextUpdate
        if let nextUpdate {
            let timer = Timer(timeInterval: nextUpdate.timeIntervalSince(current), repeats: false) { [weak self] timer in
                MainActor.assumeIsolated {
                    timer.invalidate()
                    self?.refreshSnoozes()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            snoozeTimer = timer
        }
    }

    private func snoozeIndices(_ target: ThreadSnoozeTarget) -> (Int, Int)? {
        guard let p = workspace.projects.firstIndex(where: { $0.id == target.projectID && $0.detached != true }),
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == target.threadID }) else { return nil }
        return (p, t)
    }

    private func wakeForRuntimeRequest() {
        guard let thread = conversation, let deadline = thread.snoozedUntil else { return }
        let current = now()
        guard deadline > current else { return }
        try? saveThread(thread.id) { $0.snoozedUntil = current }
    }

    private func threadPermission(in project: Project, thread: Conversation,
                                  provider: Provider?) -> ToolPermissionResolution {
        let restriction: ToolPermissionResolution.Source? = if thread.automationRun?.context != nil { .automation }
        else if thread.delegatedPermission != nil { .delegated }
        else { nil }
        return workspace.resolvePermission(for: provider, in: project, ceiling: thread.toolPermissionCeiling,
                                           restriction: restriction)
    }

    private func resolvedPermission(in project: Project, thread: Conversation, provider: Provider?) -> ToolPermission {
        threadPermission(in: project, thread: thread, provider: provider).mode
    }

    private func resolvedPermission(in project: Project, thread: Conversation) -> ToolPermission {
        let provider = thread.importedPiSessionID == nil ? modelSettings(for: thread, in: project).provider : nil
        return resolvedPermission(in: project, thread: thread, provider: provider)
    }

    var composerPermission: ToolPermissionResolution {
        guard let project, let conversation else { return .init(mode: .supervised, source: .provider) }
        let provider = phase.isRunning ? connectedModel?.provider : effectiveModel.provider
        let current = threadPermission(in: project, thread: conversation, provider: provider)
        if phase.isRunning, let connectedPermission, connectedPermission != current.mode {
            return .init(mode: connectedPermission, source: connectedPermissionSource ?? current.source)
        }
        return current
    }

    var currentThreadPermission: ToolPermission { composerPermission.mode }

    func openComposerPermissionSettings() {
        let provider = (phase.isRunning ? connectedModel?.provider : nil) ?? effectiveModel.provider
        switch composerPermission.source {
        case .project:
            openSettings(.threads, anchor: .projectPermissions, projectID: project?.id,
                         focusDestination: true, provider: provider)
        case .provider:
            openSettings(.model, anchor: .basePermission, focusDestination: true, provider: provider)
        case .delegated, .automation:
            break
        }
    }

    func offeredThreadPermissions(by provider: Provider) -> [ToolPermission] {
        guard let project, let conversation else { return [] }
        let policy = workspace.resolvePermission(for: provider, in: project).mode
        let ceiling = policy.limited(by: conversation.toolPermissionCeiling)
        return ToolPermission.offered(by: provider).filter { $0.limited(by: ceiling) == $0 }
    }

    func setDelegatedPermission(_ permission: ToolPermission) {
        guard !operationsInProgress, let conversation, conversation.delegatedPermission != nil,
              conversation.automationRun?.context == nil, permission != currentThreadPermission,
              offeredThreadPermissions(by: effectiveModel.provider).contains(permission) else { return }
        do {
            try saveThread(conversation.id) { $0.delegatedPermission = permission }
            reopenForPermissionChange()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func newProject(path: String, title: String, createdAt: Date) -> Project {
        Project(id: UUID(), path: path, title: title, createdAt: createdAt)
    }

    /// Settings → Threads → Tool approvals: whether an agent's call to `tool` stops for approval. A call already
    /// waiting keeps its card.
    func updateToolApproval(_ tool: AppToolApproval, asks: Bool) throws {
        guard workspace.asksApproval(forTool: tool.rawValue) != asks else { return }
        var unasked = (workspace.toolsWithoutApproval ?? []).filter { $0 != tool.rawValue }
        if !asks { unasked.append(tool.rawValue) }
        var updated = workspace
        updated.toolsWithoutApproval = unasked.isEmpty ? nil : unasked
        try persist(updated)
    }

    /// Settings → Threads → Response streaming for All projects. A turn already running keeps the mode it started with.
    func updateResponseStreamingMode(_ mode: ResponseStreamingMode) throws {
        let stored: ResponseStreamingMode? = mode == .initial ? nil : mode
        guard workspace.responseStreamingMode != stored else { return }
        var updated = workspace
        updated.responseStreamingMode = stored
        try persist(updated)
    }

    /// One project's Response streaming; nil follows All projects again.
    func updateResponseStreamingMode(_ mode: ResponseStreamingMode?, forProject id: UUID) throws {
        guard let index = workspace.projects.firstIndex(where: { $0.id == id && $0.detached != true }) else {
            throw WorkspaceError("That project is no longer open.")
        }
        guard workspace.projects[index].responseStreamingMode != mode else { return }
        var updated = workspace
        updated.projects[index].responseStreamingMode = mode
        try persist(updated)
    }

    /// Settings → Threads → Start new threads with. Drafts not sent yet follow the new order.
    func updateNewThreadModelPriority(_ priority: NewThreadModelPriority) throws {
        let stored: NewThreadModelPriority? = priority == .initial ? nil : priority
        guard workspace.newThreadModelPriority != stored else { return }
        var updated = workspace
        updated.newThreadModelPriority = stored
        try persist(updated)
        reopenForNewThreadModel()
    }

    /// An open draft not sent yet reopens on the model new threads now start with.
    private func reopenForNewThreadModel() {
        guard conversation?.awaitsFirstSend == true, connectedModel != (try? effectiveModel.validated()) else { return }
        connect(keepingThread: true)
    }

    /// Settings → Threads → Workspace for All projects. Drafts already open keep their workspace.
    func updateDefaultThreadEnvMode(_ mode: ThreadEnvMode) throws {
        let stored: ThreadEnvMode? = mode == .local ? nil : mode
        guard workspace.defaultThreadEnvMode != stored else { return }
        var updated = workspace
        updated.defaultThreadEnvMode = stored
        try persist(updated)
    }

    /// One project's Workspace setting; nil follows All projects again.
    func updateThreadEnvMode(_ mode: ThreadEnvMode?, forProject id: UUID) throws {
        guard let index = workspace.projects.firstIndex(where: { $0.id == id && $0.detached != true }) else {
            throw WorkspaceError("That project is no longer open.")
        }
        guard workspace.projects[index].threadEnvMode != mode else { return }
        var updated = workspace
        updated.projects[index].threadEnvMode = mode
        try persist(updated)
    }

    func updateToolPermission(_ permission: ToolPermission?, for provider: Provider, inProject id: UUID) throws {
        guard let index = workspace.projects.firstIndex(where: { $0.id == id && $0.detached != true }) else {
            throw WorkspaceError("That project is no longer open.")
        }
        if let permission, !ToolPermission.offered(by: provider).contains(permission) {
            throw WorkspaceError("The requested provider does not offer that runtime mode.")
        }
        guard workspace.projects[index].permissionOverride(for: provider) != permission else { return }
        var updated = workspace
        updated.projects[index].setPermissionOverride(permission, for: provider)
        try persist(updated)
        if project?.id == id { reopenForPermissionChange() }
    }

    /// The Default model picker's provider rail, grouped by account like the composer's.
    func defaultModelProviders(current: ModelSettings) -> [ComposerModelProvider] {
        var providers: [ComposerModelProvider] = []
        for option in defaultModelOptions(current: current) {
            if let index = providers.firstIndex(where: { $0.account == option.settings.account }) {
                providers[index].options.append(option)
            } else {
                providers.append(.init(account: option.settings.account, provider: option.settings.provider,
                                       endpoint: option.settings.endpoint, options: [option]))
            }
        }
        return inPickerOrder(providers)
    }

    /// The pickers' rail in provider order, each account's models as Settings → Providers lists them: favorites
    /// in starred order, then the saved order, then the catalog by ID and custom models last. The model in use
    /// has no say, so picking one in the open picker never reshuffles its rows.
    private func inPickerOrder(_ providers: [ComposerModelProvider]) -> [ComposerModelProvider] {
        let providerOrder = instanceOrder
        return providers.map { entry in
            var entry = entry
            let favorites = favoriteModelIDs(account: entry.account)
            let preferences = workspace.preferences(for: entry.provider)
            let saved = preferences.modelOrder ?? []
            let custom = preferences.customModels ?? []
            let catalog = modelCatalog[entry.provider] ?? [:]
            func rank(_ model: String) -> (Int, Int, Int, Int) {
                (favorites.firstIndex(of: model) ?? .max, saved.firstIndex(of: model) ?? .max,
                 catalog[model] == nil ? 1 : 0, custom.firstIndex(of: model) ?? .max)
            }
            entry.options.sort { left, right in
                let lhs = rank(left.settings.model), rhs = rank(right.settings.model)
                return lhs != rhs ? lhs < rhs
                    : left.settings.model.localizedStandardCompare(right.settings.model) == .orderedAscending
            }
            return entry
        }.sorted { left, right in
            let lhs = providerOrder.firstIndex(of: left.provider) ?? .max, rhs = providerOrder.firstIndex(of: right.provider) ?? .max
            return lhs != rhs ? lhs < rhs : left.account.localizedStandardCompare(right.account) == .orderedAscending
        }
    }

    /// A model's effort levels and the one it runs at. Without a chosen level it runs at `defaultLevel`, else at
    /// the agent's own default for the model (as T3 Code marks it), else at Pi's, as the sidecar does. Before Pi
    /// reports its catalog, every level is listed.
    func effort(for settings: ModelSettings, defaultLevel: ModelSettings.ThinkingLevel? = nil) -> ModelEffort {
        // Pi registers a local model without reasoning.
        let levels = settings.provider == .local ? [.off]
            : modelThinkingLevels[settings.provider]?[settings.model] ?? ModelSettings.ThinkingLevel.piLevels
        let fallback = defaultLevel ?? agentDefaultEffort(settings) ?? .conversationDefault
        let chosen = settings.thinkingLevel ?? fallback
        let selected = chosen == .persistent && !levels.contains(.persistent) ? fallback : chosen
        return ModelEffort(levels: levels, selected: selected.clamped(to: levels),
                           defaultLevel: fallback.clamped(to: levels))
    }

    private func agentDefaultEffort(_ settings: ModelSettings) -> ModelSettings.ThinkingLevel? {
        guard settings.provider.isAgent else { return nil }
        return agentStatuses[settings.provider]?.models.first { $0.id == settings.model }?.defaultEffort
            .flatMap(ModelSettings.ThinkingLevel.init(rawValue:))
    }

    /// An agent model's options besides its effort and the values it runs at, once the agent's status check lists
    /// them.
    func modelOptions(for settings: ModelSettings) -> ModelOptions {
        guard settings.provider.isAgent,
              let listed = agentStatuses[settings.provider]?.models.first(where: { $0.id == settings.model }),
              let descriptors = listed.options, !descriptors.isEmpty else { return .none }
        return ModelOptions(descriptors: descriptors, chosen: settings.options,
                            hasEffortLevels: effort(for: settings).isChoosable)
    }

    /// The settings with one model option chosen, or nil when the model does not offer that value or already
    /// runs at it.
    func choosingModelOption(_ id: String, _ value: ModelOptionValue, in settings: ModelSettings) -> ModelSettings? {
        guard let option = modelOptions(for: settings).all.first(where: { $0.id == id }), option.accepts(value),
              option.value != value else { return nil }
        var next = settings
        next.options = (settings.options ?? [:]).merging([id: value]) { $1 }
        return next
    }

    /// The catalog name of a model setting, as the pickers list it.
    func modelName(_ settings: ModelSettings) -> String {
        modelCatalog[settings.provider]?[settings.model] ?? settings.displayModel
    }

    /// An instance's name from Settings › Providers, else its provider's own.
    func providerTitle(_ provider: Provider) -> String {
        provider.instanceTitle(displayName: workspace.preferences(for: provider).displayName)
    }

    /// Saved Pi sign-ins the pickers offer: those of providers listed in Settings › Providers. ChatGPT has one
    /// entry, so Pi's second ChatGPT sign-in is left out.
    private var offeredPiLogins: [ModelSettings] {
        let listed = Set(piInstances)
        return piLogins.profiles().filter { !$0.provider.isRetired && listed.contains($0.provider) }
    }

    /// Pi providers listed in Settings › Providers with a saved API key, on the model Pi starts each on.
    private var offeredPiKeys: [ModelSettings] {
        piInstances.filter { $0.authKind == .apiKey && hasProviderKey($0) }
            .map { ModelSettings(provider: $0, model: $0.defaultModel) }
    }

    /// Models the Default model picker offers: every signed-in account, saved key and custom model.
    func defaultModelOptions(current: ModelSettings) -> [ComposerModelOption] {
        var profiles = [current] + offeredAgents + offeredPiLogins + offeredPiKeys
        profiles += instanceOrder.flatMap { provider in
            (workspace.preferences(for: provider).customModels ?? []).compactMap { instanceModel(provider, id: $0) }
        }
        return composerModelOptions(profiles: profiles)
    }

    // MARK: Providers

    /// When Settings → Providers last refreshed provider status.
    @Published private(set) var providersCheckedAt: Date?

    /// Adds an account beside Claude's or Codex's own (`family`), with the home folder its sign-in and settings
    /// live in: the folder given, else a new one under tncode's own. Codex refuses a CODEX_HOME that does not
    /// exist, so its folder is made here.
    func addAccount(of family: Provider, name: String, homePath: String) throws -> Provider {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = homePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw WorkspaceError(String(localized: "Enter a name for this \(family.label) account."))
        }
        guard home.isEmpty || home.hasPrefix("/") || home.hasPrefix("~/") else {
            throw WorkspaceError(String(localized: "Enter an absolute \(family.label) config directory or a path starting with ~/."))
        }
        let id = UUID()
        let defaultHome = root.appending(path: family == .codex ? "codex-accounts" : "claude-accounts")
            .appending(path: id.uuidString.lowercased()).path
        let path = accountHome(home.isEmpty ? defaultHome : home)
        try checkAccountHome(path, of: family, for: nil)
        if family == .codex {
            do {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            } catch {
                throw WorkspaceError(String(localized: "The \(family.label) config directory could not be created."))
            }
        }
        let provider = Provider.account(of: family, id)
        var updated = workspace
        var preferences = updated.providers ?? [:]
        preferences[provider.rawValue] = ProviderPreferences(displayName: name, homePath: path)
        updated.providers = preferences
        try persist(updated)
        checkAgents()
        return provider
    }

    private func accountHome(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded)
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(expanded)
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// The Terminal command that signs an added account in: the agent's own sign-in, run with the account's home
    /// folder. Claude's also drops the variables that would sign it in some other way.
    func accountSignInCommand(for provider: Provider) -> String? {
        guard provider.isNamedAccount, let home = workspace.preferences(for: provider).homePath,
              let status = agentStatuses[provider], let executable = status.executablePath, executable.hasPrefix("/")
        else { return nil }
        func quote(_ value: String) -> String {
            let escaped = value.map { character in
                switch character {
                case "'": "'\"'\"'"
                case "\\": "'\"\\\\\"'"
                default: String(character)
                }
            }.joined()
            return "'" + escaped + "'"
        }
        if provider.isCodex {
            return ["/usr/bin/env", quote("CODEX_HOME=" + home), quote(executable), "login"].joined(separator: " ")
        }
        guard let unset = status.signInUnsetEnv,
              unset.allSatisfy({ $0.range(of: #"\A[A-Z_][A-Z_0-9]*\z"#, options: .regularExpression) != nil })
        else { return nil }
        let environment = unset.flatMap { ["-u", $0] }
        return (["/usr/bin/env"] + environment + [quote("CLAUDE_CONFIG_DIR=" + home), quote(executable), "auth", "login"])
            .joined(separator: " ")
    }

    /// Two accounts of an agent never share a home folder: they would share its sign-in.
    private func checkAccountHome(_ path: String, of family: Provider, for provider: Provider?) throws {
        let profiles = [family] + workspace.namedAccounts(of: family)
        guard !profiles.contains(where: { other in
            guard other != provider, let configured = workspace.preferences(for: other).homePath else { return false }
            return accountHome(configured) == path
        }) else {
            throw WorkspaceError(String(localized: "That config directory is already assigned to a \(family.label) account."))
        }
    }

    func removeAccount(_ provider: Provider) throws {
        guard provider.isNamedAccount, var preferences = workspace.providers,
              preferences[provider.rawValue] != nil else { return }
        let used = defaultModelUses(provider)
            || workspace.delegatedTasks?.contains(where: { $0.model.provider == provider }) == true
            || workspace.projects.contains { project in
                project.conversations.contains {
                    $0.modelSelection?.provider == provider || $0.historyModel?.provider == provider
                }
            }
        guard !used else {
            throw WorkspaceError(String(localized: "This \(provider.label) account is in use. Turn it off to hide it from new threads."))
        }
        var updated = workspace
        preferences[provider.rawValue] = nil
        updated.providers = preferences
        updated.favoriteModels?.removeAll { $0.account == provider.rawValue }
        updated.dismissedResumeCompaction?.removeAll { $0 == provider.rawValue }
        updated.removePermissionOverrides(for: provider)
        try persist(updated)
        agentStatuses[provider] = nil
        modelCatalog[provider] = nil
        modelThinkingLevels[provider] = nil
        refreshLimitsIfRequested()
    }

    func updateProviderPreferences(_ provider: Provider, _ change: (inout ProviderPreferences) -> Void) throws {
        let previous = workspace.preferences(for: provider)
        var next = previous
        change(&next)
        var stored = next.normalized(enabledByDefault: provider.isEnabledByDefault)
        if provider.isNamedAccount {
            guard let home = previous.homePath else {
                throw WorkspaceError(String(localized: "This \(provider.label) account is unavailable."))
            }
            stored.homePath = home
            stored.displayName = stored.displayName ?? previous.displayName
        } else if let family = provider.accountFamily, let home = stored.homePath, home != previous.homePath {
            try checkAccountHome(accountHome(home), of: family, for: provider)
        }
        if let permission = stored.toolPermission, permission != previous.toolPermission,
           !ToolPermission.offered(by: provider).contains(permission) {
            throw WorkspaceError("The requested provider does not offer that runtime mode.")
        }
        guard stored != previous.normalized(enabledByDefault: provider.isEnabledByDefault) else { return }
        var updated = workspace
        var all = updated.providers ?? [:]
        all[provider.rawValue] = stored == ProviderPreferences() ? nil : stored
        updated.providers = all.isEmpty ? nil : all
        try persist(updated)
        next = workspace.preferences(for: provider)
        if next.isEnabled != previous.isEnabled || next.agentRuntime != previous.agentRuntime {
            if provider.isAgent {
                agentStatuses[provider] = nil
                if next.isEnabled { checkAgents() }
            }
            refreshLimitsIfRequested()
        } else if next.displayName != previous.displayName {
            refreshLimitsIfRequested()
        }
        // Turning a provider off or on can move a thread that has not started to another model.
        if next.isEnabled != previous.isEnabled, conversation != nil, !phase.isRunning,
           connectedModel != (try? effectiveModel.validated()) {
            connect(keepingThread: true)
        } else if next.toolPermission != previous.toolPermission {
            reopenForPermissionChange()
        }
    }

    /// A model choice as new threads use it. As in T3 Code's `resolveSelectableProviderInstanceEntry`, a choice
    /// on a provider turned off in Settings → Providers gives way to the default model of the first provider that
    /// is ready, else the first one turned on. The saved choice stays, so turning its provider back on restores it.
    func selectableModel(_ choice: ModelSettings) -> ModelSettings {
        guard !workspace.preferences(for: choice.provider).isEnabled else { return choice }
        let enabled = instanceOrder.filter { workspace.preferences(for: $0).isEnabled }
        guard let provider = enabled.first(where: { providerStatus($0).key == .ready }) ?? enabled.first else {
            return choice
        }
        let preferences = workspace.preferences(for: provider)
        // Pi's default for the provider, unless it is hidden in Settings → Providers.
        let catalog = (modelCatalog[provider] ?? [:]).keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let candidates = [provider.defaultModel] + (preferences.modelOrder ?? []) + catalog + (preferences.customModels ?? [])
        let id = candidates.first { !preferences.hidden.contains($0) } ?? provider.defaultModel
        return instanceModel(provider, id: id) ?? ModelSettings(provider: provider, model: id)
    }

    /// Models the running agent reported for this instance, by ID.
    func reportedModels(for provider: Provider) -> [(id: String, name: String)] {
        (modelCatalog[provider] ?? [:]).map { (id: $0.key, name: $0.value) }
            .sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    func refreshProviders() {
        providersCheckedAt = now()
        objectWillChange.send()
        checkAgents()
        refreshPiCatalog()
        refreshLimitsIfRequested()
    }

    /// The open thread's Pi instance as its worker loaded it, beside the agents' models as their programs reported.
    private func applyPiCatalog(_ catalog: [Provider: [String: String]],
                                _ levels: [Provider: [String: [ModelSettings.ThinkingLevel]]]) {
        modelCatalog.merge(catalog.filter { !$0.key.isAgent }) { $1 }
        modelThinkingLevels.merge(levels.filter { !$0.key.isAgent }) { $1 }
    }

    // MARK: Pi's providers

    /// Settings › Providers' Pi rows: the ones added from Pi's catalog, then any a default model still uses.
    var piInstances: [Provider] {
        var rows = (workspace.piProviders ?? setUpPiProviders ?? Provider.legacyPiInstances.map(\.rawValue))
            .compactMap(Provider.init(rawValue:))
            .filter { !$0.isAgent && !$0.isRetired }
        for provider in defaultModelProviders where !provider.isAgent && !provider.isRetired && !rows.contains(provider) {
            rows.append(provider)
        }
        return rows
    }

    /// Every instance in Settings › Providers' order: the agents, then Pi's rows.
    var instanceOrder: [Provider] { workspace.agentProviders + piInstances }

    /// The providers used by default models, including those for text generation.
    private var defaultModelProviders: [Provider] {
        ([workspace.model] + workspace.projects.compactMap(\.modelOverride)
            + [workspace.commitWriting?.writerModel, workspace.pullRequestGuide?.model,
               threadTitleSettings.model].compactMap { $0 }).map(\.provider)
    }

    /// Whether a default model uses the instance, so Settings › Providers keeps its row.
    func defaultModelUses(_ provider: Provider) -> Bool { defaultModelProviders.contains(provider) }

    /// Pi's instances Add provider offers: each provider's sign-in and API key, and a local endpoint.
    var addablePiInstances: (signIns: [Provider], apiKeys: [Provider], local: [Provider]) {
        (piCatalog.signIns, piCatalog.apiKeys, [.local])
    }

    func addPiProvider(_ provider: Provider) throws {
        guard !provider.isAgent, !provider.isRetired else { return }
        let rows = piInstances.map(\.rawValue)
        guard !rows.contains(provider.rawValue) else { return }
        var updated = workspace
        updated.piProviders = rows + [provider.rawValue]
        try persist(updated)
    }

    /// Takes the row out of Settings › Providers with its settings and saved API key. A thread on it keeps running;
    /// a saved Pi sign-in stays in Pi's folder, which Pi itself shares.
    func removePiProvider(_ provider: Provider) throws {
        guard !defaultModelUses(provider) else {
            throw WorkspaceError("A default model uses this provider. Choose another default model first.")
        }
        if provider.authKind == .apiKey, hasProviderKey(provider) { try removeProviderKey(provider) }
        var updated = workspace
        updated.piProviders = piInstances.map(\.rawValue).filter { $0 != provider.rawValue }
        updated.providers?[provider.rawValue] = nil
        if updated.providers?.isEmpty == true { updated.providers = nil }
        updated.removePermissionOverrides(for: provider)
        try persist(updated)
        reopenForPermissionChange()
    }

    /// Pi's rows until a row is first added or removed, found at launch by `listSetUpPiProviders`. They stay out of
    /// the workspace, so opening it writes nothing.
    private var setUpPiProviders: [String]?

    /// Until a Pi row is added or removed, Settings › Providers lists the rows already set up or in use: a saved
    /// sign-in, a thread or default on it, or changed settings. The rest wait in Add provider, a saved API key
    /// included: launch reads nothing from the Keychain.
    private func listSetUpPiProviders() {
        guard workspace.piProviders == nil else { return }
        let signedIn = piLogins.profiles().map(\.provider)
        var used = Set(defaultModelProviders)
        for project in workspace.projects {
            for conversation in project.conversations {
                if let provider = conversation.modelSelection?.provider { used.insert(provider) }
                if let provider = conversation.historyModel?.provider { used.insert(provider) }
            }
        }
        let legacy = Provider.legacyPiInstances.filter { provider in
            signedIn.contains(provider) || used.contains(provider) || workspace.providers?[provider.rawValue] != nil
        }
        let others = signedIn.filter { !legacy.contains($0) && !$0.isRetired }
        setUpPiProviders = (legacy + others).map(\.rawValue)
    }

    private func usePiCatalog(_ catalog: PiCatalog) {
        PiCatalog.current = catalog
        piCatalog = catalog
        for (provider, entry) in catalog.routes {
            modelCatalog[provider] = Dictionary(entry.models.map { ($0.id, $0.name) }) { first, _ in first }
            modelThinkingLevels[provider] = Dictionary(entry.models.map { model in
                (model.id, (model.levels ?? []).compactMap(ModelSettings.ThinkingLevel.init(rawValue:))
                    .filter(ModelSettings.ThinkingLevel.piLevels.contains))
            }) { first, _ in first }
        }
    }

    /// Asks the bundled Pi for its providers, and keeps the answer for the next launch.
    func refreshPiCatalog() {
        guard piCatalogCheck == nil else { return }
        let helper: PiJSONProcess<PiCatalogEvent>
        do {
            helper = try makeCatalogHelper()
        } catch {
            return
        }
        piCatalogCheck = helper
        helper.onClose = { [weak self, weak helper] in
            guard let self, let helper, piCatalogCheck === helper else { return }
            piCatalogCheck = nil
            helper.close()
        }
        helper.onEvent = { [weak self, weak helper] event in
            guard let self, let helper, piCatalogCheck === helper else { return }
            if let providers = event.providers, !providers.isEmpty {
                let catalog = PiCatalog(providers: providers)
                if catalog != piCatalog {
                    usePiCatalog(catalog)
                    try? store?.savePiCatalog(catalog)
                }
            }
            helper.onClose?()
        }
        do {
            try helper.send(["type": "catalog"])
        } catch {
            helper.onClose?()
        }
    }

    private func agentProbe(_ provider: Provider) -> AgentProbeRequest.Agent {
        let preferences = workspace.preferences(for: provider)
        return .init(provider, runtime: agentRuntime(for: provider) ?? preferences.agentRuntime,
                     displayName: preferences.displayName)
    }

    private var enabledAgentProbes: [AgentProbeRequest.Agent] {
        workspace.agentProviders.filter { workspace.preferences(for: $0).isEnabled }.map(agentProbe)
    }

    /// Checks Codex, Claude and GitHub Copilot's programs: installed, version, sign-in and models.
    func checkAgents(onlyMissingLimits: Bool = false) {
        guard agentStatusCheck == nil else { return }
        let configured = enabledAgentProbes
        let probes = onlyMissingLimits ? configured.filter {
            let failure = providerLimits.limits[$0.provider]?.failure
            // A rate-limited account is signed in, and starting its CLI would ask the limits endpoint again.
            return !hasAgentLimits($0.provider) || (failure != nil && failure != .rateLimited)
        } : configured
        lastAgentCheckAt = now()
        guard !probes.isEmpty else { return }
        let request = AgentProbeRequest(type: .status, agents: probes)
        let worker: any PiConnection
        do {
            worker = try makeAgentProcess("agent-status.mjs", FileManager.default.homeDirectoryForCurrentUser.path, nil)
        } catch {
            return
        }
        agentStatusCheck = worker
        worker.onClose = { [weak self, weak worker] in
            guard let self, let worker, self.agentStatusCheck === worker else { return }
            self.agentStatusCheck = nil
            worker.close()
            if configured != self.enabledAgentProbes { self.checkAgents() }
        }
        worker.onEvent = { [weak self, weak worker] event in
            guard let self, let worker, self.agentStatusCheck === worker else { return }
            switch event {
            case let .agentStatus(status):
                if self.workspace.preferences(for: status.provider).isEnabled,
                   request.agents.contains(self.agentProbe(status.provider)) { self.receiveAgentStatus(status) }
            case .statusDone:
                worker.onClose?()
            default: break
            }
        }
        do {
            try worker.send(request)
        } catch {
            worker.onClose?()
        }
    }

    private func receiveAgentStatus(_ status: AgentStatus) {
        let hadLimits = hasAgentLimits(status.provider)
        agentStatuses[status.provider] = status
        if hadLimits != hasAgentLimits(status.provider) { refreshLimitsIfRequested() }
        guard !status.models.isEmpty else { return }
        modelCatalog[status.provider] = Dictionary(status.models.map { ($0.id, $0.name) }) { first, _ in first }
        // A model the agent lists without efforts has none to choose.
        modelThinkingLevels[status.provider] = Dictionary(status.models.map { model in
            (model.id, status.levels(for: model.id) ?? [])
        }) { first, _ in first }
    }

    func providerStatus(_ provider: Provider) -> ProviderInstanceStatus {
        guard workspace.preferences(for: provider).isEnabled else {
            return .init(key: .disabled, headline: String(localized: "Disabled"),
                         detail: String(localized: "This provider is installed but disabled for new sessions in tncode."))
        }
        switch provider.authKind {
        case .piSignIn:
            let method = provider.signInMethodLabel
            return piLogins.profiles().contains(where: { $0.provider == provider })
                ? .init(key: .ready, headline: String(localized: "Authenticated · \(method)"), detail: nil)
                : .init(key: .warning, headline: String(localized: "Not authenticated · \(method)"), detail: nil)
        case .apiKey:
            return ((try? credentialExists(provider.rawValue)) ?? false)
                ? .init(key: .ready, headline: String(localized: "Authenticated · API key"), detail: nil)
                : .init(key: .warning, headline: String(localized: "Not authenticated · API key"), detail: nil)
        case .customEndpoint:
            return .init(key: .ready, headline: String(localized: "Available · Custom API endpoint"), detail: nil)
        case .agentCLI:
            // T3 Code's provider summary for a CLI: found or not, then its sign-in.
            guard let status = agentStatuses[provider] else {
                return .init(key: .neutral, headline: String(localized: "Checking provider status"), detail: nil)
            }
            guard status.installed else {
                return .init(key: .error, headline: String(localized: "Not found"),
                             detail: status.error ?? String(localized: "CLI not detected on PATH."))
            }
            switch status.auth {
            case .authenticated:
                return .init(key: .ready, headline: status.authLabel.map { String(localized: "Authenticated · \($0)") }
                                 ?? String(localized: "Authenticated"), detail: status.error)
            case .unauthenticated:
                return .init(key: .warning, headline: status.authLabel.map { String(localized: "Not authenticated · \($0)") }
                                 ?? String(localized: "Not authenticated"), detail: status.error)
            case .unknown:
                return .init(key: status.error == nil ? .ready : .warning, headline: String(localized: "Available"),
                             detail: status.error)
            }
        }
    }

    func hasProviderKey(_ provider: Provider) -> Bool { (try? credentialExists(provider.rawValue)) ?? false }

    /// OpenCode's Server password, in the Keychain beside the workspace's API keys.
    func hasServerPassword(_ provider: Provider) -> Bool {
        (try? credentialExists(AgentRuntime.serverPasswordAccount(provider))) ?? false
    }

    func saveServerPassword(_ provider: Provider, _ password: String) throws {
        guard provider.isAgent, !password.isEmpty else { return }
        guard !password.contains(where: \.isNewline) else { throw WorkspaceError("Enter the password on a single line.") }
        try vault.save(password, account: AgentRuntime.serverPasswordAccount(provider))
        agentRuntimeChanged(provider)
    }

    func removeServerPassword(_ provider: Provider) throws {
        try vault.remove(AgentRuntime.serverPasswordAccount(provider))
        agentRuntimeChanged(provider)
    }

    /// A changed runtime applies to threads opened afterwards and to the next status check.
    private func agentRuntimeChanged(_ provider: Provider) {
        for (key, request) in threadTitleRequests where request.model.provider == provider {
            threadTitleRequests.removeValue(forKey: key)?.task.cancel()
        }
        objectWillChange.send()
        agentStatuses[provider] = nil
        if workspace.preferences(for: provider).isEnabled { checkAgents() }
        refreshLimitsIfRequested()
    }

    func saveProviderKey(_ provider: Provider, key: String) throws {
        guard provider.authKind == .apiKey else { return }
        try vault.save(KeyVault.validatedKey(key), account: provider.rawValue)
        objectWillChange.send()
        if (try? effectiveModel.validated())?.account == provider.rawValue { connect(keepingThread: true) }
    }

    /// Saves what Pi's own questions returned for a provider whose entry asks more than a key.
    func saveProviderCredential(_ provider: Provider, _ credential: PiAPIKeyCredential) throws {
        guard provider.authKind == .apiKey else { return }
        if let key = credential.key { _ = try KeyVault.validatedKey(key) }
        try vault.save(credential.stored, account: provider.rawValue)
        objectWillChange.send()
        if (try? effectiveModel.validated())?.account == provider.rawValue { connect(keepingThread: true) }
    }

    /// The secret in a saved credential, which must never reach a prompt or a transcript: the key itself, or the key
    /// inside a credential Pi's own questions returned.
    private func credentialSecret(_ account: String) throws -> String? {
        try readCredential(account).flatMap(PiAPIKeyCredential.secret(in:))
    }

    func removeProviderKey(_ provider: Provider) throws {
        guard provider.authKind == .apiKey else { return }
        try vault.remove(provider.rawValue)
        objectWillChange.send()
        if (try? effectiveModel.validated())?.account == provider.rawValue { connect(keepingThread: true) }
    }

    /// A model of this instance as a selectable model setting, or nil when its account is not signed in.
    func instanceModel(_ provider: Provider, id: String) -> ModelSettings? {
        switch provider.authKind {
        case .piSignIn:
            guard var profile = piLogins.profiles().first(where: { $0.provider == provider }) else { return nil }
            profile.model = id
            return profile
        case .apiKey, .agentCLI:
            return ModelSettings(provider: provider, model: id)
        case .customEndpoint:
            let preferences = workspace.preferences(for: .local)
            var settings = ModelSettings(provider: .local, model: id)
            let fallback = [workspace.model, project?.modelOverride].compactMap { $0 }.first { $0.provider == .local }
            settings.endpoint = preferences.endpoint ?? fallback?.endpoint ?? settings.endpoint
            settings.contextWindow = preferences.contextWindow ?? fallback?.contextWindow ?? settings.contextWindow
            settings.localTools = preferences.localTools ?? fallback?.localTools
            settings.localImages = preferences.localImages ?? fallback?.localImages
            return settings
        }
    }

    func hasCredential(for settings: ModelSettings) -> Bool {
        guard let settings = try? settings.validated() else { return false }
        if settings.provider.isAgent { return agentUnavailableReason(settings.provider) == nil }
        return (try? credentialExists(settings.account)) ?? false
    }

    /// Why an agent's program can't run a thread, from its last status check; nil while it is unchecked. The agent
    /// signs in with its own CLI, so tncode holds no credential for it.
    func agentUnavailableReason(_ provider: Provider) -> String? {
        guard provider.isAgent, let status = agentStatuses[provider] else { return nil }
        if !status.installed {
            return status.error ?? String(localized: "\(provider.label) was not found. Install it or set its Binary path in Settings › Providers.")
        }
        if status.auth == .unauthenticated { return status.error ?? provider.missingCredentialMessage }
        return nil
    }

    /// Codex, Claude and GitHub Copilot as the pickers offer them: each agent whose program was found, on the
    /// model it reports as its default.
    private var offeredAgents: [ModelSettings] {
        workspace.agentProviders.compactMap { provider in
            guard let status = agentStatuses[provider], status.installed else { return nil }
            let model = status.models.first(where: { $0.isDefault == true })?.id ?? status.models.first?.id
            return ModelSettings(provider: provider, model: model ?? provider.defaultModel)
        }
    }

    /// A Pi sign-in choice without a working account, pointed at the account saved for its provider.
    /// Codex choices from before the move to Pi open this way, as do choices made before signing in.
    func withSavedLogin(_ settings: ModelSettings) -> ModelSettings {
        guard settings.provider.piProviderID != nil, !hasCredential(for: settings),
              let saved = piLogins.profiles().first(where: { $0.provider == settings.provider }) else { return settings }
        var settings = settings
        settings.piLoginProfile = saved.piLoginProfile
        return settings
    }

    /// After a sign-in in Settings → Providers, the default model uses the new account when it names that
    /// provider and its own account no longer works.
    func adoptSignIn(_ profile: ModelSettings) {
        refreshProviders()
        let model = withSavedLogin(workspace.model)
        guard model != workspace.model, model.provider == profile.provider else { return }
        save { $0.model = model }
    }

    var canChooseComposerModel: Bool {
        canUseQueue && queueEdit == nil && pendingAgentQuestion == nil &&
            ([.closed, .ready, .running].contains(phase) || isReopeningForSettings) &&
            !blocksLeavingThread && pendingThreadLink == nil
    }

    private var inheritedModel: ModelSettings { project?.modelOverride ?? workspace.model }

    func composerModelOptions() -> [ComposerModelOption] {
        modelPickerOptions(current: effectiveModel, inherited: inheritedModel)
    }

    /// The picker's models for a thread that runs on `current`, in a project whose threads start on `inherited`.
    private func modelPickerOptions(current: ModelSettings, inherited: ModelSettings) -> [ComposerModelOption] {
        // Custom models from Settings → Providers join the picker like reported ones.
        let custom = instanceOrder.flatMap { provider in
            (workspace.preferences(for: provider).customModels ?? []).compactMap { instanceModel(provider, id: $0) }
        }
        return composerModelOptions(profiles: [current, inherited, workspace.model] + offeredAgents
                                        + offeredPiLogins + offeredPiKeys + custom)
    }

    /// A started thread may take any of them. T3 Code switches providers in a started thread through a context
    /// handoff; here a thread moves that way between agents (agent-transcript.mjs) and between an agent and Pi
    /// (thread-history.mjs), while Pi changes model and account inside its own session.
    private func composerModelOptions(profiles: [ModelSettings], includeCatalog: Bool = true) -> [ComposerModelOption] {
        var seen = Set<ModelSettings.Identity>()
        var hasCredential: [String: Bool] = [:]
        var options: [ComposerModelOption] = []

        let current = profiles.first.map { ((try? $0.validated()) ?? $0).identity }
        func add(_ profile: ModelSettings, name: String) {
            let validated = try? profile.validated()
            let settings = validated ?? profile
            let preferences = workspace.preferences(for: settings.provider)
            // Disabled instances and models hidden in Settings stay out of the picker, except the one in use.
            if settings.identity != current,
               !preferences.isEnabled || preferences.hidden.contains(settings.model) { return }
            guard seen.insert(settings.identity).inserted else { return }
            let reason: String?
            if validated == nil {
                reason = String(localized: "Check this model’s configuration in Settings.")
            } else if settings.provider.isAgent {
                // The agent checks its own models, custom ones included.
                reason = agentUnavailableReason(settings.provider)
            } else if settings.provider != .local, let catalog = modelCatalog[settings.provider],
                      catalog[settings.model] == nil {
                reason = String(localized: "This model is missing from Pi’s bundled catalog.")
            } else {
                let exists = hasCredential[settings.account] ?? ((try? credentialExists(settings.account)) ?? false)
                hasCredential[settings.account] = exists
                reason = exists ? nil : settings.provider.missingCredentialMessage
            }
            options.append(.init(settings: settings, name: name, unavailableReason: reason,
                                 providerName: preferences.displayName))
        }

        for profile in profiles {
            add(profile, name: modelCatalog[profile.provider]?[profile.model] ?? profile.displayModel)
        }
        guard includeCatalog else { return options }
        for profile in profiles {
            guard let models = modelCatalog[profile.provider] else { continue }
            // Favorites first, in the order they were starred, then the order set in Settings → Providers.
            let favorites = favoriteModelIDs(account: ((try? profile.validated()) ?? profile).account)
            let order = workspace.preferences(for: profile.provider).modelOrder ?? []
            let sorted = models.sorted { left, right in
                let leftRank = (favorites.firstIndex(of: left.key) ?? Int.max, order.firstIndex(of: left.key) ?? Int.max)
                let rightRank = (favorites.firstIndex(of: right.key) ?? Int.max, order.firstIndex(of: right.key) ?? Int.max)
                if leftRank != rightRank { return leftRank < rightRank }
                return left.key.localizedStandardCompare(right.key) == .orderedAscending
            }
            for (id, name) in sorted {
                var settings = profile
                settings.model = id
                add(settings, name: name)
            }
        }
        return options
    }

    /// The picker's provider rail: one entry per account, in a fixed provider order.
    func composerModelProviders() -> [ComposerModelProvider] {
        modelPickerProviders(composerModelOptions())
    }

    private func modelPickerProviders(_ options: [ComposerModelOption]) -> [ComposerModelProvider] {
        var providers: [ComposerModelProvider] = []
        for option in options {
            if let index = providers.firstIndex(where: { $0.account == option.settings.account }) {
                providers[index].options.append(option)
            } else {
                providers.append(.init(account: option.settings.account, provider: option.settings.provider,
                                       endpoint: option.settings.endpoint, options: [option]))
            }
        }
        for index in providers.indices {
            guard let settings = providers[index].options.lazy.compactMap({ try? $0.settings.validated() }).first else { continue }
            if settings.provider.isAgent {
                providers[index].setupReason = agentUnavailableReason(settings.provider)
            } else if (try? credentialExists(settings.account)) != true {
                providers[index].setupReason = settings.provider.missingCredentialMessage
            }
        }
        return inPickerOrder(providers)
    }

    /// The model's catalog name, as the picker lists it.
    var effectiveModelName: String {
        let settings = effectiveModel
        return modelCatalog[settings.provider]?[settings.model] ?? settings.displayModel
    }

    /// Starred model IDs of one account, in the order they were starred.
    func favoriteModelIDs(account: String) -> [String] {
        (workspace.favoriteModels ?? []).filter { $0.account == account }.map(\.model)
    }

    /// The account a Settings → Providers instance stars its models under.
    func favoriteAccount(for provider: Provider) -> String {
        instanceModel(provider, id: "model").flatMap { (try? $0.validated())?.account } ?? provider.rawValue
    }

    /// Moves a starred model up or down among its account's favorites.
    func moveFavoriteModel(_ identity: ModelSettings.Identity, by offset: Int) {
        save(navigation: .replace) { workspace in
            var favorites = workspace.favoriteModels ?? []
            let mine = favorites.indices.filter { favorites[$0].account == identity.account }
            guard let position = mine.firstIndex(where: { favorites[$0].model == identity.model }),
                  mine.indices.contains(position + offset) else { return }
            favorites.swapAt(mine[position], mine[position + offset])
            workspace.favoriteModels = favorites
        }
    }

    /// Removes a model from the favorites, as when its custom model is deleted.
    func unfavoriteModel(_ identity: ModelSettings.Identity) {
        guard favoriteModels.contains(identity) else { return }
        toggleFavoriteModel(identity)
    }

    var favoriteModels: Set<ModelSettings.Identity> {
        Set((workspace.favoriteModels ?? []).map { ModelSettings.Identity(account: $0.account, model: $0.model) })
    }

    func toggleFavoriteModel(_ identity: ModelSettings.Identity) {
        save(navigation: .replace) { workspace in
            var favorites = workspace.favoriteModels ?? []
            if let index = favorites.firstIndex(where: { $0.account == identity.account && $0.model == identity.model }) {
                favorites.remove(at: index)
            } else {
                favorites.append(.init(account: identity.account, model: identity.model))
            }
            workspace.favoriteModels = favorites.isEmpty ? nil : favorites
        }
    }

    @discardableResult
    func chooseComposerModel(_ option: ComposerModelOption, in scope: DraftProjectScope) -> Bool {
        guard canChooseComposerModel, scope == draftProjectScope, conversation != nil else { return false }
        guard option.unavailableReason == nil else { return false }
        if effectiveModel.identity == option.id { return true }
        guard hasCredential(for: option.settings) else {
            error = option.settings.provider.missingCredentialMessage
            return false
        }
        return selectComposerModel(option.settings)
    }

    /// Changes the reasoning level of the thread's current model.
    @discardableResult
    func chooseComposerThinkingLevel(_ level: ModelSettings.ThinkingLevel, in scope: DraftProjectScope) -> Bool {
        guard canChooseComposerModel, scope == draftProjectScope, conversation != nil,
              var settings = try? effectiveModel.validated(), settings.provider != .local else { return false }
        if effort(for: settings).selected == level { return true }
        settings.thinkingLevel = level
        return selectComposerModel(settings)
    }

    /// Changes one of the options of the thread's current agent model, such as its speed or context window.
    @discardableResult
    func chooseComposerModelOption(_ id: String, _ value: ModelOptionValue, in scope: DraftProjectScope) -> Bool {
        guard canChooseComposerModel, scope == draftProjectScope, conversation != nil,
              let settings = try? effectiveModel.validated(),
              let option = modelOptions(for: settings).all.first(where: { $0.id == id }), option.accepts(value) else {
            return false
        }
        guard let next = choosingModelOption(id, value, in: settings) else { return true }
        return selectComposerModel(next)
    }

    private func selectComposerModel(_ settings: ModelSettings) -> Bool {
        guard let conversation else { return false }
        do {
            guard let p = selectedProjectIndex,
                  let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == conversation.id }),
                  save({
                      $0.projects[p].conversations[t].modelSelection = settings
                      // T3 Code's sticky model selection: new drafts start with the latest pick.
                      $0.lastPickedModel = settings
                  }) else {
                throw WorkspaceError(error ?? "Could not save the thread.")
            }
            if !phase.isRunning, connectedModel != (try? effectiveModel.validated()) {
                error = nil
                connect(keepingThread: true, reopeningForSettings: true)
            }
            return true
        } catch {
            let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = message.isEmpty ? String(localized: "Try again.") : message
            toasts.add(.error, title: String(localized: "Could not apply model selection"),
                       description: String(localized: "This model pick was not saved. \(detail)"))
            return false
        }
    }

    func applySettings(_ settings: ModelSettings, in scope: ModelSettingsScope,
                       newKey: String, removeKey: Bool) throws {
        guard !blocksLeavingThread, !phase.isRunning || (newKey.isEmpty && !removeKey), store != nil else {
            throw WorkspaceError("Wait for the current operation to finish.")
        }
        let settings = try settings.validated()
        if settings.provider.piProviderID != nil {
            guard newKey.isEmpty, !removeKey, hasCredential(for: settings) else {
                throw WorkspaceError(settings.provider.missingCredentialMessage)
            }
        }
        var updated = workspace
        let affectsActiveProject: Bool
        switch scope {
        case .workspace:
            // The newest choice wins: a new default replaces the last composer pick until the next one.
            if settings != updated.model { updated.lastPickedModel = nil }
            updated.model = settings
            affectsActiveProject = true
        case .project(let id):
            let index = try modelSettingsProjectIndex(id)
            let inherited = try? workspace.model.validated()
            if updated.projects[index].modelOverride != nil || settings != inherited {
                updated.projects[index].modelOverride = settings
            }
            affectsActiveProject = project?.id == id
        }

        let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = !removeKey && !key.isEmpty ? try KeyVault.validatedKey(key) : nil
        try persistModelDefaults(updated)
        defer {
            let route = try? effectiveModel.validated()
            if !phase.isRunning, (affectsActiveProject && route != connectedModel) ||
                ((removeKey || replacement != nil) && settings.account == route?.account) {
                connect(keepingThread: true)
            }
        }
        do {
            if removeKey { try vault.remove(settings.account) }
            else if let replacement { try vault.save(replacement, account: settings.account) }
        } catch {
            throw WorkspaceError(String(localized: "Model settings were saved. \(error.localizedDescription)"))
        }
    }

    func resetProjectModel(_ id: UUID) throws {
        guard !blocksLeavingThread, store != nil else {
            throw WorkspaceError("Wait for the current operation to finish.")
        }
        let index = try modelSettingsProjectIndex(id)
        guard workspace.projects[index].modelOverride != nil else { return }
        var updated = workspace
        updated.projects[index].modelOverride = nil
        try persistModelDefaults(updated)
        if !phase.isRunning, project?.id == id, connectedModel != (try? effectiveModel.validated()) {
            connect(keepingThread: true)
        }
    }

    private func persistModelDefaults(_ updated: Workspace) throws {
        guard let store else { throw WorkspaceError("Could not open the workspace.") }
        var next = updated
        var runningModels = parkedTurns.compactMapValues { $0.phase.isRunning ? $0.model : nil }
        if phase.isRunning, let connectedThread { runningModels[connectedThread.threadID] = connectedModel }
        for (p, project) in workspace.projects.enumerated() {
            let previous = try? selectableModel(project.modelOverride ?? workspace.model).validated()
            let replacement = try? selectableModel(next.projects[p].modelOverride ?? next.model).validated()
            guard previous != replacement else { continue }
            for (t, thread) in project.conversations.enumerated()
                where thread.modelSelection == nil && thread.importedPiSessionID == nil {
                if previous?.account != replacement?.account,
                   thread.historyModel != nil || thread.isDraft == false || thread.forkOrigin != nil ||
                        thread.composerSubmission != nil || thread.worktreeLaunch?.awaitingHistory == true ||
                        store.hasSavedHistory(project: project.id, conversation: thread.id) {
                    let prior = modelSettings(for: thread, in: project)
                    next.projects[p].conversations[t].historyModel = (try? prior.validated()) ?? prior
                }
                // A thread with a live turn keeps its model even when the new default shares its account.
                if let running = runningModels[thread.id] {
                    let route = next.modelSettings(for: next.projects[p].conversations[t], in: next.projects[p],
                                                   selectable: selectableModel)
                    if (try? route.validated()) != running {
                        next.projects[p].conversations[t].historyModel = running
                        next.projects[p].conversations[t].retainsHistoryModel = true
                    }
                }
            }
        }
        try persist(next)
    }

    private func modelSettingsProjectIndex(_ id: UUID) throws -> Int {
        guard let index = workspace.projects.firstIndex(where: { $0.id == id && $0.detached != true }) else {
            throw WorkspaceError("That project is no longer open.")
        }
        return index
    }

    func changeThreadLocation(_ choice: ThreadLocationChoice) async throws {
        guard canChangeWorkspace, let project, let conversation, let scope = draftProjectScope else {
            throw WorkspaceError("Choose the workspace before the first message.")
        }
        guard choice.changes(conversation.workingLocation) else { return }
        let git = GitWorkspace(path: project.path)
        let location: ThreadLocation = try await performGitMutation {
            let location: ThreadLocation
            switch choice {
            case .project:
                location = .project
            case let .existing(path):
                guard let checkout = try await git.worktrees().first(where: { $0.path == path }) else {
                    throw WorkspaceError("This worktree is no longer registered with the repository.")
                }
                location = .worktree(path: checkout.path, base: nil)
            case .newWorktree:
                let base = try await git.defaultWorktreeBase()
                location = .newWorktree(branch: ThreadLocation.defaultWorktreeBranch(for: conversation.id), base: base?.id ?? "")
            case let .create(branch, base):
                let branch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
                location = .newWorktree(branch: branch, base: base)
            }
            if location != conversation.workingLocation, let checkout = conversation.worktreeLaunch?.checkout,
               checkout.path != location.directory(in: project) {
                try await git.discardPendingCheckout(checkout, attached: false)
            }
            return location
        }
        guard draftProjectScope == scope else { throw CancellationError() }
        try saveThread(conversation.id) { thread in
            if !location.needsWorktree {
                thread.worktreeStartsFromRemote = nil
            } else if !thread.workingLocation.needsWorktree {
                thread.worktreeStartsFromRemote = workspace.startNewWorktreesFromRemote
            }
            if thread.workingLocation != location, var launch = thread.worktreeLaunch {
                launch.stage = location.needsWorktree ? .createCheckout : .openThread
                launch.failure = nil
                launch.targetPath = nil
                launch.checkout = nil
                launch.id = UUID()
                thread.worktreeLaunch = launch
            }
            thread.location = location
        }
        if let thread = self.project?.conversations.first(where: { $0.id == conversation.id }),
           let files = WorkspaceFilesLocation(thread: thread, project: project) {
            fileSaves.recoverMovedDrafts(in: files)
        }
        connect()
    }

    struct BranchPickerScope: Equatable, Identifiable {
        let projectID: UUID
        let threadID: UUID
        let location: ThreadLocation
        let directory: String

        var id: UUID { threadID }
    }

    var branchPickerScope: BranchPickerScope? {
        guard let project, !project.isScratch, let conversation else { return nil }
        let location = conversation.workingLocation
        return BranchPickerScope(projectID: project.id, threadID: conversation.id, location: location,
                                 directory: location.directory(in: project))
    }

    var branchChangeBlocked: String? {
        if phase.isRunning { return String(localized: "Stop the current turn to switch branches or worktrees.") }
        if operationsInProgress { return String(localized: "Wait for the active operation to finish.") }
        guard let conversation, !conversation.archived else { return String(localized: "Restore the thread to change its branch.") }
        if conversation.worktreeLaunch != nil { return String(localized: "Finish or cancel worktree setup before changing branches.") }
        if conversation.composerSubmission != nil { return String(localized: "Wait for the current message to finish saving.") }
        return nil
    }

    enum BranchChoice {
        case existing(String)
        case create(name: String, base: String)
    }

    /// Where a draft that started in a new worktree from Settings → Threads → Workspace goes once Git answers.
    /// Outside a Git repository it works locally, as T3 Code sends such drafts (resolveSendEnvMode).
    private func defaultWorktreeLocation(branch: String, in project: Project) async throws -> ThreadLocation {
        let git = GitWorkspace(path: project.path)
        guard try await git.isInsideWorkTree() else { return .project }
        let refs = try await git.branchRefs()
        guard let base = GitBranchRef.defaultWorktreeBase(in: refs, current: try await git.currentBranch()) else {
            // A repository just made with `git init` has no branch to choose in Thread workspace yet.
            if refs.isEmpty, try await git.headObjectID() == nil {
                throw WorkspaceError("This repository has no commits yet. Make the first commit and retry, or work locally.")
            }
            throw WorkspaceError("Choose a base branch in Thread workspace.")
        }
        return .newWorktree(branch: branch, base: base.id)
    }

    /// Fills in the base of the open draft's new worktree so the composer shows where it starts.
    func chooseDefaultWorktreeBase(in scope: BranchPickerScope) async {
        guard case let .newWorktree(branch, "") = scope.location, let project, project.id == scope.projectID,
              let location = try? await defaultWorktreeLocation(branch: branch, in: project),
              branchPickerScope == scope, conversation?.worktreeLaunch == nil else { return }
        try? saveThread(scope.threadID) { thread in
            thread.location = location
            if !location.needsWorktree { thread.worktreeStartsFromRemote = nil }
        }
    }

    func updateWorktreeStartsFromRemote(_ enabled: Bool, in scope: BranchPickerScope) throws {
        guard branchPickerScope == scope, scope.location.needsWorktree else {
            throw WorkspaceError("The selected thread or checkout changed. Open the branch picker again.")
        }
        if let reason = branchChangeBlocked { throw WorkspaceError(reason) }
        try saveThread(scope.threadID) { $0.worktreeStartsFromRemote = enabled }
    }

    func changeThreadBranch(_ choice: BranchChoice, in scope: BranchPickerScope) async throws {
        guard branchPickerScope == scope, let project else {
            throw WorkspaceError("The selected thread or checkout changed. Open the branch picker again.")
        }
        if let reason = branchChangeBlocked { throw WorkspaceError(reason) }

        let launches = workspace.projects.flatMap(\.conversations).flatMap { thread -> [String] in
            guard let launch = thread.worktreeLaunch else { return [] }
            if let checkout = launch.checkout { return [checkout.path] }
            if case let .worktree(path, _) = thread.workingLocation { return [path] }
            return []
        }
        let pullRequestCheckouts = workspace.projects.flatMap { $0.pendingPullRequestCheckouts ?? [] }
        let pending = Set((launches + pullRequestCheckouts.map(\.checkout.path)).map(GitWorkspace.canonicalCheckoutPath))
        let git = GitWorkspace(path: scope.directory)
        try await performGitMutation {
            switch choice {
            case let .existing(refID):
                if case let .newWorktree(branch, _) = scope.location {
                    guard try await git.branchRefs().contains(where: { $0.id.utf8.elementsEqual(refID.utf8) }) else {
                        throw WorkspaceError("The selected base branch is no longer available.")
                    }
                    try saveThread(scope.threadID) { $0.location = .newWorktree(branch: branch, base: refID) }
                } else if let destination = try await git.switchBranch(to: refID, protecting: pending,
                                                                       beforeSwitch: fileSaves.flushBeforeSwitchingBranch) {
                    guard queueEdit == nil else {
                        throw WorkspaceError("Finish editing the queued message before moving this thread.")
                    }
                    let location: ThreadLocation = destination == GitWorkspace.canonicalCheckoutPath(project.path)
                        ? .project : .worktree(path: destination, base: nil)
                    try saveThread(scope.threadID) { $0.location = location }
                    if let thread = conversation, let files = WorkspaceFilesLocation(thread: thread, project: project) {
                        fileSaves.recoverMovedDrafts(in: files)
                    }
                    connect()
                }
            case let .create(name, base):
                guard !scope.location.needsWorktree else {
                    throw WorkspaceError("Use Thread workspace to name the branch that will be created on first send.")
                }
                try await git.createBranch(name, from: base, protecting: pending,
                                           beforeSwitch: fileSaves.flushBeforeSwitchingBranch)
            }
        }
    }

    private func saveThread(_ conversationID: UUID, _ edit: (inout Conversation) -> Void) throws {
        guard let index = selectedProjectIndex,
              let thread = workspace.projects[index].conversations.firstIndex(where: { $0.id == conversationID }),
              save({ edit(&$0.projects[index].conversations[thread]) }) else {
            throw WorkspaceError(error ?? "Could not save the thread.")
        }
    }

    func performGitMutation<T>(_ operation: () async throws -> T) async throws -> T {
        guard !operationsInProgress else {
            throw WorkspaceError("Wait for the active operation before changing the checkout.")
        }
        return try await runGitMutation(operation)
    }

    func saveThreadTitleSettings(_ settings: ThreadTitleSettings) throws {
        guard settings.interval >= 0 else {
            throw WorkspaceError("Enter zero or a positive whole number.")
        }
        guard settings.model?.provider != .copilot else {
            throw WorkspaceError("GitHub Copilot does not support automatic thread titles.")
        }
        var settings = settings
        settings.model = try settings.model?.validated()
        guard settings != threadTitleSettings else { return }
        var updated = workspace
        updated.threadTitles = settings == .init() ? nil : settings
        try persist(updated)
    }

    func saveCommitWritingSettings(_ settings: CommitWritingSettings) throws {
        var settings = settings
        settings.customInstructions = settings.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.writerModel = try settings.writerModel?.validated()
        guard settings != commitWritingSettings else { return }
        var updated = workspace
        updated.commitWriting = settings == CommitWritingSettings() ? nil : settings
        try persist(updated)
    }

    func savePullRequestGuideSettings(_ settings: PullRequestGuideSettings) throws {
        var settings = settings
        settings.instructions = settings.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.model = try settings.model?.validated()
        guard settings != pullRequestGuideSettings else { return }
        var updated = workspace
        updated.pullRequestGuide = settings == PullRequestGuideSettings() ? nil : settings
        try persist(updated)
    }

    func loadPullRequestGuide(for reference: GitHubPullRequestReference) {
        guard pullRequestGuides[reference] == nil else { return }
        do {
            pullRequestGuides[reference] = PullRequestGuideState(guide: try store?.loadPullRequestGuide(for: reference))
        } catch {
            pullRequestGuides[reference] = PullRequestGuideState(run: .failed(error), runUpdatedAt: now())
        }
    }

    func setPullRequestGuidePosition(_ next: Int, for guide: PullRequestGuide, finishing: Bool = false) {
        guard var state = pullRequestGuides[guide.reference], var current = state.guide,
              current.generatedAt == guide.generatedAt else { return }
        current.visit(next)
        if finishing { current.seen.insert(current.position) }
        state.guide = current
        pullRequestGuides[guide.reference] = state
        // The tour still works in this session if its progress cannot be saved.
        try? store?.savePullRequestGuide(current)
    }

    private func preparePullRequestGuide(inheriting inherited: ModelSettings) throws -> (ModelSettings, String) {
        guard store != nil else { throw PullRequestGuideError.noWorkspace }
        let settings = pullRequestGuideSettings
        guard settings.isEnabled else { throw PullRequestGuideError.disabled }
        let config = try (settings.model.map(selectableModel) ?? inherited).validated()
        guard config.provider != .copilot, workspace.preferences(for: config.provider).isEnabled else {
            throw PullRequestGuideError.unsupportedModel
        }
        return (config, settings.instructions)
    }

    func writePullRequestGuide(reader: GitHubReader, details: GitHubPullRequestDetails) async {
        let reference = details.reference
        loadPullRequestGuide(for: reference)
        guard pullRequestGuides[reference]?.run.isRunning != true else { return }
        do {
            let (config, instructions) = try preparePullRequestGuide(inheriting: effectiveModel)
            setPullRequestGuideRun(.running(headOID: details.headOID), for: reference)
            await finishPullRequestGuide(reader: reader, details: details, config: config, instructions: instructions)
        } catch {
            setPullRequestGuideRun(.failed(error, headOID: details.headOID), for: reference)
        }
    }

    private func startAgentPullRequestGuide(reader: GitHubReader, details: GitHubPullRequestDetails,
                                            config: ModelSettings, instructions: String) throws -> String {
        let reference = details.reference
        loadPullRequestGuide(for: reference)
        if case .running(let head)? = pullRequestGuides[reference]?.run {
            guard head == details.headOID else { throw GitHubPullRequestFilesError.revisionChanged }
            return "running"
        }
        setPullRequestGuideRun(.running(headOID: details.headOID), for: reference)
        agentGuideRuns[reference] = Task { [weak self] in
            guard let self else { return }
            defer { self.agentGuideRuns[reference] = nil }
            await self.finishPullRequestGuide(reader: reader, details: details, config: config, instructions: instructions)
        }
        return "started"
    }

    private func setPullRequestGuideRun(_ run: PullRequestGuideState.Run, for reference: GitHubPullRequestReference) {
        guard var state = pullRequestGuides[reference] else { return }
        state.run = run
        state.runUpdatedAt = now()
        pullRequestGuides[reference] = state
    }

    private func finishPullRequestGuide(reader: GitHubReader, details: GitHubPullRequestDetails, config: ModelSettings,
                                        instructions: String) async {
        let reference = details.reference
        do {
            try Task.checkCancellation()
            guard let store else { throw PullRequestGuideError.noWorkspace }
            let (input, revision) = try await PullRequestGuideInput.load(reader: reader, details: details)
            let reply = try await generatePullRequestGuide(input, config: config, instructions: instructions)
            let guide = try input.guide(from: reply, model: config, date: now())
            guard try await reader.fileRevision(for: reference) == revision else {
                throw GitHubPullRequestFilesError.revisionChanged
            }
            try Task.checkCancellation()
            try store.savePullRequestGuide(guide)
            pullRequestGuides[reference] = PullRequestGuideState(guide: guide)
        } catch is CancellationError {
            setPullRequestGuideRun(.idle, for: reference)
        } catch {
            setPullRequestGuideRun(.failed(error, headOID: details.headOID), for: reference)
        }
    }

    private func generatePullRequestGuide(_ input: PullRequestGuideInput, config: ModelSettings,
                                          instructions: String) async throws -> String {
        guard let store else { throw PullRequestGuideError.noWorkspace }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tncode-review-guide-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let worker = config.provider.isAgent ? try makeAgentProcess("agent-worker.mjs", folder.path, nil)
            : try makeProcess(store.config, folder.path, nil)
        defer { worker.close() }
        let (events, responses) = AsyncStream<PiEvent>.makeStream()
        defer { responses.finish() }
        worker.onEvent = { responses.yield($0) }
        worker.onClose = { responses.finish() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let context = String(decoding: try encoder.encode(input), as: UTF8.self)
        try worker.send(GeneratePullRequestGuide(
            config: config, context: context,
            instructions: PullRequestGuideInput.bounded(instructions, bytes: 4_096),
            runtime: agentRuntime(for: config.provider)
        ))
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case let .credential(id, read):
                try replyToCredential(id, read: read, account: config.account, worker: worker)
            case let .reviewGuide(reply):
                return reply
            case let .fatal(message):
                throw WorkspaceError(message)
            default:
                break
            }
        }
        try Task.checkCancellation()
        throw PullRequestGuideError.workerExited
    }

    private func cancelThreadTitleRequests() {
        for request in threadTitleRequests.values { request.task.cancel() }
        threadTitleRequests.removeAll()
    }

    private func cancelInvalidThreadTitleRequests() {
        for (key, request) in threadTitleRequests where !isCurrentThreadTitleRequest(request, for: key) {
            threadTitleRequests.removeValue(forKey: key)?.task.cancel()
        }
    }

    private func isCurrentThreadTitleRequest(_ request: ThreadTitleRequest, for key: ThreadKey) -> Bool {
        guard let state = pullRequestThread(key), state.thread.automaticTitleHistory != nil,
              state.thread.title == request.originalTitle else { return false }
        return threadTitleModel(for: state.thread, project: state.project) == request.model
            && workspace.preferences(for: request.model.provider).agentRuntime == request.runtimePreferences
    }

    private func threadTitleModel(for thread: Conversation, project: Project) -> ModelSettings? {
        let settings = threadTitleSettings
        guard settings.enabled else { return nil }
        var model = settings.model ?? modelSettings(for: thread, in: project)
        if settings.model == nil {
            model.thinkingLevel = nil
            model.options = nil
        }
        guard model.provider != .copilot, workspace.preferences(for: model.provider).isEnabled else { return nil }
        return try? model.validated()
    }

    private func recordThreadTitleMessages(in history: [ChatMessage], for key: ThreadKey?, panelSubmissionID: UUID? = nil) {
        guard let key, let state = pullRequestThread(key) else { return }
        var thread = state.thread
        let update = thread.trackTitleMessages(in: history, settings: threadTitleSettings, panelSubmissionID: panelSubmissionID)
        if case .unchanged = update { return }
        guard (try? savePullRequestThread(key) { $0.titleHistory = thread.titleHistory }) != nil else { return }
        requestThreadTitle(update, for: key)
    }

    private func requestThreadTitle(_ update: Conversation.TitleUpdate, for key: ThreadKey) {
        guard case let .generate(context) = update, let state = pullRequestThread(key),
              let model = threadTitleModel(for: state.thread, project: state.project) else { return }
        threadTitleRequests.removeValue(forKey: key)?.task.cancel()
        let id = UUID()
        let runtime = agentRuntime(for: model.provider)
        let runtimePreferences = workspace.preferences(for: model.provider).agentRuntime
        let task = Task { [weak self] in
            let title = try? await self?.generateThreadTitle(context, model: model, runtime: runtime)
            guard let self, let request = self.threadTitleRequests[key], request.id == id else { return }
            self.threadTitleRequests[key] = nil
            guard !Task.isCancelled, let title, !title.isEmpty,
                  self.isCurrentThreadTitleRequest(request, for: key) else { return }
            try? self.savePullRequestThread(key) { $0.title = title }
        }
        threadTitleRequests[key] = .init(id: id, originalTitle: state.thread.title, model: model,
                                         runtimePreferences: runtimePreferences, task: task)
    }

    private func generateThreadTitle(_ context: [String], model: ModelSettings, runtime: AgentRuntime?) async throws -> String? {
        try Task.checkCancellation()
        guard let store, !context.isEmpty else { return nil }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tncode-thread-title-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = model.provider.isAgent ? try makeAgentProcess("agent-worker.mjs", directory.path, nil)
            : try makeProcess(store.config, directory.path, nil)
        defer { worker.close() }
        let (events, replies) = AsyncStream<PiEvent>.makeStream()
        defer { replies.finish() }
        worker.onEvent = { replies.yield($0) }
        worker.onClose = { replies.finish() }
        try worker.send(GenerateThreadTitle(config: model, messages: context, runtime: runtime))
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case let .credential(id, read):
                try replyToCredential(id, read: read, account: model.account, worker: worker)
            case let .threadTitle(title):
                return title
            case .fatal:
                return nil
            default:
                break
            }
        }
        return nil
    }

    func generateCommitMessage(_ context: GitWorkspace.CommitContext, writing: CommitWritingSettings,
                               inheritedModel: ModelSettings) async throws -> String {
        guard let store else { throw WorkspaceError("Open a workspace before generating a commit message.") }
        // The thread's model writes without the thread's effort; commit messages have their own default.
        var inherited = inheritedModel
        inherited.thinkingLevel = nil
        inherited.options = nil
        let config = try (writing.writerModel.map(selectableModel) ?? inherited).validated()
        try Task.checkCancellation()
        // Codex and Claude write it with their own CLI, as T3 Code's text generators do; T3 Code has none for Copilot.
        if config.provider == .copilot {
            throw WorkspaceError("GitHub Copilot can’t write commit messages. Choose another model under Settings › Source control & issues.")
        }
        let worker = config.provider.isAgent ? try makeAgentProcess("agent-worker.mjs", context.checkout.root, nil)
            : try makeProcess(store.config, context.checkout.root, nil)
        defer { worker.close() }
        let (events, input) = AsyncStream<PiEvent>.makeStream()
        defer { input.finish() }
        worker.onEvent = { input.yield($0) }
        worker.onClose = { input.finish() }
        try worker.send(GenerateCommitMessage(config: config, patch: context.patch, style: writing.style,
                                              instructions: writing.style == .custom ? writing.customInstructions : nil,
                                              relatedSubjects: context.relatedSubjects,
                                              runtime: agentRuntime(for: config.provider)))
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case let .credential(id, read):
                try replyToCredential(id, read: read, account: config.account, worker: worker)
            case let .commitMessage(message):
                return message
            case let .fatal(message):
                throw WorkspaceError(message)
            default:
                break
            }
        }
        try Task.checkCancellation()
        throw WorkspaceError("The Pi helper exited while generating the commit message. Try again or enter a message.")
    }

    /// Thread details' Git actions: a pull request's title and body from the branch's commits and diff, written by
    /// the commit writing model as T3 Code's `generatePrContent` does.
    func generatePullRequestContent(base: String, head: String, range: GitRangeContext, directory: String,
                                    writing: CommitWritingSettings, inheritedModel: ModelSettings)
        async throws -> (title: String, body: String) {
        guard let store else { throw WorkspaceError("Open a workspace before generating a commit message.") }
        var inherited = inheritedModel
        inherited.thinkingLevel = nil
        inherited.options = nil
        let config = try (writing.writerModel.map(selectableModel) ?? inherited).validated()
        try Task.checkCancellation()
        if config.provider == .copilot {
            throw WorkspaceError("GitHub Copilot can’t write pull request descriptions. Choose another model under Settings › Source control & issues.")
        }
        let worker = config.provider.isAgent ? try makeAgentProcess("agent-worker.mjs", directory, nil)
            : try makeProcess(store.config, directory, nil)
        defer { worker.close() }
        let (events, input) = AsyncStream<PiEvent>.makeStream()
        defer { input.finish() }
        worker.onEvent = { input.yield($0) }
        worker.onClose = { input.finish() }
        try worker.send(GeneratePullRequestContent(config: config, baseBranch: base, headBranch: head,
                                                   commitSummary: range.commitSummary, diffSummary: range.diffSummary,
                                                   diffPatch: range.diffPatch,
                                                   runtime: agentRuntime(for: config.provider)))
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case let .credential(id, read):
                try replyToCredential(id, read: read, account: config.account, worker: worker)
            case let .pullRequestContent(title, body):
                return (title, body)
            case let .fatal(message):
                throw WorkspaceError(message)
            default:
                break
            }
        }
        try Task.checkCancellation()
        throw WorkspaceError("The helper exited while writing the pull request description. Try again.")
    }

    /// T3 Code's `pr.state === "open"` for the Git actions: the open thread links or found an open pull request
    /// whose head is `branch`.
    func hasOpenPullRequest(branch: String) -> Bool {
        guard let scope = gitHubScope else { return false }
        let tracked = Set(branchLinks(in: scope).map(\.reference))
        return selectedPullRequestLinks(in: scope).contains { link in
            let snapshot = pullRequestStatus(for: link).snapshot
            if let state = snapshot?.state, state != .open && state != .draft { return false }
            return tracked.contains(link.reference) || snapshot?.headBranch == branch
        }
    }

    /// Links a pull request the Git actions opened, or found already open, to its thread, as `pull_request_create`
    /// does.
    func linkGitActionsPullRequest(_ details: GitHubPullRequestDetails, created: Bool, projectID: UUID, threadID: UUID) throws {
        try savePullRequestThread(.init(projectID: projectID, threadID: threadID), watchNewLinks: true) {
            $0.setPullRequestLink(details, source: created ? .created : .branch, at: now())
        }
    }

    private func runGitMutation<T>(_ operation: () async throws -> T) async throws -> T {
        gitMutationInProgress = true
        defer {
            gitMutationInProgress = false
            repositoryRevision += 1
        }
        return try await operation()
    }

    func send() {
        guard rewindRequest == nil else { return }
        if let question = sideChatCommand, canSend, let parentID = conversation?.id {
            startSideChat(in: parentID, question: question)
            return
        }
        if armFreshSessionFromDraft() { return }
        guard canSend, conversation != nil else { return }
        if isReopeningForSettings {
            sendsAfterReopening = true
            return
        }
        guard let process, let conversation else { return }
        // T3 Code refuses a fresh session while a merge-back waits for this thread's next turn.
        if freshSessionArmed, conversation.contextTransfers?.contains(where: { $0.status == .pending }) == true {
            error = String(localized: "Send a message without /clear to apply the merged context first.")
            return
        }
        let text = promptText
        let attachments = conversation.composerAttachments
        let submissionID = attachments == nil ? nil : UUID()
        do {
            guard try canUsePrompt(text, attachments: attachments, fromComposer: true) else { return }
            if connectedPermissionChanged {
                sendsAfterReopening = true
                connect(keepingThread: true, reopeningForSettings: true)
                return
            }
            if conversation.workingLocation.needsWorktree {
                let launch = WorktreeLaunch(prompt: text, originalDraft: draft)
                try saveThread(conversation.id) {
                    $0.composerText = nil
                    $0.worktreeLaunch = launch
                }
                try startWorktreeLaunch(launch, in: conversation)
                composerDidSubmit.send(conversation.id)
                return
            }
            if compactsBeforeSending(text, at: now()) {
                try compactBeforeSending(text, attachments: attachments, in: conversation, using: process)
                composerDidSubmit.send(conversation.id)
                return
            }
            let submission = Conversation.ComposerSubmission(
                previousUserMessageID: messages.last { $0.role == .user }?.id, id: submissionID
            )
            try preparePrompt(in: conversation) { $0.composerSubmission = submission }
            fileMentionDrag = nil
        } catch {
            self.error = error.localizedDescription
            return
        }
        do {
            try beginTurn(text, using: process, submissionID: submissionID, attachments: attachments)
            composerDidSubmit.send(conversation.id)
        } catch {
            self.error = String(localized: "Pi is unavailable. Reconnect to send your message.")
            shutdown()
        }
    }

    func queueDraft(steering: Bool = false) {
        guard rewindRequest == nil else { return }
        if armFreshSessionFromDraft() { return }
        guard canQueueDraft, !steering || canSteer else { return }
        do {
            let text = promptText
            let attachments = conversation?.composerAttachments
            guard try canUsePrompt(text, attachments: attachments, fromComposer: true) else { return }
            let item = QueuedMessage(text: text, attachments: attachments)
            guard let id = conversation?.id else { return }
            try saveThread(id) { thread in
                thread.queuedMessages = (thread.queuedMessages ?? []) + [item]
                thread.composerText = nil
                thread.composerAttachments = nil
            }
            fileMentionDrag = nil
            error = nil
            if steering { sendQueuedMessageNow(item.id) }
            composerDidSubmit.send(id)
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Sends a thread how a command run from its chat ended (ChatCommand.report), as its next message: at once when
    /// the thread is idle, else after its turn, through its queue. Behind messages already waiting in a paused queue
    /// it waits with them. A thread that is not open gets it in the background, as its queue is sent wherever the
    /// user is.
    func sendTerminalReport(_ text: String, to threadID: UUID) {
        let item = QueuedMessage(text: text, isTerminalReport: true)
        if conversation?.id == threadID {
            guard canUseQueue else { return }
            let first = queuedMessages.isEmpty
            do {
                try saveThread(threadID) { $0.queuedMessages = ($0.queuedMessages ?? []) + [item] }
                if first, canStartQueuedMessage { startQueuedMessage(item) } else { drainQueue() }
            } catch {
                self.error = error.localizedDescription
            }
            return
        }
        guard let project = workspace.projects.first(where: { project in
            project.detached != true && project.conversations.contains { $0.id == threadID }
        }) else { return }
        let key = ThreadKey(projectID: project.id, threadID: threadID)
        guard let state = pullRequestThread(key) else { return }
        let first = (state.thread.queuedMessages ?? []).isEmpty
        do {
            try savePullRequestThread(key) { $0.queuedMessages = ($0.queuedMessages ?? []) + [item] }
            drainBackgroundQueue(key, history: [], delivery: QueueDelivery(paused: !first))
        } catch {
            parkedErrors[threadID] = error.localizedDescription
        }
    }

    func editQueuedMessage(_ id: UUID) {
        guard canStartEditingQueuedMessage, let item = queuedMessages.first(where: { $0.id == id }) else { return }
        queueEdit = QueueEdit(id: id, text: item.text, attachments: item.attachments)
    }

    func updateQueuedMessage() {
        guard canUpdateQueuedMessage, let edit = queueEdit else { return }
        do {
            let text = promptText
            guard try canUsePrompt(text, attachments: edit.attachments, fromComposer: true, requiresKey: false) else { return }
            try saveQueue { queue in
                guard let index = queue.firstIndex(where: { $0.id == edit.id }) else { return }
                queue[index].text = text
                queue[index].attachments = edit.attachments
            }
            cancelQueuedMessageEdit()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func cancelQueuedMessageEdit() {
        guard queueEdit != nil else { return }
        queueEdit = nil
        drainQueue()
    }

    func removeQueuedMessage(_ id: UUID) {
        guard canEditQueue, queueEdit?.id != id, queuedMessages.contains(where: { $0.id == id }) else { return }
        try? saveQueue { $0.removeAll { $0.id == id } }
    }

    func moveQueuedMessageToFront(_ id: UUID) {
        guard canEditQueue, queueEdit?.id != id, queuedMessages.first?.id != id,
              let item = queuedMessages.first(where: { $0.id == id }) else { return }
        do {
            try saveQueue { queue in
                queue.removeAll { $0.id == id }
                queue.insert(item, at: 0)
            }
            drainQueue()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func resumeQueuedMessages() {
        guard queueDelivery.paused, canStartQueuedMessage, let item = queuedMessages.first,
              queueEdit?.id != item.id else { return }
        startQueuedMessage(item)
    }

    func sendQueuedMessageNow(_ id: UUID) {
        guard canUseQueue, queueEdit?.id != id, let item = queuedMessages.first(where: { $0.id == id }) else { return }
        if canStartQueuedMessage {
            startQueuedMessage(item)
            return
        }
        guard let process, let activeTurnID, canSteer || canSkipCompaction else { return }
        guard validateQueuedPrompt(item) else { return }
        do {
            let skipping = canSkipCompaction
            try process.send(SendQueuedInput(type: skipping ? .skipCompaction : .steer, turnID: activeTurnID,
                                             queuedID: item.id, text: skipping ? nil : item.text,
                                             attachments: skipping ? nil : item.attachments))
            queueDelivery.inFlight.insert(item.id)
            if skipping { queueDelivery.mode = .waiting }
        } catch {
            connectionFailed(String(localized: "Pi disconnected while sending a queued message. Reconnect to try again."))
        }
    }

    private func saveQueue(_ edit: (inout [QueuedMessage]) -> Void) throws {
        guard let id = conversation?.id else { throw WorkspaceError("Select a thread first.") }
        try saveThread(id) {
            var queue = $0.queuedMessages ?? []
            edit(&queue)
            $0.queuedMessages = queue.isEmpty ? nil : queue
        }
    }

    private func reconcileQueue(_ history: [ChatMessage]) {
        let recorded = Set(history.compactMap(\.queuedID))
        guard conversation?.queuedMessages?.contains(where: { recorded.contains($0.id) }) == true else { return }
        do {
            try saveQueue { $0.removeAll { recorded.contains($0.id) } }
        } catch {
            queueDelivery.paused = true
        }
    }

    private func startQueuedMessage(_ item: QueuedMessage) {
        guard canStartQueuedMessage, let process, let conversation else { return }
        if connectedPermissionChanged {
            queueDelivery.paused = false
            queueDelivery.skipAfterTurn = item.id
            connect(keepingThread: true, reopeningForSettings: true)
            return
        }
        queueDelivery.paused = true
        guard validateQueuedPrompt(item) else { return }
        do {
            try preparePrompt(in: conversation)
        } catch {
            self.error = error.localizedDescription
            return
        }
        do {
            try beginTurn(item.text, using: process, queuedID: item.id, skippingCompaction: item.skipCompaction == true,
                          attachments: item.attachments)
            queueDelivery.inFlight.insert(item.id)
            queueDelivery.paused = false
        } catch {
            connectionFailed(String(localized: "Could not send the queued message. Reconnect to try again."))
        }
    }

    private func validateQueuedPrompt(_ item: QueuedMessage) -> Bool {
        do {
            return try canUsePrompt(item.text, attachments: item.attachments)
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func drainQueue() {
        guard canStartQueuedMessage, !queueDelivery.paused else { return }
        let queue = queuedMessages
        let selected = queue.first { $0.id == queueDelivery.skipAfterTurn } ?? queue.first
        guard let selected, queueEdit?.id != selected.id else { return }
        queueDelivery.skipAfterTurn = nil
        startQueuedMessage(selected)
    }

    /// How a turn started in the background treats the thread's queue when it ends: a queue already waiting stays
    /// paused, and messages the user queues after opening the thread go out after it, as in `beginTurn`.
    private func backgroundQueueDelivery(_ key: ThreadKey) -> QueueDelivery {
        QueueDelivery(paused: !(pullRequestThread(key)?.thread.queuedMessages ?? []).isEmpty)
    }

    /// Drops the queued messages a background turn recorded, as `reconcileQueue` does for the open thread, so the
    /// thread does not read as having work waiting.
    private func reconcileBackgroundQueue(_ recorded: Set<UUID>, thread key: ThreadKey) {
        guard pullRequestThread(key)?.thread.queuedMessages?.contains(where: { recorded.contains($0.id) }) == true else { return }
        try? savePullRequestThread(key) { thread in
            let queue = (thread.queuedMessages ?? []).filter { !recorded.contains($0.id) }
            thread.queuedMessages = queue.isEmpty ? nil : queue
        }
    }

    /// After a turn that ended in the background, sends the thread's next queued message there, as `drainQueue` does
    /// once the open thread's turn ends: T3 Code sends a thread's queue wherever the user is, so a message queued
    /// behind a compaction or a long turn does not wait for the thread to be opened. A paused queue waits.
    private func drainBackgroundQueue(_ key: ThreadKey, history: [ChatMessage], delivery: QueueDelivery) {
        guard !delivery.paused, openThreadKey != key, connectedThread != key, parkedTurns[key.threadID] == nil,
              let store, let state = pullRequestThread(key), state.thread.composerSubmission == nil else { return }
        let recorded = Set(history.compactMap(\.queuedID))
        let queue = (state.thread.queuedMessages ?? []).filter { !recorded.contains($0.id) }
        guard let item = queue.first(where: { $0.id == delivery.skipAfterTurn }) ?? queue.first else { return }
        do {
            if let reason = attachmentSendError(for: item.attachments ?? [], supportsImages: true) {
                throw WorkspaceError(reason)
            }
            try checkBackgroundPrompt(item.text, on: modelSettings(for: state.thread, in: state.project).validated())
            let command = try openCommand(project: state.project, thread: state.thread, store: store)
            queueBackgroundStarts[key.threadID] = item.id
            try startBackgroundTurn(key, command: command, store: store,
                                    queueDelivery: QueueDelivery(paused: false, skipAfterTurn: item.id))
        } catch {
            // The message waits in the paused queue, and the thread shows why once opened.
            queueBackgroundStarts[key.threadID] = nil
            parkedErrors[key.threadID] = error.localizedDescription
            syncThreadPanel(key.threadID)
        }
    }

    /// Sends the queued message a background worker opened for, as `startQueuedMessage` does in the open thread. If
    /// the thread changed meanwhile, the message waits in the queue for the thread to be opened.
    private func deliverParkedQueuedMessage(_ turn: ParkedTurn, queuedID: UUID, history: [ChatMessage],
                                            supportsImages: Bool) {
        let id = turn.thread.threadID
        guard turn.phase == .connecting else { return }
        guard let state = pullRequestThread(turn.thread), state.thread.composerSubmission == nil,
              let item = state.thread.queuedMessages?.first(where: { $0.id == queuedID }),
              !history.contains(where: { $0.queuedID == queuedID }),
              (try? modelSettings(for: state.thread, in: state.project).validated()) == turn.model else {
            endParkedTurn(id, error: nil)
            return
        }
        do {
            if let reason = attachmentSendError(for: item.attachments ?? [], supportsImages: supportsImages) {
                throw WorkspaceError(reason)
            }
            if state.thread.historyModel != turn.model {
                try savePullRequestThread(turn.thread) { $0.historyModel = turn.model }
            }
            // A /clear armed before the message was queued goes with it, as in `beginTurn`.
            let fresh = freshSessionThreads.contains(id)
            let mentioned = threadContexts(in: item.text)
            try sendPrompt(SendPrompt(turnID: turn.turnID, text: item.text, queuedID: item.id,
                                      skipCompaction: item.skipCompaction == true ? true : nil,
                                      attachments: item.attachments, freshContext: fresh ? true : nil,
                                      threadContexts: mentioned.isEmpty ? nil : mentioned),
                           to: turn.worker, in: turn.thread)
            if fresh { freshSessionThreads.remove(id) }
            turn.phase = .running
            turn.messages = history
            turn.supportsImages = supportsImages
            turn.queueDelivery.inFlight.insert(item.id)
            turn.queueDelivery.skipAfterTurn = nil
            turnStartTimes[id] = now()
            backgroundTurns[id] = turn.status
        } catch {
            parkedErrors[id] = error.localizedDescription
            endParkedTurn(id, error: nil)
        }
    }

    func retryWorktree(threadID: UUID, launchID: UUID?) {
        guard canRetryWorktree, let conversation, conversation.id == threadID,
              let launch = conversation.worktreeLaunch, launch.id == launchID else { return }
        if launch.interruption != nil {
            finishWorktreeInterruption()
            return
        }
        do {
            guard try canUsePrompt(launch.prompt, attachments: conversation.composerAttachments) else { return }
            try startWorktreeLaunch(launch, in: conversation)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func canUsePrompt(_ text: String, attachments: [ComposerAttachment]? = nil,
                              fromComposer: Bool = false, requiresKey: Bool = true) throws -> Bool {
        if let reason = attachmentSendError(for: attachments ?? []) { throw WorkspaceError(reason) }
        let settings = try effectiveModel.validated()
        // Codex, Claude and GitHub Copilot sign in with their own CLI.
        if settings.provider.isAgent {
            guard let reason = agentUnavailableReason(settings.provider) else { return true }
            error = reason
            return false
        }
        guard let key = try credentialSecret(settings.account) else {
            if !requiresKey { return true }
            if settings.provider.piProviderID != nil {
                if hasCredential(for: settings) { return true }
                error = settings.provider.missingCredentialMessage
                openSettings(.model, anchor: .accountSignIn)
            } else {
                openSettings(.model, anchor: .apiKey)
            }
            return false
        }
        guard key.isEmpty || !text.contains(key) else {
            if fromComposer { draft = "" }
            error = String(localized: "Enter your API key in Settings › Providers.")
            return false
        }
        if !key.isEmpty, (attachments ?? []).contains(where: {
            $0.name.contains(key) || ($0.payload.map { !$0.isImage && String(decoding: $0.data, as: UTF8.self).contains(key) } ?? false)
        }) {
            throw WorkspaceError("Remove the attachment that contains your API key.")
        }
        return true
    }

    private func startWorktreeLaunch(_ launch: WorktreeLaunch, in thread: Conversation) throws {
        guard let store, let project else { return }
        // Older launches without an ID may already have created a checkout under the default root.
        let worktreesDirectory = launch.id == nil ? nil : workspace.worktreesDirectory
        let stage: WorktreeLaunch.Stage = thread.workingLocation.needsWorktree ? .createCheckout : .openThread
        if launch.stage != stage || launch.failure != nil || (launch.checkout == nil && launch.targetPath != nil) {
            try saveThread(thread.id) {
                $0.worktreeLaunch?.stage = stage
                $0.worktreeLaunch?.failure = nil
                $0.worktreeLaunch?.targetPath = launch.checkout?.path
            }
        }
        shutdown()
        preparingWorktree = true
        error = nil
        worktreeTask = Task {
            var failure: Error?
            do {
                try Task.checkCancellation()
                var location = thread.workingLocation
                if case let .newWorktree(branch, "") = location {
                    location = try await defaultWorktreeLocation(branch: branch, in: project)
                    try Task.checkCancellation()
                    try saveThread(thread.id) { thread in
                        thread.location = location
                        if !location.needsWorktree { thread.worktreeStartsFromRemote = nil }
                    }
                }
                if case let .newWorktree(branch, base) = location {
                    let git = GitWorkspace(path: project.path)
                    let path = try await runGitMutation {
                        let checkout: GitWorkspace.PendingCheckout
                        if let pinned = launch.checkout {
                            checkout = pinned
                        } else {
                            let target = try store.worktree(project: project.id, conversation: thread.id,
                                                            directory: worktreesDirectory)
                            try saveThread(thread.id) { $0.worktreeLaunch?.targetPath = target.path }
                            checkout = try await git.pinWorktree(at: target.path, branch: branch, base: base,
                                                                owner: launch.id ?? thread.id, legacy: launch.id == nil,
                                                                startFromRemote: thread.worktreeStartsFromRemote == true)
                            try Task.checkCancellation()
                            try saveThread(thread.id) { $0.worktreeLaunch?.checkout = checkout }
                        }
                        return try await git.createWorktreeRecordingBase(checkout, legacy: launch.id == nil)
                    }
                    location = .worktree(path: path, base: base)
                }
                try Task.checkCancellation()
                try saveThread(thread.id) {
                    $0.location = location
                    $0.worktreeLaunch?.stage = .openThread
                    $0.worktreeLaunch?.failure = nil
                }
            } catch {
                failure = error
            }
            guard worktreeTask != nil else { return }
            worktreeTask = nil
            if conversation?.worktreeLaunch?.interruption != nil {
                finishWorktreeInterruption()
            } else if let failure {
                failWorktreeLaunch(at: stage, message: failure.localizedDescription)
            } else {
                connect()
            }
        }
    }

    func interruptWorktree(_ interruption: WorktreeLaunch.Interruption, threadID: UUID, launchID: UUID?) {
        guard canInterruptWorktree, let conversation, conversation.id == threadID,
              conversation.worktreeLaunch?.id == launchID,
              interruption == .cancel || canWorkLocally else { return }
        do {
            try saveThread(conversation.id) {
                $0.worktreeLaunch?.interruption = interruption
                $0.worktreeLaunch?.failure = nil
            }
        } catch { return }
        shutdown()
        if let worktreeTask {
            worktreeTask.cancel()
        } else {
            finishWorktreeInterruption()
        }
    }

    private func finishWorktreeInterruption() {
        guard worktreeTask == nil, let project, let conversation,
              let launch = conversation.worktreeLaunch, let interruption = launch.interruption else { return }
        preparingWorktree = true
        error = nil
        worktreeTask = Task {
            do {
                if let checkout = launch.checkout {
                    try await runGitMutation {
                        try await GitWorkspace(path: project.path)
                            .discardPendingCheckout(checkout, attached: !conversation.workingLocation.needsWorktree)
                    }
                }
                try Task.checkCancellation()
                let localLaunchID = UUID()
                try saveThread(conversation.id) { thread in
                    if interruption == .workLocally {
                        thread.location = .project
                        thread.worktreeStartsFromRemote = nil
                        thread.worktreeLaunch?.id = localLaunchID
                        thread.worktreeLaunch?.stage = .openThread
                        thread.worktreeLaunch?.targetPath = nil
                        thread.worktreeLaunch?.checkout = nil
                        thread.worktreeLaunch?.interruption = nil
                        thread.worktreeLaunch?.failure = nil
                    } else {
                        if let checkout = launch.checkout,
                           case let .worktree(path, base) = thread.workingLocation, path == checkout.path {
                            thread.location = .newWorktree(branch: checkout.branch, base: base ?? checkout.head)
                        }
                        thread.composerText = thread.composerText ?? launch.originalDraft ?? launch.prompt
                        thread.worktreeLaunch = nil
                    }
                }
                worktreeTask = nil
                preparingWorktree = false
                if interruption == .workLocally {
                    retryWorktree(threadID: conversation.id, launchID: localLaunchID)
                } else {
                    connect()
                }
            } catch {
                guard worktreeTask != nil else { return }
                worktreeTask = nil
                failWorktreeLaunch(at: launch.stage, message: error.localizedDescription)
            }
        }
    }

    private func failWorktreeLaunch(at stage: WorktreeLaunch.Stage, message: String) {
        defer { preparingWorktree = false }
        guard let conversation, conversation.worktreeLaunch != nil else { return }
        do {
            try saveThread(conversation.id) {
                $0.worktreeLaunch?.stage = stage
                $0.worktreeLaunch?.failure = message
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func beginTurn(_ text: String, using process: any PiConnection, queuedID: UUID? = nil,
                           skippingCompaction: Bool = false, submissionID: UUID? = nil,
                           attachments: [ComposerAttachment]? = nil, watchWake: Bool = false, turnID: UUID = UUID(),
                           freshContext: Bool = false, automationTaskID: UUID? = nil,
                           idleCompaction: IdleCompactionReason? = nil) throws {
        let thread = connectedThread?.threadID ?? conversation?.id
        // Read once: a /clear armed while this message is on its way belongs to the next one. An idle compaction
        // leaves it for the message after.
        let armed = !watchWake && idleCompaction == nil && (thread.map { freshSessionThreads.contains($0) } ?? false)
        let mentioned = threadContexts(in: text)
        try sendPrompt(SendPrompt(turnID: turnID, text: text, queuedID: queuedID,
                                  skipCompaction: skippingCompaction ? true : nil, submissionID: submissionID,
                                  attachments: attachments, freshContext: armed || freshContext ? true : nil,
                                  threadContexts: mentioned.isEmpty ? nil : mentioned,
                                  automationTaskID: automationTaskID, idleCompaction: idleCompaction),
                       to: process, in: connectedThread ?? openThreadKey)
        if armed, let thread { freshSessionThreads.remove(thread) }
        if let thread {
            cancelIdleCompaction(thread)
            if idleCompaction != nil { silentCompactionThreads.insert(thread) } else { silentCompactionThreads.remove(thread) }
        }
        // A turn that starts with nothing queued, the user's or one the app sends such as a compaction, sends what is
        // queued during it once it ends. A queue left paused before it stays paused.
        if queuedMessages.isEmpty { queueDelivery.paused = false }
        activeTurnID = turnID
        if let thread = connectedThread?.threadID ?? conversation?.id { turnStartTimes[thread] = now() }
        setPartial("")
        stream.setActivity("")
        error = nil
        phase = .running
        if let thread = conversation, thread.snoozedUntil != nil {
            try? saveThread(thread.id) { $0.snoozedUntil = nil }
        }
    }

    private func preparePrompt(in thread: Conversation, update: ((inout Conversation) -> Void)? = nil) throws {
        guard let connectedModel, connectedModel == (try effectiveModel.validated()) else {
            throw WorkspaceError("Reconnect this thread to its selected model before sending.")
        }
        guard thread.historyModel != connectedModel || update != nil else { return }
        try saveThread(thread.id) {
            $0.historyModel = connectedModel
            update?(&$0)
        }
    }

    func cancel() {
        guard phase.canStop, let process, let activeTurnID else { return }
        cancelPullRequestCalls(for: connectedThread?.threadID)
        cancelAutomationCalls(for: connectedThread?.threadID)
        pendingToolApproval = nil
        pendingAgentQuestion = nil
        do {
            try process.send(CancelPrompt(turnID: activeTurnID))
            awaitStopAcknowledgement(turnID: activeTurnID, from: process)
        } catch {
            self.error = String(localized: "Pi disconnected while stopping the request.")
            if let thread = connectedThread {
                finishLocalDelegation(thread: thread, runID: activeTurnID, error: self.error, history: nil, cancelled: true)
            }
            shutdown()
        }
    }

    private func awaitStopAcknowledgement(turnID: UUID, from worker: any PiConnection) {
        queueDelivery.paused = true
        queueDelivery.skipAfterTurn = nil
        phase = .stopping
        stopTimeout?.cancel()
        let deadline = ContinuousClock.now + .seconds(10)
        stopTimeout = Task { [weak self, weak worker, threadID = conversation?.id] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            if let worker { self?.stopAcknowledgementExpired(turnID: turnID, threadID: threadID, from: worker) }
        }
    }

    func stopAcknowledgementExpired(turnID: UUID, threadID: UUID?, from worker: any PiConnection) {
        guard process === worker, conversation?.id == threadID, activeTurnID == turnID, phase == .stopping else { return }
        phase = .stopTimedOut
    }

    func respond(to requestID: String, with decision: ToolApprovalDecision) {
        guard phase == .running, let process, let approval = pendingToolApproval,
              approval.requestID == requestID, approval.turnID == activeTurnID,
              approval.threadID == conversation?.id else { return }
        pendingToolApproval = nil
        if decision == .decline { stream.setActivity("") }
        if let continuation = appToolApprovals.removeValue(forKey: requestID) {
            continuation.resume(returning: decision == .approve)
            return
        }
        do {
            try process.send(ToolApprovalResult(approval, decision: decision))
        } catch {
            shutdown()
            self.error = String(localized: "The Pi helper disconnected while sending the tool decision.")
        }
    }

    func respond(to scope: AgentQuestionScope, with decision: AgentQuestionReply.Decision) {
        guard phase == .running, let process, let pending = pendingAgentQuestion,
              pending.request.scope == scope, scope.turnID == activeTurnID,
              scope.threadID == conversation?.id, !pending.submitting else { return }
        if case .answer(let answers) = decision {
            let text = answers.compactMap { answer -> String? in
                if case .text(let text) = answer.value { return text }
                return nil
            }
            if !text.isEmpty {
                do {
                    if let key = try credentialSecret(effectiveModel.validated().account), !key.isEmpty,
                       text.contains(where: { $0.contains(key) }) {
                        pendingAgentQuestion?.error = String(localized: "Remove the API key from your answer.")
                        return
                    }
                } catch {
                    pendingAgentQuestion?.error = error.localizedDescription
                    return
                }
            }
        }
        pendingAgentQuestion?.error = nil
        pendingAgentQuestion?.submitting = true
        do {
            try process.send(AgentQuestionReply(scope: scope, decision: decision))
        } catch {
            connectionFailed(String(localized: "The Pi helper disconnected while sending the question response."))
        }
    }

    /// Saves a secret card: the values go to owner-only files and Pi gets only their paths.
    func saveSecret(_ values: [String], for scope: AgentQuestionScope) {
        guard phase == .running, let pending = pendingAgentQuestion, pending.request.scope == scope,
              pending.request.secret?.inputs.count == values.count, scope.turnID == activeTurnID,
              scope.threadID == conversation?.id, !pending.submitting else { return }
        guard let files = writeSecretFiles(values) else {
            pendingAgentQuestion?.error = String(localized: "Could not store the secret.")
            return
        }
        respond(to: scope, with: .save(files))
    }

    private func writeSecretFiles(_ values: [String]) -> [String]? {
        secretFiles.sweep(now: now())
        return try? secretFiles.write(values)
    }

    private var selectedProjectIndex: Int? {
        workspace.projects.firstIndex { $0.id == workspace.selectedProject }
    }

    private func resetConnection(keepingThread: Bool = false, keepingRepository: Bool = false) {
        shutdown(keepingQueue: keepingThread)
        if !keepingThread { messages = [] }
        setPartial("")
        stream.setActivity("")
        // Reopening on new settings leaves the checkout alone, so Git and GitHub views keep their contents.
        if !keepingRepository { repositoryRevision += 1 }
    }

    private func setPartial(_ text: String) {
        stream.setPartial(text)
        if isStreamingReply == text.isEmpty { isStreamingReply = !text.isEmpty }
    }

    func connect() {
        connect(keepingThread: false)
    }

    private var connectedPermissionChanged: Bool {
        guard let project, let conversation, let connectedModel else { return false }
        return connectedPermission != resolvedPermission(in: project, thread: conversation, provider: connectedModel.provider)
    }

    private var canRefreshIdlePermission: Bool {
        connectedPermissionChanged && connectedThread.map { !hasBackgroundWork($0.threadID) } == true
    }

    @discardableResult
    private func reopenForPermissionChange(beforeTurn: Bool = false) -> Bool {
        guard phase == .ready, beforeTurn ? connectedPermissionChanged : canRefreshIdlePermission else { return false }
        connect(keepingThread: true, reopeningForSettings: true)
        return true
    }

    /// The open thread has an agent process running for it (T3 Code's live provider session).
    var hasLiveAgentSession: Bool {
        process != nil && connectedThread != nil && connectedThread == openThreadKey && phase != .closed
    }

    /// T3 Code offers Disconnect agent session whenever the thread has a live session, a running turn included, and
    /// holds it only while a disconnect is under way (here also while the new process opens). tncode also waits for
    /// what uses the open process itself: a fork, a thread link, and a new worktree handing over its first message.
    var canDisconnectAgentSession: Bool {
        hasLiveAgentSession && phase != .connecting && agentSessionDisconnect == nil && !hasPendingHistoryChange &&
            pendingThreadLink == nil && !preparingWorktree && worktreeTask == nil
    }

    /// A disconnect waits for the open thread's turn to end.
    var isDisconnectingAgentSession: Bool { agentSessionDisconnect != nil }

    /// T3 Code's failure for a turn whose agent session closed under it.
    static var disconnectedTurnFailure: String {
        String(localized: "The provider event stream closed unexpectedly. Retry the turn; if it keeps failing, check the provider and server logs.")
    }

    /// T3 Code's Disconnect agent session: ends the open thread's agent process and opens the thread again on its
    /// saved session, so the next message resumes the conversation in a new process. Nothing is deleted.
    ///
    /// A running turn ends first, as T3 Code ends it when the session goes: its reply so far stays. Codex shares one
    /// app-server between threads in T3 Code, so there the turn is interrupted, as Stop interrupts it, and the queue
    /// goes on in the new process; every other agent's session closes under the turn, so the turn fails and the queue
    /// is held.
    func disconnectAgentSession() {
        if let toast = disconnectFailureToast { toasts.close(toast) }
        disconnectFailureToast = nil
        guard canDisconnectAgentSession, let process else {
            disconnectFailureToast = toasts.add(.error, title: String(localized: "Could not disconnect agent session"))
            return
        }
        guard phase.isRunning, let turnID = activeTurnID else {
            connect(keepingThread: true, reopeningForSettings: true)
            return
        }
        // Stopped already, the turn keeps Stop's ending.
        let disconnect = AgentSessionDisconnect(turnID: turnID,
                                                interrupts: connectedModel?.provider.isCodex == true || phase != .running,
                                                queuePaused: queueDelivery.paused)
        agentSessionDisconnect = disconnect
        // Nothing more goes to the turn that is ending.
        queueDelivery.paused = true
        if phase == .stopTimedOut {
            forceAgentSessionDisconnect(disconnect)
            return
        }
        if phase == .running {
            cancelPullRequestCalls(for: connectedThread?.threadID)
            cancelAutomationCalls(for: connectedThread?.threadID)
            pendingToolApproval = nil
            pendingAgentQuestion = nil
            do {
                try process.send(CancelPrompt(turnID: turnID))
            } catch {
                forceAgentSessionDisconnect(disconnect)
                return
            }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        agentSessionDisconnectTimeout = Task { [weak self, weak process] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, let process, self.process === process,
                  self.agentSessionDisconnect?.turnID == turnID else { return }
            self.forceAgentSessionDisconnect(disconnect)
        }
    }

    private func endAgentSessionDisconnect() {
        agentSessionDisconnectTimeout?.cancel()
        agentSessionDisconnectTimeout = nil
        if agentSessionDisconnect != nil { agentSessionDisconnect = nil }
    }

    /// The process did not end its turn in time, or could not be told to: it closes with the turn still open, as T3
    /// Code closes a session under a turn, and the thread opens again on its saved session.
    private func forceAgentSessionDisconnect(_ disconnect: AgentSessionDisconnect) {
        endAgentSessionDisconnect()
        let failure = disconnect.interrupts ? nil : Self.disconnectedTurnFailure
        if let thread = connectedThread {
            delegationBackgroundStarts.remove(thread.threadID)
            finishLocalDelegation(thread: thread, runID: activeTurnID, error: failure, history: nil,
                                  cancelled: disconnect.interrupts)
            if let turnID = activeTurnID {
                finishAutomationTurn(thread, turnID: turnID, failure: failure, completed: false)
            }
            if !workspaceViewed { recordUnseenTurnEnd(thread, failed: failure != nil) }
        }
        if let failure { error = failure }
        queueDelivery.paused = failure != nil || disconnect.queuePaused
        connect(keepingThread: true, reopeningForSettings: true)
    }

    /// `reopeningForSettings` restarts Pi for a model, effort or permission change without a loading state.
    private func connect(keepingThread: Bool, reopeningForSettings reopening: Bool = false,
                         rewind: RewindOpening? = nil) {
        guard worktreeTask == nil, !hasPendingHistoryChange else { return }
        if !keepingThread {
            parkRunningTurn()
            lingerIdleAgent()
        }
        let sendsAfter = reopening && sendsAfterReopening
        resetConnection(keepingThread: keepingThread, keepingRepository: reopening || rewind != nil)
        rewindOpening = rewind
        guard let store, let project, let conversation, let directory = workingDirectory else { return }
        if !keepingThread {
            error = parkedErrors.removeValue(forKey: conversation.id)
            if workspaceViewed { markTurnEndSeen(conversation.id) }
            let key = ThreadKey(projectID: project.id, threadID: conversation.id)
            if let parked = parkedTurns[conversation.id], parked.thread == key {
                parkedTurns[conversation.id] = nil
                resume(parked)
                return
            }
            if let agent = takeLingeringAgent(key) {
                resume(agent)
                return
            }
        }
        // A provider's own subagent is driven by its parent's agent: it opens on its conversation, without an agent.
        if conversation.providerSubagent?.nativeID != nil {
            messages = providerSubagentTranscript(conversation.id, projectID: project.id)
            return
        }
        if conversation.workingLocation.needsWorktree,
           workspace.delegatedTasks?.contains(where: { $0.childThreadID == conversation.id }) == true { return }
        if conversation.worktreeLaunch?.interruption != nil {
            finishWorktreeInterruption()
            return
        }
        if let launch = conversation.worktreeLaunch, !preparingWorktree, !launch.awaitingHistory { return }
        var isDirectory: ObjCBool = false
        guard conversation.importedPiSessionID != nil ||
                (FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory) && isDirectory.boolValue) else {
            connectionFailed(String(localized: "The thread’s workspace folder is no longer available."))
            return
        }
        do {
            let command = try openCommand(project: project, thread: conversation, store: store)
            if command.config == nil {
                try WorkspaceHistory.checkThread(in: root, projectID: project.id, threadID: conversation.id)
            }
            let worker = try conversationWorker(store, command: command)
            attach(worker, command: command)
            if !keepingThread, let snapshot = TranscriptSnapshot.load(
                threadID: conversation.id, from: store.history(project: project.id, conversation: conversation.id)
            ) {
                messages = snapshot
                showsTranscriptSnapshot = true
            }
            reopeningForSettings = reopening
            sendsAfterReopening = sendsAfter
            try worker.send(command)
        } catch {
            connectionFailed(error.localizedDescription)
        }
    }

    private func openCommand(project: Project, thread: Conversation, store: WorkspaceStore) throws -> OpenConversation {
        try store.recoverRewind()
        let imported = thread.importedPiSessionID != nil
        let config = imported ? nil : try modelSettings(for: thread, in: project).validated()
        let permission = resolvedPermission(in: project, thread: thread, provider: config?.provider)
        let automationContext = thread.automationRun?.context
        if automationContext != nil, config?.supportsTools != true {
            throw WorkspaceError("Choose a model with tool support for GitHub tasks.")
        }
        let history = store.history(project: project.id, conversation: thread.id)
        // Threads from tncode's earlier Codex route keep their history only in Codex, under a mapping this version
        // does not read.
        if FileManager.default.fileExists(atPath: history.appendingPathComponent("codex-thread.json").path) {
            throw WorkspaceError("This conversation was made with tncode’s earlier Codex support and can’t be opened.")
        }
        return OpenConversation(cwd: thread.workingLocation.directory(in: project),
                                    sessionDir: history.path,
                                    threadID: thread.id.uuidString,
                                    config: config,
                                    toolPermission: permission,
                                    forkMessageID: thread.forkOrigin?.messageID,
                                    requireHistory: imported,
                                    readableThreads: imported ? nil : thread.delegatedPermission == nil && thread.automationRun?.context == nil
                                        ? readableThreads(excluding: thread.id) : [],
                                    pullRequestTools: !imported && !thread.archived && !thread.workingLocation.needsWorktree
                                        && thread.automationRun?.context == nil && config?.supportsTools == true,
                                    automationTools: !imported && !thread.archived && !project.isScratch &&
                                        thread.allowsAutomationTools && config?.supportsTools == true,
                                    automationContext: automationContext,
                                    delegationTools: !imported && !thread.archived && !thread.workingLocation.needsWorktree
                                        && thread.automationRun?.context == nil && config?.supportsTools == true,
                                    interactionMode: thread.delegatedInteractionMode,
                                    launchArgs: config?.provider.isAgent == true ? nil : try launchArguments(for: config),
                                    runtime: config.flatMap { agentRuntime(for: $0.provider) },
                                    contextWindows: config.flatMap { reportedContextWindows[$0.provider] })
    }

    /// How a thread's agent program starts: its instance's runtime, and Claude's Compact idle threads resolved against
    /// the default in Settings › Providers › Advanced, which answers Claude Code's resume prompt.
    /// OpenCode's Server password comes from the Keychain only when a Server URL names the server it opens.
    private func agentRuntime(for provider: Provider) -> AgentRuntime? {
        guard provider.isAgent else { return nil }
        var runtime = workspace.preferences(for: provider).agentRuntime
        if provider.isClaude { runtime.idleCompaction = workspace.idleCompactionMode(for: provider).rawValue }
        if runtime.serverUrl != nil {
            runtime.serverPassword = try? readCredential(AgentRuntime.serverPasswordAccount(provider))
        }
        return runtime
    }

    /// The Launch arguments of the instance a session runs on.
    private func launchArguments(for config: ModelSettings?) throws -> [String]? {
        guard let provider = config?.provider, let text = workspace.preferences(for: provider).launchArgs else { return nil }
        switch PiLaunchArguments.resolve(text) {
        case .success(let arguments): return arguments.isEmpty ? nil : arguments
        case .failure(let problem): throw WorkspaceError(problem.message)
        }
    }

    private func conversationWorker(_ store: WorkspaceStore, command: OpenConversation) throws -> any PiConnection {
        // Codex, Claude and GitHub Copilot run on their own program, as T3 Code runs them.
        // What the thread's agent runs carries the thread, for Thread details' Servers.
        let thread = UUID(uuidString: command.threadID)
        if command.config?.provider.isAgent == true {
            return try makeAgentProcess("agent-worker.mjs", command.cwd, thread)
        }
        return try makeProcess(store.config, command.config == nil ? store.root.path : command.cwd, thread)
    }

    private func attach(_ worker: any PiConnection, command: OpenConversation) {
        phase = .connecting
        bind(worker, config: command.config, permission: command.toolPermission)
    }

    private func bind(_ worker: any PiConnection, config: ModelSettings?, permission: ToolPermission,
                      source: ToolPermissionResolution.Source? = nil) {
        process = worker
        connectedModel = config
        connectedPermission = permission
        connectedPermissionSource = if let source { source }
        else if let project, let conversation {
            threadPermission(in: project, thread: conversation, provider: config?.provider).source
        } else { nil }
        connectedThread = openThreadKey
        worker.onEvent = { [weak self, weak worker] event in
            guard let self, let worker, self.process === worker else { return }
            self.receive(event, from: worker, account: config?.account)
        }
        worker.onClose = { [weak self, weak worker] in
            guard let self, let worker, self.process === worker else { return }
            let message = self.error ?? String(localized: "The agent disconnected. Reconnect to this conversation.")
            if self.sendsRewindPreparation {
                self.completeRewindPreparation(throwing: WorkspaceError(message))
            } else {
                self.connectionFailed(message)
            }
        }
    }

    private var openThreadKey: ThreadKey? {
        guard let project, let conversation else { return nil }
        return ThreadKey(projectID: project.id, threadID: conversation.id)
    }

    /// Keeps the history a worker reported for `thread`, shown the next time the thread opens.
    private func saveTranscriptSnapshot(_ history: [ChatMessage], of thread: ThreadKey?) {
        guard let store, let thread else { return }
        TranscriptSnapshot.save(history, threadID: thread.threadID,
                                in: store.history(project: thread.projectID, conversation: thread.threadID))
    }

    /// Leaving a thread mid-turn hands the turn to the background instead of stopping it.
    private func parkRunningTurn() {
        guard let worker = process, let thread = connectedThread, thread != openThreadKey,
              phase.isRunning || (phase == .connecting && delegationBackgroundStarts.contains(thread.threadID))
                else { return }
        let turnID = activeTurnID ?? UUID()
        let turn = ParkedTurn(thread: thread, worker: worker, model: connectedModel, permission: connectedPermission ?? .supervised, turnID: turnID, phase: phase,
                              messages: messages, partial: partial, activity: activity, approval: pendingToolApproval,
                              question: pendingAgentQuestion, queueDelivery: queueDelivery,
                              supportsImages: supportsImageInput)
        turn.permissionSource = connectedPermissionSource
        installParkedTurn(turn)
        stopTimeout?.cancel()
        stopTimeout = nil
        // Detached first, so the reset that follows leaves the worker running.
        process = nil
        activeTurnID = nil
        pendingToolApproval = nil
        pendingAgentQuestion = nil
    }

    /// Background commands or subagents the thread's agent still runs. They end with its process.
    private func hasBackgroundWork(_ threadID: UUID) -> Bool {
        !(agentBackgroundTasks[threadID] ?? []).isEmpty ||
            providerSubagents(of: threadID).contains { $0.providerSubagent?.isWorking == true }
    }

    /// Leaving a thread whose agent is idle but still runs background work keeps the agent until that work ends,
    /// instead of closing it and the work with it.
    private func lingerIdleAgent() {
        guard let worker = process, let thread = connectedThread, thread != openThreadKey, phase == .ready,
              hasBackgroundWork(thread.threadID) else { return }
        installLingeringAgent(LingeringAgent(thread: thread, worker: worker, model: connectedModel,
                                             permission: connectedPermission ?? .supervised, messages: messages,
                                             supportsImages: supportsImageInput))
        // Detached first, so the reset that follows leaves the worker running.
        process = nil
    }

    private func installLingeringAgent(_ agent: LingeringAgent) {
        let id = agent.thread.threadID
        agent.worker.onEvent = { [weak self, weak worker = agent.worker] event in
            guard let self, let worker, let agent = self.lingeringAgents[id], agent.worker === worker else { return }
            self.receive(event, lingering: agent)
        }
        agent.worker.onClose = { [weak self, weak worker = agent.worker] in
            guard let self, let worker, self.lingeringAgents[id]?.worker === worker else { return }
            self.closeLingeringAgent(id)
        }
        lingeringAgents[id] = agent
    }

    private func takeLingeringAgent(_ key: ThreadKey) -> LingeringAgent? {
        guard let agent = lingeringAgents[key.threadID], agent.thread == key else { return nil }
        lingeringAgents[key.threadID] = nil
        return agent
    }

    /// Opening the thread again picks its kept agent up, as if that agent had just opened the thread.
    private func resume(_ agent: LingeringAgent) {
        bind(agent.worker, config: agent.model, permission: agent.permission)
        phase = .connecting
        let commands = workingDirectory.flatMap { piCommandsByDirectory[$0] } ?? []
        receive(.ready(agent.messages, supportsImages: agent.supportsImages, commands: commands), from: agent.worker,
                account: agent.model?.account)
    }

    /// A turn that starts in the background in a thread whose agent was kept runs on that agent, since a second one
    /// would open the same conversation beside it. When the thread's settings changed since, the kept agent goes and
    /// the turn opens a new one on them, as it would have.
    private func adoptLingeringAgent(_ key: ThreadKey, for command: OpenConversation) -> LingeringAgent? {
        guard let agent = lingeringAgents[key.threadID], agent.thread == key else { return nil }
        guard agent.model == command.config, agent.permission == command.toolPermission else {
            closeLingeringAgent(key.threadID)
            return nil
        }
        return takeLingeringAgent(key)
    }

    /// Starts a background turn on a kept agent: the turn begins as it would once a new agent reported it was ready.
    private func startBackgroundTurn(_ key: ThreadKey, on agent: LingeringAgent, queueDelivery: QueueDelivery = .init()) {
        let turn = ParkedTurn(thread: key, worker: agent.worker, model: agent.model, permission: agent.permission, turnID: UUID(),
                              phase: .connecting, messages: agent.messages, partial: "", activity: "", approval: nil,
                              question: nil, queueDelivery: queueDelivery, supportsImages: agent.supportsImages)
        installParkedTurn(turn)
        receive(.ready(agent.messages, supportsImages: agent.supportsImages), parked: turn)
    }

    private func receive(_ event: PiEvent, lingering agent: LingeringAgent) {
        let id = agent.thread.threadID
        switch event {
        case let .credential(requestID, read):
            do {
                guard let account = agent.model?.account else { throw CancellationError() }
                try replyToCredential(requestID, read: read, account: account, worker: agent.worker)
            } catch {
                closeLingeringAgent(id)
                return
            }
        case let .modelCatalog(catalog, levels):
            applyPiCatalog(catalog, levels)
        case let .history(history):
            agent.messages = history
            saveTranscriptSnapshot(history, of: agent.thread)
            syncThreadPanel(id, history: history)
        case let .notice(notice):
            addNotice(notice, to: id, after: agent.messages.last?.id)
        case let .contextUsage(usage):
            recordContextUsage(usage, of: id, provider: agent.model?.provider)
        case let .contextCompaction(afterTokens):
            recordContextCompaction(afterTokens: afterTokens, of: id, provider: agent.model?.provider)
        case let .contextWindow(model, tokens):
            recordContextWindow(model: model, tokens: tokens, provider: agent.model?.provider)
        case let .subagent(update):
            receiveProviderSubagent(update, parent: agent.thread, provider: agent.model?.provider, after: agent.messages.last?.id)
        case let .subagentMessage(message):
            receiveProviderSubagentMessage(message, parent: agent.thread)
        case let .subagentActivity(nativeID, text):
            receiveProviderSubagentActivity(nativeID: nativeID, text: text, parent: agent.thread)
        case let .backgroundTasks(tasks):
            setBackgroundTasks(tasks, of: id)
        case .backgroundWorkStopFailed:
            backgroundWorkStopFailed(in: id)
        // With no turn running, the agent's tool calls are turned down as they are in an idle open thread.
        case let .delegationTool(request):
            receiveDelegationTool(request, for: agent.thread, from: agent.worker)
        case let .delegationToolCancelled(cancellation):
            cancelDelegationCall(cancellation, threadID: id)
        case let .automationTool(request):
            receiveAutomationTool(request, for: agent.thread, worker: agent.worker)
        case let .automationToolCancelled(cancellation):
            cancelAutomationTool(cancellation, threadID: id)
        case let .pullRequestTool(request):
            receivePullRequestTool(request, for: agent.thread, from: agent.worker)
        case let .pullRequestToolCancelled(cancellation):
            cancelPullRequestTool(cancellation, threadID: id)
        case .resumeCompactionDismissed:
            dismissResumeCompaction(for: agent.model?.provider)
        case .fatal:
            closeLingeringAgent(id)
            return
        // Turn events need a turn, and the agent has none until something takes it over.
        case .ready, .partial, .activity, .toolApproval, .toolApprovalEnded, .agentQuestion, .agentQuestionEnded,
             .agentQuestionRejected, .inputMode, .queueRejected, .finished, .sentAttachment, .compactionSkipped, .forked,
             .rewindPrepared, .commitMessage, .reviewGuide, .pullRequestContent, .threadTitle, .extensionStatus, .agentStatus, .statusDone:
            break
        }
        if lingeringAgents[id] === agent, !hasBackgroundWork(id) { closeLingeringAgent(id) }
    }

    /// The kept agent goes, and its background work with it: it ended, or the thread went.
    private func closeLingeringAgent(_ threadID: UUID) {
        guard let agent = lingeringAgents.removeValue(forKey: threadID) else { return }
        cancelPullRequestCalls(for: threadID)
        cancelDelegationCalls(for: threadID)
        cancelAutomationCalls(for: threadID)
        agent.worker.close()
        settleProviderSubagents(of: threadID)
        setBackgroundTasks([], of: threadID)
    }

    private func installParkedTurn(_ turn: ParkedTurn) {
        let thread = turn.thread
        if turn.permissionSource == nil, let state = pullRequestThread(thread) {
            turn.permissionSource = threadPermission(in: state.project, thread: state.thread, provider: turn.model?.provider).source
        }
        let worker = turn.worker
        cancelIdleCompaction(thread.threadID)
        worker.onEvent = { [weak self, weak worker] event in
            guard let self, let worker, let parked = self.parkedTurns[thread.threadID], parked.worker === worker else { return }
            self.receive(event, parked: parked)
        }
        worker.onClose = { [weak self, weak worker] in
            guard let self, let worker, self.parkedTurns[thread.threadID]?.worker === worker else { return }
            self.endParkedTurn(thread.threadID,
                               error: String(localized: "The agent disconnected. Reconnect to this conversation."))
        }
        parkedTurns[thread.threadID] = turn
        backgroundTurns[thread.threadID] = turn.status
        syncThreadPanel(thread.threadID)
    }

    /// Opening a thread whose turn is still running in the background picks that turn up.
    private func resume(_ turn: ParkedTurn) {
        // A message the side panel sent waits in the composer: the open thread sends its own.
        restoreThreadPanelPrompt(turn.thread.threadID)
        // A compaction before the cache expires that has not gone out yet gives way to the thread the user opened.
        if turn.phase == .connecting, idleCompactionStarts.remove(turn.thread.threadID) != nil {
            silentCompactionThreads.remove(turn.thread.threadID)
        }
        // A queued message that has not gone out yet goes from the opened thread's own queue.
        if turn.phase == .connecting { queueBackgroundStarts[turn.thread.threadID] = nil }
        backgroundTurns[turn.thread.threadID] = nil
        bind(turn.worker, config: turn.model, permission: turn.permission, source: turn.permissionSource)
        messages = turn.messages
        setPartial(turn.partial)
        stream.setActivity(turn.activity)
        activeTurnID = turn.phase == .connecting ? nil : turn.turnID
        pendingToolApproval = turn.approval
        pendingAgentQuestion = turn.question
        queueDelivery = turn.queueDelivery
        supportsImageInput = turn.supportsImages
        if let error = turn.error { self.error = error }
        phase = turn.phase
        if phase == .stopping { awaitStopAcknowledgement(turnID: turn.turnID, from: turn.worker) }
        reconcileComposerSubmission(in: messages)
        confirmWorktreePrompt(in: messages)
    }

    private func receive(_ event: PiEvent, parked turn: ParkedTurn) {
        let id = turn.thread.threadID
        defer { syncThreadPanel(id) }
        switch event {
        case let .credential(requestID, read):
            guard let account = turn.model?.account else {
                endParkedTurn(id, error: String(localized: "The Pi transcript cannot access model credentials."))
                return
            }
            do {
                try replyToCredential(requestID, read: read, account: account, worker: turn.worker)
            } catch {
                endParkedTurn(id, error: String(localized: "The Pi helper disconnected during Keychain access."))
            }
        case let .modelCatalog(catalog, levels):
            applyPiCatalog(catalog, levels)
        case let .ready(history, supportsImages, _):
            if turn.phase == .connecting, let provider = turn.model?.provider, let state = pullRequestThread(turn.thread),
               turn.permission != resolvedPermission(in: state.project, thread: state.thread, provider: provider) {
                do {
                    guard let store else { throw WorkspaceError("The task's thread is unavailable.") }
                    let command = try openCommand(project: state.project, thread: state.thread, store: store)
                    guard command.config == turn.model else {
                        throw WorkspaceError("Reconnect this thread to its selected model before sending.")
                    }
                    turn.worker.onClose = nil
                    turn.worker.onEvent = nil
                    turn.worker.close()
                    turn.worker = try conversationWorker(store, command: command)
                    turn.permission = command.toolPermission
                    turn.permissionSource = nil
                    installParkedTurn(turn)
                    try turn.worker.send(command)
                } catch {
                    endParkedTurn(id, error: error.localizedDescription)
                }
                return
            }
            recordThreadTitleMessages(in: history, for: turn.thread)
            if delegationBackgroundStarts.remove(id) != nil {
                deliverParkedDelegation(turn, history: history, supportsImages: supportsImages)
            } else if let queuedID = queueBackgroundStarts.removeValue(forKey: id) {
                deliverParkedQueuedMessage(turn, queuedID: queuedID, history: history, supportsImages: supportsImages)
            } else if automationState(turn.thread)?.thread.automationRun?.stage.isQueued == true {
                deliverParkedAutomation(turn, history: history, supportsImages: supportsImages)
            } else if threadPanelPrompts[id] != nil {
                deliverParkedPanelPrompt(turn, history: history, supportsImages: supportsImages)
            } else if idleCompactionStarts.remove(id) != nil {
                deliverParkedIdleCompaction(turn, history: history, supportsImages: supportsImages)
            } else {
                deliverParkedPullRequestWake(turn, history: history, supportsImages: supportsImages)
            }
        case let .delegationTool(request):
            receiveDelegationTool(request, for: turn.thread, from: turn.worker)
        case let .delegationToolCancelled(cancellation):
            cancelDelegationCall(cancellation, threadID: id)
        case let .automationTool(request):
            receiveAutomationTool(request, for: turn.thread, worker: turn.worker)
        case let .automationToolCancelled(cancellation):
            cancelAutomationTool(cancellation, threadID: id)
        case let .pullRequestTool(request):
            receivePullRequestTool(request, for: turn.thread, from: turn.worker)
        case let .pullRequestToolCancelled(cancellation):
            cancelPullRequestTool(cancellation, threadID: id)
        case let .history(history):
            recordThreadTitleMessages(in: history, for: turn.thread, panelSubmissionID: turn.turnID)
            reconcileDelegationDelivery(history, thread: turn.thread)
            reconcilePullRequestWakes(history, thread: turn.thread)
            turn.messages = history
            turn.partial = ""
            saveTranscriptSnapshot(history, of: turn.thread)
        case let .partial(text):
            turn.partial = text
            turn.activity = ""
        case let .activity(tool):
            turn.activity = tool
        case let .toolApproval(approval):
            guard turn.phase == .running, approval.turnID == turn.turnID, approval.threadID == id else { return }
            if let previous = turn.approval,
               let continuation = appToolApprovals.removeValue(forKey: previous.requestID) {
                continuation.resume(returning: false)
            }
            turn.approval = approval
            backgroundTurns[id] = turn.status
            wakeThread(turn.thread)
        case let .toolApprovalEnded(requestID):
            guard turn.approval?.requestID == requestID else { return }
            turn.approval = nil
            backgroundTurns[id] = turn.status
        case let .notice(notice):
            addNotice(notice, to: id, after: turn.messages.last?.id)
        case let .contextUsage(usage):
            recordContextUsage(usage, of: id, provider: turn.model?.provider)
        case let .contextCompaction(afterTokens):
            recordContextCompaction(afterTokens: afterTokens, of: id, provider: turn.model?.provider)
        case let .contextWindow(model, tokens):
            recordContextWindow(model: model, tokens: tokens, provider: turn.model?.provider)
        case let .subagent(update):
            receiveProviderSubagent(update, parent: turn.thread, provider: turn.model?.provider, after: turn.messages.last?.id)
        case let .subagentMessage(message):
            receiveProviderSubagentMessage(message, parent: turn.thread)
        case let .subagentActivity(nativeID, text):
            receiveProviderSubagentActivity(nativeID: nativeID, text: text, parent: turn.thread)
        case let .backgroundTasks(tasks):
            setBackgroundTasks(tasks, of: id)
        case .backgroundWorkStopFailed:
            backgroundWorkStopFailed(in: id)
        case let .agentQuestion(request):
            guard turn.phase == .running, request.scope.turnID == turn.turnID, request.scope.threadID == id,
                  !request.questions.isEmpty || request.secret != nil, turn.question == nil else { return }
            turn.question = PendingAgentQuestion(request: request)
            backgroundTurns[id] = turn.status
            wakeThread(turn.thread)
        case let .agentQuestionEnded(end):
            guard turn.question?.request.scope == end.scope else { return }
            turn.question = nil
            turn.activity = ""
            backgroundTurns[id] = turn.status
            if end.status == .expired {
                turn.phase = .stopping
                turn.queueDelivery.paused = true
                turn.queueDelivery.skipAfterTurn = nil
                turn.error = String(localized: "The question expired. You can send a new message after the turn ends.")
            }
        case let .agentQuestionRejected(scope):
            guard turn.question?.request.scope == scope else { return }
            turn.question?.submitting = false
            turn.question?.error = String(localized: "Pi rejected the response. Review your answers and try again.")
        case let .inputMode(turnID, mode):
            guard turnID == turn.turnID, turn.phase == .running else { return }
            turn.queueDelivery.mode = mode
        case let .queueRejected(turnID, queuedID, _):
            guard turnID == turn.turnID, turn.queueDelivery.inFlight.remove(queuedID) != nil else { return }
            turn.queueDelivery.paused = true
        case let .compactionSkipped(turnID, queuedID):
            // Skip compaction chosen just before the user left: the chosen message goes next, as in the open thread.
            guard turnID == turn.turnID, turn.phase == .running, turn.queueDelivery.inFlight.contains(queuedID) else { return }
            do {
                try savePullRequestThread(turn.thread) { thread in
                    if let index = thread.queuedMessages?.firstIndex(where: { $0.id == queuedID }) {
                        thread.queuedMessages?[index].skipCompaction = true
                    }
                }
                turn.queueDelivery.skipAfterTurn = queuedID
                turn.queueDelivery.paused = false
            } catch {
                turn.queueDelivery.paused = true
            }
        case let .finished(turnID, history, error, _):
            guard turnID == turn.turnID else { return }
            recordThreadTitleMessages(in: history, for: turn.thread, panelSubmissionID: turnID)
            let completed = turn.phase == .running
            let recorded = Set(history.compactMap(\.queuedID))
            var undelivered = turn.queueDelivery.inFlight.subtracting(recorded)
            if let skipped = turn.queueDelivery.skipAfterTurn { undelivered.remove(skipped) }
            reconcileDelegationDelivery(history, thread: turn.thread)
            finishAutomationTurn(turn.thread, turnID: turnID, failure: error, completed: completed)
            reconcilePullRequestWakes(history, thread: turn.thread)
            reconcileBackgroundQueue(recorded, thread: turn.thread)
            saveTranscriptSnapshot(history, of: turn.thread)
            endParkedTurn(id, error: error, finalHistory: history, keepingAgent: hasBackgroundWork(id))
            armIdleCompaction(turn.thread, history: history, completed: completed && error == nil,
                              provider: turn.model?.provider)
            // As in the open thread, a turn that failed, stopped or left a message unsent pauses the queue.
            if completed, error == nil, undelivered.isEmpty {
                drainBackgroundQueue(turn.thread, history: history, delivery: turn.queueDelivery)
            }
        case let .fatal(error):
            endParkedTurn(id, error: error)
        case .resumeCompactionDismissed:
            dismissResumeCompaction(for: turn.model?.provider)
        case .sentAttachment, .forked, .rewindPrepared, .commitMessage, .reviewGuide, .pullRequestContent, .threadTitle,
             .extensionStatus, .agentStatus, .statusDone:
            break
        }
    }

    /// Pi has recorded the turn; opening the thread reopens its history and reconciles it. `keepingAgent` keeps the
    /// agent of a turn that ended while background work still runs in it, until that work ends. A turn given up before
    /// it sent anything keeps its agent too while that work runs: the agent was kept for it and nothing went wrong.
    private func endParkedTurn(_ threadID: UUID, error: String?, finalHistory: [ChatMessage]? = nil, keepingAgent: Bool = false) {
        cancelPullRequestCalls(for: threadID)
        cancelDelegationCalls(for: threadID)
        guard let turn = parkedTurns.removeValue(forKey: threadID) else { return }
        let keepingAgent = keepingAgent || (error == nil && turn.phase == .connecting && hasBackgroundWork(threadID))
        delegationBackgroundStarts.remove(threadID)
        queueBackgroundStarts[threadID] = nil
        cancelAutomationCalls(for: threadID)
        if let error { failAutomation(turn.thread, message: error) }
        if keepingAgent {
            installLingeringAgent(LingeringAgent(thread: turn.thread, worker: turn.worker, model: turn.model,
                                                 permission: turn.permission, messages: finalHistory ?? turn.messages,
                                                 supportsImages: turn.supportsImages))
        } else {
            turn.worker.close()
            settleProviderSubagents(of: threadID)
            setBackgroundTasks([], of: threadID)
        }
        backgroundTurns[threadID] = nil
        turnStartTimes[threadID] = nil
        idleCompactionStarts.remove(threadID)
        // An idle compaction leaves no Done behind, only a failure (T3 Code's silent run).
        let silent = silentCompactionThreads.remove(threadID) != nil
        if (turn.phase != .connecting && !silent) || error != nil {
            let failed = error != nil || automationState(turn.thread)?.thread.automationRun?.stage == .failed
            recordUnseenTurnEnd(turn.thread, failed: failed)
        }
        if let error {
            parkedErrors[threadID] = error
            wakeThread(turn.thread)
        }
        repositoryRevision += 1
        discoverBranchPullRequest(turn.thread)
        finishLocalDelegation(thread: turn.thread, runID: turn.turnID, error: error, history: finalHistory,
                              cancelled: turn.phase == .stopping || turn.phase == .stopTimedOut)
        if finalHistory != nil { drainDelegationDelivery(turn.thread) }
        restoreThreadPanelPrompt(threadID)
        syncThreadPanel(threadID, history: finalHistory ?? turn.messages)
    }

    /// How the thread's last turn ended, while the user hasn't viewed it since: the sidebar's Done or Failed.
    func unseenTurnEnd(of threadID: UUID) -> UnseenTurnEnd? {
        for project in workspace.projects {
            if let thread = project.conversations.first(where: { $0.id == threadID }) { return thread.unseenTurnEnd }
        }
        return nil
    }

    /// The window reports whether the user can see it. Coming back to it counts as viewing the open thread, as
    /// T3 Code's visit tracker records a visit once its document is visible and focused again.
    func setWorkspaceViewed(_ viewed: Bool) {
        guard viewed != workspaceViewed else { return }
        workspaceViewed = viewed
        if viewed, let thread = conversation?.id { markTurnEndSeen(thread) }
    }

    /// A turn ended in a thread the user isn't viewing: in the background, or in the open thread while the window
    /// was out of sight.
    private func recordUnseenTurnEnd(_ key: ThreadKey, failed: Bool) {
        let end: UnseenTurnEnd = failed ? .failed : .done
        guard let p = workspace.projects.firstIndex(where: { $0.id == key.projectID }),
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == key.threadID }),
              workspace.projects[p].conversations[t].unseenTurnEnd != end else { return }
        _ = save(navigation: .replace) { $0.projects[p].conversations[t].unseenTurnEnd = end }
    }

    private func markTurnEndSeen(_ threadID: UUID) {
        guard let p = workspace.projects.firstIndex(where: { project in
                  project.conversations.contains { $0.id == threadID && $0.unseenTurnEnd != nil }
              }),
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == threadID }) else { return }
        _ = save(navigation: .replace) { $0.projects[p].conversations[t].unseenTurnEnd = nil }
    }

    /// Brings a snoozed thread back when its agent needs attention.
    private func wakeThread(_ key: ThreadKey) {
        guard let p = workspace.projects.firstIndex(where: { $0.id == key.projectID }),
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == key.threadID }),
              let deadline = workspace.projects[p].conversations[t].snoozedUntil else { return }
        let current = now()
        guard deadline > current else { return }
        _ = save(navigation: .replace) { $0.projects[p].conversations[t].snoozedUntil = current }
    }

    /// A thread whose turn runs in the background stays put until the turn ends.
    func hasBackgroundTurn(_ threadID: UUID) -> Bool { parkedTurns[threadID] != nil }

    private func connectionFailed(_ message: String) {
        if let pending = pendingThreadLink, pending.worker === process { rejectPendingThreadLink(message) }
        let interruptedTurn = phase.isRunning ? connectedThread : nil
        if let thread = connectedThread {
            delegationBackgroundStarts.remove(thread.threadID)
            silentCompactionThreads.remove(thread.threadID)
            finishLocalDelegation(thread: thread, runID: activeTurnID, error: message, history: nil,
                                  cancelled: phase == .stopping || phase == .stopTimedOut)
        }
        if let connectedThread { failAutomation(connectedThread, message: message) }
        shutdown()
        if let interruptedTurn, !workspaceViewed { recordUnseenTurnEnd(interruptedTurn, failed: true) }
        // A snapshot stands in only while the worker opens the thread; a thread that did not open shows none.
        if showsTranscriptSnapshot { messages = [] }
        if preparingWorktree {
            failWorktreeLaunch(at: .openThread, message: message)
        } else {
            error = message
        }
    }

    private func submitWorktreePrompt(using worker: any PiConnection) {
        guard let conversation, let launch = conversation.worktreeLaunch,
              launch.stage == .openThread, launch.canInterrupt else { return }
        if reopenForPermissionChange(beforeTurn: true) { return }
        do {
            guard try canUsePrompt(launch.prompt, attachments: conversation.composerAttachments) else {
                throw WorkspaceError(effectiveModel.provider.missingCredentialMessage)
            }
            try preparePrompt(in: conversation) {
                $0.worktreeLaunch?.stage = .sendPrompt
            }
        } catch {
            shutdown()
            failWorktreeLaunch(at: .openThread, message: error.localizedDescription)
            return
        }
        preparingWorktree = false
        do {
            let attachments = conversation.composerAttachments
            try beginTurn(launch.prompt, using: worker, submissionID: attachments == nil ? nil : launch.id,
                          attachments: attachments)
            queueDelivery.paused = false
        } catch {
            connectionFailed(String(localized: "Pi disconnected while sending the message. Reconnect to check its history."))
        }
    }

    @discardableResult
    private func confirmWorktreePrompt(in history: [ChatMessage]) -> Bool {
        guard let conversation, let launch = conversation.worktreeLaunch else { return false }
        let recorded = if conversation.composerAttachments != nil, let id = launch.id {
            history.first { $0.role == .user && $0.submissionID == id }
        } else {
            history.first { $0.role == .user }.flatMap { $0.text == launch.prompt ? $0 : nil }
        }
        guard let recorded else { return false }
        preparingWorktree = false
        let settings = threadTitleSettings
        var titleUpdate = Conversation.TitleUpdate.unchanged
        if (try? saveThread(conversation.id) {
            let nextDraft = $0.composerText
            $0.recordPrompt(launch.prompt)
            $0.composerText = nextDraft
            $0.worktreeLaunch = nil
            titleUpdate = $0.trackTitleMessages(in: history, settings: settings, composerMessageID: recorded.id)
        }) != nil, let project {
            if conversation.isDraft == true { promotedDraftLinks[conversation.id] = project.id }
            requestThreadTitle(titleUpdate, for: .init(projectID: project.id, threadID: conversation.id))
        }
        return true
    }

    private func reconcileComposerSubmission(in history: [ChatMessage], ended: Bool = false, handled: Bool = false) {
        guard let conversation, let submission = conversation.composerSubmission else { return }
        let text = conversation.composerText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let latest = history.last { $0.role == .user }
        let recorded = if let id = submission.id {
            history.first { $0.role == .user && $0.submissionID == id }
        } else {
            latest.flatMap { $0.id != submission.previousUserMessageID && $0.text == text ? $0 : nil }
        }
        // Pi took /compact or an extension's command without recording a message.
        let accepted = handled || recorded != nil
        guard accepted || ended else { return }
        guard let p = selectedProjectIndex,
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == conversation.id }) else { return }
        var titleUpdate = Conversation.TitleUpdate.unchanged
        if accepted {
            var thread = workspace.projects[p].conversations[t]
            thread.recordPrompt(text)
            if let recorded {
                titleUpdate = thread.trackTitleMessages(in: history, settings: threadTitleSettings,
                                                        composerMessageID: recorded.id)
            }
            workspace.projects[p].conversations[t] = thread
            if conversation.isDraft == true { promotedDraftLinks[conversation.id] = workspace.projects[p].id }
        } else {
            workspace.projects[p].conversations[t].composerSubmission = nil
        }
        composerDirty = true
        unsavedIsTypedDraft = false
        if savePendingComposer() {
            requestThreadTitle(titleUpdate, for: .init(projectID: workspace.projects[p].id, threadID: conversation.id))
        }
    }

    func dismissUnconfirmedWorktreePrompt() {
        guard phase == .ready, !operationsInProgress,
              let conversation, !conversation.archived,
              conversation.worktreeLaunch?.awaitingHistory == true else { return }
        try? saveThread(conversation.id) {
            if $0.composerAttachments != nil, let launch = $0.worktreeLaunch {
                $0.composerText = launch.originalDraft
            }
            $0.worktreeLaunch = nil
            if $0.isDraft == true, !messages.contains(where: { $0.role == .user }) { $0.historyModel = nil }
        }
        if connectedModel != (try? effectiveModel.validated()) { connect(keepingThread: true) }
    }

    private func releaseUnsentModel(in history: [ChatMessage]) {
        guard phase == .ready, let thread = conversation, thread.isDraft == true,
              thread.historyModel != nil, thread.composerSubmission == nil,
              thread.worktreeLaunch?.awaitingHistory != true, !history.contains(where: { $0.role == .user }) else { return }
        try? saveThread(thread.id) { $0.historyModel = nil }
    }

    private func replyToCredential(_ id: String, read: Bool, account: String, worker: any PiConnection) throws {
        var result = CredentialResult(requestID: id)
        do {
            if read { result.key = try readCredential(account) }
            else { result.exists = try credentialExists(account) }
        } catch {
            result.error = true
        }
        try worker.send(result)
    }

    private func receive(_ event: PiEvent, from worker: any PiConnection, account: String?) {
        switch event {
        case let .delegationTool(request):
            if let thread = connectedThread { receiveDelegationTool(request, for: thread, from: worker) }
        case let .delegationToolCancelled(cancellation):
            if let thread = connectedThread { cancelDelegationCall(cancellation, threadID: thread.threadID) }
        case let .automationTool(request):
            if let key = connectedThread { receiveAutomationTool(request, for: key, worker: worker) }
        case let .automationToolCancelled(cancellation):
            if let key = connectedThread { cancelAutomationTool(cancellation, threadID: key.threadID) }
        case let .pullRequestTool(request):
            if let thread = connectedThread { receivePullRequestTool(request, for: thread, from: worker) }
        case let .pullRequestToolCancelled(cancellation):
            if let thread = connectedThread { cancelPullRequestTool(cancellation, threadID: thread.threadID) }
        case let .sentAttachment(requestID, payload):
            sentAttachmentRequests.removeValue(forKey: requestID)?.resume(returning: payload)
        case let .credential(id, read):
            guard let account else {
                connectionFailed(String(localized: "The Pi transcript cannot access model credentials."))
                return
            }
            do {
                try replyToCredential(id, read: read, account: account, worker: worker)
            } catch {
                connectionFailed(String(localized: "The Pi helper disconnected during Keychain access."))
            }
        case let .modelCatalog(catalog, levels):
            applyPiCatalog(catalog, levels)
        case let .ready(history, supportsImages, commands):
            guard phase == .connecting else { return }
            let rewind = rewindOpening
            if let rewind, history.map(\.id) != rewind.historyIDs {
                connectionFailed(String(localized: "The reopened conversation does not match the rewound history."))
                return
            }
            if let thread = connectedThread { delegationBackgroundStarts.remove(thread.threadID) }
            reconcileDelegationDelivery(history, thread: connectedThread)
            if let directory = workingDirectory { piCommandsByDirectory[directory] = commands }
            extensionStatuses = []
            let sendsAfter = sendsAfterReopening
            sendsAfterReopening = false
            reopeningForSettings = false
            let matchesSnapshot = showsTranscriptSnapshot && messages == history
            if matchesSnapshot {
                showsTranscriptSnapshot = false
            } else {
                messages = history
            }
            reconcilePullRequestWakes(history, thread: connectedThread)
            if !matchesSnapshot { saveTranscriptSnapshot(history, of: connectedThread) }
            supportsImageInput = supportsImages
            recordThreadTitleMessages(in: history, for: connectedThread)
            reconcileQueue(history)
            phase = .ready
            sendSentAttachmentReads(to: worker)
            if let pending = pendingThreadLink, pending.worker === worker {
                pendingThreadLink = nil
                finishOpeningThreadLink()
                pending.result.resume(returning: true)
            }
            guard account != nil else { return }
            reconcileComposerSubmission(in: history, ended: true)
            releaseUnsentModel(in: history)
            if connectedModel != (try? effectiveModel.validated()) || canRefreshIdlePermission {
                // The settings changed again while Pi was opening.
                sendsAfterReopening = sendsAfter
                connect(keepingThread: true, reopeningForSettings: true, rewind: rewind)
                return
            }
            if let rewind {
                rewindOpening = nil
                if rewind.resend, draftProjectScope == rewind.scope,
                   composerRevision == rewind.composerRevision, composerAttachments == rewind.attachments,
                   effectiveModel == rewind.model {
                    send()
                }
                return
            }
            if !confirmWorktreePrompt(in: history), preparingWorktree {
                submitWorktreePrompt(using: worker)
            }
            if let thread = connectedThread, submitSelectedDelegation(thread, using: worker) { return }
            if let connectedThread, deliverSelectedAutomation(connectedThread, worker: worker) { return }
            drainQueue()
            if sendsAfter { send() }
            drainDelegationDelivery(connectedThread)
            drainPullRequestWakes(connectedThread)
        case let .history(history):
            // The reopening worker confirms that it can load the installed prefix with its ready event.
            guard rewindOpening == nil else { return }
            reconcileDelegationDelivery(history, thread: connectedThread)
            messages = history
            setPartial("")
            reconcilePullRequestWakes(history, thread: connectedThread)
            saveTranscriptSnapshot(history, of: connectedThread)
            reconcileComposerSubmission(in: history)
            confirmWorktreePrompt(in: history)
            recordThreadTitleMessages(in: history, for: connectedThread, panelSubmissionID: activeTurnID)
        case let .partial(text):
            setPartial(text)
            stream.setActivity("")
        case let .activity(tool):
            stream.setActivity(tool)
        case let .toolApproval(approval):
            guard phase == .running, approval.turnID == activeTurnID,
                  approval.threadID == conversation?.id else { return }
            if let prior = pendingToolApproval,
               let continuation = appToolApprovals.removeValue(forKey: prior.requestID) {
                continuation.resume(returning: false)
            }
            pendingToolApproval = approval
            wakeForRuntimeRequest()
        case let .toolApprovalEnded(requestID):
            if pendingToolApproval?.requestID == requestID { pendingToolApproval = nil }
        case let .notice(notice):
            if let thread = connectedThread?.threadID ?? conversation?.id {
                addNotice(notice, to: thread, after: messages.last?.id)
            }
        case let .extensionStatus(key, text):
            extensionStatuses.removeAll { $0.key == key }
            if let text { extensionStatuses.append(ExtensionStatus(key: key, text: text)) }
        case let .contextUsage(usage):
            recordContextUsage(usage, of: connectedThread?.threadID, provider: connectedModel?.provider)
        case let .contextCompaction(afterTokens):
            recordContextCompaction(afterTokens: afterTokens, of: connectedThread?.threadID, provider: connectedModel?.provider)
        case let .contextWindow(model, tokens):
            recordContextWindow(model: model, tokens: tokens, provider: connectedModel?.provider)
        case let .subagent(update):
            if let parent = connectedThread {
                receiveProviderSubagent(update, parent: parent, provider: connectedModel?.provider, after: messages.last?.id)
            }
        case let .subagentMessage(message):
            if let parent = connectedThread { receiveProviderSubagentMessage(message, parent: parent) }
        case let .subagentActivity(nativeID, text):
            if let parent = connectedThread { receiveProviderSubagentActivity(nativeID: nativeID, text: text, parent: parent) }
        case let .backgroundTasks(tasks):
            if let thread = connectedThread?.threadID { setBackgroundTasks(tasks, of: thread) }
        case .backgroundWorkStopFailed:
            backgroundWorkStopFailed(in: connectedThread?.threadID)
        case let .agentQuestion(request):
            guard phase == .running, request.scope.turnID == activeTurnID,
                  request.scope.threadID == conversation?.id,
                  !request.questions.isEmpty || request.secret != nil, pendingAgentQuestion == nil else { return }
            pendingAgentQuestion = PendingAgentQuestion(request: request)
            wakeForRuntimeRequest()
        case let .agentQuestionEnded(end):
            guard pendingAgentQuestion?.request.scope == end.scope else { return }
            pendingAgentQuestion = nil
            stream.setActivity("")
            if end.status == .expired {
                awaitStopAcknowledgement(turnID: end.scope.turnID, from: worker)
                error = String(localized: "The question expired. You can send a new message after the turn ends.")
            }
        case let .agentQuestionRejected(scope):
            guard pendingAgentQuestion?.request.scope == scope else { return }
            pendingAgentQuestion?.submitting = false
            pendingAgentQuestion?.error = String(localized: "Pi rejected the response. Review your answers and try again.")
        case let .inputMode(turnID, mode):
            guard activeTurnID == turnID, phase == .running else { return }
            queueDelivery.mode = mode
        case let .queueRejected(turnID, queuedID, reason):
            guard activeTurnID == turnID, queueDelivery.inFlight.remove(queuedID) != nil else { return }
            queueDelivery.paused = true
            if phase == .running {
                error = (reason ?? String(localized: "The turn reached a different stage.")) + String(localized: " The message stayed in the queue.")
            }
        case let .compactionSkipped(turnID, queuedID):
            guard activeTurnID == turnID, phase == .running, queueDelivery.inFlight.contains(queuedID) else { return }
            do {
                try saveQueue { queue in
                    if let index = queue.firstIndex(where: { $0.id == queuedID }) {
                        queue[index].skipCompaction = true
                    }
                }
                queueDelivery.skipAfterTurn = queuedID
                queueDelivery.paused = false
            } catch {
                self.error = error.localizedDescription
                queueDelivery.paused = true
            }
        case .resumeCompactionDismissed:
            dismissResumeCompaction(for: connectedModel?.provider)
        case .commitMessage, .reviewGuide, .pullRequestContent, .threadTitle, .agentStatus, .statusDone:
            break
        case let .forked(threadID, error):
            finishFork(threadID, failure: error)
        case let .rewindPrepared(requestID, failure):
            guard rewindRequest == requestID else { return }
            completeRewindPreparation(throwing: failure.map { WorkspaceError($0) })
        case let .finished(turnID, history, reportedError, handled):
            guard activeTurnID == turnID else { return }
            // The turn a Disconnect agent session ended: interrupted, or failed as T3 Code fails it.
            let disconnect = agentSessionDisconnect?.turnID == turnID ? agentSessionDisconnect : nil
            if let disconnect {
                endAgentSessionDisconnect()
                queueDelivery.paused = disconnect.queuePaused
            }
            let error = disconnect.map { $0.interrupts ? reportedError : reportedError ?? Self.disconnectedTurnFailure }
                ?? reportedError
            let wasStopping = phase == .stopping || phase == .stopTimedOut || disconnect?.interrupts == true
            reconcileDelegationDelivery(history, thread: connectedThread)
            cancelDelegationCalls(for: connectedThread?.threadID)
            if let connectedThread {
                finishAutomationTurn(connectedThread, turnID: turnID, failure: error,
                                     completed: phase == .running && !wasStopping)
            }
            cancelPullRequestCalls(for: connectedThread?.threadID)
            cancelAutomationCalls(for: connectedThread?.threadID)
            stopTimeout?.cancel()
            stopTimeout = nil
            let skipped = queueDelivery.skipAfterTurn
            let recorded = Set(history.compactMap(\.queuedID))
            var undelivered = queueDelivery.inFlight.subtracting(recorded)
            if let skipped { undelivered.remove(skipped) }
            queueDelivery.inFlight.removeAll()
            queueDelivery.mode = .waiting
            if error != nil || !undelivered.isEmpty { queueDelivery.paused = true }
            if let error { self.error = error }
            else if !undelivered.isEmpty && phase == .running { self.error = String(localized: "The message stayed in the queue.") }
            pendingToolApproval = nil
            pendingAgentQuestion = nil
            activeTurnID = nil
            if let thread = connectedThread?.threadID { turnStartTimes[thread] = nil }
            messages = history
            reconcilePullRequestWakes(history, thread: connectedThread)
            saveTranscriptSnapshot(history, of: connectedThread)
            setPartial("")
            stream.setActivity("")
            repositoryRevision += 1
            phase = .ready
            if let thread = connectedThread {
                discoverBranchPullRequest(thread)
                finishLocalDelegation(thread: thread, runID: turnID, error: error, history: history,
                                      cancelled: wasStopping)
            }
            let silent = connectedThread.map { silentCompactionThreads.remove($0.threadID) != nil } ?? false
            if !workspaceViewed, let thread = connectedThread, !silent || error != nil {
                let failed = error != nil || automationState(thread)?.thread.automationRun?.stage == .failed
                recordUnseenTurnEnd(thread, failed: failed)
            }
            if let thread = connectedThread {
                armIdleCompaction(thread, history: history, completed: error == nil && !wasStopping,
                                  provider: connectedModel?.provider)
            }
            if error != nil { wakeForRuntimeRequest() }
            reconcileComposerSubmission(in: history, ended: true, handled: handled && error == nil)
            recordThreadTitleMessages(in: history, for: connectedThread, panelSubmissionID: turnID)
            reconcileQueue(history)
            if !confirmWorktreePrompt(in: history), conversation?.worktreeLaunch?.awaitingHistory == true {
                self.error = nil
                failWorktreeLaunch(at: .sendPrompt, message: error ?? String(localized: "Pi stopped before recording your message."))
            }
            if queueDelivery.paused { queueDelivery.skipAfterTurn = nil }
            releaseUnsentModel(in: history)
            // Reopen the same history with new settings before the next queued turn, or on a new process after
            // Disconnect agent session.
            if disconnect != nil || connectedModel != (try? effectiveModel.validated()) || canRefreshIdlePermission {
                connect(keepingThread: true, reopeningForSettings: true)
            } else {
                drainQueue()
                // A scheduled run that waited for this turn goes next, once the user's own queue has gone.
                if let connectedThread, phase == .ready { _ = deliverSelectedAutomation(connectedThread, worker: worker) }
                drainDelegationDelivery(connectedThread)
                if error == nil { drainPullRequestWakes(connectedThread) }
            }
        case let .fatal(error):
            if sendsRewindPreparation {
                completeRewindPreparation(throwing: WorkspaceError(error))
            } else {
                connectionFailed(error)
            }
        }
    }
}

extension WorkspaceModel {
    var sideChatCommand: String? { SideChat.command(in: draft) }

    var canStartSideChat: Bool {
        guard !gitMutationInProgress, !preparingWorktree, rewindRequest == nil,
              let parent = conversation, !parent.archived,
              parent.importedPiSessionID == nil,
              // A provider's own subagent has no agent history of its own to start one from.
              parent.providerSubagent?.nativeID == nil,
              parent.worktreeLaunch == nil, !parent.workingLocation.needsWorktree,
              // A side chat starts from the parent's history once its worker has reported it.
              !showsTranscriptSnapshot else { return false }
        return messages.contains { $0.role == .user }
    }

    func sideChat(_ scope: SideChatScope) -> SideChat? {
        workspace.projects.first { $0.id == scope.projectID }?.conversations
            .first { $0.id == scope.parentID }?.sideChats?.first { $0.id == scope.id }
    }

    func sideChatSession(_ scope: SideChatScope) -> SideChatSession? {
        sideChatSessions[scope]
    }

    private func activeSideChatSession(_ scope: SideChatScope) -> SideChatSession? {
        guard rewindRequest == nil, project?.id == scope.projectID,
              conversation?.id == scope.parentID, conversation?.archived == false,
              let session = sideChatSessions[scope], !session.releaseWhenIdle, !session.discardWhenIdle else { return nil }
        return session
    }

    func sideChatAttachmentTarget(_ scope: SideChatScope) -> ComposerAttachmentTarget? {
        guard let session = activeSideChatSession(scope), sideChat(scope) != nil else { return nil }
        return .init(sideChat: scope, draftGeneration: session.draftGeneration)
    }

    func canChooseSideChatModel(_ scope: SideChatScope) -> Bool {
        guard let session = activeSideChatSession(scope), let child = sideChat(scope), child.submissionID == nil else {
            return false
        }
        return session.phase == .ready || session.phase == .closed
    }

    func sideChatModelProviders(_ scope: SideChatScope) -> [ComposerModelProvider] {
        guard let project, project.id == scope.projectID, let parent = conversation, parent.id == scope.parentID,
              let child = sideChat(scope) else { return [] }
        return modelPickerProviders(modelPickerOptions(current: child.model, inherited: modelSettings(for: parent, in: project)))
    }

    @discardableResult
    func chooseSideChatModel(_ option: ComposerModelOption, in scope: SideChatScope) -> Bool {
        guard canChooseSideChatModel(scope), option.unavailableReason == nil, let child = sideChat(scope),
              let session = activeSideChatSession(scope) else { return false }
        if child.model.identity == option.id { return true }
        guard hasCredential(for: option.settings) else {
            session.error = option.settings.provider.missingCredentialMessage
            return false
        }
        return selectSideChatModel(option.settings, in: session)
    }

    @discardableResult
    func chooseSideChatThinkingLevel(_ level: ModelSettings.ThinkingLevel, in scope: SideChatScope) -> Bool {
        guard canChooseSideChatModel(scope), let child = sideChat(scope), let session = activeSideChatSession(scope),
              var settings = try? child.model.validated(), settings.provider != .local else { return false }
        let effort = effort(for: settings)
        guard effort.levels.contains(level) else { return false }
        if effort.selected == level { return true }
        settings.thinkingLevel = level
        return selectSideChatModel(settings, in: session)
    }

    @discardableResult
    func chooseSideChatModelOption(_ id: String, _ value: ModelOptionValue, in scope: SideChatScope) -> Bool {
        guard canChooseSideChatModel(scope), let child = sideChat(scope), let session = activeSideChatSession(scope),
              let settings = try? child.model.validated(),
              let next = choosingModelOption(id, value, in: settings) else { return false }
        return selectSideChatModel(next, in: session)
    }

    private func selectSideChatModel(_ settings: ModelSettings, in session: SideChatSession) -> Bool {
        do {
            let validated = try settings.validated()
            try saveSideChat(session.scope) { $0.model = validated }
            session.disconnect()
            connectSideChat(session)
            return true
        } catch {
            session.error = error.localizedDescription
            return false
        }
    }

    func startSideChat(in parentID: UUID, question: String? = nil) {
        guard canStartSideChat, let project, let parent = conversation, parent.id == parentID, let store else { return }
        do {
            let config = try effectiveModel.validated()
            let fromSlash = question != nil
            if fromSlash, let prior = parent.sideChats?.first(where: { $0.sourceDraft == draft }) {
                let scope = SideChatScope(projectID: project.id, parentID: parentID, id: prior.id)
                openSideChat(scope, sendDraft: !prior.hasStarted)
                retrySideChat(scope)
                return
            }
            if question?.isEmpty == true, let pending = sideChatSessions.values.first(where: {
                $0.scope.parentID == parentID && $0.emptySlash == draft
            }) {
                openSideChat(pending.scope)
                retrySideChat(pending.scope)
                return
            }
            // A thread reference was added for the parent. A slash question can carry the ordinary files.
            let attachments = fromSlash ? (parent.composerAttachments ?? []).filter { $0.sideChatReference != true } : []
            if fromSlash && isImportingComposerAttachments {
                throw WorkspaceError("Wait for attachments to finish pasting, then try again.")
            }
            if let reason = attachmentSendError(for: attachments) { throw WorkspaceError(reason) }
            let sends = !(question ?? "").isEmpty || !attachments.isEmpty
            // A side chat on an agent's program gets the parent's messages as text, so it starts at no message.
            let cutoff = config.provider.isAgent ? nil : messages.last(where: { $0.canFork == true })?.id
            let child = SideChat(id: UUID(), cutoff: cutoff,
                                 model: config, draft: question ?? "", attachments: attachments.isEmpty ? nil : attachments,
                                 sourceDraft: fromSlash && sends ? draft : nil)
            let scope = SideChatScope(projectID: project.id, parentID: parentID, id: child.id)
            let directory = try store.sideChatHistory(scope)
            guard !FileManager.default.fileExists(atPath: directory.path) else {
                throw WorkspaceError("A history folder already exists for this side chat. Try again.")
            }
            try saveThread(parentID) {
                $0.sideChats = ($0.sideChats ?? []) + [child]
            }
            openSideChat(scope, sendDraft: sends, emptySlash: fromSlash && !sends ? draft : nil)
        } catch {
            toasts.add(.warning, title: String(localized: "Side chat not started"), description: ToastCenter.describe(error))
        }
    }

    func openSideChat(_ scope: SideChatScope, sendDraft: Bool = false, emptySlash: String? = nil) {
        guard project?.id == scope.projectID, conversation?.id == scope.parentID, sideChat(scope) != nil else { return }
        loadSideChat(scope)
        guard let session = sideChatSessions[scope] else { return }
        sideChatToOpen = SideChatOpenRequest(scope: scope)
        if let emptySlash { session.emptySlash = emptySlash }
        if sendDraft, session.phase == .ready {
            sendSideChat(scope)
        } else if sendDraft {
            session.sendWhenReady = true
        }
    }

    func loadSideChat(_ scope: SideChatScope) {
        guard rewindRequest == nil, project?.id == scope.projectID,
              conversation?.id == scope.parentID, sideChat(scope) != nil else { return }
        let session = sideChatSessions[scope] ?? SideChatSession(scope: scope)
        let isNew = sideChatSessions[scope] == nil
        sideChatSessions[scope] = session
        session.releaseWhenIdle = false
        session.discardWhenIdle = false
        if isNew { connectSideChat(session) }
    }

    func retrySideChat(_ scope: SideChatScope) {
        guard project?.id == scope.projectID, conversation?.id == scope.parentID,
              let session = sideChatSessions[scope], session.phase == .closed else { return }
        connectSideChat(session)
    }

    private func sideChatPermission(in project: Project, parent: Conversation, provider: Provider) -> ToolPermission {
        let parentPermission = resolvedPermission(in: project, thread: parent)
        let ceiling = connectedThread == openThreadKey ? parentPermission.limited(by: connectedPermission ?? .fullAccess) : parentPermission
        return workspace.resolvePermission(for: provider, in: project, ceiling: ceiling).mode
    }

    private func connectSideChat(_ session: SideChatSession) {
        let scope = session.scope
        guard rewindRequest == nil, let project, project.id == scope.projectID,
              let parent = conversation, parent.id == scope.parentID,
              let child = sideChat(scope), let store else { return }
        do {
            let directory = try store.sideChatHistory(scope)
            let staging = try sideChatDeletionDirectory(directory)
            if FileManager.default.fileExists(atPath: staging.path) {
                try FileManager.default.moveItem(at: staging, to: directory)
            }
            let cwd = parent.workingLocation.directory(in: project)
            let config = try child.model.validated()
            let permission = sideChatPermission(in: project, parent: parent, provider: config.provider)
            let source = OpenConversation.SideChatSource(
                threadID: parent.id, sessionDir: store.history(project: project.id, conversation: parent.id).path,
                cutoff: child.cutoff
            )
            // A side chat on Codex, Claude or GitHub Copilot runs on that agent's program, with the parent's
            // conversation as text: their sessions can't be copied up to a message as Pi's can.
            let worker = config.provider.isAgent ? try makeAgentProcess("agent-worker.mjs", cwd, child.id)
                : try makeProcess(store.config, cwd, child.id)
            session.process = worker
            session.toolPermission = permission
            session.error = nil
            session.phase = .connecting
            worker.onEvent = { [weak self, weak session, weak worker] event in
                guard let self, let session, let worker, session.process === worker else { return }
                self.receiveSideChat(event, session: session, worker: worker, account: config.account,
                                     provider: config.provider)
            }
            worker.onClose = { [weak self, weak session, weak worker] in
                guard let self, let session, let worker, session.process === worker else { return }
                self.sideChatFailed(session, String(localized: "The Pi helper exited. Reconnect to this side chat."))
            }
            try worker.send(OpenConversation(cwd: cwd, sessionDir: directory.path, threadID: child.id.uuidString,
                                             config: config,
                                             toolPermission: permission,
                                             requireHistory: child.hasStarted, sideChatSource: source,
                                             readableThreads: readableThreads(excluding: child.id),
                                             launchArgs: config.provider.isAgent ? nil : try launchArguments(for: config),
                                             runtime: agentRuntime(for: config.provider),
                                             contextWindows: reportedContextWindows[config.provider]))
        } catch {
            sideChatFailed(session, error.localizedDescription)
        }
    }

    func editSideChat(_ text: String, in scope: SideChatScope) {
        guard let session = activeSideChatSession(scope), let child = sideChat(scope),
              child.submissionID == nil, child.draft != text else { return }
        do {
            if let key = try credentialSecret(child.model.account), !key.isEmpty, text.contains(key) {
                throw WorkspaceError("Enter your API key in Settings › Providers.")
            }
            guard let (p, t, index) = sideChatIndices(scope, in: workspace) else { return }
            if child.prompt.isEmpty != text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                session.objectWillChange.send()
            }
            _workspace.quiet.projects[p].conversations[t].sideChats?[index].draft = text
            scheduleComposerSave(typedDraft: true)
        } catch {
            session.error = error.localizedDescription
        }
    }

    func canSendSideChat(_ scope: SideChatScope) -> Bool {
        guard let child = sideChat(scope), child.submissionID == nil, let session = activeSideChatSession(scope),
              session.phase == .ready, session.process != nil else { return false }
        let target = ComposerAttachmentTarget(sideChat: scope, draftGeneration: session.draftGeneration)
        let attachments = child.attachments ?? []
        return (!child.prompt.isEmpty || !attachments.isEmpty) && pendingAttachmentImports[target] == nil &&
            attachmentSendError(for: attachments, supportsImages: session.supportsImages) == nil
    }

    func sendSideChat(_ scope: SideChatScope) {
        guard rewindRequest == nil, let project, project.id == scope.projectID,
              let parent = conversation, parent.id == scope.parentID, !parent.archived,
              let child = sideChat(scope), child.submissionID == nil, let session = sideChatSessions[scope], session.phase == .ready,
              let worker = session.process else { return }
        let target = ComposerAttachmentTarget(sideChat: scope, draftGeneration: session.draftGeneration)
        let attachments = child.attachments ?? []
        guard !child.prompt.isEmpty || !attachments.isEmpty else { return }
        if pendingAttachmentImports[target] != nil {
            session.error = String(localized: "Wait for attachments to finish pasting, then try again.")
            return
        }
        if let reason = attachmentSendError(for: attachments, supportsImages: session.supportsImages) {
            session.error = reason
            return
        }
        if session.toolPermission != sideChatPermission(in: project, parent: parent, provider: child.model.provider) {
            session.disconnect()
            session.sendWhenReady = true
            connectSideChat(session)
            return
        }
        do {
            guard SideChat.command(in: child.prompt) == nil else {
                throw WorkspaceError("Side chats cannot start side chats.")
            }
            let key = child.model.provider.isAgent ? nil : try credentialSecret(child.model.account)
            if child.model.provider.isAgent {
                if let reason = agentUnavailableReason(child.model.provider) { throw WorkspaceError(reason) }
            } else if key == nil && (child.model.provider.piProviderID == nil || !hasCredential(for: child.model)) {
                throw WorkspaceError(child.model.provider.missingCredentialMessage)
            }
            if let key, !key.isEmpty, child.prompt.contains(key) {
                throw WorkspaceError("Enter your API key in Settings › Providers.")
            }
            for attachment in attachments {
                try Self.validateAttachment(attachment.payload, key: key, alongside: [])
                if let key, !key.isEmpty, attachment.name.contains(key) {
                    throw WorkspaceError("Remove the attachment that contains your API key.")
                }
            }
            let id = UUID()
            try saveSideChat(scope) { $0.submissionID = id }
            let context = child.hasStarted ? nil
                : SideChat.context(after: child.model.provider.isAgent ? nil : child.cutoff, in: messages)
            do {
                let mentioned = threadContexts(in: child.prompt)
                try worker.send(SendPrompt(turnID: id, text: child.prompt, submissionID: id,
                                           attachments: child.attachments, sideChatContext: context,
                                           threadContexts: mentioned.isEmpty ? nil : mentioned,
                                           responseStreaming: workspace.responseStreaming(forProject: scope.projectID)))
            } catch {
                sideChatFailed(session, String(localized: "Pi is unavailable. Reconnect to this side chat."))
                return
            }
            session.turnID = id
            composerDidSubmit.send(scope.id)
            session.error = nil
            session.phase = .running
        } catch {
            session.error = error.localizedDescription
        }
    }

    func stopSideChat(_ scope: SideChatScope) {
        guard let session = sideChatSessions[scope], session.phase.canStop, let id = session.turnID,
              let worker = session.process else { return }
        do {
            try worker.send(CancelPrompt(turnID: id))
            session.phase = .stopping
            session.approval = nil
            session.question = nil
            Task { [weak session, weak worker] in
                try? await Task.sleep(for: .seconds(10))
                guard let session, let worker, session.process === worker, session.turnID == id,
                      session.phase == .stopping else { return }
                session.phase = .stopTimedOut
            }
        } catch {
            sideChatFailed(session, String(localized: "Pi disconnected while stopping the side chat."))
        }
    }

    func approveSideChatTool(_ approval: ToolApproval, in scope: SideChatScope, decision: ToolApprovalDecision) {
        guard project?.id == scope.projectID, conversation?.id == scope.parentID, let session = sideChatSessions[scope],
              session.approval?.requestID == approval.requestID, session.turnID == approval.turnID,
              approval.threadID == scope.id, let worker = session.process else { return }
        session.approval = nil
        do {
            try worker.send(ToolApprovalResult(approval, decision: decision))
        } catch {
            sideChatFailed(session, String(localized: "The Pi helper disconnected while sending the tool decision."))
        }
    }

    func answerSideChatQuestion(_ request: AgentQuestionScope, in scope: SideChatScope, decision: AgentQuestionReply.Decision) {
        guard project?.id == scope.projectID, conversation?.id == scope.parentID, let session = sideChatSessions[scope],
              session.question?.request.scope == request, session.question?.submitting == false,
              request.turnID == session.turnID, request.threadID == scope.id,
              let worker = session.process, let child = sideChat(scope) else { return }
        do {
            if case .answer(let answers) = decision, let key = try credentialSecret(child.model.account), !key.isEmpty {
                let containsKey = answers.contains {
                    guard case .text(let text) = $0.value else { return false }
                    return text.contains(key)
                }
                if containsKey { throw WorkspaceError("Remove the API key from your answer.") }
            }
        } catch {
            session.question?.error = error.localizedDescription
            return
        }
        session.question?.error = nil
        session.question?.submitting = true
        do {
            try worker.send(AgentQuestionReply(scope: request, decision: decision))
        } catch {
            sideChatFailed(session, String(localized: "The Pi helper disconnected while sending the question response."))
        }
    }

    /// A side chat's secret card, saved as `saveSecret` saves the thread's own.
    func saveSideChatSecret(_ values: [String], for request: AgentQuestionScope, in scope: SideChatScope) {
        guard project?.id == scope.projectID, conversation?.id == scope.parentID, let session = sideChatSessions[scope],
              let pending = session.question, pending.request.scope == request, !pending.submitting,
              pending.request.secret?.inputs.count == values.count, request.turnID == session.turnID,
              request.threadID == scope.id, session.process != nil else { return }
        guard let files = writeSecretFiles(values) else {
            session.question?.error = String(localized: "Could not store the secret.")
            return
        }
        answerSideChatQuestion(request, in: scope, decision: .save(files))
    }

    func canAddSideChatToParent(_ scope: SideChatScope) -> Bool {
        project?.id == scope.projectID && conversation?.id == scope.parentID && canUseQueue &&
            sideChatSessions[scope]?.messages.contains(where: { $0.role == .user }) == true
    }

    func addSideChatToParent(_ scope: SideChatScope) {
        guard canAddSideChatToParent(scope), let child = sideChat(scope), let session = sideChatSessions[scope] else { return }
        let reference = child.reference(to: session.messages)
        let target = ComposerAttachmentTarget(threadID: scope.parentID, draftGeneration: composerDraftGenerations[scope.parentID])
        _ = editAttachments(in: target) { attachments, settings in
            let index = attachments.firstIndex { $0.id == child.id }
            guard index != nil || attachments.count < ComposerAttachment.maxCount else {
                throw WorkspaceError(String(localized: "Attach up to \(ComposerAttachment.maxCount) files per message."))
            }
            let key = try credentialSecret(settings.validated().account)
            guard key.map({ $0.isEmpty || !reference.name.contains($0) }) != false else {
                throw WorkspaceError("The side chat title contains your API key.")
            }
            try Self.validateAttachment(reference.payload, key: key, alongside: attachments.filter { $0.id != child.id })
            if let index { attachments[index] = reference } else { attachments.append(reference) }
        }
    }

    func closeSideChat(_ scope: SideChatScope) {
        guard let session = sideChatSessions[scope] else { return }
        let unused = sideChat(scope)?.hasStarted == false && sideChat(scope)?.submissionID == nil
        if session.phase == .connecting {
            session.discardWhenIdle = unused && !session.sendWhenReady
        } else if !session.phase.isRunning && unused {
            deleteSideChat(scope)
            return
        }
        releaseSideChat(session)
    }

    func deleteSideChat(_ scope: SideChatScope) {
        guard let store, let (project, thread, index) = sideChatIndices(scope, in: workspace),
              let session = sideChatSessions[scope], session.phase != .connecting, !session.phase.isRunning else { return }
        session.disconnect()
        do {
            let directory = try store.sideChatHistory(scope)
            let staging = try sideChatDeletionDirectory(directory)
            let files = FileManager.default
            if files.fileExists(atPath: directory.path) { try files.moveItem(at: directory, to: staging) }
            var updated = workspace
            updated.projects[project].conversations[thread].sideChats?.remove(at: index)
            do {
                try persist(updated)
            } catch {
                if files.fileExists(atPath: staging.path) { try files.moveItem(at: staging, to: directory) }
                throw error
            }
            if files.fileExists(atPath: staging.path) { try files.removeItem(at: staging) }
            sideChatSessions.removeValue(forKey: scope)
        } catch {
            toasts.error(String(localized: "Could not delete the side chat"), error)
        }
    }

    private func sideChatDeletionDirectory(_ directory: URL) throws -> URL {
        let staging = directory.deletingLastPathComponent().appendingPathComponent(directory.lastPathComponent + ".deleting")
        guard staging.resolvingSymlinksInPath().path == staging.path else {
            throw WorkspaceError("The side chat deletion folder must be inside this workspace.")
        }
        return staging
    }

    private func sideChatIndices(_ scope: SideChatScope, in state: Workspace) -> (Int, Int, Int)? {
        guard let project = state.projects.firstIndex(where: { $0.id == scope.projectID }),
              let thread = state.projects[project].conversations.firstIndex(where: { $0.id == scope.parentID }),
              let child = state.projects[project].conversations[thread].sideChats?.firstIndex(where: { $0.id == scope.id })
        else { return nil }
        return (project, thread, child)
    }

    private func saveSideChat(_ scope: SideChatScope, _ edit: (inout SideChat) -> Void) throws {
        var updated = workspace
        guard let (project, thread, child) = sideChatIndices(scope, in: updated),
              var chats = updated.projects[project].conversations[thread].sideChats else {
            throw WorkspaceError("This side chat is no longer available.")
        }
        edit(&chats[child])
        updated.projects[project].conversations[thread].sideChats = chats
        try persist(updated)
    }

    private func releaseSideChat(_ session: SideChatSession) {
        if session.phase == .connecting || session.phase.isRunning {
            session.releaseWhenIdle = true
        } else {
            session.disconnect()
            sideChatSessions.removeValue(forKey: session.scope)
        }
    }

    private func sideChatFailed(_ session: SideChatSession, _ message: String) {
        session.disconnect()
        session.error = message
        if session.discardWhenIdle { deleteSideChat(session.scope) }
        if session.releaseWhenIdle { releaseSideChat(session) }
    }

    private func finishSideChatSubmission(_ session: SideChatSession, successful: Bool) {
        let scope = session.scope
        guard let child = sideChat(scope), child.submissionID != nil || session.emptySlash != nil,
              let (project, thread, index) = sideChatIndices(scope, in: workspace) else { return }
        var updated = workspace
        var saved = child
        let recorded = child.submissionID.flatMap { id in session.messages.firstIndex { $0.submissionID == id && $0.role == .user } }
        if let recorded {
            saved.draft = ""
            saved.attachments = nil
            saved.hasStarted = true
            if child.title == "Side chat", !session.messages[recorded].text.isEmpty {
                let text = session.messages[recorded].text
                saved.title = String((text.split(whereSeparator: \.isNewline).first ?? Substring(text)).prefix(54))
            }
        }
        let original = session.emptySlash ?? child.sourceDraft
        let completed = recorded.map { index in
            successful && session.messages.dropFirst(index + 1).contains { $0.role == .assistant && $0.incompleteReply != .interrupted }
        } ?? (session.emptySlash != nil)
        if completed, let original, updated.projects[project].conversations[thread].composerText == original {
            updated.projects[project].conversations[thread].composerText = nil
            saved.sourceDraft = nil
        }
        saved.submissionID = nil
        updated.projects[project].conversations[thread].sideChats?[index] = saved
        do {
            try persist(updated)
            if recorded != nil { session.draftGeneration = UUID() }
            session.emptySlash = nil
        } catch {
            session.error = error.localizedDescription
        }
    }

    private func receiveSideChat(_ event: PiEvent, session: SideChatSession, worker: any PiConnection, account: String,
                                 provider: Provider) {
        let scope = session.scope
        switch event {
        case let .credential(id, read):
            do { try replyToCredential(id, read: read, account: account, worker: worker) }
            catch { sideChatFailed(session, String(localized: "The Pi helper disconnected during Keychain access.")) }
        case let .ready(history, supportsImages, _):
            session.supportsImages = supportsImages
            session.messages = history
            session.phase = .ready
            if session.discardWhenIdle {
                deleteSideChat(scope)
                return
            }
            finishSideChatSubmission(session, successful: true)
            if session.sendWhenReady {
                session.sendWhenReady = false
                sendSideChat(scope)
            }
            if session.releaseWhenIdle { releaseSideChat(session) }
        case let .history(history):
            session.messages = history
            session.stream.setPartial("")
        case let .partial(text):
            session.stream.setPartial(text)
        case let .toolApproval(approval) where approval.threadID == scope.id && approval.turnID == session.turnID:
            session.approval = approval
        case let .toolApprovalEnded(requestID) where session.approval?.requestID == requestID:
            session.approval = nil
        case let .agentQuestion(question) where question.scope.threadID == scope.id && question.scope.turnID == session.turnID:
            session.question = PendingAgentQuestion(request: question)
        case let .agentQuestionEnded(end) where session.question?.request.scope == end.scope:
            session.question = nil
        case let .agentQuestionRejected(request) where session.question?.request.scope == request:
            session.question?.submitting = false
            session.question?.error = String(localized: "Pi rejected the response. Review your answers and try again.")
        case let .finished(id, history, error, _) where id == session.turnID:
            session.messages = history
            session.stream.setPartial("")
            session.approval = nil
            session.question = nil
            session.turnID = nil
            session.error = error
            session.phase = .ready
            finishSideChatSubmission(session, successful: error == nil)
            if session.releaseWhenIdle { releaseSideChat(session) }
        case let .contextWindow(model, tokens):
            recordContextWindow(model: model, tokens: tokens, provider: provider)
        case let .fatal(error):
            sideChatFailed(session, error)
        default:
            break
        }
    }
}

extension WorkspaceModel {
    private struct PullRequestWatchTarget: Hashable {
        let thread: ThreadKey
        let reference: GitHubPullRequestReference
    }

    /// Who started a watch: the automatic watch setting, the user from Linked items, or an agent's tool call.
    private enum PullRequestWatchOrigin {
        case automatic, manual, agent
    }

    func canStartPullRequestWatch(in scope: ThreadGitHubScope) -> Bool {
        let key = ThreadKey(projectID: scope.projectID, threadID: scope.threadID)
        guard scope == gitHubScope, let state = pullRequestThread(key) else { return false }
        return canStartPullRequestWatch(for: state.thread, in: state.project)
    }

    private func canStartPullRequestWatch(for thread: Conversation, in project: Project) -> Bool {
        thread.threadShelf != .settled && FileManager.default.fileExists(atPath: thread.workingLocation.directory(in: project)) &&
            (try? modelSettings(for: thread, in: project).validated().supportsTools) == true
    }

    private func markNewPullRequestWatches(in state: inout Workspace, project p: Int, thread t: Int)
        -> (key: ThreadKey, links: [ThreadPullRequestLink]) {
        let project = state.projects[p]
        let thread = project.conversations[t]
        let key = ThreadKey(projectID: project.id, threadID: thread.id)
        guard state.threadPullRequests.watchNewLinks, project.detached != true, !thread.archived,
              thread.automationRun?.context == nil, thread.importedPiSessionID == nil,
              canStartPullRequestWatch(for: thread, in: project) else { return (key, []) }
        let previous = workspace.projects.first { $0.id == project.id }?.conversations.first { $0.id == thread.id }
        let existing = Set(previous?.pullRequestLinks.map(\.reference) ?? [])
        var links = thread.pullRequestLinks
        var pending: [ThreadPullRequestLink] = []
        for index in links.indices where links[index].isOpen && !existing.contains(links[index].reference) {
            links[index].pendingAutomaticWatch = .init(baseline: links[index].snapshot)
            pending.append(links[index])
        }
        if !pending.isEmpty { state.projects[p].conversations[t].linkedPullRequests = links }
        return (key, pending)
    }

    private func startPendingPullRequestWatches(_ links: [ThreadPullRequestLink], in key: ThreadKey) {
        guard !links.isEmpty else { return }
        Task { [weak self] in
            for link in links {
                guard let self, self.pullRequestWatchLoop != nil else { return }
                await self.startPendingPullRequestWatch(link, in: key)
            }
        }
    }

    private func startPendingPullRequestWatch(_ link: ThreadPullRequestLink, in key: ThreadKey) async {
        let reference = link.reference
        guard let registration = link.registrationID, let state = pullRequestThread(key),
              state.thread.automationRun?.context == nil,
              canStartPullRequestWatch(for: state.thread, in: state.project),
              startingPullRequestWatches[.init(thread: key, reference: reference)] == nil else { return }
        let scope = ThreadGitHubScope(project: state.project, thread: state.thread)
        _ = try? await startPullRequestWatch(reference, in: key, reader: linkedGitHubReader(in: scope),
                                            source: link.source, until: nil, origin: .automatic) {
            try Task.checkCancellation()
            guard let current = self.pullRequestThread(key),
                  scope == ThreadGitHubScope(project: current.project, thread: current.thread),
                  self.canStartPullRequestWatch(for: current.thread, in: current.project),
                  current.thread.pullRequestLinks.contains(where: {
                      $0.reference == reference && $0.registrationID == registration && $0.pendingAutomaticWatch != nil
                  }) else { throw CancellationError() }
        }
    }

    func setPullRequestWatching(_ watching: Bool, reference: GitHubPullRequestReference, in scope: ThreadGitHubScope) async throws {
        guard scope == gitHubScope, conversation?.archived == false else {
            throw WorkspaceError("Reopen Linked items for the current thread.")
        }
        let key = ThreadKey(projectID: scope.projectID, threadID: scope.threadID)
        guard watching else {
            try removePullRequest(reference, from: key, unlink: false)
            return
        }
        guard canStartPullRequestWatch(in: scope), let link = selectedPullRequestLinks(in: scope).first(where: {
            $0.reference == reference
        }) else {
            throw WorkspaceError("This thread is unavailable for pull request watches.")
        }
        let selection = threadSelectionRevision
        let checkout = pullRequestDiscoveryCheckout(in: scope)
        let inferred = conversation?.pullRequestLinks.contains { $0.reference == reference } != true
        let result = try await startPullRequestWatch(
            reference, in: key, reader: gitHubReader(in: scope), source: link.source, until: nil, origin: .manual
        ) {
            _ = try self.linkedItemsThread(in: scope, revision: selection)
            guard self.canStartPullRequestWatch(in: scope),
                  !inferred || (self.pullRequestDiscoveryCheckout(in: scope) == checkout &&
                    self.selectedPullRequestLinks(in: scope).contains(where: { $0.reference == reference })) else {
                throw WorkspaceError("This thread is unavailable for pull request watches.")
            }
        }
        if result.watch == nil {
            throw WorkspaceError("This pull request is no longer open.")
        }
    }

    private func startPullRequestWatch(
        _ reference: GitHubPullRequestReference, in key: ThreadKey, reader: GitHubReader,
        source: ThreadPullRequestLink.Source?, until: PullRequestWatchUntil?, origin: PullRequestWatchOrigin,
        validate: GitHubAgentPullRequests.BeforeWrite
    ) async throws -> (watch: ThreadPullRequestWatch?, details: GitHubPullRequestDetails?) {
        try validate()
        let automatic = origin == .automatic
        if var watch = pullRequestThread(key)?.thread.pullRequestWatches?.first(where: { $0.reference == reference }) {
            let original = watch
            if let until { watch.until = until }
            // The agent asked to hear of every change, whoever started the watch.
            if origin == .agent {
                watch.automatic = nil
                watch.manual = nil
            }
            if watch != original {
                try savePullRequestThread(key) { thread in
                    guard let index = thread.pullRequestWatches?.firstIndex(where: { $0.id == watch.id }) else { return }
                    thread.pullRequestWatches?[index] = watch
                }
            }
            startPullRequestWatchLoop()
            return (watch, nil)
        }

        let target = PullRequestWatchTarget(thread: key, reference: reference)
        let originalLink = pullRequestThread(key)?.thread.pullRequestLinks.first { $0.reference == reference }
        let registration = UUID()
        startingPullRequestWatches[target] = registration
        defer {
            if startingPullRequestWatches[target] == registration { startingPullRequestWatches[target] = nil }
        }
        let service = GitHubAgentPullRequests(reader: reader, repository: reference.repository)
        let startedAt = (automatic ? originalLink?.linkedAt : nil) ?? now()
        let snapshot = try await service.watchSnapshot(reference, requireFeedback: true)
        try validate()
        guard startingPullRequestWatches[target] == registration,
              let thread = pullRequestThread(key)?.thread else { throw CancellationError() }
        if let originalLink {
            guard thread.pullRequestLinks.contains(where: {
                $0.reference == reference && $0.registrationID == originalLink.registrationID
            }) else { throw CancellationError() }
        }
        let baseline = automatic ? originalLink?.pendingAutomaticWatch?.baseline : nil
        let watch = snapshot.details.pullRequest.state.uppercased() == "OPEN"
            ? ThreadPullRequestWatch(id: registration, reference: reference, until: until ?? .checks,
                                     cursor: .init(snapshot, now: startedAt, linkBaseline: baseline),
                                     automatic: automatic ? true : nil, manual: origin == .manual ? true : nil)
            : nil
        if watch != nil || originalLink?.pendingAutomaticWatch != nil {
            try savePullRequestThread(key) { thread in
                thread.setPullRequestLink(snapshot.details, source: source, at: now())
                thread.clearPendingPullRequestWatches([reference])
                if let watch { thread.pullRequestWatches = (thread.pullRequestWatches ?? []) + [watch] }
            }
        }
        startPullRequestWatchLoop()
        return (watch, snapshot.details)
    }

    private func removePullRequest(_ reference: GitHubPullRequestReference, from key: ThreadKey,
                                   unlink: Bool, dismiss: Bool = false) throws {
        try savePullRequestThread(key) {
            if unlink { $0.removePullRequestLinks([reference], inferred: dismiss ? [reference] : []) }
            else { $0.stopPullRequestWatches([reference]) }
        }
        startingPullRequestWatches[.init(thread: key, reference: reference)] = nil
    }

    func isWatchingPullRequest(_ reference: GitHubPullRequestReference, in scope: ThreadGitHubScope) -> Bool {
        let key = ThreadKey(projectID: scope.projectID, threadID: scope.threadID)
        guard let thread = pullRequestThread(key)?.thread else { return false }
        return thread.pullRequestWatches?.contains { $0.reference == reference } == true ||
            thread.pullRequestLinks.contains { $0.reference == reference && $0.pendingAutomaticWatch != nil }
    }

    private func pullRequestThread(_ key: ThreadKey) -> (project: Project, thread: Conversation)? {
        guard let project = workspace.projects.first(where: { $0.id == key.projectID && $0.detached != true }),
              let thread = project.conversations.first(where: { $0.id == key.threadID && !$0.archived }),
              thread.importedPiSessionID == nil, thread.worktreeLaunch == nil,
              !thread.workingLocation.needsWorktree else { return nil }
        return (project, thread)
    }

    private func savePullRequestThread(_ key: ThreadKey, navigation: NavigationChange = .replace,
                                       watchNewLinks: Bool = false, _ edit: (inout Conversation) -> Void) throws {
        guard let p = workspace.projects.firstIndex(where: { $0.id == key.projectID }),
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == key.threadID }) else {
            throw WorkspaceError("This pull request's thread is unavailable.")
        }
        var updated = workspace
        edit(&updated.projects[p].conversations[t])
        let starts = watchNewLinks ? markNewPullRequestWatches(in: &updated, project: p, thread: t).links : []
        try persist(updated, navigation: navigation)
        startPendingPullRequestWatches(starts, in: key)
    }

    private func appToolTurnIsRunning(_ key: ThreadKey, turnID: UUID, worker: any PiConnection) -> Bool {
        if process === worker {
            return connectedThread == key && phase == .running && activeTurnID == turnID
        }
        guard let parked = parkedTurns[key.threadID] else { return false }
        return parked.worker === worker && parked.thread == key && parked.phase == .running && parked.turnID == turnID
    }

    private func receivePullRequestTool(_ request: PullRequestToolRequest, for key: ThreadKey, from worker: any PiConnection) {
        guard request.threadID == key.threadID, pullRequestCalls[request.requestID] == nil,
              appToolTurnIsRunning(key, turnID: request.turnID, worker: worker) else { return }

        let task = Task { [weak self, weak worker] in
            guard let self, let worker else { return }
            defer { self.pullRequestCalls[request.requestID] = nil }
            let result: PullRequestToolResult
            do {
                let value = try await self.runPullRequestTool(request, key: key, worker: worker)
                let data = try JSONSerialization.data(withJSONObject: value)
                guard data.count <= 2 * 1024 * 1024 else { throw GitHubReader.ReadError.responseTooLarge }
                result = .init(requestID: request.requestID, threadID: key.threadID, turnID: request.turnID,
                               resultJSON: String(decoding: data, as: UTF8.self), error: nil)
            } catch is CancellationError {
                return
            } catch {
                result = .init(requestID: request.requestID, threadID: key.threadID, turnID: request.turnID,
                               resultJSON: nil, error: error.localizedDescription)
            }
            guard !Task.isCancelled, self.appToolTurnIsRunning(key, turnID: request.turnID, worker: worker) else { return }
            try? worker.send(result)
        }
        pullRequestCalls[request.requestID] = (request, task)
    }

    private func cancelPullRequestCall(_ id: UUID) {
        guard let call = pullRequestCalls[id] else { return }
        call.1.cancel()
        cancelAppToolApproval(id, threadID: call.0.threadID)
    }

    private func cancelAppToolApproval(_ id: UUID, threadID: UUID) {
        guard let continuation = appToolApprovals.removeValue(forKey: id.uuidString) else { return }
        if pendingToolApproval?.requestID == id.uuidString { pendingToolApproval = nil }
        if let turn = parkedTurns[threadID], turn.approval?.requestID == id.uuidString {
            turn.approval = nil
            backgroundTurns[threadID] = turn.status
            syncThreadPanel(threadID)
        }
        continuation.resume(returning: false)
    }

    private func cancelPullRequestCalls(for threadID: UUID?) {
        guard let threadID else { return }
        for (id, call) in pullRequestCalls where call.0.threadID == threadID { cancelPullRequestCall(id) }
    }

    private func cancelPullRequestTool(_ cancellation: PullRequestToolCancellation, threadID: UUID) {
        guard let existing = pullRequestCalls[cancellation.requestID]?.0,
              existing.threadID == threadID, cancellation.threadID == threadID,
              existing.turnID == cancellation.turnID else { return }
        cancelPullRequestCall(cancellation.requestID)
    }

    private func approvePullRequestTool(_ request: PullRequestToolRequest, key: ThreadKey, worker: any PiConnection,
                                        target: String) async -> Bool {
        let id = request.requestID.uuidString
        let approval = ToolApproval(requestID: id, threadID: key.threadID, turnID: request.turnID,
                                    tool: request.name, details: "\(target)\n\n\(request.argumentsJSON)")
        return await approveAppTool(approval, key: key, worker: worker)
    }

    private func approveAppTool(_ approval: ToolApproval, key: ThreadKey, worker: any PiConnection) async -> Bool {
        let id = approval.requestID
        return await withCheckedContinuation { continuation in
            guard !Task.isCancelled, appToolTurnIsRunning(key, turnID: approval.turnID, worker: worker) else {
                continuation.resume(returning: false)
                return
            }
            if process === worker, pendingToolApproval == nil {
                appToolApprovals[id] = continuation
                pendingToolApproval = approval
                wakeForRuntimeRequest()
            } else if let turn = parkedTurns[key.threadID], turn.worker === worker, turn.approval == nil {
                appToolApprovals[id] = continuation
                turn.approval = approval
                backgroundTurns[key.threadID] = turn.status
                syncThreadPanel(key.threadID)
                wakeThread(key)
            } else {
                continuation.resume(returning: false)
            }
        }
    }

    private func runPullRequestTool(_ request: PullRequestToolRequest, key: ThreadKey, worker: any PiConnection)
        async throws -> [String: Any] {
        guard let state = pullRequestThread(key) else { throw WorkspaceError("This thread's checkout is unavailable.") }
        if let issueTool = IssueTool(rawValue: request.name) {
            return try await runIssueTool(issueTool, request: request, key: key, worker: worker, owner: state)
        }
        guard let tool = PullRequestTool(rawValue: request.name) else { throw WorkspaceError("Unknown pull request action.") }
        let args: PullRequestToolArguments = try request.arguments()
        if tool == .listLinks { return try listAgentPullRequestLinks(state.thread, args: args) }
        let directory = state.thread.workingLocation.directory(in: state.project)
        let reader = makeGitHubReader(directory)
        let repository = try await reader.repository()
        let service = GitHubAgentPullRequests(reader: reader, repository: repository)
        if tool == .list { return try await service.list(args) }
        let createTarget = tool == .create ? try await service.createTarget(args) : nil
        let reference: GitHubPullRequestReference?
        switch tool {
        case .create, .linkBatch, .unlinkBatch, .writeGuides:
            reference = nil
        case .readGuide:
            reference = try args.target.reference(in: repository)
        default:
            reference = try await service.reference(for: args)
        }
        let stack: GitHubPullRequestStack?
        if tool == .merge, args.stack == true, let reference {
            stack = try await service.mergeStack(for: reference, input: args)
        } else {
            stack = nil
        }

        let parked = parkedTurns[key.threadID]
        let connectionPermission = process === worker ? connectedPermission : parked?.permission
        let provider = process === worker ? connectedModel?.provider : parked?.model?.provider
        let currentPermission = resolvedPermission(in: state.project, thread: state.thread, provider: provider)
        let permission = currentPermission.limited(by: connectionPermission ?? .supervised)
        let validateTurn: GitHubAgentPullRequests.BeforeWrite = {
            try Task.checkCancellation()
            guard self.appToolTurnIsRunning(key, turnID: request.turnID, worker: worker),
                  let current = self.pullRequestThread(key),
                  self.resolvedPermission(in: current.project, thread: current.thread, provider: provider) == currentPermission,
                  current.thread.workingLocation.directory(in: current.project) == directory else {
                throw WorkspaceError("The owning thread's checkout or access changed. Retry the tool.")
            }
        }
        if tool.needsApproval {
            guard state.thread.delegatedInteractionMode != .plan else {
                throw WorkspaceError("This tool requires Default interaction mode.")
            }
            try validateTurn()
            if permission != .fullAccess, workspace.asksApproval(forTool: tool.rawValue) {
                let target = stack.map { stack in
                    stack.mergeLayers.map { "#\($0.number) at \($0.headOID ?? "")" }.joined(separator: "\n")
                        + "\n" + stack.reference.url.absoluteString
                } ?? reference?.url.absoluteString ?? createTarget.map {
                    "\(repository.cliName)  \($0.branch) → \($0.base)\nCommit \($0.head)"
                } ?? repository.cliName
                guard await approvePullRequestTool(request, key: key, worker: worker, target: target) else {
                    throw WorkspaceError("The pull request change was declined.")
                }
            }
            try validateTurn()
            _ = try await reader.repository(matching: repository)
        }
        if let createTarget {
            let result = try await service.create(args, target: createTarget, beforeWrite: validateTurn)
            try validateTurn()
            try savePullRequestThread(key, watchNewLinks: true) {
                $0.setPullRequestLink(result.0, source: result.created ? .created : .agent, at: now())
            }
            return service.representation(result.0).merging(["created": result.created]) { _, created in created }
        }
        switch tool {
        case .linkBatch:
            return try await linkAgentPullRequests(args, key: key, service: service, validateTurn: validateTurn)
        case .unlinkBatch:
            return try unlinkAgentPullRequests(args, key: key, repository: repository, validateTurn: validateTurn)
        case .writeGuides:
            return try await writeAgentPullRequestGuides(args, service: service,
                                                        inheritedModel: modelSettings(for: state.thread, in: state.project),
                                                        validateTurn: validateTurn)
        default:
            break
        }
        guard let reference else { throw WorkspaceError("A pull request target is required.") }
        switch tool {
        case .read:
            let result = try await service.read(reference, input: args)
            if (try? validateTurn()) != nil { refreshAgentPullRequestLink(result.details, key: key) }
            return result.value
        case .readGuide:
            let details = try await reader.linkedPullRequestDetails(for: reference)
            loadPullRequestGuide(for: reference)
            return agentPullRequestGuideResult(details)
        case .logs, .rerun:
            return try await service.checks(reference, input: args, beforeRerun: tool == .rerun ? validateTurn : nil)
        case .update, .review, .respond, .merge:
            let result = try await service.mutate(tool, reference: reference, input: args, stack: stack, beforeWrite: validateTurn)
            repositoryRevision += 1
            if (try? validateTurn()) != nil { refreshAgentPullRequestLink(result.details, key: key) }
            return result.value
        case .link:
            let details = try await reader.linkedPullRequestDetails(for: reference)
            _ = try await reader.repository(matching: repository)
            try validateTurn()
            let alreadyLinked = pullRequestThread(key)?.thread.pullRequestLinks.contains { $0.reference == reference } == true
            try savePullRequestThread(key, watchNewLinks: true) { $0.setPullRequestLink(details, source: .agent, at: now()) }
            return service.representation(details).merging(["alreadyLinked": alreadyLinked]) { _, value in value }
        case .unlink, .unwatch:
            try validateTurn()
            let scope = ThreadGitHubScope(project: state.project, thread: state.thread)
            let dismiss = branchLinks(in: scope).contains { $0.reference == reference }
            try removePullRequest(reference, from: key, unlink: tool == .unlink, dismiss: dismiss)
            return ["url": reference.url.absoluteString, "watching": false]
        case .watch:
            let result = try await startPullRequestWatch(reference, in: key, reader: reader, source: .agent,
                                                        until: args.until, origin: .agent, validate: validateTurn)
            var value = result.details.map(service.representation) ?? ["url": reference.url.absoluteString]
            value["watching"] = result.watch != nil
            if let watch = result.watch { value["waiting"] = watch.waiting }
            return value
        default:
            throw WorkspaceError("Unknown pull request action.")
        }
    }

    private func runIssueTool(_ tool: IssueTool, request: PullRequestToolRequest, key: ThreadKey,
                              worker: any PiConnection, owner: (project: Project, thread: Conversation)) async throws -> [String: Any] {
        let args: IssueToolArguments = try request.arguments()
        let targetKey: ThreadKey
        if let threadID = args.threadId, threadID != key.threadID {
            guard [.link, .unlink, .listLinks].contains(tool),
                  let project = workspace.projects.first(where: { $0.conversations.contains { $0.id == threadID } }) else {
                throw WorkspaceError(String(localized: "The target issue thread is unavailable."))
            }
            targetKey = .init(projectID: project.id, threadID: threadID)
        } else {
            targetKey = key
        }
        guard let target = pullRequestThread(targetKey) else {
            throw WorkspaceError(String(localized: "The target issue thread is unavailable."))
        }
        let projectID = args.projectId ?? target.project.id
        guard let project = workspace.projects.first(where: { $0.id == projectID }) else {
            throw WorkspaceError(String(localized: "The issue project is unavailable."))
        }
        let ownerDirectory = owner.thread.workingLocation.directory(in: owner.project)
        let targetDirectory = target.thread.workingLocation.directory(in: target.project)
        let directory = projectID == target.project.id ? targetDirectory : project.path
        let reader = makeGitHubReader(directory)
        let service = GitHubAgentIssues(reader: reader, projectID: projectID)
        if tool == .listLinks {
            return ["issues": target.thread.issueLinks.map { link in
                service.identity(link.reference).merging(["source": link.source?.rawValue ?? "manual", "title": link.title]) { _, new in new }
            }]
        }
        let repository: GitHubRepository?
        if tool == .read || tool == .link || tool == .unlink, args.url != nil {
            repository = tool == .read ? try? await reader.repository() : nil
        } else {
            repository = try await reader.repository()
        }
        if tool == .list, let repository { return try await service.list(args, in: repository) }
        let reference = tool == .create ? nil : try args.reference(in: repository)
        if tool == .read, let reference { return try await service.read(reference, writable: reference.repository == repository) }
        if tool == .comment || tool == .state, reference?.repository != repository {
            throw WorkspaceError(String(localized: "Writing is available for issues in the selected checkout’s GitHub repository."))
        }

        let parked = parkedTurns[key.threadID]
        let connectionPermission = process === worker ? connectedPermission : parked?.permission
        let provider = process === worker ? connectedModel?.provider : parked?.model?.provider
        let ownerPermission = resolvedPermission(in: owner.project, thread: owner.thread, provider: provider)
        let targetPermission = targetKey == key ? ownerPermission : resolvedPermission(in: target.project, thread: target.thread)
        let permission = ownerPermission.limited(by: connectionPermission ?? .supervised)
        let separateProject = projectID != owner.project.id
        let projectPermission = workspace.resolvePermission(for: provider, in: project).mode
        let validate: @MainActor () throws -> Void = {
            try Task.checkCancellation()
            guard self.appToolTurnIsRunning(key, turnID: request.turnID, worker: worker),
                  let liveOwner = self.pullRequestThread(key), let liveTarget = self.pullRequestThread(targetKey),
                  let liveProject = self.workspace.projects.first(where: { $0.id == projectID }),
                  liveOwner.thread.workingLocation.directory(in: liveOwner.project) == ownerDirectory,
                  liveTarget.thread.workingLocation.directory(in: liveTarget.project) == targetDirectory,
                  self.resolvedPermission(in: liveOwner.project, thread: liveOwner.thread, provider: provider) == ownerPermission,
                  targetKey == key || self.resolvedPermission(in: liveTarget.project, thread: liveTarget.thread) == targetPermission,
                  !separateProject || self.workspace.resolvePermission(for: provider, in: liveProject).mode == projectPermission,
                  liveProject.path == project.path else {
                throw GitHubIssueWriteError.selectionChanged
            }
        }
        let creation = tool == .create ? try GitHubIssueCreation(args) : nil
        if let scope = args.scope, tool == .create,
           GitHubRepository(nameWithOwner: scope.trimmingCharacters(in: .whitespacesAndNewlines)) != repository {
            throw WorkspaceError(String(localized: "Use the selected checkout’s GitHub repository as the issue scope."))
        }
        if tool.needsApproval {
            try validate()
            guard owner.thread.delegatedInteractionMode != .plan else {
                throw WorkspaceError("This tool requires Default interaction mode.")
            }
            if permission != .fullAccess || targetPermission != .fullAccess || (separateProject && projectPermission != .fullAccess),
               workspace.asksApproval(forTool: tool.rawValue) {
                var approvalTarget = reference?.url.absoluteString ?? repository?.cliName ?? directory
                if tool == .link || tool == .unlink {
                    approvalTarget += "\n" + target.thread.title + " (\(target.thread.id.uuidString))"
                }
                guard await approvePullRequestTool(request, key: key, worker: worker, target: approvalTarget) else {
                    throw WorkspaceError(String(localized: "The issue change was declined."))
                }
            }
            try validate()
            if let repository { _ = try await reader.repository(matching: repository) }
        }
        if let creation, let repository {
            let created = try await createAgentIssue(creation, in: repository, via: reader, validate: validate)
            gitHubIssueSessions.issueListChanged(in: repository)
            return service.identity(created)
        }
        guard let reference else { throw GitHubReader.ReadError.invalidResponse(.issues) }
        var result = service.identity(reference)
        switch tool {
        case .link:
            let details = try await reader.linkedIssueDetails(for: reference)
            if let repository { _ = try await reader.repository(matching: repository) }
            try validate()
            let alreadyLinked = self.pullRequestThread(targetKey)?.thread.issueLinks.contains { $0.reference == reference } == true
            if !alreadyLinked {
                try savePullRequestThread(targetKey) { thread in
                    thread.linkedIssues = thread.issueLinks + [.init(reference: reference, title: details.title, source: .agent)]
                }
            }
            result["alreadyLinked"] = alreadyLinked
        case .unlink:
            try validate()
            let wasLinked = self.pullRequestThread(targetKey)?.thread.issueLinks.contains { $0.reference == reference } == true
            if wasLinked {
                try savePullRequestThread(targetKey) { thread in
                    let remaining = thread.issueLinks.filter { $0.reference != reference }
                    thread.linkedIssues = remaining.isEmpty ? nil : remaining
                }
            }
            result["wasLinked"] = wasLinked
        case .comment, .state:
            let before = try await reader.issueSnapshot(for: reference)
            let change: GitHubIssueChange
            if tool == .comment {
                change = .comment(args.body ?? "")
            } else {
                let states = try await reader.issueStatuses(for: reference, issueID: before.activity.id)
                let wanted = args.state?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let state = states.states.first(where: { $0.name == wanted }) else {
                    throw WorkspaceError(String(localized: "Choose an issue state returned by read_issue."))
                }
                change = .state(state)
            }
            try validate()
            try await gitHubIssueSessions.session(for: reference).perform(change, expectedID: before.activity.id, via: reader) {
                (try? validate()) != nil
            }
        default:
            throw GitHubReader.ReadError.invalidResponse(.issues)
        }
        return result
    }

    private func createAgentIssue(_ input: GitHubIssueCreation, in repository: GitHubRepository, via reader: GitHubReader,
                                  validate: @escaping @MainActor () throws -> Void) async throws -> GitHubIssueReference {
        guard let store else { throw WorkspaceError("Could not open the workspace.") }
        guard activeIssueCreations.insert(repository).inserted else { throw GitHubIssueWriteError.writeInProgress }
        defer { activeIssueCreations.remove(repository) }
        if let pending = try store.pendingIssueCreation(input, in: repository) {
            let confirmed = try await reader.reconcileIssueCreation(pending, in: repository)
            _ = try await reader.repository(matching: repository)
            try validate()
            try store.setPendingIssueCreation(nil, input: input, in: repository)
            return confirmed
        }
        let baseline = try await reader.issueCreationBaseline(in: repository)
        let pending = PendingIssueCreation(input: input, viewerID: baseline.viewerID, previousNumber: baseline.number)
        _ = try await reader.repository(matching: repository)
        var recorded = false
        let created: GitHubIssueReference
        do {
            created = try await reader.createIssue(input, in: repository) {
                try validate()
                try store.setPendingIssueCreation(pending, input: input, in: repository)
                recorded = true
            }
        } catch GitHubIssueWriteError.acknowledgementLost where recorded {
            do {
                created = try await reader.reconcileIssueCreation(pending, in: repository)
            } catch {
                throw GitHubIssueWriteError.creationUnconfirmed
            }
        } catch {
            if recorded { try store.setPendingIssueCreation(nil, input: input, in: repository) }
            throw error
        }
        try store.setPendingIssueCreation(nil, input: input, in: repository)
        return created
    }

    private struct AgentPullRequestLinkCursor: Codable {
        let threadID: UUID
        let states: Set<ThreadPullRequestState>?
        let after: GitHubPullRequestReference
    }

    private func listAgentPullRequestLinks(_ thread: Conversation, args: PullRequestToolArguments) throws -> [String: Any] {
        let states = args.states.map(Set.init)
        let links = thread.pullRequestLinks.filter { link in
            states?.contains(link.snapshot?.toolState ?? .open) ?? true
        }
        let start: Int
        if let token = args.cursor {
            let cursor = try GitHubAgentPullRequests.decodeCursor(AgentPullRequestLinkCursor.self, token)
            guard cursor.threadID == thread.id, cursor.states == states,
                  let index = links.firstIndex(where: { $0.reference == cursor.after }) else {
                throw GitHubAgentPullRequests.invalidCursor
            }
            start = index + 1
        } else {
            start = 0
        }
        let page = links.dropFirst(start).prefix(100)
        let entries = page.map { link -> [String: Any] in
            let watch = thread.pullRequestWatches?.first { $0.reference == link.reference }
            return GitHubAgentPullRequests.identity(link.reference).merging([
                "title": link.title, "watching": watch != nil || link.pendingAutomaticWatch != nil,
                "waiting": watch?.waiting ?? (link.pendingAutomaticWatch != nil),
                "state": link.snapshot?.toolState?.rawValue as Any? ?? NSNull(),
                "headBranch": link.snapshot?.headBranch as Any? ?? NSNull(),
                "baseBranch": link.snapshot?.baseBranch as Any? ?? NSNull(),
                "isDraft": link.snapshot?.isDraft as Any? ?? NSNull(),
            ]) { _, value in value }
        }
        let next: String?
        if let last = page.last, start + page.count < links.count {
            next = try GitHubAgentPullRequests.encodeCursor(AgentPullRequestLinkCursor(
                threadID: thread.id, states: states, after: last.reference
            ))
        } else {
            next = nil
        }
        return ["pullRequests": entries, "nextCursor": next as Any? ?? NSNull()]
    }

    private func linkAgentPullRequests(_ args: PullRequestToolArguments, key: ThreadKey, service: GitHubAgentPullRequests,
                                       validateTurn: GitHubAgentPullRequests.BeforeWrite) async throws -> [String: Any] {
        guard let urls = args.urls, (1...100).contains(urls.count) else {
            throw WorkspaceError("Pass between 1 and 100 pull request URLs.")
        }
        var references: [GitHubPullRequestReference] = []
        var invalidURLs: [String] = []
        var seen: Set<GitHubPullRequestReference> = []
        for url in urls {
            let target = PullRequestToolTarget(url: url, number: nil, repository: nil, host: nil)
            if let reference = try? target.reference(in: service.repository) {
                if seen.insert(reference).inserted { references.append(reference) }
            } else {
                invalidURLs.append(url)
            }
        }

        var resolved: [GitHubPullRequestReference: ThreadPullRequestLink] = [:]
        for link in pullRequestThread(key)?.thread.pullRequestLinks ?? [] {
            resolved[link.reference] = link
        }
        var errors: [GitHubPullRequestReference: String] = [:]
        for reference in references where resolved[reference] == nil {
            try validateTurn()
            do {
                let details = try await service.reader.linkedPullRequestDetails(for: reference)
                resolved[reference] = ThreadPullRequestLink(details, source: .agent, at: now())
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                errors[reference] = error.localizedDescription
            }
        }

        _ = try await service.reader.repository(matching: service.repository)
        try validateTurn()
        let existing = Set(pullRequestThread(key)?.thread.pullRequestLinks.map(\.reference) ?? [])
        let alreadyLinked = references.filter { existing.contains($0) }
        let toLink = references.filter { !existing.contains($0) }
        let links = toLink.compactMap { resolved[$0] }
        if !links.isEmpty {
            try savePullRequestThread(key, watchNewLinks: true) { thread in
                thread.linkedPullRequests = thread.pullRequestLinks + links
                thread.restoreDismissedPullRequests(links.map(\.reference))
            }
        }
        let failures = toLink.compactMap { reference -> [String: Any]? in
            guard let detail = errors[reference] else { return nil }
            return GitHubAgentPullRequests.identity(reference).merging(["detail": detail]) { _, value in value }
        }
        func group(_ references: [GitHubPullRequestReference]) -> [[String: Any]] {
            guard !references.isEmpty else { return [] }
            return [["host": "github.com", "repository": service.repository.slug, "numbers": references.map(\.number)]]
        }
        var result: [String: Any] = ["linked": group(links.map(\.reference)), "alreadyLinked": group(alreadyLinked),
                                     "linkedCount": links.count + alreadyLinked.count]
        if !invalidURLs.isEmpty { result["invalidUrls"] = invalidURLs }
        if !failures.isEmpty { result["failed"] = failures }
        return result
    }

    private func unlinkAgentPullRequests(_ args: PullRequestToolArguments, key: ThreadKey, repository: GitHubRepository,
                                         validateTurn: GitHubAgentPullRequests.BeforeWrite) throws -> [String: Any] {
        guard let states = args.states, (1...3).contains(states.count) else {
            throw WorkspaceError("Pass one or more pull request states.")
        }
        try validateTurn()
        guard let links = pullRequestThread(key)?.thread.pullRequestLinks else {
            throw WorkspaceError("This pull request's thread is unavailable.")
        }
        let matching = links.filter { link in
            link.reference.repository == repository && link.snapshot?.toolState.map(states.contains) == true
        }
        let targets = Set(matching.map(\.reference))
        let remaining = links.filter { !targets.contains($0.reference) }
        if !matching.isEmpty {
            let inferred = gitHubScope.flatMap { scope -> Set<GitHubPullRequestReference>? in
                guard scope.projectID == key.projectID, scope.threadID == key.threadID else { return nil }
                return targets.intersection(branchLinks(in: scope).map(\.reference))
            } ?? []
            try savePullRequestThread(key) { thread in
                thread.removePullRequestLinks(targets, inferred: inferred)
            }
            for reference in targets { startingPullRequestWatches[.init(thread: key, reference: reference)] = nil }
        }
        let groups: [[String: Any]] = Set(states).sorted { $0.rawValue < $1.rawValue }.compactMap { state in
            let numbers = matching.filter { $0.snapshot?.toolState == state }.map { $0.reference.number }
            guard !numbers.isEmpty else { return nil }
            return ["host": "github.com", "repository": repository.slug, "state": state.rawValue, "numbers": numbers]
        }
        return ["unlinked": groups, "unlinkedCount": matching.count, "remaining": remaining.count]
    }

    private func refreshAgentPullRequestLink(_ details: GitHubPullRequestDetails, key: ThreadKey) {
        let current = ThreadPullRequestLink(details)
        guard let existing = pullRequestThread(key)?.thread.pullRequestLinks.first(where: { $0.reference == current.reference }),
              existing.snapshot != current.snapshot || existing.title != current.title else { return }
        try? savePullRequestThread(key) { $0.setPullRequestLink(details) }
    }

    private func writeAgentPullRequestGuides(
        _ args: PullRequestToolArguments, service: GitHubAgentPullRequests, inheritedModel: ModelSettings,
        validateTurn: GitHubAgentPullRequests.BeforeWrite
    ) async throws -> [String: Any] {
        guard let targets = args.pullRequests, (1...20).contains(targets.count) else {
            throw WorkspaceError("Pass between 1 and 20 pull requests.")
        }
        let (config, instructions) = try preparePullRequestGuide(inheriting: inheritedModel)
        var outcomes: [[String: Any]] = []
        for target in targets {
            try validateTurn()
            var identity = target.suppliedIdentity
            do {
                let reference = try target.reference(in: service.repository)
                identity = GitHubAgentPullRequests.identity(reference)
                let details = try await service.reader.linkedPullRequestDetails(for: reference)
                _ = try await service.reader.repository(matching: service.repository)
                try validateTurn()
                guard pullRequestGuideSettings.isEnabled else { throw PullRequestGuideError.disabled }
                identity["outcome"] = try startAgentPullRequestGuide(reader: service.reader, details: details,
                                                                     config: config, instructions: instructions)
                identity["detail"] = NSNull()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try validateTurn()
                identity["outcome"] = "failed"
                identity["detail"] = error.localizedDescription
            }
            outcomes.append(identity)
        }
        return ["guides": outcomes]
    }

    private func agentPullRequestGuideResult(_ details: GitHubPullRequestDetails) -> [String: Any] {
        let state = pullRequestGuides[details.reference]
        var result = GitHubAgentPullRequests.identity(details.reference)
        result["currentHeadSha"] = details.headOID
        result["stale"] = state?.guide.map { $0.headOID != details.headOID } ?? false
        result["guide"] = NSNull()
        let date = ISO8601DateFormatter()
        if let guide = state?.guide {
            let stops = guide.stops.map { stop -> [String: Any] in
                ["title": stop.title, "summary": stop.summary,
                 "attention": stop.attention.map { ["kind": $0.kind.rawValue, "note": $0.note] } as Any? ?? NSNull(),
                 "excerpts": stop.excerpts.map { excerpt in
                    ["path": excerpt.anchor.path, "side": excerpt.anchor.side.rawValue, "start": excerpt.anchor.start,
                     "end": excerpt.anchor.end, "caption": excerpt.anchor.caption] as [String: Any]
                 },
                 "files": stop.files.map { ["path": $0.path, "note": $0.note] },
                 "notes": stop.notes.map { ["path": $0.path, "line": $0.line, "title": $0.title, "body": $0.body] as [String: Any] },
                 "questions": stop.questions]
            }
            result["guide"] = ["headSha": guide.headOID, "generatedAt": date.string(from: guide.generatedAt),
                               "modelSelection": ["instanceId": guide.model.provider.rawValue, "model": guide.model.model],
                               "stops": stops, "limitedContext": guide.limitedContext] as [String: Any]
        }
        let changedAt = state?.runUpdatedAt.map(date.string(from:)) ?? date.string(from: now())
        switch state?.run ?? .idle {
        case .idle:
            result["run"] = NSNull()
        case .running(let head):
            result["run"] = ["_tag": "Running", "headSha": head, "startedAt": changedAt]
        case .failed(let error, let head):
            result["run"] = ["_tag": "Failed", "headSha": head ?? details.headOID, "failedAt": changedAt,
                             "detail": error.localizedDescription]
        }
        return result
    }

    private static let pullRequestRefreshSeconds = 45

    private enum StackRead {
        case missing, unavailable
        case found([ThreadPullRequestLink])
    }

    private func pullRequestDiscoveryCheckout(in scope: ThreadGitHubScope) -> ThreadPullRequestDiscoveryRequest.Checkout {
        .init(scope: scope, selectionRevision: threadSelectionRevision, repositoryRevision: repositoryRevision)
    }

    func pullRequestDiscoveryRequest(in scope: ThreadGitHubScope) -> ThreadPullRequestDiscoveryRequest? {
        guard scope == gitHubScope, let thread = conversation, !thread.archived else { return nil }
        return .init(checkout: pullRequestDiscoveryCheckout(in: scope), links: thread.pullRequestLinks.map(\.reference))
    }

    private func branchLinks(in scope: ThreadGitHubScope) -> [ThreadPullRequestLink] {
        guard scope == gitHubScope, let discovery = discoveredBranchLinks,
              discovery.checkout == pullRequestDiscoveryCheckout(in: scope) else { return [] }
        return discovery.links
    }

    func selectedPullRequestLinks(in scope: ThreadGitHubScope) -> [ThreadPullRequestLink] {
        guard scope == gitHubScope, let thread = conversation else { return [] }
        let links = thread.pullRequestLinks
        let existing = Set(links.map(\.reference)).union(thread.dismissedPullRequests ?? [])
        return links + branchLinks(in: scope).filter { !existing.contains($0.reference) }
    }

    func discoverSelectedPullRequests(_ request: ThreadPullRequestDiscoveryRequest) async {
        let scope = request.checkout.scope
        guard !Task.isCancelled, request == pullRequestDiscoveryRequest(in: scope), let thread = conversation else { return }
        if discoveredBranchLinks?.checkout != request.checkout {
            var links: [ThreadPullRequestLink] = []
            if scope.canReadRepository, project?.isScratch == false, thread.worktreeLaunch == nil,
               let details = await lookUpBranchPullRequest(request.checkout, thread: thread) {
                guard !Task.isCancelled, request.checkout == pullRequestDiscoveryRequest(in: scope)?.checkout else { return }
                if let current = conversation, current.ownsBranchPullRequest(.init(details, at: now())) {
                    links = [.init(details, source: .branch, at: now())]
                    // A worktree is the thread's own checkout. The project checkout's branch can be anyone's, so a
                    // thread there keeps the pull request only when its own turn ends on that branch.
                    if case .worktree = current.workingLocation {
                        keepBranchPullRequest(details, key: ThreadKey(projectID: scope.projectID, threadID: scope.threadID),
                                              scope: scope)
                    }
                }
            }
            guard !Task.isCancelled, request.checkout == pullRequestDiscoveryRequest(in: scope)?.checkout else { return }
            discoveredBranchLinks = (request.checkout, links)
            startPullRequestWatchLoop()
        }
        guard request == pullRequestDiscoveryRequest(in: scope) else { return }
        if pullRequestStackReads?.checkout != request.checkout {
            pullRequestStackReads = (request.checkout, [:])
        }

        let branch = branchLinks(in: scope).first
        let anchors = request.links + [branch?.reference].compactMap { $0 }.filter {
            thread.dismissedPullRequests?.contains($0) != true
        }
        let reader = linkedGitHubReader(in: scope)
        for reference in anchors where pullRequestStackReads?.results[reference] == nil {
            let read: StackRead
            do {
                read = try await reader.pullRequestStack(for: reference).map { .found($0.threadLinks()) } ?? .missing
            } catch {
                read = .unavailable
            }
            guard !Task.isCancelled, request.checkout == pullRequestDiscoveryRequest(in: scope)?.checkout else { return }
            pullRequestStackReads?.results[reference] = read
            if case .found(let layers) = read {
                for layer in layers { pullRequestStackReads?.results[layer.reference] = read }
            }
            guard request == pullRequestDiscoveryRequest(in: scope) else { return }
        }
        guard let current = conversation, let results = pullRequestStackReads?.results else { return }
        var discovered: [ThreadPullRequestLink] = []
        var discoveredReferences: Set<GitHubPullRequestReference> = []
        for reference in request.links where !discoveredReferences.contains(reference) {
            if case .found(let layers) = results[reference] {
                discovered += layers.filter { discoveredReferences.insert($0.reference).inserted }
            }
        }
        let positions = Dictionary(uniqueKeysWithValues: discovered.map { ($0.reference, $0.stackPosition) })
        var links = current.pullRequestLinks.map { original in
            var link = original
            if let position = positions[link.reference] { link.stackPosition = position }
            if case .missing = results[link.reference] { link.stackPosition = nil }
            return link
        }
        if current.threadShelf != .settled {
            let existing = Set(request.links).union(current.dismissedPullRequests ?? [])
            links += discovered.filter { !existing.contains($0.reference) }.map { layer in
                var link = layer
                link.registrationID = UUID()
                link.linkedAt = now()
                return link
            }
        }
        if links != current.pullRequestLinks {
            let key = ThreadKey(projectID: scope.projectID, threadID: scope.threadID)
            try? savePullRequestThread(key, watchNewLinks: true) { $0.linkedPullRequests = links }
        }
        if var branch, case .found(let layers) = results[branch.reference] {
            branch.stackPosition = layers.first(where: { $0.reference == branch.reference })?.stackPosition
            let related = [branch] + layers.filter { $0.reference != branch.reference }
            if branchLinks(in: scope) != related { discoveredBranchLinks = (request.checkout, related) }
        }
    }

    private func lookUpBranchPullRequest(_ checkout: ThreadPullRequestDiscoveryRequest.Checkout,
                                         thread: Conversation) async -> GitHubPullRequestDetails? {
        if let lookup = branchPullRequestLookup, lookup.checkout == checkout { return await lookup.task.value }
        let reader = gitHubReader(in: checkout.scope)
        let exactCheckout: Bool
        if case .worktree = thread.workingLocation { exactCheckout = true } else { exactCheckout = false }
        let task = Task { try? await reader.trackedPullRequest(exactCheckout: exactCheckout) }
        branchPullRequestLookup = (checkout, task)
        return await task.value
    }

    /// T3 Code's branchPullRequest: the pull request found for the thread's branch stays with the thread, so the
    /// sidebar shows it, its status refreshes in the background, and its merge settles the thread. Drafts keep none,
    /// and a pull request removed from the thread is not added back.
    private func keepBranchPullRequest(_ details: GitHubPullRequestDetails, key: ThreadKey, scope: ThreadGitHubScope) {
        guard let current = pullRequestThread(key),
              ThreadGitHubScope(project: current.project, thread: current.thread) == scope else { return }
        let thread = current.thread
        guard thread.isDraft != true, thread.ownsBranchPullRequest(.init(details, at: now())),
              thread.dismissedPullRequests?.contains(details.reference) != true,
              !thread.pullRequestLinks.contains(where: { $0.reference == details.reference }) else { return }
        try? savePullRequestThread(key, watchNewLinks: true) { $0.setPullRequestLink(details, source: .branch, at: now()) }
    }

    /// A thread whose turn ended looks up its branch's pull request, as T3 Code's ThreadPullRequestService does after
    /// a thread's own events. The open thread in its own worktree already looks it up as it shows.
    private func discoverBranchPullRequest(_ key: ThreadKey) {
        guard let current = pullRequestThread(key), !current.project.isScratch, current.thread.isDraft != true else { return }
        let scope = ThreadGitHubScope(project: current.project, thread: current.thread)
        let exactCheckout: Bool
        if case .worktree = current.thread.workingLocation { exactCheckout = true } else { exactCheckout = false }
        guard scope.canReadRepository, !(exactCheckout && scope == gitHubScope) else { return }
        let reader = gitHubReader(in: scope)
        Task { [weak self] in
            guard let details = try? await reader.trackedPullRequest(exactCheckout: exactCheckout), let self else { return }
            self.keepBranchPullRequest(details, key: key, scope: scope)
            self.startPullRequestWatchLoop()
        }
    }

    func pullRequestStatus(for link: ThreadPullRequestLink) -> ThreadPullRequestStatus {
        let result = pullRequestStatuses[link.reference]
        if let snapshot = link.snapshot,
           snapshot.readAt > (result?.checkedAt ?? .distantPast) {
            return now().timeIntervalSince(snapshot.readAt) <= Double(Self.pullRequestRefreshSeconds)
                ? .current(snapshot) : .stale(snapshot)
        }
        if case .current(let snapshot) = result?.status,
           now().timeIntervalSince(snapshot.readAt) > Double(Self.pullRequestRefreshSeconds * 2) {
            return .stale(snapshot)
        }
        return result?.status ?? .pending
    }

    func loadSelectedPullRequestStatuses(in scope: ThreadGitHubScope) async {
        guard selectedPullRequestLinks(in: scope).contains(where: {
            guard pullRequestStatuses[$0.reference] == nil else { return false }
            if case .current = pullRequestStatus(for: $0) { return false }
            return true
        }) else { return }
        await pollPullRequestWatches()
    }

    private var needsPullRequestPolling: Bool {
        let preferences = workspace.threadPullRequests
        return gitHubScope.map { !selectedPullRequestLinks(in: $0).isEmpty } == true || workspace.projects.contains { project in
            project.detached != true && project.conversations.contains { thread in
                !thread.archived && (thread.pullRequestWatches?.contains {
                    $0.automatic != true || thread.isDraft != true
                } == true || thread.pullRequestWakes?.isEmpty == false || thread.showsOpenPullRequest ||
                    (!thread.workingLocation.needsWorktree && thread.worktreeLaunch == nil && thread.threadShelf != .settled &&
                        thread.pullRequestLinks.contains { $0.pendingAutomaticWatch != nil }) ||
                    (preferences.automaticSettlement && thread.threadShelf == .active && thread.isDraft != true &&
                        (preferences.inactivityDays != nil || !thread.pullRequestLinks.isEmpty)))
            }
        }
    }

    private func startPullRequestWatchLoop() {
        guard pullRequestWatchLoop == nil, needsPullRequestPolling else { return }
        pullRequestWatchLoop = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(Self.pullRequestRefreshSeconds)) } catch { return }
                guard let self else { return }
                guard self.needsPullRequestPolling else {
                    self.pullRequestWatchLoop = nil
                    return
                }
                await self.pollPullRequestWatches()
            }
        }
    }

    func pollPullRequestWatches(afterMerging merged: Set<GitHubPullRequestReference> = []) async {
        // A pre-merge poll may already have read these links. Run a fresh pass after it finishes.
        while let active = pullRequestPoll {
            guard !Task.isCancelled, !merged.isEmpty || !active.checksAllThreads else { return }
            await active.task.value
        }
        guard !Task.isCancelled else { return }
        let poll = Task {
            defer { pullRequestPoll = nil }
            await refreshPullRequestThreads(afterMerging: merged)
        }
        pullRequestPoll = (poll, merged.isEmpty)
        await withTaskCancellationHandler { await poll.value } onCancel: { poll.cancel() }
    }

    private func refreshPullRequestThreads(afterMerging merged: Set<GitHubPullRequestReference>) async {
        let preferences = workspace.threadPullRequests
        let selected = gitHubScope
        var detailsByReference: [GitHubPullRequestReference: (GitHubPullRequestDetails, ThreadPullRequestSnapshot)] = [:]
        var failedReads: [String: Set<GitHubPullRequestReference>] = [:]
        for project in workspace.projects where project.detached != true {
            for thread in project.conversations {
                guard !Task.isCancelled else { return }
                let scope = ThreadGitHubScope(project: project, thread: thread)
                let links = scope == selected ? selectedPullRequestLinks(in: scope) : thread.pullRequestLinks
                guard merged.isEmpty || links.contains(where: { merged.contains($0.reference) }) else { continue }
                let key = ThreadKey(projectID: project.id, threadID: thread.id)
                for link in links where link.pendingAutomaticWatch != nil && (merged.isEmpty || merged.contains(link.reference)) {
                    await startPendingPullRequestWatch(link, in: key)
                    guard !Task.isCancelled else { return }
                }
                let watches = pullRequestThread(key)?.thread.pullRequestWatches ?? []
                let settle = preferences.automaticSettlement && canAutoSettlePullRequestThread(thread)
                // The sidebar shows the thread's pull requests, so the open ones refresh even when it cannot settle.
                let refresh = thread.showsOpenPullRequest
                guard scope == selected || settle || refresh || !watches.isEmpty || thread.pullRequestWakes?.isEmpty == false
                else { continue }
                var snapshots: [GitHubPullRequestReference: ThreadPullRequestSnapshot] = [:]
                let reader = linkedGitHubReader(in: scope)
                for link in links {
                    let reference = link.reference
                    let watch = watches.first { $0.reference == reference }
                    guard scope == selected || settle || watch != nil || (refresh && link.isOpen),
                          isCurrentPullRequestLink(link, in: scope) else { continue }

                    if detailsByReference[reference] == nil, failedReads[scope.directory]?.contains(reference) != true {
                        let details = try? await reader.linkedPullRequestDetails(for: reference, includeMergeability: true)
                        guard !Task.isCancelled else { return }
                        guard isCurrentPullRequestLink(link, in: scope) else { continue }
                        if let details {
                            let snapshot = ThreadPullRequestSnapshot(details, at: now())
                            detailsByReference[reference] = (details, snapshot)
                            pullRequestStatuses[reference] = (.current(snapshot), snapshot.readAt)
                        } else {
                            failedReads[scope.directory, default: []].insert(reference)
                            let lastKnown = pullRequestStatus(for: link).snapshot
                            pullRequestStatuses[reference] = (lastKnown.map(ThreadPullRequestStatus.stale) ?? .unavailable, now())
                        }
                    }
                    guard let (details, snapshot) = detailsByReference[reference] else { continue }
                    snapshots[reference] = snapshot
                    if let watch { await advancePullRequestWatch(watch, with: details, key: key, scope: scope, reader: reader) }
                }
                guard !Task.isCancelled else { return }
                if settle || !snapshots.isEmpty {
                    updateLinkedPullRequestThread(key, scope: scope, originalLinks: thread.pullRequestLinks, snapshots: snapshots)
                }
                drainPullRequestWakes(key)
            }
        }
    }

    private func linkedPullRequestThread(in scope: ThreadGitHubScope) -> Conversation? {
        guard let project = workspace.projects.first(where: { $0.id == scope.projectID && $0.detached != true }),
              let thread = project.conversations.first(where: { $0.id == scope.threadID }),
              scope == ThreadGitHubScope(project: project, thread: thread),
              !thread.archived || scope == gitHubScope else { return nil }
        return thread
    }

    private func isCurrentPullRequestLink(_ link: ThreadPullRequestLink, in scope: ThreadGitHubScope) -> Bool {
        guard let thread = linkedPullRequestThread(in: scope) else { return false }
        if thread.pullRequestLinks.contains(link) { return true }
        return thread.dismissedPullRequests?.contains(link.reference) != true &&
            branchLinks(in: scope).contains(link)
    }

    private func advancePullRequestWatch(_ watch: ThreadPullRequestWatch, with details: GitHubPullRequestDetails,
                                         key: ThreadKey, scope: ThreadGitHubScope, reader: GitHubReader) async {
        let reference = watch.reference
        guard watch.automatic != true || pullRequestThread(key)?.thread.isDraft != true else { return }
        guard let snapshot = try? await GitHubAgentPullRequests(reader: reader, repository: reference.repository)
                .watchSnapshot(details, requireFeedback: false),
              !Task.isCancelled, let current = pullRequestThread(key),
              watch.automatic != true || current.thread.isDraft != true,
              scope == ThreadGitHubScope(project: current.project, thread: current.thread),
              current.thread.pullRequestLinks.contains(where: { $0.reference == reference }),
              current.thread.pullRequestWatches?.contains(watch) == true else { return }
        let preferences = workspace.threadPullRequests
        let next = watch.cursor.advance(snapshot, reference: reference, now: now()) {
            watch.reaction(to: $0, preferences: preferences)
        }
        guard next.cursor != watch.cursor || next.wake != nil || next.ended else { return }
        try? savePullRequestThread(key) { thread in
            if next.ended {
                thread.pullRequestWatches?.removeAll { $0.id == watch.id }
                if thread.pullRequestWatches?.isEmpty == true { thread.pullRequestWatches = nil }
            } else if let index = thread.pullRequestWatches?.firstIndex(where: { $0.id == watch.id }) {
                thread.pullRequestWatches?[index].cursor = next.cursor
            }
            if let wake = next.wake { thread.pullRequestWakes = (thread.pullRequestWakes ?? []) + [wake] }
        }
    }

    private func canAutoSettlePullRequestThread(_ thread: Conversation) -> Bool {
        guard !thread.archived, thread.threadShelf == .active, thread.isDraft != true, !thread.workingLocation.needsWorktree,
              thread.worktreeLaunch == nil, thread.composerSubmission == nil, thread.importedPiSessionID == nil,
              thread.snoozeStatus(at: now())?.isSnoozed != true,
              thread.composerText?.isEmpty != false, (thread.composerAttachments ?? []).isEmpty,
              (thread.queuedMessages ?? []).isEmpty, (thread.pullRequestWatches ?? []).isEmpty,
              !thread.pullRequestLinks.contains(where: { $0.pendingAutomaticWatch != nil }),
              (thread.pullRequestWakes ?? []).isEmpty, parkedTurns[thread.id] == nil,
              !delegatedTasks(for: thread.id).contains(where: { !$0.status.isTerminal || $0.needsDelivery }),
              thread.automationRun?.stage == nil || thread.automationRun?.stage == .finished ||
                  thread.automationRun?.stage == .declined || thread.automationRun?.stage == .failed,
              !TerminalSessionView.hasRunningJobs(in: thread.id),
              pendingAttachmentImports[attachmentTarget(for: thread.id)] == nil, fileSaves.pendingFiles(for: thread.id).isEmpty,
              !(thread.sideChats ?? []).contains(where: { !$0.draft.isEmpty || !($0.attachments ?? []).isEmpty || $0.submissionID != nil }),
              !sideChatSessions.values.contains(where: { $0.scope.parentID == thread.id && $0.phase.isRunning }) else {
            return false
        }
        if conversation?.id == thread.id {
            return !operationsInProgress && phase != .connecting && queueEdit == nil && pendingAgentQuestion == nil
                && pendingToolApproval == nil
        }
        return true
    }

    private func updateLinkedPullRequestThread(_ key: ThreadKey, scope: ThreadGitHubScope, originalLinks: [ThreadPullRequestLink],
                                               snapshots: [GitHubPullRequestReference: ThreadPullRequestSnapshot]) {
        guard let current = linkedPullRequestThread(in: scope), current.pullRequestLinks == originalLinks else { return }
        let preferences = workspace.threadPullRequests
        let settle = preferences.automaticSettlement && canAutoSettlePullRequestThread(current) &&
            preferences.shouldSettle(current, snapshots: snapshots, now: now())
        let refreshed = originalLinks.map { link -> ThreadPullRequestLink in
            guard let snapshot = snapshots[link.reference] else { return link }
            var updated = link
            if link.snapshot?.hasSameStatus(as: snapshot) != true {
                updated.title = snapshot.title
                updated.snapshot = snapshot
            }
            if link.linkedAt == nil, snapshot.state == .open || snapshot.state == .draft {
                updated.linkedAt = snapshot.readAt
                updated.registrationID = UUID()
            }
            return updated
        }
        guard settle || refreshed != originalLinks else { return }
        try? savePullRequestThread(key) { thread in
            if settle { changeSidebarShelf(of: &thread, to: .settled) }
            if refreshed != originalLinks { thread.linkedPullRequests = refreshed }
        }
    }

    private func reconcilePullRequestWakes(_ history: [ChatMessage], thread key: ThreadKey?) {
        guard let key, let wakes = pullRequestThread(key)?.thread.pullRequestWakes, !wakes.isEmpty else { return }
        let recorded = Set(history.compactMap(\.queuedID))
        let remaining = wakes.filter { !recorded.contains($0.id) }
        if remaining.count != wakes.count {
            try? savePullRequestThread(key) { $0.pullRequestWakes = remaining.isEmpty ? nil : remaining }
        }
    }

    private func drainPullRequestWakes(_ key: ThreadKey?) {
        guard let key, let state = pullRequestThread(key), let wake = state.thread.pullRequestWakes?.first,
              parkedTurns[key.threadID] == nil, let store else { return }
        if openThreadKey == key {
            guard phase == .ready, let process, connectedThread == key,
                  connectedModel?.supportsTools == true,
                  !operationsInProgress, queueEdit == nil, queuedMessages.isEmpty,
                  !messages.contains(where: { $0.queuedID == wake.id }) else { return }
            if reopenForPermissionChange(beforeTurn: true) { return }
            do {
                try preparePrompt(in: state.thread)
                try beginTurn(wake.prompt, using: process, queuedID: wake.id, watchWake: true)
            } catch {
                self.error = error.localizedDescription
            }
            return
        }
        guard connectedThread != key, (state.thread.queuedMessages ?? []).isEmpty else { return }
        do {
            let command = try openCommand(project: state.project, thread: state.thread, store: store)
            guard command.pullRequestTools == true else { return }
            try startBackgroundTurn(key, command: command, store: store)
        } catch {
            parkedErrors[key.threadID] = error.localizedDescription
        }
    }

    private func deliverParkedPullRequestWake(_ turn: ParkedTurn, history: [ChatMessage], supportsImages: Bool) {
        guard turn.phase == .connecting else { return }
        reconcilePullRequestWakes(history, thread: turn.thread)
        guard let state = pullRequestThread(turn.thread),
              let wake = state.thread.pullRequestWakes?.first,
              !history.contains(where: { $0.queuedID == wake.id }),
              (try? modelSettings(for: state.thread, in: state.project).validated()) == turn.model else {
            endParkedTurn(turn.thread.threadID, error: nil)
            return
        }
        do {
            if state.thread.historyModel != turn.model {
                try savePullRequestThread(turn.thread) { $0.historyModel = turn.model }
            }
            try sendPrompt(SendPrompt(turnID: turn.turnID, text: wake.prompt, queuedID: wake.id),
                           to: turn.worker, in: turn.thread)
            turn.phase = .running
            turn.messages = history
            turn.supportsImages = supportsImages
            turnStartTimes[turn.thread.threadID] = now()
            wakeThread(turn.thread)
        } catch {
            endParkedTurn(turn.thread.threadID, error: error.localizedDescription)
        }
    }
}

extension WorkspaceModel {
    private func isPendingDelegationThread(_ threadID: UUID) -> Bool {
        workspace.delegatedTasks?.contains { $0.childThreadID == threadID && !$0.status.isTerminal } == true
    }

    func delegatedTasks(for threadID: UUID) -> [DelegatedTask] {
        (workspace.delegatedTasks ?? []).filter { $0.parentThreadID == threadID }
    }

    func delegationParent(of threadID: UUID) -> (threadID: UUID, projectID: UUID)? {
        guard let task = workspace.delegatedTasks?.first(where: { $0.childThreadID == threadID }),
              let parent = task.parentThreadID else { return nil }
        return (parent, task.projectID)
    }

    func delegationStatus(_ task: DelegatedTask) -> DelegatedTaskStatus {
        if !task.status.isTerminal, let child = task.childThreadID,
           (connectedThread?.threadID == child && (pendingToolApproval != nil || pendingAgentQuestion != nil)) ||
            (parkedTurns[child].map { $0.approval != nil || $0.question != nil } ?? false) {
            return .waiting
        }
        return task.status
    }

    /// What a working subagent is doing now: its current activity, else the reply it is writing.
    func delegationProgress(_ task: DelegatedTask) -> String? {
        guard !task.status.isTerminal, let child = task.childThreadID else { return nil }
        let current: (activity: String, partial: String)?
        if connectedThread?.threadID == child, phase.isRunning {
            current = (activity, partial)
        } else {
            current = parkedTurns[child].map { ($0.activity, $0.partial) }
        }
        guard let current else { return nil }
        return [current.activity, current.partial].first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// The name of a linked environment from linked-environments.json, or nil when it is not linked here.
    func linkedEnvironmentLabel(_ environmentID: String) -> String? {
        (try? remoteDelegationClient?.environments())?.first { $0.environmentId == environmentID }?.label
    }

    /// Where the thread a linked environment delegated this one from opens, or nil when it was deleted there.
    func delegationParentLink(_ origin: Conversation.DelegatedFrom) async throws -> URL? {
        guard let remoteDelegationClient else { throw WorkspaceError("Linked environments are unavailable.") }
        return try await remoteDelegationClient.threadLink(environmentId: origin.environmentID, threadId: origin.threadID)
    }

    private func delegationTask(_ id: UUID) -> DelegatedTask? {
        workspace.delegatedTasks?.first { $0.id == id }
    }

    private func localDelegation(for thread: ThreadKey) -> DelegatedTask? {
        workspace.delegatedTasks?.first {
            $0.childThreadID == thread.threadID && $0.projectID == thread.projectID && !$0.status.isTerminal
        }
    }

    @discardableResult
    private func updateDelegation(_ id: UUID, _ edit: (inout DelegatedTask) -> Void) throws -> DelegatedTask {
        guard let index = workspace.delegatedTasks?.firstIndex(where: { $0.id == id }),
              var task = workspace.delegatedTasks?[index] else { throw WorkspaceError("This delegated task is unavailable.") }
        edit(&task)
        var updated = workspace
        updated.delegatedTasks?[index] = task
        try persist(updated, navigation: .replace)
        return task
    }

    private func cancelDelegationCalls(for threadID: UUID?) {
        guard let threadID else { return }
        for (request, task) in delegationCalls.values where request.threadID == threadID { task.cancel() }
    }

    private func cancelDelegationCall(_ cancellation: PullRequestToolCancellation, threadID: UUID) {
        guard let (request, task) = delegationCalls[cancellation.requestID], request.threadID == threadID,
              cancellation.threadID == threadID, cancellation.turnID == request.turnID else { return }
        task.cancel()
    }

    private func receiveDelegationTool(_ request: DelegationToolRequest, for key: ThreadKey, from worker: any PiConnection) {
        guard request.threadID == key.threadID, delegationCalls[request.requestID] == nil,
              appToolTurnIsRunning(key, turnID: request.turnID, worker: worker) else { return }
        let call = Task { [weak self, weak worker] in
            guard let self, let worker else { return }
            defer { self.delegationCalls[request.requestID] = nil }
            var result = DelegationToolResult(requestID: request.requestID, threadID: key.threadID, turnID: request.turnID)
            var readResultID: UUID?
            do {
                let (value, readID) = try await self.runDelegationTool(request, key: key, worker: worker)
                result.resultJSON = String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
                readResultID = readID
            } catch {
                result.error = error.localizedDescription
            }
            guard !Task.isCancelled, self.appToolTurnIsRunning(key, turnID: request.turnID, worker: worker) else { return }
            do {
                try worker.send(result)
                if let id = readResultID, self.delegationTask(id)?.needsDelivery == true {
                    try self.updateDelegation(id) { $0.deliveredAt = self.now() }
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
        delegationCalls[request.requestID] = (request, call)
    }

    private struct DelegationLookup: Decodable {
        let taskId: UUID
        var reason: String?
    }

    private struct DelegationCapabilitiesInput: Decodable {
        let environmentId: String?
        let search: String?
    }

    private func runDelegationTool(_ request: DelegationToolRequest, key: ThreadKey, worker: any PiConnection)
        async throws -> ([String: Any], UUID?) {
        try Task.checkCancellation()
        guard let state = pullRequestThread(key),
              let parentModel = process === worker ? connectedModel : parkedTurns[key.threadID]?.model else {
            throw WorkspaceError("This thread's checkout is unavailable.")
        }
        switch request.name {
        case .capabilities:
            let args = try request.arguments(DelegationCapabilitiesInput.self)
            let capabilities: DelegationCapabilities
            if let environment = args.environmentId {
                guard let remoteDelegationClient else { throw WorkspaceError("Linked environments are unavailable.") }
                capabilities = try await remoteDelegationClient.capabilities(environmentId: environment, search: args.search)
            } else {
                capabilities = delegationCapabilities(inheriting: parentModel, in: state.project)
            }
            let connectionPermission = process === worker ? connectedPermission : parkedTurns[key.threadID]?.permission
            let permission = resolvedPermission(in: state.project, thread: state.thread, provider: parentModel.provider)
                .limited(by: connectionPermission ?? .supervised)
            var result = try delegationCapabilitiesResult(capabilities, search: args.search, parent: key, model: parentModel,
                permission: permission, interaction: state.thread.delegatedInteractionMode ?? .default)
            if args.environmentId == nil, let client = remoteDelegationClient {
                do { result["linkedEnvironments"] = try client.environments().map { try delegationJSON($0) } }
                catch { result["linkedEnvironmentError"] = error.localizedDescription }
            }
            return (result, nil)
        case .status, .cancel:
            let args = try request.arguments(DelegationLookup.self)
            guard let task = delegationTask(args.taskId), task.parentThreadID == key.threadID, task.projectID == key.projectID else {
                throw WorkspaceError("No delegated task with that ID belongs to this thread.")
            }
            if request.name == .cancel {
                try requestDelegationCancellation(task.id, reason: args.reason)
                let current = delegationTask(task.id) ?? task
                return (["taskId": task.id.uuidString, "status": current.status.isTerminal
                    ? current.status.rawValue : "cancel_requested"], nil)
            }
            return (try delegationResult(task), task.status.isTerminal ? task.id : nil)
        case .delegate:
            let args = try request.arguments(DelegationArguments.self)
            let task: DelegatedTask
            if let clientID = args.clientRequestId, !clientID.isEmpty, clientID.count <= 200,
               let existing = workspace.delegatedTasks?.first(where: {
                   $0.parentThreadID == key.threadID && $0.projectID == key.projectID && $0.clientRequestID == clientID
               }) {
                task = existing
            } else {
                task = try await createDelegation(args, parent: key, turnID: request.turnID, parentModel: parentModel, worker: worker)
            }

            var timedOut = false
            if args.mode == .wait {
                let duration = min(45_000, max(0, args.timeoutMs ?? 45_000))
                let deadline = ContinuousClock.now + .milliseconds(Int64(duration))
                while let current = delegationTask(task.id), !current.status.isTerminal,
                      delegationStatus(current) != .waiting || current.waitingForChildResults == true {
                    guard ContinuousClock.now < deadline else { timedOut = true; break }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            let current = delegationTask(task.id) ?? task
            return (try delegationResult(current, timedOut: timedOut), current.status.isTerminal ? current.id : nil)
        }
    }

    private func delegationJSON<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WorkspaceError("The delegation response was unreadable.")
        }
        return json
    }

    func delegationCapabilities(inheriting inherited: ModelSettings? = nil,
                                in project: Project? = nil) -> DelegationCapabilities {
        let providers = instanceOrder.compactMap { provider -> DelegationCapabilities.ProviderInstance? in
            guard !provider.isRetired, workspace.preferences(for: provider).isEnabled,
                  let settings = instanceModel(provider, id: provider.defaultModel),
                  hasCredential(for: settings) else { return nil }
            let reported = agentStatuses[provider]?.models ?? []
            let preferences = workspace.preferences(for: provider)
            let currentModel = inherited.flatMap { $0.provider == provider ? $0.model : nil }
            let known = Set(reported.map(\.id)).union(modelCatalog[provider]?.keys.map { $0 } ?? [])
                .union(preferences.customModels ?? []).union([provider.defaultModel])
                .subtracting(preferences.hidden).union(currentModel.map { [$0] } ?? [])
            let models = known.sorted { left, right in
                let preferred = currentModel ?? reported.first(where: { $0.isDefault == true })?.id ?? provider.defaultModel
                if left == preferred { return right != preferred }
                if right == preferred { return false }
                return left < right
            }.map { id in
                let native = reported.first { $0.id == id }
                let efforts = native?.efforts ?? modelThinkingLevels[provider]?[id]?.map(\.rawValue) ?? []
                var options = native?.options ?? []
                if !efforts.isEmpty {
                    options.append(.init(id: "reasoningEffort", label: "Reasoning effort", type: .select,
                                         options: efforts.map { .init(id: $0, label: $0) }))
                }
                return DelegationCapabilities.Model(id: id, label: native?.name ?? modelCatalog[provider]?[id] ?? id,
                                                   options: options)
            }
            let permission = workspace.resolvePermission(for: provider, in: project).mode
            return .init(providerInstanceId: provider.rawValue, driverKind: provider.agentDriverID ?? "pi",
                         label: provider.instanceTitle(displayName: preferences.displayName), models: models,
                         runtimeModes: ToolPermission.offered(by: provider).filter {
                             $0.limited(by: permission) == $0
                         }.map(\.delegationMode),
                         interactionModes: provider.supportsPlanMode ? [.default, .plan] : [.default])
        }
        return .init(providers: providers, isolationModes: [.shared, .worktree])
    }

    private func delegationCapabilitiesResult(_ capabilities: DelegationCapabilities, search: String?,
                                              parent: ThreadKey, model: ModelSettings, permission: ToolPermission,
                                              interaction: DelegationInteractionMode) throws -> [String: Any] {
        let query = search?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let limit = query.isEmpty ? 12 : 40
        let providers: [[String: Any]] = try capabilities.providers.map { provider in
            let matches = query.isEmpty ? provider.models : provider.models.filter {
                $0.id.localizedCaseInsensitiveContains(query) || $0.label.localizedCaseInsensitiveContains(query)
            }
            let models: [[String: Any]] = try matches.prefix(limit).map { candidate in
                let options = candidate.options.map { option in
                    let values: [ModelOptionValue] = switch option.type {
                    case .boolean: [.flag(false), .flag(true)]
                    case .select: (option.options ?? []).map { .choice($0.id) }
                    }
                    return DelegationCapabilityOption(id: option.id, values: values, defaultValue: option.currentValue)
                }
                var result: [String: Any] = ["id": candidate.id, "label": candidate.label]
                if !options.isEmpty { result["options"] = try options.map { try delegationJSON($0) } }
                return result
            }
            return ["providerInstanceId": provider.providerInstanceId, "driverKind": provider.driverKind,
                    "displayName": provider.label, "models": models, "omittedModels": (provider.omittedModels ?? 0) + max(0, matches.count - limit),
                    "runtimeModes": provider.runtimeModes.filter { mode in
                        let candidate = ToolPermission(mode)
                        return candidate.limited(by: permission) == candidate
                    }.map(\.rawValue),
                    "interactionModes": provider.interactionModes.map(\.rawValue),
                    "canRunChildTask": true, "canRunCrossProviderChildTask": true, "constraints": [String]()]
        }
        var result: [String: Any] = [
            "parentThreadId": parent.threadID.uuidString, "inheritedProviderInstanceId": model.provider.rawValue,
            "inheritedModel": model.model, "runtimeMode": permission.delegationMode.rawValue,
            "interactionMode": interaction.rawValue, "providers": providers,
            "isolationModes": capabilities.isolationModes.map(\.rawValue),
            "features": ["appOwnedSubagents": true, "asyncPolling": true, "cancellation": true,
                "batchThreadCreation": false, "threadManagement": false, "incrementalThreadRead": false,
                "scheduledTasks": true, "maxBatchThreads": 0] as [String: Any],
        ]
        if let options = delegationOptions(model) {
            result["inheritedOptions"] = try delegationSelections(options)
        }
        return result
    }

    private func delegationSelections(_ options: [String: ModelOptionValue]) throws -> [[String: Any]] {
        try options.sorted { $0.key < $1.key }.map {
            try delegationJSON(DelegationOptionSelection(id: $0.key, value: $0.value))
        }
    }

    private func delegationLink(_ task: DelegatedTask) -> String? {
        if let remote = task.remoteSnapshot?.child { return remote.link }
        guard let child = task.childThreadID, let workspaceID = workspace.threadLinkID else { return nil }
        let link = ThreadLink(workspaceID: workspaceID, root: root, projectID: task.projectID, threadID: child)
        return "[\(task.title.replacingOccurrences(of: "]", with: "\\]"))](\(link.text))"
    }

    private func delegationResult(_ task: DelegatedTask, timedOut: Bool = false) throws -> [String: Any] {
        let snapshot = delegationSnapshot(task)
        let terminal = task.status.isTerminal
        var result: [String: Any] = [
            "taskId": task.id.uuidString,
            "childNodeId": task.id.uuidString,
            "childThreadId": task.childThreadID?.uuidString as Any? ?? NSNull(),
            "childRunId": snapshot.runId as Any? ?? NSNull(),
            "status": snapshot.status.rawValue,
            "workState": terminal ? "result_available" : task.waitingForChildResults == true ? "waiting_for_children" : "working",
            "hasPendingChildRuns": task.childThreadID.map { child in
                delegatedTasks(for: child).contains { !$0.status.isTerminal }
            } == true,
            "latestTerminalRunId": terminal ? snapshot.runId as Any? ?? NSNull() : NSNull(),
            "latestTerminalStatus": terminal ? task.status.rawValue as Any : NSNull(),
            "latestTerminalSummary": terminal ? task.summary as Any? ?? NSNull() : NSNull(),
            "latestTerminalResultContextTransferId": terminal ? task.id.uuidString as Any : NSNull(),
            "providerInstanceId": snapshot.providerInstanceId ?? task.model.provider.rawValue,
            "model": snapshot.model ?? task.model.model,
            "executedModel": snapshot.executedModel as Any? ?? NSNull(),
            "summary": task.summary as Any? ?? NSNull(),
            "resultContextTransferId": terminal ? task.id.uuidString as Any : NSNull(),
            "hasPendingQuestion": snapshot.hasPendingQuestion,
            "pendingApproval": try snapshot.pendingApproval.map { try delegationJSON($0) as Any } ?? NSNull(),
            "waitTimedOut": timedOut,
        ]
        if let options = task.remoteRequest?.options ?? delegationOptions(task.model) {
            result["options"] = try delegationSelections(options)
        }
        if let child = snapshot.child, task.remoteRequest != nil { result["remoteChild"] = try delegationJSON(child) }
        if let link = delegationLink(task) { result["link"] = link }
        if !terminal, snapshot.status != .waiting || task.waitingForChildResults == true { result["next"] = DelegatedTask.next }
        return result
    }

    private func createDelegation(_ args: DelegationArguments, parent: ThreadKey, turnID: UUID,
                                  parentModel: ModelSettings, worker: any PiConnection) async throws -> DelegatedTask {
        guard let state = pullRequestThread(parent) else { throw WorkspaceError("This thread's checkout is unavailable.") }
        let connectionPermission = process === worker ? connectedPermission : parkedTurns[parent.threadID]?.permission
        let currentPermission = resolvedPermission(in: state.project, thread: state.thread, provider: parentModel.provider)
        let parentPermission = currentPermission.limited(by: connectionPermission ?? .supervised)
        let requestedPermission: ToolPermission
        if let requested = args.runtimeMode, requested != "inherit" {
            guard let mode = DelegationRuntimeMode(rawValue: requested) else { throw WorkspaceError("Unknown runtime mode.") }
            requestedPermission = ToolPermission(mode)
            guard requestedPermission.limited(by: parentPermission) == requestedPermission else {
                throw WorkspaceError("The child cannot run with broader permissions than its parent.")
            }
        } else { requestedPermission = parentPermission }
        let isolation = args.isolation ?? .shared
        let title = String((args.title.flatMap { $0.isEmpty ? nil : $0 } ??
            String(args.task.split(whereSeparator: \.isNewline).first ?? Substring(args.task))).prefix(120))
        let driver = args.target?.driverKind
        if args.target?.providerInstanceId == nil, driver == "pi", parentModel.provider.isAgent {
            throw WorkspaceError("Choose a Pi provider instance from orchestrator_capabilities.")
        }
        let providerID = args.target?.providerInstanceId ?? (driver == "pi" ? parentModel.provider.rawValue : driver)
        let environment = args.target?.environmentId
        let id = UUID()
        let directory = state.thread.workingLocation.directory(in: state.project)
        let interactionMode: DelegationInteractionMode
        let parentInteractionMode = state.thread.delegatedInteractionMode ?? .default
        if let requested = args.interactionMode, requested != "inherit" {
            guard let mode = DelegationInteractionMode(rawValue: requested) else { throw WorkspaceError("Unknown interaction mode.") }
            guard parentInteractionMode == .default || mode == .plan else {
                throw WorkspaceError("A child of a Plan mode thread must use Plan mode.")
            }
            interactionMode = mode
        } else { interactionMode = parentInteractionMode }
        if let clientID = args.clientRequestId, clientID.isEmpty || clientID.count > 200 {
            throw WorkspaceError("Use a request ID of 1 to 200 characters.")
        }
        let clientRequestID = args.clientRequestId

        if let environment {
            guard remoteDelegationClient != nil else { throw WorkspaceError("Linked environments are unavailable.") }
            let openCode = driver == Provider.opencode.rawValue || providerID == Provider.opencode.rawValue
            let permission = openCode ? requestedPermission.compatible(with: .opencode) : requestedPermission
            let inheritsPermission = args.runtimeMode == nil || args.runtimeMode == "inherit"
            if !inheritsPermission && permission != requestedPermission {
                throw WorkspaceError("The requested provider does not offer that runtime mode.")
            }
            try validateDelegationPrompt(args.task, settings: parentModel)
            let repository: String?
            if args.target?.projectId == nil {
                repository = try await makeGitHubReader(directory).repository().slug
            } else { repository = nil }
            try Task.checkCancellation()
            guard appToolTurnIsRunning(parent, turnID: turnID, worker: worker),
                  let current = pullRequestThread(parent),
                  current.thread.workingLocation.directory(in: current.project) == directory,
                  resolvedPermission(in: current.project, thread: current.thread, provider: parentModel.provider) == currentPermission else {
                throw WorkspaceError("The parent thread's checkout or access changed. Retry delegation.")
            }
            if let clientRequestID, let existing = delegatedTasks(for: parent.threadID).first(where: {
                $0.clientRequestID == clientRequestID
            }) { return existing }
            let instance = providerID ?? parentModel.provider.rawValue
            let inheritsProvider = instance == parentModel.provider.rawValue
            guard let model = args.target?.model ?? (inheritsProvider ? parentModel.model : nil) else {
                throw WorkspaceError("Choose a model from the linked environment’s orchestrator_capabilities.")
            }
            let request = RemoteDelegationStart(address: .init(environmentId: environment, taskId: id),
                projectId: args.target?.projectId, repository: repository,
                providerInstanceId: instance, model: model,
                options: args.target?.options ?? (inheritsProvider && model == parentModel.model ? delegationOptions(parentModel) : nil),
                task: args.task, title: title, role: args.role?.rawValue, isolation: isolation,
                runtimeMode: permission.delegationMode, interactionMode: interactionMode,
                inheritsRuntimeMode: inheritsPermission && permission == requestedPermission,
                driverKind: args.target?.driverKind,
                delegatedFrom: .init(threadId: parent.threadID.uuidString, title: current.thread.displayTitle))
            var task = DelegatedTask(id: id, projectID: parent.projectID, parentThreadID: parent.threadID,
                parentTurnID: turnID, childThreadID: nil, clientRequestID: clientRequestID, title: title,
                role: args.role?.rawValue, model: parentModel, permission: permission, isolation: isolation,
                createdAt: now(), sourceDirectory: nil)
            task.parentMessageID = (process === worker ? messages : parkedTurns[parent.threadID]?.messages)?
                .last { $0.role == .user }?.id
            task.remoteRequest = request
            try registerDelegation(task)
            launchRemoteDelegation(id)
            return task
        }

        guard args.target?.projectId == nil else { throw WorkspaceError("A project target requires a linked environment.") }
        let settings = try delegationModel(providerID: providerID, model: args.target?.model, options: args.target?.options,
                                           inherited: parentModel)
        guard interactionMode == .default || settings.provider.supportsPlanMode else {
            throw WorkspaceError("The requested provider does not support Plan mode for delegated tasks.")
        }
        let supportedPermissions = ToolPermission.offered(by: settings.provider)
        if let explicit = args.runtimeMode, explicit != "inherit", !supportedPermissions.contains(requestedPermission) {
            throw WorkspaceError("The requested provider does not offer that runtime mode.")
        }
        let grant: ToolPermission
        if !settings.provider.isAgent {
            grant = supportedPermissions.last { $0.limited(by: requestedPermission) == $0 } ?? .supervised
        } else {
            grant = requestedPermission
        }
        guard isolation != .worktree || !state.project.isScratch else {
            throw WorkspaceError("A separate worktree requires a Git project.")
        }
        try validateDelegationPrompt(args.task, settings: parentModel)
        var task = DelegatedTask(id: id, projectID: parent.projectID, parentThreadID: parent.threadID,
            parentTurnID: turnID, childThreadID: UUID(), clientRequestID: clientRequestID, title: title,
            role: args.role?.rawValue, model: settings, permission: grant, isolation: isolation,
            createdAt: now(), sourceDirectory: directory)
        task.parentMessageID = (process === worker ? messages : parkedTurns[parent.threadID]?.messages)?
            .last { $0.role == .user }?.id
        task.interactionMode = interactionMode
        task.initialPrompt = delegationPrompt(args.task, role: args.role?.rawValue)
        try registerDelegation(task, location: state.thread.workingLocation)
        launchLocalDelegation(task.id)
        return task
    }

    private func delegationOptions(_ model: ModelSettings) -> [String: ModelOptionValue]? {
        guard let thinking = model.thinkingLevel else { return model.options }
        var options = model.options ?? [:]
        options["reasoningEffort"] = .choice(thinking.rawValue)
        return options
    }

    private func delegationModel(providerID: String?, model: String?, options: [String: ModelOptionValue]?,
                                 inherited: ModelSettings?) throws -> ModelSettings {
        let provider: Provider
        if let providerID {
            guard let found = Provider(rawValue: providerID), !found.isRetired,
                  workspace.preferences(for: found).isEnabled else { throw WorkspaceError("The requested provider is unavailable.") }
            provider = found
        } else if let inherited { provider = inherited.provider }
        else { throw WorkspaceError("Choose a provider for this task.") }
        let native = agentStatuses[provider]?.models ?? []
        let modelID = model ?? (inherited?.provider == provider ? inherited?.model : nil) ??
            native.first(where: { $0.isDefault == true })?.id ?? native.first?.id ?? provider.defaultModel
        guard workspace.preferences(for: provider).isEnabled,
              var settings = inherited?.provider == provider ? inherited : instanceModel(provider, id: modelID) else {
            throw WorkspaceError("The requested provider is unavailable.")
        }
        if settings.model != modelID {
            settings.thinkingLevel = nil
            settings.options = nil
        }
        settings.model = modelID
        if var options {
            if let effort = options.removeValue(forKey: "reasoningEffort") {
                guard case let .choice(id) = effort, let level = ModelSettings.ThinkingLevel(rawValue: id) else {
                    throw WorkspaceError("Unknown reasoning effort.")
                }
                let levels = agentStatuses[provider]?.levels(for: modelID) ?? modelThinkingLevels[provider]?[modelID]
                guard levels?.contains(level) != false else { throw WorkspaceError("The model does not offer that reasoning effort.") }
                settings.thinkingLevel = level
            } else if options.isEmpty {
                settings.thinkingLevel = nil
            }
            if !options.isEmpty {
                let descriptors = native.first { $0.id == modelID }?.options ?? []
                for (key, value) in options {
                    guard let descriptor = descriptors.first(where: { $0.id == key }) else {
                        throw WorkspaceError("The model does not offer option \(key).")
                    }
                    switch value {
                    case .flag where descriptor.type == .boolean: break
                    case let .choice(id) where descriptor.options?.contains(where: { $0.id == id }) == true: break
                    default: throw WorkspaceError("Invalid value for model option \(key).")
                    }
                }
            }
            settings.options = options.isEmpty ? nil : (settings.options ?? [:]).merging(options) { _, new in new }
        }
        settings = try settings.validated()
        guard hasCredential(for: settings) else { throw WorkspaceError(provider.missingCredentialMessage) }
        return settings
    }

    private func delegationPrompt(_ task: String, role: String?) -> String {
        guard let role, role != "general" else { return task }
        return "Act as the \(role) sub-agent for this task.\n\n\(task)"
    }

    private func validateDelegationPrompt(_ text: String, settings: ModelSettings) throws {
        if let key = try credentialSecret(settings.account), !key.isEmpty, text.contains(key) {
            throw WorkspaceError("Remove the API key from the delegated task.")
        }
    }

    private func registerDelegation(_ task: DelegatedTask, location: ThreadLocation = .project,
                                    delegatedFrom: Conversation.DelegatedFrom? = nil) throws {
        var updated = workspace
        if let child = task.childThreadID {
            guard let project = updated.projects.firstIndex(where: { $0.id == task.projectID && $0.detached != true }) else {
                throw WorkspaceError("The delegated task's project is unavailable.")
            }
            updated.projects[project].conversations.append(Conversation(id: child, title: task.title, lastActiveAt: now(),
                location: task.isolation == .worktree ? .newWorktree(branch: delegationBranch(task.id), base: "HEAD") : location,
                isDraft: false, modelSelection: task.model, historyModel: task.model,
                delegatedPermission: task.permission, delegatedInteractionMode: task.interactionMode,
                delegatedFrom: delegatedFrom))
            if updated.threadLinkID == nil { updated.threadLinkID = UUID() }
        }
        updated.delegatedTasks = (updated.delegatedTasks ?? []) + [task]
        try persist(updated, navigation: .replace)
    }

    private func delegationBranch(_ id: UUID) -> String { "tncode/delegate-\(id.uuidString.lowercased())" }

    private func launchLocalDelegation(_ id: UUID) {
        guard delegationJobs[id] == nil else { return }
        delegationJobs[id] = Task { [weak self] in await self?.prepareLocalDelegation(id) }
    }

    private func prepareLocalDelegation(_ id: UUID) async {
        defer { delegationJobs[id] = nil }
        guard let task = delegationTask(id), task.status == .queued,
              let threadID = task.childThreadID, let directory = task.sourceDirectory, let store else { return }
        let key = ThreadKey(projectID: task.projectID, threadID: threadID)
        do {
            if task.isolation == .worktree {
                let git = GitWorkspace(path: directory)
                let checkout: GitWorkspace.PendingCheckout
                if let pinned = task.pinnedCheckout { checkout = pinned }
                else {
                    guard let head = try await git.headObjectID() else { throw WorkspaceError("The parent checkout has no commit.") }
                    // T3 Code starts the child from the parent's branch while that branch is at the parent's commit,
                    // so the branch is recorded as the child's base and its pull request targets it.
                    var base = head
                    if let branch = try await git.currentBranch(), try await git.commit(of: "refs/heads/" + branch) == head {
                        base = "refs/heads/" + branch
                    }
                    try Task.checkCancellation()
                    guard delegationTask(id)?.status == .queued else { return }
                    let path = try store.worktree(project: task.projectID, conversation: threadID, directory: workspace.worktreesDirectory)
                    checkout = try await git.pinWorktree(at: path.path, branch: delegationBranch(id),
                                                         base: base, owner: id)
                    try Task.checkCancellation()
                    guard delegationTask(id)?.status == .queued else { return }
                    try updateDelegation(id) { $0.pinnedCheckout = checkout }
                }
                let path = try await git.createWorktreeRecordingBase(checkout)
                try Task.checkCancellation()
                try savePullRequestThread(key) { $0.location = .worktree(path: path, base: checkout.head) }
            }
            guard delegationTask(id)?.status == .queued else { return }
            try updateDelegation(id) { $0.status = .starting }
            if openThreadKey == key {
                if phase == .ready, let process, connectedThread == key { _ = submitSelectedDelegation(key, using: process) }
                else if phase == .closed { connect() }
            } else {
                try openDelegationWorker(key)
            }
        } catch is CancellationError {
            return
        } catch {
            completeDelegation(id, as: .failed, summary: error.localizedDescription)
        }
    }

    private func openDelegationWorker(_ key: ThreadKey) throws {
        guard parkedTurns[key.threadID] == nil, connectedThread != key, let store,
              let state = pullRequestThread(key) else { throw WorkspaceError("The task's thread is unavailable.") }
        let command = try openCommand(project: state.project, thread: state.thread, store: store)
        guard command.config != nil else { throw WorkspaceError("The task's provider is unavailable.") }
        if let agent = adoptLingeringAgent(key, for: command) {
            delegationBackgroundStarts.insert(key.threadID)
            startBackgroundTurn(key, on: agent)
            return
        }
        let worker = try conversationWorker(store, command: command)
        let turn = ParkedTurn(thread: key, worker: worker, model: command.config, permission: command.toolPermission, turnID: UUID(), phase: .connecting,
                              messages: [], partial: "", activity: "", approval: nil, question: nil,
                              queueDelivery: backgroundQueueDelivery(key), supportsImages: false)
        delegationBackgroundStarts.insert(key.threadID)
        installParkedTurn(turn)
        do { try worker.send(command) }
        catch { endParkedTurn(key.threadID, error: error.localizedDescription); throw error }
    }

    private func pendingDelegationDelivery(_ key: ThreadKey) -> DelegatedTask? {
        if workspace.delegatedTasks?.contains(where: {
            $0.childThreadID == key.threadID && ($0.cancelRequestedAt != nil || $0.status == .cancelled)
        }) == true { return nil }
        return workspace.delegatedTasks?.first {
            $0.parentThreadID == key.threadID && $0.projectID == key.projectID && $0.needsDelivery
        }
    }

    private func submitSelectedDelegation(_ key: ThreadKey, using worker: any PiConnection) -> Bool {
        guard let task = localDelegation(for: key), task.status == .starting, let prompt = task.initialPrompt else { return false }
        if reopenForPermissionChange(beforeTurn: true) { return true }
        let id = UUID()
        do {
            guard connectedModel == task.model else { throw WorkspaceError("The selected provider changed before the task started.") }
            if let model = connectedModel { try validateDelegationPrompt(prompt, settings: model) }
            try recordDelegationRun(task.id, runID: id)
            try beginTurn(prompt, using: worker, queuedID: task.id, watchWake: true, turnID: id)
        } catch {
            completeDelegation(task.id, as: .failed, summary: error.localizedDescription)
            self.error = error.localizedDescription
        }
        return true
    }

    private func recordDelegationRun(_ taskID: UUID, runID: UUID) throws {
        try updateDelegation(taskID) {
            $0.runID = runID
            $0.status = .running
            $0.startedAt = $0.startedAt ?? now()
            $0.waitingForChildResults = nil
        }
    }

    private func deliverParkedDelegation(_ turn: ParkedTurn, history: [ChatMessage], supportsImages: Bool) {
        guard turn.phase == .connecting else { return }
        reconcileDelegationDelivery(history, thread: turn.thread)
        let child = localDelegation(for: turn.thread).flatMap { $0.status == .starting ? $0 : nil }
        let delivery = pendingDelegationDelivery(turn.thread)
        guard let task = child ?? delivery else {
            endParkedTurn(turn.thread.threadID, error: nil)
            return
        }
        do {
            let prompt: String
            if child != nil {
                guard let initialPrompt = task.initialPrompt, let model = turn.model, model == task.model else {
                    throw WorkspaceError("The selected provider changed before the task started.")
                }
                try validateDelegationPrompt(initialPrompt, settings: model)
                try recordDelegationRun(task.id, runID: turn.turnID)
                prompt = initialPrompt
            } else {
                if let model = turn.model { try savePullRequestThread(turn.thread) { $0.historyModel = model } }
                if let waiting = localDelegation(for: turn.thread), waiting.waitingForChildResults == true {
                    try recordDelegationRun(waiting.id, runID: turn.turnID)
                }
                try resumeAutomationAfterChildren(turn.thread, turnID: turn.turnID)
                prompt = task.completionPrompt(link: delegationLink(task))
            }
            try sendPrompt(SendPrompt(turnID: turn.turnID, text: prompt, queuedID: task.id),
                           to: turn.worker, in: turn.thread)
            turn.phase = .running
            turn.messages = history
            turn.supportsImages = supportsImages
            turnStartTimes[turn.thread.threadID] = now()
        } catch {
            endParkedTurn(turn.thread.threadID, error: error.localizedDescription)
        }
    }

    private func finishLocalDelegation(thread: ThreadKey, runID: UUID?, error: String?, history: [ChatMessage]?,
                                       cancelled: Bool) {
        guard let task = localDelegation(for: thread), task.runID == nil || task.runID == runID,
              task.status != .queued else { return }
        if task.cancelRequestedAt != nil || cancelled {
            completeDelegation(task.id, as: .cancelled, summary: task.cancelReason)
        } else if let error {
            completeDelegation(task.id, as: .failed, summary: error)
        } else if let history {
            let start = history.lastIndex { $0.role == .user }.map { $0 + 1 } ?? history.startIndex
            let summary = history[start...].last(where: \.isReply)?.text
            if delegatedTasks(for: thread.threadID).contains(where: { !$0.status.isTerminal || $0.needsDelivery }) {
                do {
                    try updateDelegation(task.id) {
                        $0.status = .waiting
                        $0.waitingForChildResults = true
                        $0.summary = summary.map { String($0.prefix(100_000)) }
                    }
                } catch { self.error = error.localizedDescription }
            } else {
                completeDelegation(task.id, as: .completed, summary: summary)
            }
        }
    }

    private func completeDelegation(_ id: UUID, as status: DelegatedTaskStatus, summary: String?,
                                    remoteSnapshot: RemoteDelegationSnapshot? = nil) {
        guard let existing = delegationTask(id), !existing.status.isTerminal else { return }
        do {
            let task = try updateDelegation(id) {
                $0.status = status
                $0.summary = summary.map { String($0.prefix(100_000)) }
                $0.completedAt = now()
                $0.initialPrompt = nil
                $0.remoteSnapshot = remoteSnapshot ?? $0.remoteSnapshot
            }
            delegationStopTimers.removeValue(forKey: id)?.cancel()
            if let parent = task.parentThreadID {
                let key = ThreadKey(projectID: task.projectID, threadID: parent)
                wakeThread(key)
                drainDelegationDelivery(key)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func reconcileDelegationDelivery(_ history: [ChatMessage], thread key: ThreadKey?) {
        guard let key else { return }
        let recorded = Set(history.compactMap(\.queuedID))
        for task in delegatedTasks(for: key.threadID) where task.needsDelivery && recorded.contains(task.id) {
            _ = try? updateDelegation(task.id) { $0.deliveredAt = now() }
        }
    }

    private func drainDelegationDelivery(_ key: ThreadKey?) {
        guard let key, let task = pendingDelegationDelivery(key), let state = pullRequestThread(key),
              parkedTurns[key.threadID] == nil, (state.thread.queuedMessages ?? []).isEmpty else { return }
        do {
            if openThreadKey == key {
                guard !operationsInProgress, queueEdit == nil else { return }
                if phase == .closed { connect(); return }
                guard phase == .ready, let process, connectedThread == key,
                      !messages.contains(where: { $0.queuedID == task.id }) else { return }
                if reopenForPermissionChange(beforeTurn: true) { return }
                try preparePrompt(in: state.thread)
                let runID = UUID()
                if let waiting = localDelegation(for: key), waiting.waitingForChildResults == true {
                    try recordDelegationRun(waiting.id, runID: runID)
                }
                try resumeAutomationAfterChildren(key, turnID: runID)
                try beginTurn(task.completionPrompt(link: delegationLink(task)), using: process, queuedID: task.id,
                              watchWake: true, turnID: runID)
            } else if connectedThread != key {
                try openDelegationWorker(key)
            }
        } catch {
            if openThreadKey == key { self.error = error.localizedDescription }
            else { parkedErrors[key.threadID] = error.localizedDescription }
        }
    }

    /// The stop button of a delegated subagent; a failure shows T3 Code's toast.
    func cancelDelegation(_ id: UUID) {
        do { try requestDelegationCancellation(id, reason: nil) }
        catch { toasts.add(.error, title: String(localized: "Could not stop subagent")) }
    }

    private func requestDelegationCancellation(_ id: UUID, reason: String?) throws {
        guard let task = delegationTask(id), !task.status.isTerminal, task.cancelRequestedAt == nil else { return }
        let current = try updateDelegation(id) {
            $0.cancelRequestedAt = now()
            $0.cancelReason = reason.map { String($0.prefix(2_000)) }
        }
        if let child = current.childThreadID {
            for descendant in delegatedTasks(for: child) where !descendant.status.isTerminal {
                try requestDelegationCancellation(descendant.id, reason: reason)
            }
        }
        if current.remoteRequest != nil {
            launchRemoteDelegation(id)
        } else {
            stopLocalDelegation(current)
        }
    }

    private func stopLocalDelegation(_ task: DelegatedTask) {
        guard let child = task.childThreadID else { return }
        if connectedThread?.threadID == child, phase.canStop, activeTurnID == task.runID {
            cancel()
        } else if let turn = parkedTurns[child], turn.phase == .running {
            cancelDelegationCalls(for: child)
            cancelPullRequestCalls(for: child)
            turn.phase = .stopping
            turn.approval = nil
            turn.question = nil
            backgroundTurns[child] = turn.status
            syncThreadPanel(child)
            do { try turn.worker.send(CancelPrompt(turnID: turn.turnID)) }
            catch { endParkedTurn(child, error: nil); return }
        } else {
            if parkedTurns[child] != nil { endParkedTurn(child, error: nil) }
            completeDelegation(task.id, as: .cancelled, summary: task.cancelReason)
            return
        }
        delegationStopTimers[task.id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, self.delegationTask(task.id)?.status.isTerminal == false else { return }
            if self.parkedTurns[child] != nil {
                self.endParkedTurn(child, error: nil)
            } else if self.connectedThread?.threadID == child, self.activeTurnID == task.runID {
                self.shutdown()
            }
            self.completeDelegation(task.id, as: .cancelled, summary: task.cancelReason)
        }
    }

    private func recoverDelegation() {
        guard !recoveredDelegation else { return }
        recoveredDelegation = true
        for task in workspace.delegatedTasks ?? [] where !task.status.isTerminal && task.remoteRequest == nil {
            if task.cancelRequestedAt != nil {
                completeDelegation(task.id, as: .cancelled, summary: task.cancelReason)
            } else if task.waitingForChildResults == true {
                continue
            } else if task.status == .queued {
                launchLocalDelegation(task.id)
            } else if task.status == .starting {
                if (try? updateDelegation(task.id, { $0.status = .queued })) != nil { launchLocalDelegation(task.id) }
            } else {
                completeDelegation(task.id, as: .interrupted, summary: "The app closed while the delegated task was running.")
            }
        }
        resumeRemoteDelegations()
        drainPendingDelegationDeliveries()
    }

    private func drainPendingDelegationDeliveries() {
        for task in workspace.delegatedTasks ?? [] where task.needsDelivery {
            if let parent = task.parentThreadID { drainDelegationDelivery(.init(projectID: task.projectID, threadID: parent)) }
        }
    }
}

extension WorkspaceModel {
    private func delegationSnapshot(_ task: DelegatedTask) -> RemoteDelegationSnapshot {
        if task.remoteRequest != nil {
            if !task.status.isTerminal, let remote = task.remoteSnapshot { return remote }
            return RemoteDelegationSnapshot(taskId: task.id, status: task.status, child: task.remoteSnapshot?.child,
                runId: task.remoteSnapshot?.runId, providerInstanceId: task.remoteSnapshot?.providerInstanceId
                    ?? task.remoteRequest?.providerInstanceId, model: task.remoteSnapshot?.model ?? task.remoteRequest?.model,
                executedModel: task.remoteSnapshot?.executedModel, summary: task.summary)
        }
        let childID = task.childThreadID
        let active = childID != nil && connectedThread?.threadID == childID
        let parked = childID.flatMap { parkedTurns[$0] }
        let approval = task.status.isTerminal ? nil : active ? pendingToolApproval : parked?.approval
        let question = task.status.isTerminal ? nil : active ? pendingAgentQuestion : parked?.question
        return RemoteDelegationSnapshot(taskId: task.id, status: delegationStatus(task),
            runId: task.runID?.uuidString, providerInstanceId: task.model.provider.rawValue, model: task.model.model,
            summary: task.summary, hasPendingQuestion: question != nil,
            pendingApproval: approval.map { .init(requestId: $0.requestID, kind: "permission", runId: $0.turnID.uuidString) })
    }

    private func resumeRemoteDelegations() {
        for task in workspace.delegatedTasks ?? [] where task.remoteRequest != nil && !task.status.isTerminal {
            launchRemoteDelegation(task.id)
        }
    }

    private func launchRemoteDelegation(_ id: UUID) {
        guard delegationJobs[id] == nil, remoteDelegationClient != nil else { return }
        delegationJobs[id] = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, await self.followRemoteDelegation(id) else { break }
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            }
            self?.delegationJobs[id] = nil
        }
    }

    private func followRemoteDelegation(_ id: UUID) async -> Bool {
        guard let task = delegationTask(id), !task.status.isTerminal,
              let request = task.remoteRequest, let remoteDelegationClient else { return false }
        do {
            let snapshot: RemoteDelegationSnapshot
            if task.cancelRequestedAt != nil {
                snapshot = try await remoteDelegationClient.cancel(request.address, reason: task.cancelReason)
            } else if task.remoteSnapshot == nil {
                snapshot = try await remoteDelegationClient.start(request)
            } else {
                snapshot = try await remoteDelegationClient.status(request.address)
            }
            try Task.checkCancellation()
            guard snapshot.taskId == id,
                  snapshot.child.map({ $0.environmentId == request.address.environmentId }) != false else {
                throw RemoteDelegationRejected(message: "The linked environment returned a different delegated task.")
            }
            if snapshot.status.isTerminal {
                completeDelegation(id, as: snapshot.status, summary: snapshot.summary, remoteSnapshot: snapshot)
                return delegationTask(id)?.status.isTerminal == false
            }
            if task.remoteSnapshot != snapshot {
                try updateDelegation(id) {
                    $0.remoteSnapshot = snapshot
                    $0.status = snapshot.status
                    if $0.startedAt == nil, snapshot.status == .running || snapshot.status == .waiting { $0.startedAt = now() }
                }
            }
            return true
        } catch is CancellationError {
            return false
        } catch let error as LinkedDelegationError where error.isLaunchRejection ||
            [.pairingRequired, .threadNotFound, .runNotFound, .http(401), .http(403)].contains(error) {
            completeDelegation(id, as: .failed, summary: error.localizedDescription)
            return delegationTask(id)?.status.isTerminal == false
        } catch let error as RemoteDelegationRejected {
            completeDelegation(id, as: .failed, summary: error.localizedDescription)
            return delegationTask(id)?.status.isTerminal == false
        } catch {
            return true
        }
    }

    /// Only an authenticated peer may supply the source environment ID.
    func startLinkedDelegation(_ request: RemoteDelegationStart, sourceEnvironmentID: String) async throws
        -> RemoteDelegationSnapshot {
        recoverDelegation()
        let id = request.address.taskId
        if delegationTask(id) != nil { return try linkedDelegationStatus(request.address, sourceEnvironmentID: sourceEnvironmentID) }
        guard !request.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              request.task.utf8.count <= 100_000, !request.task.utf8.contains(0) else {
            throw RemoteDelegationRejected(message: "The requested task or interaction mode is unavailable.")
        }
        let projectID: UUID
        if let requested = request.projectId, let id = UUID(uuidString: requested) {
            projectID = id
        } else if request.projectId == nil, let repository = request.repository {
            var matches: [UUID] = []
            for project in workspace.projects where project.detached != true && !project.isScratch && project.folderIsAvailable {
                if (try? await makeGitHubReader(project.path).repository().slug) == repository { matches.append(project.id) }
            }
            guard matches.count == 1, let match = matches.first else {
                throw RemoteDelegationRejected(message: "Choose a project in the linked environment.")
            }
            projectID = match
        } else {
            throw RemoteDelegationRejected(message: "Choose a project in the linked environment.")
        }
        try Task.checkCancellation()
        if delegationTask(id) != nil { return try linkedDelegationStatus(request.address, sourceEnvironmentID: sourceEnvironmentID) }
        guard let project = workspace.projects.first(where: { $0.id == projectID && $0.detached != true }),
              project.folderIsAvailable, !project.isScratch else {
            throw RemoteDelegationRejected(message: "The requested project is unavailable.")
        }
        do {
            let model = try delegationModel(providerID: request.providerInstanceId, model: request.model,
                                            options: request.options, inherited: nil)
            guard request.interactionMode == .default || model.provider.supportsPlanMode else {
                throw WorkspaceError("The requested provider does not support Plan mode for delegated tasks.")
            }
            try validateDelegationPrompt(request.task, settings: model)
            var task = DelegatedTask(id: id, projectID: projectID, parentThreadID: nil, parentTurnID: nil,
                childThreadID: UUID(), clientRequestID: nil, title: String(request.title.prefix(120)), role: request.role,
                model: model, permission: ToolPermission(request.runtimeMode), isolation: request.isolation,
                createdAt: now(), sourceDirectory: project.path)
            task.interactionMode = request.interactionMode
            task.initialPrompt = delegationPrompt(request.task, role: request.role)
            task.remoteSource = sourceEnvironmentID
            try registerDelegation(task, delegatedFrom: request.delegatedFrom.map {
                .init(environmentID: sourceEnvironmentID, threadID: $0.threadId, title: String($0.title.prefix(200)))
            })
            launchLocalDelegation(task.id)
            return try linkedDelegationStatus(request.address, sourceEnvironmentID: sourceEnvironmentID)
        } catch {
            throw RemoteDelegationRejected(message: error.localizedDescription)
        }
    }

    func linkedDelegationStatus(_ address: RemoteDelegationAddress, sourceEnvironmentID: String) throws
        -> RemoteDelegationSnapshot {
        guard let task = delegationTask(address.taskId), task.remoteSource == sourceEnvironmentID,
              let child = task.childThreadID else { throw RemoteDelegationRejected(message: "The delegated task is unavailable.") }
        var result = delegationSnapshot(task)
        result.child = .init(environmentId: address.environmentId, threadId: child.uuidString,
                             label: task.title, link: delegationLink(task))
        // As orchestrator_capabilities names this app's drivers.
        result.driverKind = task.model.provider.agentDriverID ?? "pi"
        return result
    }

    func cancelLinkedDelegation(_ address: RemoteDelegationAddress, sourceEnvironmentID: String, reason: String?) throws
        -> RemoteDelegationSnapshot {
        _ = try linkedDelegationStatus(address, sourceEnvironmentID: sourceEnvironmentID)
        try requestDelegationCancellation(address.taskId, reason: reason)
        return try linkedDelegationStatus(address, sourceEnvironmentID: sourceEnvironmentID)
    }
}

/// A request to show the Scheduled tasks page: its list, or one task's page.
struct ScheduledTasksRequest: Equatable {
    let id = UUID()
    let task: UUID?
}

extension WorkspaceModel {
    var automationTasks: [AutomationTask] { workspace.automationTasks ?? [] }

    /// Shows the Scheduled tasks page over the open thread, on its list or on a task's page.
    func openScheduledTasks(task: UUID? = nil) {
        scheduledTasksRequest = ScheduledTasksRequest(task: task)
    }

    @discardableResult
    func saveAutomation(_ draft: AutomationTask) throws -> AutomationTask {
        guard projects.contains(where: { $0.id == draft.projectID }) else {
            throw WorkspaceError("Choose a registered project.")
        }
        let previous = automationTasks.first { $0.id == draft.id }
        if let model = draft.modelSelection, model != previous?.modelSelection {
            guard hasCredential(for: model) else { throw WorkspaceError(model.provider.missingCredentialMessage) }
        }
        return try saveApprovedAutomation(draft.configured(replacing: previous, at: now()), previous: previous)
    }

    /// The model a task's runs use when it chose none: its project's, wherever the runs post.
    func automationDefaultModel(for task: AutomationTask) -> ModelSettings {
        selectableModel(projects.first { $0.id == task.projectID }?.modelOverride ?? workspace.model)
    }

    func deleteAutomation(_ id: UUID) throws {
        var updated = workspace
        updated.automationTasks = automationTasks.filter { $0.id != id }
        try persist(updated, navigation: .replace)
        automationErrors[id] = nil
    }

    func runAutomationNow(_ id: UUID) throws {
        guard let index = automationTasks.firstIndex(where: { $0.id == id }),
              !automationTasks[index].trigger.isGitHub else { return }
        try enqueueTimedAutomation(at: index, manual: true)
        drainAutomationRuns()
    }

    /// The tasks whose runs post into a thread: the thread details' Automations rows.
    func automationTasks(boundTo threadID: UUID) -> [AutomationTask] {
        automationTasks.filter { $0.boundThreadID == threadID }
    }

    /// The Automations row's switch: pause or resume a task.
    func setAutomationEnabled(_ id: UUID, enabled: Bool) throws {
        guard var task = automationTasks.first(where: { $0.id == id }), task.enabled != enabled else { return }
        task.enabled = enabled
        try saveAutomation(task)
    }

    /// Starts a run: in a new thread, or queued in the thread the task is bound to. A task bound to no thread yet
    /// starts one with its first run and posts there from then on.
    private func enqueueTimedAutomation(at index: Int, manual: Bool) throws {
        let task = automationTasks[index]
        var updated = workspace
        let date = now()
        if !manual, let scheduled = task.nextRunAt {
            updated.automationTasks?[index].nextRunAt = task.trigger.nextRun(after: date, since: scheduled)
        }
        if let bound = task.boundThreadID {
            let queued: Bool
            do {
                queued = try updated.queueBoundAutomationRun(for: task, in: bound, at: date)
            } catch {
                guard !manual else { throw error }
                // The occurrence is spent; the task shows that it failed and tries again at its next run.
                updated.automationTasks?[index].lastRunStatus = .failed
                try persist(updated, navigation: .replace)
                throw error
            }
            if !queued {
                if manual { throw WorkspaceError("The previous run in this thread hasn’t finished yet.") }
                try persist(updated, navigation: .replace)
                return
            }
            updated.automationTasks?[index].lastThreadID = bound
        } else {
            guard let project = updated.projects.firstIndex(where: { $0.id == task.projectID && $0.detached != true }) else {
                throw WorkspaceError("The scheduled task’s project is unavailable.")
            }
            let thread = updated.addAutomationRun(for: task, projectIndex: project, at: date)
            updated.automationTasks?[index].lastThreadID = thread
            if task.destination != .newThread { updated.automationTasks?[index].threadID = thread }
        }
        updated.automationTasks?[index].lastRunStatus = .running
        try persist(updated, navigation: .replace)
    }

    private func startAutomationLoop() {
        guard automationLoop == nil else { return }
        automationLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                self?.advanceAutomations()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    func advanceAutomations() {
        let date = now()
        for (index, task) in automationTasks.enumerated() where task.enabled && task.nextRunAt.map({ $0 <= date }) == true {
            do {
                try enqueueTimedAutomation(at: index, manual: false)
                automationErrors[task.id] = nil
            } catch {
                automationErrors[task.id] = error.localizedDescription
            }
        }
        drainAutomationRuns()
        guard automationGitHubPoll == nil, nextAutomationPoll.map({ $0 <= date }) ?? true,
              automationTasks.contains(where: { $0.enabled && $0.trigger.isGitHub }) else { return }
        nextAutomationPoll = date.addingTimeInterval(60)
        automationGitHubPoll = Task { [weak self] in
            await self?.pollGitHubAutomations()
            self?.automationGitHubPoll = nil
        }
    }

    func pollGitHubAutomations() async {
        for task in automationTasks where task.enabled && task.trigger.isGitHub {
            guard !Task.isCancelled else { return }
            do {
                try await pollGitHubAutomation(task)
                if automationTasks.contains(where: { $0.id == task.id }) { automationErrors[task.id] = nil }
            } catch is CancellationError {
                return
            } catch {
                if automationTasks.contains(where: { $0.id == task.id }) { automationErrors[task.id] = error.localizedDescription }
            }
        }
        drainAutomationRuns()
    }

    private func pollGitHubAutomation(_ task: AutomationTask) async throws {
        guard case let .github(kind, label) = task.trigger, var cursor = task.cursor else { return }
        guard let project = projects.first(where: { $0.id == task.projectID }) else {
            throw WorkspaceError("The scheduled task’s project is unavailable.")
        }
        let reader = makeGitHubReader(project.path)
        let repository = try await reader.repository()
        if let pinned = cursor.repository, pinned != repository.slug {
            throw WorkspaceError("The project’s GitHub repository changed. Create a new task for this repository.")
        }
        let items = try await reader.automationItems(in: repository, after: cursor)
        _ = try await reader.repository(matching: repository)
        var updated = workspace
        guard let taskIndex = automationTasks.firstIndex(of: task),
              let projectIndex = updated.projects.firstIndex(where: {
                  $0.id == project.id && $0.path == project.path && $0.detached != true
              }) else { return }

        cursor.repository = repository.slug
        var lastThread = task.lastThreadID
        for item in items {
            cursor.record(item)
            if item.matches(kind: kind, label: label), let context = item.context(in: repository) {
                lastThread = updated.addAutomationRun(for: task, projectIndex: projectIndex, at: now(), context: context)
            }
        }
        if cursor != task.cursor {
            updated.automationTasks?[taskIndex].cursor = cursor
            if lastThread != task.lastThreadID { updated.automationTasks?[taskIndex].lastRunStatus = .running }
            updated.automationTasks?[taskIndex].lastThreadID = lastThread
            try persist(updated, navigation: .replace)
        }
    }

    private func automationState(_ key: ThreadKey) -> (project: Project, thread: Conversation)? {
        guard let project = projects.first(where: { $0.id == key.projectID }),
              let thread = project.conversations.first(where: { $0.id == key.threadID && !$0.archived }),
              thread.automationRun != nil else { return nil }
        return (project, thread)
    }

    private func recoverInterruptedAutomations() {
        var updated = workspace
        var changed = false
        for project in updated.projects.indices {
            for thread in updated.projects[project].conversations.indices {
                guard var run = updated.projects[project].conversations[thread].automationRun,
                      let turnID = run.stage.turnID else { continue }
                run.conclude(turnID: turnID, failure: String(localized: "The app closed before this run finished."))
                updated.projects[project].conversations[thread].automationRun = run
                updated.projects[project].conversations[thread].unseenTurnEnd = .failed
                updated.recordAutomationStatus(of: run, in: updated.projects[project].conversations[thread].id)
                changed = true
            }
        }
        if changed {
            do { try persist(updated, navigation: .replace) }
            catch { self.error = error.localizedDescription }
        }
    }

    /// Saves a run's progress, and with it its task's status. `claimed` marks the moment its prompt goes out, which
    /// moves the thread up the sidebar as a sent message does.
    private func storeAutomationRun(_ run: AutomationRun, in key: ThreadKey, model: ModelSettings? = nil,
                                    claimed: Bool = false) throws {
        var updated = workspace
        guard let project = updated.projects.firstIndex(where: { $0.id == key.projectID }),
              let thread = updated.projects[project].conversations.firstIndex(where: { $0.id == key.threadID }) else {
            throw WorkspaceError("The scheduled task’s thread is unavailable.")
        }
        updated.projects[project].conversations[thread].automationRun = run
        if let model { updated.projects[project].conversations[thread].historyModel = model }
        if claimed { updated.projects[project].conversations[thread].recordAutomationPrompt(at: now()) }
        if run.stage == .failed { updated.projects[project].conversations[thread].unseenTurnEnd = .failed }
        updated.recordAutomationStatus(of: run, in: key.threadID)
        try persist(updated, navigation: .replace)
    }

    private func drainAutomationRuns() {
        guard let store else { return }
        var availableSlots = 4 - parkedTurns.values.count { automationState($0.thread) != nil }
        for project in projects {
            for thread in project.conversations where !thread.archived && thread.automationRun?.stage.isQueued == true {
                let key = ThreadKey(projectID: project.id, threadID: thread.id)
                guard parkedTurns[thread.id] == nil else { continue }
                if key == openThreadKey {
                    if phase == .ready, let process, connectedThread == key {
                        _ = deliverSelectedAutomation(key, worker: process)
                    } else if phase == .closed && !operationsInProgress {
                        connect(keepingThread: true)
                    }
                    continue
                }
                guard connectedThread != key, availableSlots > 0 else { continue }
                do {
                    try applyAutomationModel(key)
                    guard let state = automationState(key) else { continue }
                    let command = try openCommand(project: state.project, thread: state.thread, store: store)
                    try startBackgroundTurn(key, command: command, store: store)
                    availableSlots -= 1
                } catch {
                    failAutomation(key, message: error.localizedDescription)
                }
            }
        }
    }

    private func startBackgroundTurn(_ key: ThreadKey, command: OpenConversation, store: WorkspaceStore,
                                     queueDelivery: QueueDelivery? = nil) throws {
        // Only a compaction before the cache expires runs without showing as work.
        if !idleCompactionStarts.contains(key.threadID) { silentCompactionThreads.remove(key.threadID) }
        if let agent = adoptLingeringAgent(key, for: command) {
            startBackgroundTurn(key, on: agent, queueDelivery: queueDelivery ?? backgroundQueueDelivery(key))
            return
        }
        let worker = try conversationWorker(store, command: command)
        let turn = ParkedTurn(thread: key, worker: worker, model: command.config, permission: command.toolPermission, turnID: UUID(),
                              phase: .connecting, messages: [], partial: "", activity: "", approval: nil,
                              question: nil, queueDelivery: queueDelivery ?? backgroundQueueDelivery(key),
                              supportsImages: false)
        installParkedTurn(turn)
        do { try worker.send(command) }
        catch { endParkedTurn(key.threadID, error: error.localizedDescription) }
    }

    /// Moves a thread a task is bound to onto the model its queued run uses, the task's or else its project's, as a
    /// pick in the thread's composer does, just before the run starts. A new thread is created on the model, and a
    /// fix continues the session its investigation ran in.
    private func applyAutomationModel(_ key: ThreadKey) throws {
        guard let state = automationState(key), let run = state.thread.automationRun, run.bound == true,
              run.stage == .queued,
              let p = workspace.projects.firstIndex(where: { $0.id == key.projectID }),
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == key.threadID }) else { return }
        var moved = state.thread
        moved.modelSelection = run.model ?? state.project.modelOverride ?? workspace.model
        guard modelSettings(for: moved, in: state.project) != modelSettings(for: state.thread, in: state.project) else { return }
        var updated = workspace
        updated.projects[p].conversations[t].modelSelection = moved.modelSelection
        try persist(updated, navigation: .replace)
    }

    private func claimAutomation(_ key: ThreadKey, turnID: UUID, model: ModelSettings?)
        throws -> (delivery: AutomationRun.Delivery, taskID: UUID)? {
        guard let state = automationState(key), var run = state.thread.automationRun,
              let delivery = run.claim(turnID: turnID) else { return nil }
        try storeAutomationRun(run, in: key, model: model, claimed: true)
        return (delivery, run.taskID)
    }

    private func deliverParkedAutomation(_ turn: ParkedTurn, history: [ChatMessage], supportsImages: Bool) {
        guard turn.phase == .connecting else { return }
        do {
            guard let claimed = try claimAutomation(turn.thread, turnID: turn.turnID, model: turn.model) else {
                endParkedTurn(turn.thread.threadID, error: nil)
                return
            }
            try sendPrompt(SendPrompt(turnID: turn.turnID, text: claimed.delivery.text,
                                      freshContext: claimed.delivery.freshContext ? true : nil,
                                      automationTaskID: claimed.taskID),
                           to: turn.worker, in: turn.thread)
            turn.phase = .running
            turn.messages = history
            turn.supportsImages = supportsImages
            turnStartTimes[turn.thread.threadID] = now()
        } catch {
            endParkedTurn(turn.thread.threadID, error: error.localizedDescription)
        }
    }

    /// Starts the open thread's queued run once the thread is idle. In a thread the task is bound to, messages the
    /// user queued go first, as a run that T3 Code queues in the thread waits behind them.
    private func deliverSelectedAutomation(_ key: ThreadKey, worker: any PiConnection) -> Bool {
        guard phase == .ready, !operationsInProgress, queueEdit == nil,
              let run = automationState(key)?.thread.automationRun, run.stage.isQueued,
              run.bound != true || queuedMessages.isEmpty || queueDelivery.paused else { return false }
        if reopenForPermissionChange(beforeTurn: true) { return true }
        do {
            try applyAutomationModel(key)
            if run.bound == true, run.stage == .queued,
               let chosen = try? effectiveModel.validated(), chosen != connectedModel {
                // The thread reopens on the task's model, and the run starts once it is ready.
                connect(keepingThread: true, reopeningForSettings: true)
                return true
            }
            let turnID = UUID()
            guard let claimed = try claimAutomation(key, turnID: turnID, model: connectedModel) else { return false }
            try beginTurn(claimed.delivery.text, using: worker, watchWake: true, turnID: turnID,
                          freshContext: claimed.delivery.freshContext, automationTaskID: claimed.taskID)
        } catch {
            failAutomation(key, message: error.localizedDescription)
        }
        return true
    }

    private func resumeAutomationAfterChildren(_ key: ThreadKey, turnID: UUID) throws {
        guard var run = automationState(key)?.thread.automationRun else { return }
        switch run.stage {
        case .waitingForInvestigationChildren: run.stage = .investigating(turnID)
        case .waitingForFixChildren: run.stage = .fixing(turnID)
        default: return
        }
        try storeAutomationRun(run, in: key)
    }

    private func finishAutomationTurn(_ key: ThreadKey, turnID: UUID, failure: String?, completed: Bool) {
        guard var run = automationState(key)?.thread.automationRun, run.stage.turnID == turnID else { return }
        let failure = failure ?? (completed ? nil : String(localized: "The scheduled turn stopped before it finished."))
        let waiting = delegatedTasks(for: key.threadID).contains { !$0.status.isTerminal || $0.needsDelivery }
        run.conclude(turnID: turnID, failure: failure, waitingForChildren: waiting)
        do { try storeAutomationRun(run, in: key) }
        catch { self.error = error.localizedDescription }
        if run.stage == .waitingForApproval { wakeThread(key) }
    }

    private func failAutomation(_ key: ThreadKey, message: String) {
        guard var run = automationState(key)?.thread.automationRun,
              run.stage.isQueued || run.stage.turnID != nil else { return }
        run.stage = .failed
        run.failure = message
        do { try storeAutomationRun(run, in: key) }
        catch { self.error = error.localizedDescription }
    }

    var automationApproval: ToolApproval? {
        guard !phase.isRunning, let conversation, let run = conversation.automationRun,
              run.stage == .waitingForApproval, let prompt = run.fixPrompt else { return nil }
        return ToolApproval(requestID: run.id.uuidString, threadID: conversation.id, turnID: run.id,
                            tool: "automation", details: prompt, title: String(localized: "Run the configured fix?"))
    }

    func decideAutomation(_ approval: ToolApproval, decision: ToolApprovalDecision) {
        guard let key = openThreadKey, key.threadID == approval.threadID,
              let current = automationApproval, current.requestID == approval.requestID,
              var run = conversation?.automationRun else { return }
        run.decide(decision)
        do {
            try storeAutomationRun(run, in: key)
            if decision == .approve { drainAutomationRuns() }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

extension WorkspaceModel {
    private func receiveAutomationTool(_ request: AutomationToolRequest, for key: ThreadKey, worker: any PiConnection) {
        guard request.threadID == key.threadID, automationCalls[request.requestID] == nil,
              appToolTurnIsRunning(key, turnID: request.turnID, worker: worker) else { return }
        let task = Task { [weak self, weak worker] in
            guard let self, let worker else { return }
            defer { self.automationCalls[request.requestID] = nil }
            var result = AutomationToolResult(request)
            do {
                let value = try await self.runAutomationTool(request, key: key, worker: worker)
                let data = try JSONSerialization.data(withJSONObject: value)
                guard data.count <= 2 * 1024 * 1024 else {
                    throw WorkspaceError("The task list is too large. Request a specific scheduled task.")
                }
                result.resultJSON = String(decoding: data, as: UTF8.self)
            } catch {
                result.error = error.localizedDescription
            }
            guard !Task.isCancelled, self.appToolTurnIsRunning(key, turnID: request.turnID, worker: worker) else { return }
            try? worker.send(result)
        }
        automationCalls[request.requestID] = (request, task)
    }

    private func cancelAutomationCall(_ id: UUID) {
        guard let call = automationCalls[id] else { return }
        call.1.cancel()
        cancelAppToolApproval(id, threadID: call.0.threadID)
    }

    private func cancelAutomationCalls(for threadID: UUID?) {
        guard let threadID else { return }
        for (id, call) in automationCalls where call.0.threadID == threadID { cancelAutomationCall(id) }
    }

    private func cancelAutomationTool(_ cancellation: AutomationToolCancellation, threadID: UUID) {
        guard let request = automationCalls[cancellation.requestID]?.0, request.threadID == threadID,
              cancellation.threadID == threadID, cancellation.turnID == request.turnID else { return }
        cancelAutomationCall(cancellation.requestID)
    }

    private func runAutomationTool(_ request: AutomationToolRequest, key: ThreadKey, worker: any PiConnection)
        async throws -> [String: Any] {
        guard let source = projects.first(where: { $0.id == key.projectID }),
              let thread = source.conversations.first(where: { $0.id == key.threadID && !$0.archived }),
              thread.allowsAutomationTools else { throw WorkspaceError("Scheduled task tools are unavailable in this thread.") }
        let input = try request.arguments()
        guard let target = projects.first(where: { $0.id == (input.projectId ?? source.id) }) else {
            throw WorkspaceError("Choose a registered project.")
        }
        let tasks = automationTasks.filter { $0.projectID == target.id }
        let existing = tasks.first { $0.id == input.scheduledTaskId }
        switch request.name {
        case .list:
            return ["tasks": tasks.filter { input.scheduledTaskId == nil || $0.id == input.scheduledTaskId }.map(automationToolFields)]
        case .save:
            guard input.scheduledTaskId == nil || existing != nil,
                  let prompt = input.prompt ?? existing?.prompt,
                  let trigger = try input.schedule?.trigger() ?? existing?.trigger else {
                throw WorkspaceError("Provide a prompt and schedule for a new task, or choose an existing task.")
            }
            let destination = try input.destination(existing: existing, callerThread: key.threadID,
                                                    callerProject: source.id, targetProject: target.id)
            var draft = AutomationTask(id: existing?.id ?? UUID(), projectID: target.id,
                                       title: input.title ?? existing?.title ?? "", prompt: prompt,
                                       fixPrompt: input.fixPrompt ?? existing?.fixPrompt,
                                       trigger: trigger, enabled: input.enabled ?? existing?.enabled ?? true,
                                       threadMode: destination.mode, threadID: destination.threadID)
            // The tool does not choose a model: an update keeps the one picked on the Scheduled tasks page.
            draft.modelSelection = existing?.modelSelection
            let validated = try draft.configured(replacing: existing, at: now())
            let preview = try JSONSerialization.data(withJSONObject: automationToolFields(validated),
                                                     options: [.prettyPrinted, .sortedKeys])
            let approval = ToolApproval(requestID: request.requestID.uuidString, threadID: key.threadID,
                                        turnID: request.turnID, tool: request.name.rawValue,
                                        details: "\(target.displayTitle)\n\n" + String(decoding: preview, as: UTF8.self),
                                        title: String(localized: "Save this scheduled task?"))
            try await requireAutomationToolApproval(approval, for: existing, key: key, worker: worker)
            return automationToolFields(try saveApprovedAutomation(validated, previous: existing))
        case .delete:
            guard let existing else { throw WorkspaceError("Choose an existing scheduled task.") }
            let approval = ToolApproval(requestID: request.requestID.uuidString, threadID: key.threadID,
                                        turnID: request.turnID, tool: request.name.rawValue,
                                        details: "\(target.displayTitle)\n\n\(existing.title)\n\(existing.prompt)",
                                        title: String(localized: "Delete this scheduled task?"))
            try await requireAutomationToolApproval(approval, for: existing, key: key, worker: worker)
            try deleteAutomation(existing.id)
            return ["scheduledTaskId": existing.id.uuidString, "deleted": true]
        }
    }

    private func saveApprovedAutomation(_ task: AutomationTask, previous: AutomationTask?) throws -> AutomationTask {
        guard projects.contains(where: { $0.id == task.projectID }),
              automationTasks.first(where: { $0.id == task.id }) == previous else {
            throw WorkspaceError("The scheduled task changed. Review it and try again.")
        }
        // A thread chosen now must be one the task can post into; one bound earlier may since have been archived.
        if let bound = task.boundThreadID, bound != previous?.boundThreadID,
           !workspace.automationThreadChoices(in: task.projectID).contains(where: { $0.id == bound }) {
            throw WorkspaceError("Choose a thread in the task’s project that isn’t archived.")
        }
        var updated = workspace
        var tasks = automationTasks
        if let index = tasks.firstIndex(where: { $0.id == task.id }) { tasks[index] = task }
        else { tasks.append(task) }
        updated.automationTasks = tasks
        try persist(updated, navigation: .replace)
        automationErrors[task.id] = nil
        return task
    }

    private func requireAutomationToolApproval(_ approval: ToolApproval, for existing: AutomationTask?,
                                               key: ThreadKey, worker: any PiConnection) async throws {
        // Settings → Threads → Tool approvals can let the tool run without asking; nothing has waited, so the
        // task cannot have changed since the caller read it.
        guard workspace.asksApproval(forTool: approval.tool) else { return }
        guard await approveAppTool(approval, key: key, worker: worker),
              !Task.isCancelled, appToolTurnIsRunning(key, turnID: approval.turnID, worker: worker) else {
            throw WorkspaceError("The scheduled task change was not approved.")
        }
        if let existing, automationTasks.first(where: { $0.id == existing.id }) != existing {
            throw WorkspaceError("The scheduled task changed. Review it and try again.")
        }
    }

    private func automationToolFields(_ task: AutomationTask) -> [String: Any] {
        let waiting = workspace.latestAutomationRun(of: task)?.stage == .waitingForApproval
        return [
            "scheduledTaskId": task.id.uuidString, "projectId": task.projectID.uuidString,
            "prompt": task.prompt, "title": task.title, "enabled": task.enabled, "schedule": task.trigger.toolFields,
            "fixPrompt": task.fixPrompt as Any? ?? NSNull(),
            "boundThreadId": task.boundThreadID?.uuidString as Any? ?? NSNull(),
            "freshSession": task.destination == .freshSession,
            "nextRunAt": task.nextRunAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
            "lastThreadId": task.lastThreadID?.uuidString as Any? ?? NSNull(),
            "lastRunStatus": waiting ? "waitingForApproval" : workspace.automationRunStatus(of: task).rawValue
        ]
    }
}

// MARK: - Threads in the side panel

extension WorkspaceModel {
    /// A thread a right panel tab shows, with its project, while it exists.
    func panelThread(_ id: UUID) -> (project: Project, thread: Conversation)? {
        for project in threadProjects {
            if let thread = project.conversations.first(where: { $0.id == id }) { return (project, thread) }
        }
        return nil
    }

    /// The thread whose agent started this one: the parent of an app-owned subagent or of a provider's own.
    func subagentParent(of threadID: UUID) -> (threadID: UUID, projectID: UUID)? {
        if let parent = delegationParent(of: threadID) { return parent }
        guard let (project, thread) = panelThread(threadID), let parent = thread.providerSubagent?.parentThreadID else {
            return nil
        }
        return (parent, project.id)
    }

    func threadPanelSession(_ threadID: UUID) -> ThreadPanelSession? {
        threadPanelSessions[threadID]
    }

    /// Opens the thread for its panel tab, reading what it last showed when no turn of it runs.
    func loadThreadPanel(_ threadID: UUID) {
        guard panelThread(threadID) != nil else { return }
        if threadPanelSessions[threadID] == nil { threadPanelSessions[threadID] = ThreadPanelSession(threadID: threadID) }
        syncThreadPanel(threadID, reload: true)
    }

    /// The panel tab closed. A turn running in the thread carries on in the background.
    func releaseThreadPanel(_ threadID: UUID) {
        threadPanelSessions[threadID] = nil
    }

    /// The thread as a paired device shows it, kept current until `unwatchRemoteThread`. Nil for a thread that is gone.
    func watchRemoteThread(_ threadID: UUID) -> ThreadPanelSession? {
        guard panelThread(threadID) != nil else {
            remoteThreadSessions[threadID] = nil
            return nil
        }
        if remoteThreadSessions[threadID] == nil { remoteThreadSessions[threadID] = ThreadPanelSession(threadID: threadID) }
        syncThreadPanel(threadID, reload: true)
        return remoteThreadSessions[threadID]
    }

    func unwatchRemoteThread(_ threadID: UUID) {
        remoteThreadSessions[threadID] = nil
    }

    /// The thread the main view holds a connection for, when a paired device shows it. Its messages, reply and
    /// approval change in the model's own state, which `syncRemoteOpenThread` copies to the device's session.
    var remoteOpenThread: UUID? {
        guard process != nil, let id = connectedThread?.threadID, remoteThreadSessions[id] != nil else { return nil }
        return id
    }

    func syncRemoteOpenThread() {
        if let id = remoteOpenThread { syncThreadPanel(id) }
    }

    // MARK: A paired device's requests

    /// Sends a paired device's message to a thread as its next one, the way `sendTerminalReport` sends a command's
    /// report: at once when the thread is idle, else after its turn, through its queue, where the Mac shows it
    /// waiting. Returns why it could not, for the device to show.
    func sendRemoteMessage(_ text: String, attachments: [ComposerAttachment] = [], to threadID: UUID) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return String(localized: "Type a message first.") }
        guard let (project, thread) = panelThread(threadID), !thread.archived else {
            return String(localized: "This thread is no longer available.")
        }
        guard thread.providerSubagent == nil else { return String(localized: "Runs on its own") }
        let item = QueuedMessage(text: text, attachments: attachments.isEmpty ? nil : attachments)
        let unavailable = String(localized: "Open this thread on your Mac to send it a message.")
        if conversation?.id == threadID {
            // Idle, it goes out now; in a turn, it waits for the turn. A thread that is still opening or stopping
            // would leave it waiting with nothing to send it, but for one that opens again for a model picked just
            // now, which sends its queue once it is open.
            guard canUseQueue, process != nil, phase == .ready || phase == .running || isReopeningForSettings else {
                return unavailable
            }
            let first = queuedMessages.isEmpty
            do {
                // Checked here, where nothing is shown on the Mac for a message that cannot go out.
                let settings = try effectiveModel.validated()
                try checkBackgroundPrompt(text, on: settings)
                try checkRemoteAttachments(attachments, on: settings, supportsImages: supportsImageInput)
                try saveThread(threadID) { $0.queuedMessages = ($0.queuedMessages ?? []) + [item] }
            } catch {
                return error.localizedDescription
            }
            if first, isReopeningForSettings {
                // As a message sent on the Mac meanwhile (`sendsAfterReopening`): it is the next to go.
                queueDelivery.paused = false
                queueDelivery.skipAfterTurn = item.id
            } else if first, canStartQueuedMessage {
                startQueuedMessage(item)
            } else {
                drainQueue()
            }
            return nil
        }
        let key = ThreadKey(projectID: project.id, threadID: threadID)
        guard let state = pullRequestThread(key), state.thread.composerSubmission == nil else { return unavailable }
        let first = (state.thread.queuedMessages ?? []).isEmpty
        do {
            let settings = try modelSettings(for: state.thread, in: state.project).validated()
            try checkBackgroundPrompt(text, on: settings)
            // Whether the model takes images is known once its worker opens, which refuses them if it does not.
            try checkRemoteAttachments(attachments, on: settings, supportsImages: true)
            try savePullRequestThread(key) {
                $0.queuedMessages = ($0.queuedMessages ?? []) + [item]
                $0.lastActiveAt = now()
                if $0.threadShelf == .settled { $0.shelf = .active }
            }
        } catch {
            return error.localizedDescription
        }
        drainBackgroundQueue(key, history: [], delivery: QueueDelivery(paused: !first))
        syncThreadPanel(threadID)
        return nil
    }

    /// What `attach` checks as files join a draft, for files that arrive with their message: the count, the size
    /// they total, and that none holds the account's API key.
    private func checkRemoteAttachments(_ attachments: [ComposerAttachment], on settings: ModelSettings,
                                        supportsImages: Bool) throws {
        guard !attachments.isEmpty else { return }
        guard attachments.count <= ComposerAttachment.maxCount else {
            throw WorkspaceError(String(localized: "Attach up to \(ComposerAttachment.maxCount) files per message."))
        }
        if let reason = attachmentSendError(for: attachments, supportsImages: supportsImages) { throw WorkspaceError(reason) }
        let key = try credentialSecret(settings.account)
        var checked: [ComposerAttachment] = []
        for attachment in attachments {
            if let key, !key.isEmpty, attachment.name.contains(key) {
                throw WorkspaceError("Enter your API key in Settings › Providers.")
            }
            try Self.validateAttachment(attachment.payload, key: key, alongside: checked)
            checked.append(attachment)
        }
    }

    /// Starts a thread with its first message for a paired device, as New thread and a send do on the Mac: in
    /// `projectID`, or without a project. The Mac keeps showing the thread it shows; the new one runs in the
    /// background, as a scheduled task's does, and its message goes out through its queue. A project whose threads
    /// start in a worktree gets its worktree first, so the agent never starts in the project's own folder instead.
    /// `choice` is the model the device picked for it, which then is the last pick, as a pick in a draft on the Mac
    /// is; `place` is where the device chose to start it, in place of the project's Workspace setting. Returns the
    /// thread, or why there is none: nothing is left behind then.
    func startRemoteThread(_ text: String, attachments: [ComposerAttachment] = [], in projectID: UUID?,
                           model choice: RemoteModelChoice? = nil,
                           workspace place: RemoteWorkspaceChoice? = nil) async -> Result<UUID, WorkspaceError> {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return .failure(WorkspaceError("Type a message first.")) }
        guard let store else { return .failure(WorkspaceError("Could not open the workspace.")) }
        var scratch: Project?
        var made: (git: GitWorkspace, checkout: GitWorkspace.PendingCheckout)?
        var picked: ModelSettings?
        do {
            var thread: Conversation
            let project: Project
            if let projectID {
                guard let found = workspace.projects.first(where: { $0.id == projectID && $0.detached != true && !$0.isScratch }) else {
                    throw WorkspaceError("This project is no longer available.")
                }
                guard found.folderIsAvailable else { throw WorkspaceError("The project folder is no longer available.") }
                project = found
                thread = workspace.newThreadWorkspace(for: found).newDraft()
                switch place {
                case .local?:
                    NewThreadWorkspace.local.apply(to: &thread)
                case .worktree?:
                    NewThreadWorkspace(mode: .worktree, startsFromRemote: workspace.startNewWorktreesFromRemote).apply(to: &thread)
                case .previous?, nil:
                    break
                }
            } else {
                // A thread without a project has no repository: it starts in its own folder whatever was chosen.
                thread = NewThreadWorkspace.local.newDraft()
                let folder = try makeScratchProject(for: thread, store: store)
                scratch = folder
                project = folder
            }
            if let choice {
                let base = modelSettings(for: thread, in: project)
                let chosen = try remoteModelSettings(choice, base: base, inherited: project.modelOverride ?? workspace.model)
                // The model the picker opened on is no pick, as choosing the model in use is none on the Mac.
                if chosen != (try? base.validated()) {
                    thread.modelSelection = chosen
                    picked = chosen
                }
            }
            let settings = try modelSettings(for: thread, in: project).validated()
            try checkBackgroundPrompt(text, on: settings)
            try checkRemoteAttachments(attachments, on: settings, supportsImages: true)
            // A draft's first send fixes the model it started on (`pinNewThreadModels`). This thread is sent as it
            // is made, so it is fixed here: the model the device was shown, and that was checked just now.
            let started = workspace.newThreadModel(in: project)
            if thread.modelSelection == nil, started != project.modelOverride ?? workspace.model {
                thread.modelSelection = started
            }

            if place == .previous, projectID != nil {
                // The Mac names the worktree: the one its own Workspace menu offers as Previous worktree.
                guard let path = project.previousWorktreePath(for: thread),
                      let checkout = try await GitWorkspace(path: project.path).worktrees().first(where: { $0.path == path }) else {
                    throw WorkspaceError("This worktree is no longer registered with the repository.")
                }
                thread.location = .worktree(path: checkout.path, base: nil)
                thread.worktreeStartsFromRemote = nil
            }
            if case let .newWorktree(branch, "") = thread.workingLocation {
                thread.location = try await defaultWorktreeLocation(branch: branch, in: project)
                if !thread.workingLocation.needsWorktree {
                    // The project's own setting works locally outside a repository; a worktree asked for here does not.
                    if place == .worktree {
                        throw WorkspaceError("Git worktrees are available in projects with a Git repository.")
                    }
                    thread.worktreeStartsFromRemote = nil
                }
            }
            if case let .newWorktree(branch, base) = thread.workingLocation {
                let git = GitWorkspace(path: project.path)
                let target = try store.worktree(project: project.id, conversation: thread.id,
                                                directory: workspace.worktreesDirectory)
                let checkout = try await git.pinWorktree(at: target.path, branch: branch, base: base, owner: thread.id,
                                                         startFromRemote: thread.worktreeStartsFromRemote == true)
                made = (git, checkout)
                let path = try await git.createWorktreeRecordingBase(checkout)
                thread.location = .worktree(path: path, base: base)
                repositoryRevision += 1
            }

            thread.queuedMessages = [QueuedMessage(text: text, attachments: attachments.isEmpty ? nil : attachments)]
            thread.recordPrompt(text)
            // The workspace may have changed while Git worked.
            var updated = workspace
            if let picked { updated.lastPickedModel = picked }
            if var folder = scratch {
                folder.conversations = [thread]
                updated.projects.append(folder)
            } else {
                guard let index = updated.projects.firstIndex(where: { $0.id == project.id && $0.detached != true }) else {
                    throw WorkspaceError("This project is no longer available.")
                }
                updated.projects[index].conversations.append(thread)
            }
            try persist(updated, navigation: .replace)
            scratch = nil
            made = nil
            // The pick is what new threads start on now: a draft the Mac shows unsent follows it.
            reopenForNewThreadModel()
            let key = ThreadKey(projectID: project.id, threadID: thread.id)
            drainBackgroundQueue(key, history: [], delivery: QueueDelivery(paused: false))
            return .success(thread.id)
        } catch {
            if let scratch { store.discardEmptyScratchFolder(scratch) }
            // No thread names the worktree: it and its branch go, as a draft's do when its launch is cancelled.
            if let made {
                try? await made.git.discardPendingCheckout(made.checkout, attached: false)
                repositoryRevision += 1
            }
            return .failure(error as? WorkspaceError ?? WorkspaceError(error.localizedDescription))
        }
    }

    /// Stops the thread's turn for a paired device. Returns why it could not.
    func stopRemoteThread(_ threadID: UUID) -> String? {
        let idle = String(localized: "Nothing is running in this thread.")
        if process != nil, connectedThread?.threadID == threadID {
            guard phase.canStop else { return idle }
            cancel()
            return nil
        }
        let delegated = workspace.delegatedTasks?.contains {
            $0.childThreadID == threadID && $0.remoteRequest == nil && !$0.status.isTerminal
        } == true
        guard delegated || parkedTurns[threadID] != nil else { return idle }
        stopThreadPanel(threadID)
        return nil
    }

    /// Answers the tool approval the thread's turn waits on, for a paired device. Returns why it could not.
    func answerRemoteApproval(_ requestID: String, in threadID: UUID, decision: ToolApprovalDecision) -> String? {
        let answered = String(localized: "This request was already answered.")
        if process != nil, connectedThread?.threadID == threadID {
            guard pendingToolApproval?.requestID == requestID else { return answered }
            respond(to: requestID, with: decision)
            return nil
        }
        guard let approval = parkedTurns[threadID]?.approval, approval.requestID == requestID else { return answered }
        respondThreadPanel(approval, decision: decision)
        return nil
    }

    /// The messages a thread holds for after its turn, as its queue shows them: not those a turn already took.
    func remoteQueuedMessages(_ threadID: UUID) -> [QueuedMessage] {
        if conversation?.id == threadID { return queuedMessages }
        guard let queue = panelThread(threadID)?.thread.queuedMessages, !queue.isEmpty else { return [] }
        let recorded = Set((parkedTurns[threadID]?.messages ?? remoteThreadSessions[threadID]?.messages ?? []).compactMap(\.queuedID))
        let inFlight = parkedTurns[threadID]?.queueDelivery.inFlight ?? []
        return queue.filter { !recorded.contains($0.id) && !inFlight.contains($0.id) }
    }

    /// The model a thread runs on, as the composer's model button names it.
    func remoteModel(for thread: Conversation, in project: Project) -> RemoteThreadUpdate.Model {
        var settings = modelSettings(for: thread, in: project)
        if let reported = thread.providerSubagent?.model, !reported.isEmpty { settings.model = reported }
        return remoteModel((try? settings.validated()) ?? settings, effortLabel: thread.providerSubagent?.effortLabel)
    }

    /// The composer's model button for `current` (`composerModelButton`): the short name, the level it runs at or
    /// Thinking on or off, the mark of a faster speed, Ultracode while it is on, and the context window.
    private func remoteModel(_ current: ModelSettings, effortLabel: String? = nil) -> RemoteThreadUpdate.Model {
        let effort = effort(for: current)
        let options = modelOptions(for: current)
        let level = effortLabel ?? (effort.isChoosable ? effort.selected.label : options.thinking.map { thinking in
            thinking.isOn ? String(localized: "\(thinking.label) On") : String(localized: "\(thinking.label) Off")
        })
        return .init(provider: current.provider.rawValue,
                     name: ComposerModelName.short(modelName(current), provider: current.provider), effort: level,
                     logo: current.provider.logo?.remoteName, speed: options.speed?.selected.mark?.remoteName,
                     ultracode: options.ultracode?.isOn == true ? true : nil,
                     context: options.all.first { $0.id == "contextWindow" }?.valueLabel)
    }

    // MARK: A paired device's model picker

    /// The model picker of a thread for a paired device, after `change` if it makes one: a pick is saved as the
    /// Mac's own picker saves it, and the thread runs on it from its next turn. Fails with why there is no picker,
    /// or why the change was not made.
    func remoteModelPicker(for threadID: UUID, applying change: RemoteModelChange? = nil) -> Result<RemoteModelPicker, WorkspaceError> {
        let gone = WorkspaceError("This thread is no longer available.")
        guard let (project, thread) = panelThread(threadID), !thread.archived else { return .failure(gone) }
        guard thread.providerSubagent == nil else { return .failure(WorkspaceError("Runs on its own")) }
        let inherited = project.modelOverride ?? workspace.model
        let disabled = remoteModelLock(thread)
        if let change {
            if let disabled { return .failure(WorkspaceError(disabled)) }
            do {
                let current = modelSettings(for: thread, in: project)
                if case let .favorite(account, model) = change {
                    try toggleRemoteFavorite(.init(account: account, model: model), current: current, inherited: inherited)
                } else if let next = try remotePick(change, from: current, inherited: inherited) {
                    try saveRemoteModel(next, for: ThreadKey(projectID: project.id, threadID: threadID))
                }
            } catch {
                return .failure(error as? WorkspaceError ?? WorkspaceError(error.localizedDescription))
            }
        }
        guard let (project, thread) = panelThread(threadID) else { return .failure(gone) }
        return .success(remoteModelPicker(current: modelSettings(for: thread, in: project), inherited: inherited,
                                          disabled: disabled))
    }

    /// The model picker of a thread a paired device is about to start, in `projectID` or without a project, for
    /// `choice` (the model New thread would start on, when there is none) after `change`. Nothing but a star is
    /// saved: the device hands the picker's choice back when it starts the thread.
    func remoteDraftModelPicker(in projectID: UUID?, choice: RemoteModelChoice?,
                                applying change: RemoteModelChange? = nil) -> Result<RemoteModelPicker, WorkspaceError> {
        do {
            let draft = try remoteDraft(in: projectID)
            let inherited = draft.project.modelOverride ?? workspace.model
            let base = modelSettings(for: draft.thread, in: draft.project)
            var current = try choice.map { try remoteModelSettings($0, base: base, inherited: inherited) } ?? base
            if case let .favorite(account, model)? = change {
                try toggleRemoteFavorite(.init(account: account, model: model), current: current, inherited: inherited)
            } else if let change, let next = try remotePick(change, from: current, inherited: inherited) {
                current = next
            }
            return .success(remoteModelPicker(current: current, inherited: inherited, disabled: nil))
        } catch {
            return .failure(error as? WorkspaceError ?? WorkspaceError(error.localizedDescription))
        }
    }

    /// The project a paired device's new thread starts in, and the draft New thread would open there. Without a
    /// project, a folder that stands in for the one the thread gets when it starts.
    private func remoteDraft(in projectID: UUID?) throws -> (project: Project, thread: Conversation) {
        guard let projectID else {
            return (Project(id: UUID(), path: "", title: "No project", kind: .scratch), NewThreadWorkspace.local.newDraft())
        }
        guard let found = workspace.projects.first(where: { $0.id == projectID && $0.detached != true && !$0.isScratch }) else {
            throw WorkspaceError("This project is no longer available.")
        }
        return (found, workspace.newThreadWorkspace(for: found).newDraft())
    }

    /// Why a thread's model cannot be changed now, in the words of the Mac's own picker while it is disabled
    /// (`canChooseComposerModel`). A turn that runs does not stand in the way: the pick is for the next one.
    private func remoteModelLock(_ thread: Conversation) -> String? {
        let locked = String(localized: "Model picker is disabled")
        if conversation?.id == thread.id { return canChooseComposerModel ? nil : locked }
        guard thread.importedPiSessionID == nil, thread.worktreeLaunch == nil, thread.composerSubmission == nil else {
            return locked
        }
        // A worker opening for the thread's next message was opened for the model it had.
        if let turn = parkedTurns[thread.id], ![.closed, .ready, .running].contains(turn.phase) { return locked }
        return nil
    }

    /// The settings a pick in the picker leads to, decided as the Mac's picker decides it (`chooseComposerModel`,
    /// `chooseComposerThinkingLevel`, `chooseComposerModelOption`); nil when the model already runs that way.
    private func remotePick(_ change: RemoteModelChange, from current: ModelSettings,
                            inherited: ModelSettings) throws -> ModelSettings? {
        let notOffered = WorkspaceError("This model does not offer that choice.")
        switch change {
        case let .model(account, model):
            let option = try remoteModelOption(.init(account: account, model: model), current: current, inherited: inherited)
            return current.identity == option.id ? nil : option.settings
        case let .level(name):
            guard let level = ModelSettings.ThinkingLevel(rawValue: name), var settings = try? current.validated(),
                  settings.provider != .local else { throw notOffered }
            let effort = effort(for: settings)
            guard effort.levels.contains(level) else { throw notOffered }
            if effort.selected == level { return nil }
            settings.thinkingLevel = level
            return settings
        case let .option(id, value):
            guard let settings = try? current.validated(),
                  let option = modelOptions(for: settings).all.first(where: { $0.id == id }), option.accepts(value) else {
                throw notOffered
            }
            return choosingModelOption(id, value, in: settings)
        case .favorite:
            return nil
        }
    }

    /// A model the picker lists for a thread on `current`, if it can run.
    private func remoteModelOption(_ identity: ModelSettings.Identity, current: ModelSettings,
                                   inherited: ModelSettings) throws -> ComposerModelOption {
        guard let option = modelPickerOptions(current: current, inherited: inherited).first(where: { $0.id == identity }) else {
            throw WorkspaceError("This model is no longer available.")
        }
        if let reason = option.unavailableReason { throw WorkspaceError(reason) }
        guard hasCredential(for: option.settings) else {
            throw WorkspaceError(option.settings.provider.missingCredentialMessage)
        }
        return option
    }

    /// The settings a device's choice stands for. The model is one the picker lists, the level is one of the
    /// app's, and an option is kept only where the account's agent lists it with that value: nothing the device
    /// sends becomes a setting unread.
    private func remoteModelSettings(_ choice: RemoteModelChoice, base: ModelSettings,
                                     inherited: ModelSettings) throws -> ModelSettings {
        let identity = ModelSettings.Identity(account: choice.account, model: choice.model)
        var settings = try remoteModelOption(identity, current: base, inherited: inherited).settings
        settings.thinkingLevel = nil
        if let name = choice.level {
            guard let level = ModelSettings.ThinkingLevel(rawValue: name), settings.provider != .local else {
                throw WorkspaceError("This model does not offer that choice.")
            }
            settings.thinkingLevel = level
        }
        // A pick of another model keeps the options chosen before it, as the Mac's picker does: an option another
        // model of the agent offers stays, for when a model that takes it is picked again.
        let listed = agentStatuses[settings.provider]?.models.flatMap { $0.options ?? [] } ?? []
        let options = (choice.options ?? [:]).filter { id, value in
            listed.contains { $0.id == id && ModelOptions.Option(descriptor: $0, value: nil).accepts(value) }
        }
        settings.options = options.isEmpty ? nil : options
        return try settings.validated()
    }

    /// Stars a model the picker lists, or takes the star from one that has it.
    private func toggleRemoteFavorite(_ identity: ModelSettings.Identity, current: ModelSettings,
                                      inherited: ModelSettings) throws {
        guard favoriteModels.contains(identity)
            || modelPickerOptions(current: current, inherited: inherited).contains(where: { $0.id == identity }) else {
            throw WorkspaceError("This model is no longer available.")
        }
        toggleFavoriteModel(identity)
    }

    /// Saves a paired device's pick for a thread, as `selectComposerModel` saves the Mac's own: the thread keeps it,
    /// and new threads start on it.
    private func saveRemoteModel(_ settings: ModelSettings, for key: ThreadKey) throws {
        if conversation?.id == key.threadID {
            guard selectComposerModel(settings) else { throw WorkspaceError("Could not apply model selection") }
            return
        }
        guard let p = workspace.projects.firstIndex(where: { $0.id == key.projectID }),
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == key.threadID }) else {
            throw WorkspaceError("This thread is no longer available.")
        }
        var updated = workspace
        updated.projects[p].conversations[t].modelSelection = settings
        updated.lastPickedModel = settings
        try persist(updated, navigation: .replace)
        // The pick is what new threads start on now: a draft the Mac shows unsent follows it.
        reopenForNewThreadModel()
    }

    private func remoteModelPicker(current: ModelSettings, inherited: ModelSettings, disabled: String?) -> RemoteModelPicker {
        let settings = (try? current.validated()) ?? current
        let favorites = favoriteModels
        let providers = modelPickerProviders(modelPickerOptions(current: current, inherited: inherited)).map { entry in
            let family = entry.provider.accountFamily
            return RemoteModelPicker.Provider(
                id: entry.account, title: entry.title, logo: entry.provider.logo?.remoteName,
                initial: entry.provider.logo == nil ? entry.provider.logoInitial : nil,
                family: family?.rawValue, familyTitle: family?.label, agent: entry.provider.isAgent ? true : nil,
                setup: entry.setupReason,
                models: entry.options.map {
                    .init(id: $0.settings.model, name: $0.name, unavailable: $0.unavailableReason,
                          favorite: favorites.contains($0.id) ? true : nil)
                })
        }
        let effort = effort(for: settings)
        let options = modelOptions(for: settings)
        return RemoteModelPicker(
            providers: providers, choice: RemoteModelChoice(settings), name: modelName(settings), chip: remoteModel(settings),
            effort: effort.isChoosable ? .init(levels: effort.levels.map { .init(id: $0.rawValue, label: $0.label) },
                                               selected: effort.selected.rawValue, defaultLevel: effort.defaultLevel.rawValue) : nil,
            thinking: options.thinking.map(RemoteModelPicker.Option.init),
            options: options.others.isEmpty ? nil : options.others.map(RemoteModelPicker.Option.init),
            speed: options.speed.map(RemoteModelPicker.Speed.init),
            ultracode: options.ultracode.map(RemoteModelPicker.Option.init), disabled: disabled)
    }

    // MARK: A paired device's workspace and permissions

    /// The Workspace menu of a thread a paired device is about to start in `projectID`, as the Mac draft's menu
    /// lists it: the project's checkout, a new worktree, and the worktree its latest thread in one runs in. A
    /// project without a Git repository has the first alone. `selected` is where New thread starts there.
    func remoteWorkspacePicker(in projectID: UUID) async -> Result<RemoteWorkspacePicker, WorkspaceError> {
        do {
            let draft = try remoteDraft(in: projectID)
            let git = GitWorkspace(path: draft.project.path)
            guard draft.project.folderIsAvailable, try await git.isInsideWorkTree() else {
                return .success(.init(choices: [.init(id: .local, label: ThreadLocation.project.label)], selected: .local))
            }
            var choices: [RemoteWorkspacePicker.Choice] = [
                .init(id: .local, label: String(localized: "Current checkout")),
                .init(id: .worktree, label: String(localized: "New worktree")),
            ]
            if let path = draft.project.previousWorktreePath(for: draft.thread),
               let checkout = try await git.worktrees().first(where: { $0.path == path }) {
                choices.append(.init(id: .previous, label: String(localized: "Previous worktree"),
                                     detail: checkout.branch ?? URL(fileURLWithPath: path).lastPathComponent))
            }
            return .success(.init(choices: choices, selected: draft.thread.workingLocation.needsWorktree ? .worktree : .local))
        } catch {
            return .failure(error as? WorkspaceError ?? WorkspaceError(error.localizedDescription))
        }
    }

    /// The permissions button of a thread's composer for a paired device, or nil where the Mac shows none: a
    /// thread that takes no message, and a model that runs no tools.
    func remotePermission(for thread: Conversation, in project: Project) -> RemotePermission? {
        let settings = modelSettings(for: thread, in: project)
        guard thread.providerSubagent == nil, settings.supportsTools else { return nil }
        return RemotePermission(remotePermissionResolution(of: thread, in: project, settings: settings))
    }

    /// The permissions a paired device can pick for a thread, after `change` if it makes one. A pick is saved in
    /// the setting the thread's mode comes from, and the thread runs by it from its next turn.
    func remotePermissionPicker(for threadID: UUID,
                                applying change: RemotePermissionChange? = nil) -> Result<RemotePermissionPicker, WorkspaceError> {
        let gone = WorkspaceError("This thread is no longer available.")
        guard let (project, thread) = panelThread(threadID), !thread.archived else { return .failure(gone) }
        guard thread.providerSubagent == nil else { return .failure(WorkspaceError("Runs on its own")) }
        do {
            if let change {
                try applyRemotePermission(change, to: thread, in: project, settings: modelSettings(for: thread, in: project))
            }
            guard let (project, thread) = panelThread(threadID) else { return .failure(gone) }
            return .success(try remotePermissionPicker(thread, in: project, settings: modelSettings(for: thread, in: project)))
        } catch {
            return .failure(error as? WorkspaceError ?? WorkspaceError(error.localizedDescription))
        }
    }

    /// The same for a thread a paired device is about to start, in `projectID` or without a project, on `choice`
    /// (the model New thread would start on, when there is none).
    func remoteDraftPermissionPicker(in projectID: UUID?, choice: RemoteModelChoice?,
                                     applying change: RemotePermissionChange? = nil) -> Result<RemotePermissionPicker, WorkspaceError> {
        func draft() throws -> (project: Project, thread: Conversation, settings: ModelSettings) {
            let draft = try remoteDraft(in: projectID)
            let base = modelSettings(for: draft.thread, in: draft.project)
            let settings = try choice.map {
                try remoteModelSettings($0, base: base, inherited: draft.project.modelOverride ?? workspace.model)
            } ?? base
            return (draft.project, draft.thread, settings)
        }
        do {
            if let change {
                let before = try draft()
                try applyRemotePermission(change, to: before.thread, in: before.project, settings: before.settings)
            }
            let current = try draft()
            return .success(try remotePermissionPicker(current.thread, in: current.project, settings: current.settings))
        } catch {
            return .failure(error as? WorkspaceError ?? WorkspaceError(error.localizedDescription))
        }
    }

    /// The mode the Mac's composer names for the thread: for the open thread what its button shows, which is the
    /// running turn's own mode while one runs.
    private func remotePermissionResolution(of thread: Conversation, in project: Project,
                                            settings: ModelSettings) -> ToolPermissionResolution {
        conversation?.id == thread.id ? composerPermission : threadPermission(in: project, thread: thread, provider: settings.provider)
    }

    /// The modes a delegated thread can run in: those within its project's setting and what it was granted
    /// (`offeredThreadPermissions`).
    private func remoteDelegatedPermissions(of thread: Conversation, in project: Project, provider: Provider) -> [ToolPermission] {
        let policy = workspace.resolvePermission(for: provider, in: project).mode
        let ceiling = policy.limited(by: thread.toolPermissionCeiling)
        return ToolPermission.offered(by: provider).filter { $0.limited(by: ceiling) == $0 }
    }

    /// Why a delegated thread's mode cannot be changed now: the Mac's own button waits while the thread works.
    private func remoteDelegatedPermissionLock(_ thread: Conversation) -> String? {
        let busy = conversation?.id == thread.id ? operationsInProgress
            : parkedTurns[thread.id].map { ![.closed, .ready].contains($0.phase) } == true
        return busy ? String(localized: "Wait for the active operation to finish.") : nil
    }

    private func remotePermissionPicker(_ thread: Conversation, in project: Project,
                                        settings: ModelSettings) throws -> RemotePermissionPicker {
        guard settings.supportsTools else { throw WorkspaceError("This model does not offer that choice.") }
        let provider = settings.provider
        let resolution = remotePermissionResolution(of: thread, in: project, settings: settings)
        func listed(_ modes: [ToolPermission]) -> [RemotePermissionPicker.Mode] {
            modes.map { .init(id: $0.rawValue, title: $0.title, summary: $0.summary) }
        }
        var picker = RemotePermissionPicker(chip: RemotePermission(resolution), scope: .thread, provider: providerTitle(provider),
                                            modes: listed([resolution.mode]), selected: resolution.mode.rawValue)
        if thread.automationRun?.context != nil {
            picker.disabled = String(localized: "A scheduled task sets this thread’s permissions.")
        } else if thread.delegatedPermission != nil {
            picker.modes = listed(remoteDelegatedPermissions(of: thread, in: project, provider: provider))
            picker.disabled = remoteDelegatedPermissionLock(thread)
        } else if project.isScratch {
            picker.scope = .provider
            picker.modes = listed(ToolPermission.offered(by: provider))
            picker.selected = workspace.basePermission(for: provider).rawValue
        } else {
            picker.scope = .project
            picker.project = project.displayTitle
            picker.modes = listed(ToolPermission.offered(by: provider))
            picker.selected = project.permissionOverride(for: provider)?.compatible(with: provider).rawValue
            picker.base = workspace.basePermission(for: provider).title
        }
        return picker
    }

    /// Saves a paired device's pick where the Mac keeps the thread's mode: a delegated thread's own mode, the base
    /// setting of the provider for a thread without a project, else the project's setting for the provider, which
    /// no mode sets back to the base setting. The mode is one the Mac offers there.
    private func applyRemotePermission(_ change: RemotePermissionChange, to thread: Conversation, in project: Project,
                                       settings: ModelSettings) throws {
        let notOffered = WorkspaceError("The requested provider does not offer that runtime mode.")
        guard settings.supportsTools else { throw notOffered }
        let provider = settings.provider
        let mode = try change.mode.map { name -> ToolPermission in
            guard let mode = ToolPermission(rawValue: name) else { throw notOffered }
            return mode
        }
        if thread.automationRun?.context != nil {
            throw WorkspaceError("A scheduled task sets this thread’s permissions.")
        } else if thread.delegatedPermission != nil {
            guard let mode, remoteDelegatedPermissions(of: thread, in: project, provider: provider).contains(mode) else {
                throw notOffered
            }
            if let lock = remoteDelegatedPermissionLock(thread) { throw WorkspaceError(lock) }
            guard mode != thread.delegatedPermission else { return }
            if conversation?.id == thread.id {
                try saveThread(thread.id) { $0.delegatedPermission = mode }
                reopenForPermissionChange()
            } else {
                try savePullRequestThread(ThreadKey(projectID: project.id, threadID: thread.id)) { $0.delegatedPermission = mode }
            }
        } else if project.isScratch {
            guard let mode else { throw notOffered }
            try updateProviderPreferences(provider) { $0.toolPermission = mode }
        } else {
            try updateToolPermission(mode, for: provider, inProject: project.id)
        }
    }

    // MARK: A paired device's row actions

    /// Does to a thread's row what the sidebar's own controls do on the Mac: settles it or brings it back, pins or
    /// unpins it, wakes a snoozed thread, or takes its Woke mark off. What already holds is done. Returns why it
    /// could not.
    func performRemoteRowAction(_ action: RemoteRowAction, on threadID: UUID) -> String? {
        guard let (project, thread) = panelThread(threadID), !thread.archived, thread.isDraft != true else {
            return String(localized: "This thread is no longer available.")
        }
        let target = ThreadSnoozeTarget(projectID: project.id, threadID: threadID)
        func move(to shelf: ThreadShelf) -> String? {
            guard thread.threadShelf != shelf else { return nil }
            moveConversation(threadID, in: project.id, to: shelf)
            // The sidebar's own button waits while an operation runs; a device is told so.
            return panelThread(threadID)?.thread.threadShelf == shelf ? nil : String(localized: "Wait for the active operation to finish.")
        }
        switch action {
        case .settle: return move(to: .settled)
        case .unsettle: return thread.threadShelf == .settled ? move(to: .active) : nil
        case .pin: return move(to: .pinned)
        case .unpin: return thread.threadShelf == .pinned ? move(to: .active) : nil
        case .wake:
            if case .snoozed(let until) = thread.snoozeStatus(at: now()) { wakeThread(target, until: until) }
        case .dismissWoke:
            if case .woke(let at) = thread.snoozeStatus(at: now()) { dismissWoke(target, at: at) }
        }
        return nil
    }

    /// The Snooze menu for a paired device: the Mac's presets, each with the time the thread would wake.
    func remoteSnoozeOptions(for threadID: UUID) -> Result<[RemoteSnoozeOption], WorkspaceError> {
        guard let (project, _) = panelThread(threadID),
              canSnooze(ThreadSnoozeTarget(projectID: project.id, threadID: threadID)) else {
            return .failure(WorkspaceError("This thread can no longer be snoozed at that time."))
        }
        let clock = now()
        return .success(snoozePresets.map {
            RemoteSnoozeOption(id: $0.id, label: $0.label,
                               detail: ThreadSnoozeSchedule.deadlineLabel($0.shownDeadline, after: clock))
        })
    }

    /// Snoozes a thread until one of the Mac's presets for a paired device. Returns why it could not.
    func snoozeRemoteThread(_ threadID: UUID, preset id: String) -> String? {
        guard let (project, _) = panelThread(threadID) else { return String(localized: "This thread is no longer available.") }
        let current = now()
        guard let preset = snoozePresets.first(where: { $0.id == id }),
              ThreadSnoozeSchedule.isFuture(preset.deadline(at: current), after: current) else {
            return String(localized: "That snooze time has passed. Choose another time.")
        }
        do {
            try snooze(ThreadSnoozeTarget(projectID: project.id, threadID: threadID), until: preset.deadline(at: current))
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Brings the thread's panel tab, and what a paired device shows of it, up to date.
    private func syncThreadPanel(_ threadID: UUID, reload: Bool = false, history: [ChatMessage]? = nil) {
        for session in [threadPanelSessions[threadID], remoteThreadSessions[threadID]] {
            if let session { syncThreadSession(session, reload: reload, history: history) }
        }
    }

    /// What a session shows for its thread: its background turn, the main view's connection when it holds the
    /// thread, else its saved transcript (or `history`, the transcript a turn just finished with).
    private func syncThreadSession(_ session: ThreadPanelSession, reload: Bool, history: [ChatMessage]?) {
        let threadID = session.threadID
        if let (project, thread) = panelThread(threadID), thread.providerSubagent?.nativeID != nil {
            let working = workingSubagentThreads[threadID] != nil
            session.apply(.init(phase: working ? .running : .ready,
                                messages: providerSubagentTranscript(threadID, projectID: project.id),
                                activity: working ? subagentActivity[threadID] ?? "" : ""))
            return
        }
        /// What the session shows already, with the saved transcript read first when it shows nothing or `reload`
        /// asks for it.
        func saved() -> [ChatMessage] {
            if history == nil, reload || session.messages.isEmpty, let store, let (project, _) = panelThread(threadID) {
                session.loadSavedMessages(from: store.history(project: project.id, conversation: threadID))
            }
            return history ?? session.messages
        }
        if let turn = parkedTurns[threadID] {
            // An agent that is still opening has not read the thread's history yet: the saved transcript stays in view.
            let opening = turn.phase == .connecting && turn.messages.isEmpty
            session.apply(.init(phase: turn.phase, messages: opening ? saved() : turn.messages, partial: turn.partial,
                                activity: turn.activity, approval: turn.approval, question: turn.question, error: turn.error))
        } else if process != nil, connectedThread?.threadID == threadID {
            // Opening again for a model or permission picked just now, the thread keeps its controls on the Mac
            // and shows no loading state (`isReopeningForSettings`): it reads as ready here too.
            session.apply(.init(phase: isReopeningForSettings ? .ready : phase, messages: messages, partial: partial,
                                activity: activity, approval: pendingToolApproval, question: pendingAgentQuestion, error: error))
        } else {
            session.apply(.init(phase: threadPanelPrompts[threadID] == nil ? .ready : .connecting, messages: saved(),
                                error: parkedErrors[threadID]))
        }
    }

    /// The panel's composer edits the thread's own unsent message, as its main view composer would.
    func canEditThreadPanel(_ threadID: UUID) -> Bool {
        guard conversation?.id != threadID, let (project, thread) = panelThread(threadID), thread.providerSubagent == nil,
              thread.composerSubmission == nil else { return false }
        return pullRequestThread(.init(projectID: project.id, threadID: threadID)) != nil
    }

    /// Sends while nothing runs or waits to run in the thread: no turn, no queued message, no delegated task at work.
    func canSendThreadPanel(_ threadID: UUID) -> Bool {
        guard canEditThreadPanel(threadID), let session = threadPanelSessions[threadID], session.phase == .ready,
              let (_, thread) = panelThread(threadID), parkedTurns[threadID] == nil,
              connectedThread?.threadID != threadID, threadPanelPrompts[threadID] == nil,
              !isPendingDelegationThread(threadID), (thread.queuedMessages ?? []).isEmpty else { return false }
        return !(thread.composerText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func editThreadPanelDraft(_ text: String, in threadID: UUID) {
        guard canEditThreadPanel(threadID), let (project, thread) = panelThread(threadID),
              (thread.composerText ?? "") != text,
              let p = workspace.projects.firstIndex(where: { $0.id == project.id }),
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == threadID }) else { return }
        var text = text
        if !text.isEmpty {
            let settings = modelSettings(for: thread, in: project)
            let leaked = String(localized: "Enter your API key in Settings › Providers.")
            if let key = try? credentialSecret(((try? settings.validated()) ?? settings).account), !key.isEmpty,
               text.contains(key) {
                parkedErrors[threadID] = leaked
                text = ""
                syncThreadPanel(threadID)
            } else if parkedErrors[threadID] == leaked {
                parkedErrors[threadID] = nil
                syncThreadPanel(threadID)
            }
        }
        let blank = { (value: String?) in (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        // The field already shows what was typed; the views hear of it when Send turns on or off.
        if blank(text) != blank(thread.composerText) { objectWillChange.send() }
        _workspace.quiet.projects[p].conversations[t].composerText = text.isEmpty ? nil : text
        // An unsent thread in the panel also shows its draft text as its sidebar title.
        scheduleComposerSave(typedDraft: thread.isDraft != true)
    }

    /// Sends the panel composer's message in a background turn of the thread, as the main view would once opened.
    func sendThreadPanel(_ threadID: UUID) {
        guard canSendThreadPanel(threadID), let store, let (project, thread) = panelThread(threadID) else { return }
        let key = ThreadKey(projectID: project.id, threadID: threadID)
        let text = (thread.composerText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        parkedErrors[threadID] = nil
        do {
            try checkBackgroundPrompt(text, on: modelSettings(for: thread, in: project).validated())
            let command = try openCommand(project: project, thread: thread, store: store)
            threadPanelPrompts[threadID] = text
            try savePullRequestThread(key) {
                $0.composerText = nil
                $0.lastActiveAt = now()
                if $0.threadShelf == .settled { $0.shelf = .active }
            }
            try startBackgroundTurn(key, command: command, store: store)
        } catch {
            restoreThreadPanelPrompt(threadID)
            parkedErrors[threadID] = error.localizedDescription
        }
        syncThreadPanel(threadID)
    }

    /// Throws why a message cannot go out in a background turn on `settings`, where no composer can ask: the agent
    /// is unavailable, the provider has no key, or the message holds the key.
    private func checkBackgroundPrompt(_ text: String, on settings: ModelSettings) throws {
        if settings.provider.isAgent {
            if let reason = agentUnavailableReason(settings.provider) { throw WorkspaceError(reason) }
        } else if let secret = try credentialSecret(settings.account) {
            if !secret.isEmpty, text.contains(secret) {
                throw WorkspaceError("Enter your API key in Settings › Providers.")
            }
        } else if settings.provider.piProviderID == nil || !hasCredential(for: settings) {
            throw WorkspaceError(settings.provider.missingCredentialMessage)
        }
    }

    private func deliverParkedPanelPrompt(_ turn: ParkedTurn, history: [ChatMessage], supportsImages: Bool) {
        let id = turn.thread.threadID
        guard turn.phase == .connecting, let text = threadPanelPrompts.removeValue(forKey: id) else { return }
        do {
            guard let state = pullRequestThread(turn.thread),
                  (try? modelSettings(for: state.thread, in: state.project).validated()) == turn.model else {
                throw WorkspaceError("Reconnect this thread to its selected model before sending.")
            }
            if state.thread.historyModel != turn.model {
                try savePullRequestThread(turn.thread) { $0.historyModel = turn.model }
            }
            let mentioned = threadContexts(in: text)
            try sendPrompt(SendPrompt(turnID: turn.turnID, text: text, submissionID: turn.turnID,
                                      threadContexts: mentioned.isEmpty ? nil : mentioned),
                           to: turn.worker, in: turn.thread)
            composerDidSubmit.send(id)
            turn.phase = .running
            turn.messages = history
            turn.supportsImages = supportsImages
            turnStartTimes[id] = now()
            backgroundTurns[id] = turn.status
        } catch {
            restoreThreadPanelPrompt(id, text)
            endParkedTurn(id, error: error.localizedDescription)
        }
    }

    /// Puts a message the panel could not send back in the thread's composer, ahead of anything typed since.
    private func restoreThreadPanelPrompt(_ threadID: UUID, _ text: String? = nil) {
        guard let text = text ?? threadPanelPrompts.removeValue(forKey: threadID),
              let p = workspace.projects.firstIndex(where: { project in project.conversations.contains { $0.id == threadID } }),
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == threadID }) else { return }
        let current = workspace.projects[p].conversations[t].composerText ?? ""
        _ = save(navigation: .replace) {
            $0.projects[p].conversations[t].composerText = current.isEmpty ? text : text + "\n\n" + current
        }
    }

    /// Stops the thread's turn: a delegated task's through cancelling the task, any other's by cancelling the turn.
    func stopThreadPanel(_ threadID: UUID) {
        if let task = workspace.delegatedTasks?.first(where: {
            $0.childThreadID == threadID && $0.remoteRequest == nil && !$0.status.isTerminal
        }) {
            cancelDelegation(task.id)
            return
        }
        guard let turn = parkedTurns[threadID] else { return }
        if turn.phase == .connecting {
            endParkedTurn(threadID, error: nil)
            return
        }
        guard turn.phase.canStop else { return }
        cancelDelegationCalls(for: threadID)
        cancelPullRequestCalls(for: threadID)
        cancelAutomationCalls(for: threadID)
        if let approval = turn.approval, let continuation = appToolApprovals.removeValue(forKey: approval.requestID) {
            continuation.resume(returning: false)
        }
        turn.phase = .stopping
        turn.approval = nil
        turn.question = nil
        backgroundTurns[threadID] = turn.status
        syncThreadPanel(threadID)
        do { try turn.worker.send(CancelPrompt(turnID: turn.turnID)) }
        catch { endParkedTurn(threadID, error: nil); return }
        let worker = turn.worker
        Task { [weak self, weak worker] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, let worker, let parked = self.parkedTurns[threadID], parked.worker === worker,
                  parked.phase == .stopping else { return }
            self.endParkedTurn(threadID, error: nil)
        }
    }

    /// Answers the tool approval a background turn shown in the panel waits on.
    func respondThreadPanel(_ approval: ToolApproval, decision: ToolApprovalDecision) {
        let threadID = approval.threadID
        guard let turn = parkedTurns[threadID], turn.phase == .running, turn.approval?.requestID == approval.requestID,
              approval.turnID == turn.turnID else { return }
        turn.approval = nil
        if decision == .decline { turn.activity = "" }
        backgroundTurns[threadID] = turn.status
        defer { syncThreadPanel(threadID) }
        if let continuation = appToolApprovals.removeValue(forKey: approval.requestID) {
            continuation.resume(returning: decision == .approve)
            return
        }
        do {
            try turn.worker.send(ToolApprovalResult(approval, decision: decision))
        } catch {
            endParkedTurn(threadID, error: String(localized: "The Pi helper disconnected while sending the tool decision."))
        }
    }

    /// Answers the question a background turn shown in the panel waits on.
    func answerThreadPanelQuestion(_ scope: AgentQuestionScope, decision: AgentQuestionReply.Decision) {
        let threadID = scope.threadID
        guard let turn = parkedTurns[threadID], turn.phase == .running, let pending = turn.question,
              pending.request.scope == scope, scope.turnID == turn.turnID, !pending.submitting else { return }
        defer { syncThreadPanel(threadID) }
        if case .answer(let answers) = decision, let account = turn.model?.account {
            let texts = answers.compactMap { answer -> String? in
                if case .text(let text) = answer.value { return text }
                return nil
            }
            do {
                if let key = try credentialSecret(account), !key.isEmpty, texts.contains(where: { $0.contains(key) }) {
                    turn.question?.error = String(localized: "Remove the API key from your answer.")
                    return
                }
            } catch {
                turn.question?.error = error.localizedDescription
                return
            }
        }
        turn.question?.error = nil
        turn.question?.submitting = true
        do {
            try turn.worker.send(AgentQuestionReply(scope: scope, decision: decision))
        } catch {
            endParkedTurn(threadID,
                          error: String(localized: "The Pi helper disconnected while sending the question response."))
        }
    }
}

// MARK: - The agents' own subagents

extension WorkspaceModel {
    /// The child threads of a thread's own subagents (provider-subagents.mjs), in the order they started.
    func providerSubagents(of threadID: UUID) -> [Conversation] {
        let children: [Conversation] = threadProjects.flatMap(\.conversations).filter { thread in
            guard let record = thread.providerSubagent else { return false }
            return record.parentThreadID == threadID && record.nativeID != nil
        }
        return children.sorted { first, second in
            let a: Date = first.providerSubagent?.startedAt ?? .distantPast
            let b: Date = second.providerSubagent?.startedAt ?? .distantPast
            return a < b
        }
    }

    /// How many subagents the open thread's running turn waits on: those it started that are still at work, the app's
    /// delegated tasks and the agent's own (T3 Code's "Waiting on a subagent" in place of the working label).
    func subagentsAwaited(in threadID: UUID) -> Int {
        guard conversation?.id == threadID, phase.isRunning,
              let turn = messages.last(where: { $0.role == .user })?.id else { return 0 }
        let natives = providerSubagents(of: threadID).filter {
            $0.providerSubagent?.parentMessageID == turn && $0.providerSubagent?.isWorking == true
        }
        let delegated = delegatedTasks(for: threadID).filter { $0.parentMessageID == turn && !delegationStatus($0).isTerminal }
        return natives.count + delegated.count
    }

    /// The background shells the open thread's agent runs now, such as Claude's `run_in_background` commands: the
    /// working row says they run, and so does the composer once the turn ended.
    func backgroundTasks(of threadID: UUID) -> [AgentBackgroundTask] {
        guard conversation?.id == threadID else { return [] }
        return agentBackgroundTasks[threadID] ?? []
    }

    private func setBackgroundTasks(_ tasks: [AgentBackgroundTask], of threadID: UUID) {
        guard (agentBackgroundTasks[threadID] ?? []) != tasks else { return }
        agentBackgroundTasks[threadID] = tasks.isEmpty ? nil : tasks
    }

    /// The agent's own subagents still at work after the open thread's turn ended, such as Claude's background
    /// agents: the composer says they run.
    func backgroundSubagents(of threadID: UUID) -> [Conversation] {
        guard conversation?.id == threadID, !phase.isRunning else { return [] }
        return providerSubagents(of: threadID).filter { $0.providerSubagent?.isWorking == true }
    }

    /// How many of a thread's own subagents are at work now, whether or not its turn still runs (T3 Code's
    /// runningSubagentCount), for its sidebar row.
    func runningSubagentCount(of threadID: UUID) -> Int {
        workingSubagentThreads.values.reduce(0) { $0 + ($1 == threadID ? 1 : 0) }
    }

    /// A provider subagent's latest line of progress while it works, else the one it last saved.
    func providerSubagentProgress(_ thread: Conversation) -> String? {
        liveSubagentProgress[thread.id] ?? thread.providerSubagent?.progress
    }

    /// Whether the agent that runs the subagent can stop it now: Claude Code's stop_task, while its parent's agent
    /// runs here.
    func canStopProviderSubagent(_ childID: UUID) -> Bool {
        stoppableSubagents.contains(childID) && subagentParentWorker(childID) != nil
    }

    /// T3 Code's Stop on a provider subagent: its parent's agent stops that one task, which then reports itself
    /// stopped.
    func stopProviderSubagent(_ childID: UUID) {
        guard canStopProviderSubagent(childID), let worker = subagentParentWorker(childID),
              let nativeID = panelThread(childID)?.thread.providerSubagent?.nativeID else { return }
        stoppableSubagents.remove(childID)
        do { try worker.send(StopSubagent(nativeId: nativeID)) } catch {
            stoppableSubagents.insert(childID)
            toasts.add(.error, title: String(localized: "Could not stop subagent"))
        }
    }

    private func subagentParentWorker(_ childID: UUID) -> (any PiConnection)? {
        guard let parent = panelThread(childID)?.thread.providerSubagent?.parentThreadID else { return nil }
        if let process, connectedThread?.threadID == parent { return process }
        return parkedTurns[parent]?.worker ?? lingeringAgents[parent]?.worker
    }

    /// The child thread of the parent's subagent `nativeID`, with its project.
    private func providerSubagentChild(_ nativeID: String, parent: ThreadKey) -> (p: Int, t: Int)? {
        guard let p = workspace.projects.firstIndex(where: { $0.id == parent.projectID }),
              let t = workspace.projects[p].conversations.firstIndex(where: {
                  $0.providerSubagent?.parentThreadID == parent.threadID && $0.providerSubagent?.nativeID == nativeID
              }) else { return nil }
        return (p, t)
    }

    /// A subagent's report: its first one makes its child thread in the parent's project and checkout, titled as T3
    /// Code titles it; later ones keep its state. `after` is the parent's last message, which its timeline row follows.
    private func receiveProviderSubagent(_ update: ProviderSubagentUpdate, parent: ThreadKey, provider: Provider?,
                                         after parentMessageID: String?) {
        if let (p, t) = providerSubagentChild(update.nativeID, parent: parent) {
            let child = workspace.projects[p].conversations[t]
            guard var record = child.providerSubagent else { return }
            let saved = record
            record.status = update.status
            record.model = update.model ?? record.model
            record.effort = update.effort ?? record.effort
            record.prompt = update.prompt ?? record.prompt
            record.result = update.result
            record.startedAt = update.startedAt ?? record.startedAt
            record.completedAt = update.completedAt
            let live = liveSubagentProgress[child.id]
            trackProviderSubagent(child.id, parent: parent.threadID, update)
            // Progress alone stays live; it is saved with the next change of state.
            var compared = record
            compared.progress = saved.progress
            if compared != saved {
                record.progress = update.progress ?? live ?? saved.progress
                _ = save(navigation: .replace) { $0.projects[p].conversations[t].providerSubagent = record }
            }
            syncThreadPanel(child.id)
            return
        }
        guard update.status.isWorking, let p = workspace.projects.firstIndex(where: { $0.id == parent.projectID }),
              let parentThread = workspace.projects[p].conversations.first(where: { $0.id == parent.threadID })
        else { return }
        let project = workspace.projects[p]
        let ordinal = project.conversations.filter {
            $0.providerSubagent?.parentThreadID == parent.threadID && $0.providerSubagent?.nativeID != nil
        }.count + 1
        var child = Conversation(id: UUID(), title: Conversation.ProviderSubagent.threadTitle(
            title: update.title, prompt: update.prompt, parentTitle: parentThread.displayTitle, ordinal: ordinal), isDraft: false)
        child.location = parentThread.location
        child.lastActiveAt = now()
        // The parent's model stands in until the provider reports the subagent's; its effort does not carry over.
        var selection = modelSettings(for: parentThread, in: project)
        selection.thinkingLevel = nil
        child.modelSelection = selection
        child.providerSubagent = .init(parentThreadID: parent.threadID, model: update.model, effort: update.effort,
                                       nativeID: update.nativeID, provider: provider, prompt: update.prompt,
                                       status: update.status, progress: update.progress, result: update.result,
                                       startedAt: update.startedAt ?? now(), completedAt: update.completedAt,
                                       parentMessageID: parentMessageID)
        trackProviderSubagent(child.id, parent: parent.threadID, update)
        _ = save(navigation: .replace) { workspace in
            guard let index = workspace.projects.firstIndex(where: { $0.id == parent.projectID }) else { return }
            workspace.projects[index].conversations.append(child)
        }
    }

    private func trackProviderSubagent(_ childID: UUID, parent: UUID, _ update: ProviderSubagentUpdate) {
        if update.status.isWorking {
            if workingSubagentThreads[childID] != parent { workingSubagentThreads[childID] = parent }
            if liveSubagentProgress[childID] != update.progress { liveSubagentProgress[childID] = update.progress }
        } else {
            if workingSubagentThreads[childID] != nil { workingSubagentThreads[childID] = nil }
            subagentActivity[childID] = nil
            if liveSubagentProgress[childID] != nil { liveSubagentProgress[childID] = nil }
        }
        if update.stoppable != stoppableSubagents.contains(childID) {
            if update.stoppable { stoppableSubagents.insert(childID) } else { stoppableSubagents.remove(childID) }
        }
    }

    /// A message of the subagent's own conversation, kept as its thread's transcript.
    private func receiveProviderSubagentMessage(_ message: ProviderSubagentMessage, parent: ThreadKey) {
        guard let (p, t) = providerSubagentChild(message.nativeID, parent: parent) else { return }
        let projectID = workspace.projects[p].id
        let childID = workspace.projects[p].conversations[t].id
        var transcript = providerSubagentTranscript(childID, projectID: projectID)
        let entry = ChatMessage(id: message.id, role: message.role, text: message.text)
        if let index = transcript.firstIndex(where: { $0.id == message.id }) {
            guard transcript[index] != entry else { return }
            transcript[index] = entry
        } else {
            transcript.append(entry)
        }
        subagentTranscripts[childID] = transcript
        if let store {
            let folder = store.history(project: projectID, conversation: childID)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            TranscriptSnapshot.save(transcript, threadID: childID, in: folder)
        }
        if conversation?.id == childID { messages = transcript }
        syncThreadPanel(childID)
    }

    private func receiveProviderSubagentActivity(nativeID: String, text: String, parent: ThreadKey) {
        guard let (p, t) = providerSubagentChild(nativeID, parent: parent) else { return }
        let childID = workspace.projects[p].conversations[t].id
        guard workingSubagentThreads[childID] != nil else { return }
        subagentActivity[childID] = text
        syncThreadPanel(childID)
    }

    /// The subagent's conversation: what arrived while the app runs, else its saved transcript.
    private func providerSubagentTranscript(_ childID: UUID, projectID: UUID) -> [ChatMessage] {
        if let transcript = subagentTranscripts[childID] { return transcript }
        guard let store else { return [] }
        let saved = TranscriptSnapshot.load(threadID: childID, from: store.history(project: projectID, conversation: childID)) ?? []
        subagentTranscripts[childID] = saved
        return saved
    }

    /// The parent's agent is gone, and its subagents with it: those still at work are interrupted.
    private func settleProviderSubagents(of parentID: UUID) {
        let children = providerSubagents(of: parentID)
        for child in children {
            stoppableSubagents.remove(child.id)
            subagentActivity[child.id] = nil
        }
        let working = Set(children.filter { $0.providerSubagent?.isWorking == true }.map(\.id))
        guard !working.isEmpty else { return }
        let ended = now()
        let progress = liveSubagentProgress
        _ = save(navigation: .replace) { workspace in
            for p in workspace.projects.indices {
                for t in workspace.projects[p].conversations.indices
                where working.contains(workspace.projects[p].conversations[t].id) {
                    let id = workspace.projects[p].conversations[t].id
                    workspace.projects[p].conversations[t].providerSubagent?.status = .interrupted
                    workspace.projects[p].conversations[t].providerSubagent?.completedAt = ended
                    if let line = progress[id] { workspace.projects[p].conversations[t].providerSubagent?.progress = line }
                }
            }
        }
        for id in working {
            workingSubagentThreads[id] = nil
            liveSubagentProgress[id] = nil
            syncThreadPanel(id)
        }
    }
}

// MARK: - Compact idle threads

extension WorkspaceModel {
    /// Settings → Providers → Advanced → Compact idle threads. Nil, like When you return, is the default.
    func setIdleCompaction(_ mode: IdleCompactionMode?) {
        var updated = workspace
        updated.idleCompaction = mode == .standard ? nil : mode
        guard updated.idleCompaction != workspace.idleCompaction else { return }
        do { try persist(updated) } catch { self.error = error.localizedDescription }
    }

    /// Whether the user chose Don't ask again at the instance's resume prompt (T3 Code's resume-compaction-dismissed).
    func resumeCompactionDismissed(for provider: Provider) -> Bool {
        workspace.dismissedResumeCompaction?.contains(provider.rawValue) == true
    }

    private func dismissResumeCompaction(for provider: Provider?) {
        guard let provider, !resumeCompactionDismissed(for: provider) else { return }
        var updated = workspace
        updated.dismissedResumeCompaction = (updated.dismissedResumeCompaction ?? []) + [provider.rawValue]
        try? persist(updated, navigation: .replace)
    }

    /// The sidebar's status of a thread's running turn: an idle compaction runs without one (T3 Code's silent run),
    /// unless it waits on the user.
    func sidebarTurnStatus(of threadID: UUID, automationApproval: Bool = false) -> BackgroundTurnStatus? {
        let status = turnStatus(of: threadID, automationApproval: automationApproval)
        return status == .working && silentCompactionThreads.contains(threadID) ? nil : status
    }

    /// T3 Code's Waiting row: subagents of the thread's agent still work, which the thread waits on once no turn
    /// runs in it. Background commands and monitors are not waited on, as in T3 Code.
    func isWaitingOnBackgroundWork(_ threadID: UUID) -> Bool {
        workingSubagentThreads.values.contains(threadID)
    }

    // MARK: Background work

    /// What T3 Code's Stop on background work stops in the open thread: its background commands and monitors, and
    /// its subagents still at work.
    private func backgroundWorkIDs(of threadID: UUID) -> Set<String> {
        Set(backgroundTasks(of: threadID).map(\.id)).union(backgroundSubagents(of: threadID).map(\.id.uuidString))
    }

    /// Stop was pressed and what it stops has not all gone yet; after 10 seconds it can be pressed again, as in T3 Code.
    func isStoppingBackgroundWork(of threadID: UUID) -> Bool {
        guard let stop = backgroundWorkStop, stop.threadID == threadID, now() < stop.retryAt else { return false }
        return !stop.ids.isDisjoint(with: backgroundWorkIDs(of: threadID))
    }

    /// Stop works while the open thread's agent runs here and between its turns: the working row offers it while
    /// a turn runs, and the composer banner once the turn ended.
    func canStopBackgroundWork(of threadID: UUID) -> Bool {
        conversation?.id == threadID && process != nil && connectedThread?.threadID == threadID &&
            (phase == .ready || phase.canStop) &&
            !isStoppingBackgroundWork(of: threadID) && !backgroundWorkIDs(of: threadID).isEmpty
    }

    /// T3 Code's Stop on background work: the agent ends the thread's background commands, monitors and subagents.
    /// Claude Code's process closes with them, and the next message resumes the conversation in a new one.
    func stopBackgroundWork(of threadID: UUID) {
        guard canStopBackgroundWork(of: threadID), let process else { return }
        do {
            try process.send(StopBackgroundWork())
        } catch {
            self.error = String(localized: "Failed to stop background work.")
            return
        }
        let retryAt = now().addingTimeInterval(10)
        backgroundWorkStop = BackgroundWorkStop(threadID: threadID, ids: backgroundWorkIDs(of: threadID), retryAt: retryAt)
        backgroundWorkStopExpiry?.cancel()
        backgroundWorkStopExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, self.backgroundWorkStop?.retryAt == retryAt else { return }
            self.backgroundWorkStop = nil
        }
    }

    private func backgroundWorkStopFailed(in threadID: UUID?) {
        guard let threadID, backgroundWorkStop?.threadID == threadID else { return }
        backgroundWorkStopExpiry?.cancel()
        backgroundWorkStop = nil
        if conversation?.id == threadID { error = String(localized: "Failed to stop background work.") }
    }

    // MARK: When you return

    /// The tokens the open thread's next message compacts first (T3 Code's resumeCompactionTokens), or nil: a Claude
    /// thread that holds at least 200,000 tokens and sat idle past its prompt cache, while nothing runs or waits in it,
    /// no `/clear` is armed, its instance does not compact Never and the user did not choose Don't ask again.
    func compactBeforeSendTokens(at date: Date) -> Int? {
        guard let thread = conversation, !thread.archived, thread.isDraft != true, phase == .ready,
              !operationsInProgress, canUseQueue, queueEdit == nil, pendingToolApproval == nil,
              pendingAgentQuestion == nil, let provider = connectedModel?.provider, provider.isClaude,
              effectiveModel.provider == provider, !freshSessionThreads.contains(thread.id),
              !resumeCompactionDismissed(for: provider) else { return nil }
        return IdleCompaction.returnTokens(record: threadContextRecords[thread.id],
                                           mode: workspace.idleCompactionMode(for: provider), now: date)
    }

    /// Whether the open thread's next message keeps its full history (the composer's Keep).
    var keepsFullHistory: Bool { conversation.map { keepFullHistoryThreads.contains($0.id) } ?? false }

    func toggleKeepFullHistory() {
        guard let id = conversation?.id else { return }
        if keepFullHistoryThreads.remove(id) == nil { keepFullHistoryThreads.insert(id) }
    }

    /// Whether sending `text` now compacts first: T3 Code's compactBeforeSend, unless the message is a `/compact` of
    /// its own.
    func compactsBeforeSending(_ text: String, at date: Date) -> Bool {
        compactBeforeSendTokens(at: date) != nil && !keepsFullHistory && !IdleCompaction.startsWithCommand(text)
    }

    /// Compact and send: the message waits in the queue while `/compact` runs as its own turn, then goes out. It
    /// counts as sent now, as T3 Code's queued message does, so the thread moves up the sidebar.
    private func compactBeforeSending(_ text: String, attachments: [ComposerAttachment]?, in thread: Conversation,
                                      using process: any PiConnection) throws {
        try preparePrompt(in: thread)
        let resumes = queuedMessages.isEmpty
        try saveThread(thread.id) {
            $0.queuedMessages = ($0.queuedMessages ?? []) + [QueuedMessage(text: text, attachments: attachments)]
            $0.recordPrompt(text)
        }
        fileMentionDrag = nil
        if resumes { queueDelivery.paused = false }
        try beginTurn(IdleCompaction.command, using: process, idleCompaction: .onReturn)
    }

    // MARK: Before the cache expires

    private func cancelIdleCompaction(_ threadID: UUID) {
        idleCompactionTimers.removeValue(forKey: threadID)?.cancel()
    }

    /// After a turn ends, waits until shortly before the prompt cache of the thread's last Claude request expires and
    /// compacts the thread then, when its instance compacts Before the cache expires (T3 Code's
    /// IdleCompactionService). A turn that failed, stopped or was itself a `/compact` waits for none.
    private func armIdleCompaction(_ key: ThreadKey, history: [ChatMessage], completed: Bool, provider: Provider?) {
        cancelIdleCompaction(key.threadID)
        guard completed, let provider, provider.isClaude, workspace.idleCompactionMode(for: provider) == .beforeCacheExpires,
              let prompt = history.last(where: { $0.role == .user }),
              !IdleCompaction.isCommand(prompt.text, attachments: prompt.attachments?.count ?? 0) else { return }
        idleCompactionTimers[key.threadID] = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let window = self.idleCompactionWindow(key) else { break }
                let wait = window.start.timeIntervalSince(self.now())
                if wait > 0 {
                    do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                    continue
                }
                self.idleCompactionTimers[key.threadID] = nil
                self.dispatchIdleCompaction(key)
                return
            }
            if !Task.isCancelled { self?.idleCompactionTimers[key.threadID] = nil }
        }
    }

    /// When the thread compacts before its cache expires, checked again each time the timer wakes: the mode may have
    /// changed, the thread may be archived, settled or snoozed, and work may have started or be waiting in it.
    private func idleCompactionWindow(_ key: ThreadKey) -> DateInterval? {
        guard let project = workspace.projects.first(where: { $0.id == key.projectID && $0.detached != true }),
              let thread = project.conversations.first(where: { $0.id == key.threadID }), thread.isDraft != true
        else { return nil }
        let provider = modelSettings(for: thread, in: project).provider
        guard provider.isClaude, workspace.preferences(for: provider).isEnabled,
              workspace.idleCompactionMode(for: provider) == .beforeCacheExpires else { return nil }
        let id = thread.id
        let open = openThreadKey == key
        let running = turnStatus(of: id) != nil || parkedTurns[id] != nil || idleCompactionStarts.contains(id) ||
            (open && phase != .ready) || (open && operationsInProgress)
        let state = IdleCompaction.ThreadState(
            archived: thread.archived,
            settled: thread.threadShelf == .settled,
            snoozed: thread.snoozedUntil.map { $0 > now() } ?? false,
            child: thread.providerSubagent != nil || subagentParent(of: id) != nil,
            busy: running || threadPanelPrompts[id] != nil || !(thread.queuedMessages ?? []).isEmpty ||
                !(thread.pullRequestWakes ?? []).isEmpty || thread.automationRun?.stage.isQueued == true ||
                thread.automationRun?.stage.turnID != nil || pendingDelegationDelivery(key) != nil ||
                thread.worktreeLaunch != nil || thread.composerSubmission != nil || (open && queueEdit != nil),
            waitingOnUser: (open && (pendingToolApproval != nil || pendingAgentQuestion != nil)) ||
                thread.automationRun?.stage == .waitingForApproval,
            pendingMergeBack: thread.contextTransfers?.contains { $0.status == .pending } == true,
            backgroundWork: hasBackgroundWork(id),
            onClaude: threadContextRecords[id]?.provider == provider)
        return IdleCompaction.cacheExpiryWindow(record: threadContextRecords[id], state: state, now: now())
    }

    /// Sends the `/compact` as a turn of its own (T3 Code's server-sent idle compaction): in the open thread on its
    /// worker, else on a background worker opened for it.
    private func dispatchIdleCompaction(_ key: ThreadKey) {
        guard idleCompactionWindow(key) != nil, let store,
              let project = workspace.projects.first(where: { $0.id == key.projectID }),
              let thread = project.conversations.first(where: { $0.id == key.threadID }) else { return }
        if key == openThreadKey {
            guard connectedThread == key, let process, canStartQueuedMessage, queuedMessages.isEmpty,
                  connectedModel?.provider.isClaude == true,
                  connectedModel == (try? effectiveModel.validated()) else { return }
            if reopenForPermissionChange(beforeTurn: true) { return }
            try? beginTurn(IdleCompaction.command, using: process, idleCompaction: .beforeCacheExpires)
            return
        }
        guard connectedThread != key else { return }
        idleCompactionStarts.insert(key.threadID)
        silentCompactionThreads.insert(key.threadID)
        do {
            try startBackgroundTurn(key, command: openCommand(project: project, thread: thread, store: store), store: store)
        } catch {
            idleCompactionStarts.remove(key.threadID)
            silentCompactionThreads.remove(key.threadID)
        }
    }

    private func deliverParkedIdleCompaction(_ turn: ParkedTurn, history: [ChatMessage], supportsImages: Bool) {
        guard turn.phase == .connecting else { return }
        do {
            try sendPrompt(SendPrompt(turnID: turn.turnID, text: IdleCompaction.command,
                                      idleCompaction: .beforeCacheExpires),
                           to: turn.worker, in: turn.thread)
            turn.phase = .running
            turn.messages = history
            turn.supportsImages = supportsImages
            turnStartTimes[turn.thread.threadID] = now()
        } catch {
            endParkedTurn(turn.thread.threadID, error: error.localizedDescription)
        }
    }
}
