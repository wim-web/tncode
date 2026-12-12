import Combine
import Foundation
import Observation

/// A project's threads as a paired device lists them: the sidebar's folder.
struct RemoteProject: Encodable, Equatable {
    let id: UUID
    let title: String
    /// The two letters of the project's icon.
    let monogram: String
    let threads: [RemoteThread]
    /// The folder of the threads without a project. A new one of those names no project.
    var scratch: Bool?
    /// The model a new thread here starts on.
    var model: RemoteThreadUpdate.Model?
}

/// A project group, which a device's project filter shows in one tap.
struct RemoteProjectGroup: Encodable, Equatable {
    let id: UUID
    let name: String
    let projects: [UUID]
}

struct RemoteThread: Encodable, Equatable {
    let id: UUID
    let title: String
    /// The sidebar's status word (`SidebarRowState.Badge`), or nil for a quiet thread.
    let status: String?
    /// Milliseconds since 1970.
    let updatedAt: Double?
    /// A quiet row, which the sidebar draws dimmer and lighter.
    let receded: Bool?
    /// When the running turn began.
    let workingSince: Double?
    /// The project's name, for a thread listed outside its folder: on a shelf, or as a card.
    var project: String?
    /// The folder such a thread belongs to, for the device's project filter.
    var projectID: UUID?
    /// The letters of the project's icon, on a card.
    var monogram: String?
    /// When a snoozed thread wakes.
    var wakesAt: Double?
    /// Pinned above the folders.
    var pinned: Bool?
    /// A message typed on the Mac and left unsent.
    var unsent: Bool?
    /// How many of the thread's terminals and of its agent's own subagents run something now.
    var terminals: Int?
    var subagents: Int?
    var pullRequest: PullRequest?
    var issues: Issues?
    /// The mark of the thread's provider: "openai", "claude", "anthropic", "github" or "opencode".
    var provider: String?
    /// Whether the Mac would offer Snooze for it now.
    var canSnooze: Bool?

    /// The row's pull request badge: the number (or `+count`), the state its glyph and color follow, and CI.
    struct PullRequest: Encodable, Equatable {
        let text: String
        /// "open", "draft", "merged" or "closed"; nil until the pull request has been read.
        let state: String?
        /// "passed", "pending" or "failed".
        let checks: String?
        let label: String

        init(_ badge: SidebarPullRequestBadge) {
            text = badge.text
            state = switch badge.state {
            case .open?: "open"
            case .draft?: "draft"
            case .merged?: "merged"
            case .closed?: "closed"
            case .unknown?, nil: nil
            }
            checks = switch badge.checks {
            case .passed?: "passed"
            case .pending?: "pending"
            case .failed?: "failed"
            case nil: nil
            }
            label = badge.label
        }
    }

    struct Issues: Encodable, Equatable {
        let text: String
        let label: String
    }
}

/// The machine the threads run on, which a row's second line names.
struct RemoteMachine: Encodable, Equatable {
    /// "laptop", "desktop", "macMini", "macStudio" or "server".
    let kind: String
    let label: String

    init(_ environment: SidebarEnvironment) {
        kind = switch environment.machine {
        case .laptop: "laptop"
        case .desktop: "desktop"
        case .macMini: "macMini"
        case .macStudio: "macStudio"
        case .server: "server"
        }
        label = environment.label
    }
}

/// The sidebar as a paired device lists it, laid out as Settings → Appearance lays the Mac's out: the pinned
/// threads as cards, then each project's folder (or, ungrouped, every thread as a card in the sidebar's own order),
/// then the snoozed and the settled shelves.
struct RemoteThreadList: Encodable, Equatable {
    let type = "threads"
    /// Threads are grouped in project folders.
    let grouped: Bool
    /// A folder's threads take two lines: the title, then the machine, pull requests, issues and provider.
    let multiline: Bool
    let machine: RemoteMachine
    let pinned: [RemoteThread]
    /// Every other listed thread, when they are not grouped. The folders then hold none.
    let active: [RemoteThread]
    let projects: [RemoteProject]
    let snoozed: [RemoteThread]
    let settled: [RemoteThread]
    var groups: [RemoteProjectGroup]?
    /// The model a new thread without a project starts on.
    var scratchModel: RemoteThreadUpdate.Model?
}

/// An account's subscription limits as the sidebar's rings show them.
struct RemoteLimits: Encodable, Equatable {
    struct Window: Encodable, Equatable {
        let id: String
        /// "5h", "Week", "Week · Opus".
        let label: String
        /// The share left, 0 to 100.
        let remaining: Int
        /// Milliseconds since 1970.
        let resetsAt: Double?
    }

    let id: String
    /// "Claude · Max".
    let title: String
    /// The mark in the middle of the rings: "openai", "claude", "anthropic", "github" or "opencode".
    let logo: String?
    /// The provider's own color for its rings, where it has one.
    let color: String?
    let failure: String?
    let windows: [Window]
    /// The windows of the double ring: 5 hours outside, the week (or the month) inside.
    let outer: String?
    let inner: String?

    init(_ reading: ProviderLimits) {
        id = reading.provider.rawValue
        title = reading.title
        logo = reading.provider.logo?.remoteName
        color = reading.provider.logo == .claude ? "#d97757" : nil
        failure = reading.failure?.message(for: reading.provider)
        windows = reading.windows.map {
            Window(id: $0.id, label: $0.shortTitle, remaining: $0.remainingPercent, resetsAt: $0.resetsAt?.remoteTime)
        }
        let rings = reading.ringWindows
        outer = rings.outer?.id
        inner = rings.inner?.id
    }
}

struct RemoteLimitsList: Encodable, Equatable {
    let type = "limits"
    let accounts: [RemoteLimits]
}

struct RemoteMessage: Encodable, Equatable {
    struct ImageAttachment: Encodable, Equatable {
        let index: Int
        let id: UUID
    }

    struct Visualization: Encodable, Equatable {
        let line: Int
        let title: String
    }

    let id: String
    let role: String
    let text: String
    let progress: Bool?
    let incomplete: String?
    let attachments: [String]?
    let imageAttachments: [ImageAttachment]?
    let widget: Bool?
    let visualizations: [Visualization]?

    /// Nil for what the transcript shows as something other than a message: a compaction the app ran on its own.
    init?(_ message: ChatMessage) {
        let names = message.attachments?.map(\.name) ?? []
        let showsWidget = message.role == .assistant && message.widget != nil
        guard message.idleCompaction == nil, !message.text.isEmpty || !names.isEmpty || showsWidget else { return nil }
        id = message.id
        role = message.role.rawValue
        text = message.text
        progress = message.isProgress == true ? true : nil
        incomplete = message.incompleteReply?.rawValue
        attachments = names.isEmpty ? nil : names
        let images: [ImageAttachment] = message.role == .user ? (message.attachments ?? []).enumerated().compactMap {
            $0.element.hasImage == true ? ImageAttachment(index: $0.offset, id: $0.element.id) : nil
        } : []
        imageAttachments = images.isEmpty ? nil : images
        widget = showsWidget ? true : nil
        let references = message.role == .assistant && !showsWidget ? ChatVisualization.references(in: message.text) : []
        visualizations = references.isEmpty ? nil : references.map { .init(line: $0.line, title: $0.reference.label) }
    }
}

/// One thread's news for the devices showing it: the messages from `from` on and the reply's text from `partialFrom`
/// on (in UTF-16 units, as the page counts), with the rest of its state whole.
struct RemoteThreadUpdate: Encodable, Equatable {
    struct Approval: Encodable, Equatable {
        /// The request's ID, which the device's answer names.
        let id: String
        let title: String
        let directory: String
        let details: String
    }

    struct Question: Encodable, Equatable {
        let questions: [String]
    }

    struct Queued: Encodable, Equatable {
        let id: UUID
        let text: String
        /// The names of the files that go with it.
        var attachments: [String]?
    }

    /// The composer's model button: the model's short name and the level it runs at, then, as the Mac's button
    /// shows them, a lightning bolt for a faster speed, Ultracode's mark while it is on, and the context window.
    struct Model: Encodable, Equatable {
        let provider: String
        let name: String
        let effort: String?
        /// The provider's mark: "openai", "claude", "anthropic", "github" or "opencode".
        var logo: String?
        /// "fast" or "ultrafast".
        var speed: String?
        var ultracode: Bool?
        var context: String?
    }

    let type = "thread"
    let threadID: UUID
    var from = 0
    var messages: [RemoteMessage] = []
    var partialFrom = 0
    var partial = ""
    var title: String?
    var project: String?
    var monogram: String?
    var phase = "ready"
    var activity: String?
    /// Milliseconds since 1970: when the running turn began.
    var workingSince: Double?
    var approval: Approval?
    var question: Question?
    var error: String?
    /// The thread was deleted or archived while a device showed it.
    var missing: Bool?
    /// The messages waiting for the running turn to end.
    var queued: [Queued]?
    var model: Model?
    /// The composer's permissions button, where the Mac shows one.
    var permission: RemotePermission?
    /// Why the thread takes no message, where it takes none.
    var readOnly: String?

    /// Everything but the messages and the reply's text, which are compared on their own.
    func hasSameState(as other: RemoteThreadUpdate) -> Bool {
        var mine = self
        var theirs = other
        (mine.from, theirs.from, mine.partialFrom, theirs.partialFrom) = (0, 0, 0, 0)
        (mine.messages, theirs.messages, mine.partial, theirs.partial) = ([], [], "", "")
        return mine == theirs
    }
}

extension WorkspaceModel.Phase {
    var remoteName: String {
        switch self {
        case .closed: "closed"
        case .connecting: "connecting"
        case .ready: "ready"
        case .running: "running"
        case .stopping: "stopping"
        case .stopTimedOut: "stopTimedOut"
        }
    }
}

private extension Date {
    /// Milliseconds since 1970, as the page counts time.
    var remoteTime: Double { (timeIntervalSince1970 * 1000).rounded() }
}

extension Project {
    /// The letters of the project's icon as a paired device draws it: its own monogram or emoji, else the letters
    /// the sidebar derives from its name.
    var remoteMonogram: String {
        switch icon {
        case .monogram(let letters, _): letters
        case .emoji(let emoji): emoji
        default: T3ProjectMonogram.letters(for: displayTitle)
        }
    }
}

extension WorkspaceModel {
    /// The sidebar for a paired device: the threads it would list, laid out by the Mac's own Appearance settings,
    /// without archived threads, unsent drafts and a provider's own subagents, which are reached from their parent.
    /// The Mac's own project filter and closed folders do not apply: the device keeps its own.
    var remoteThreadList: RemoteThreadList {
        let clock = snoozeClock
        let grouped = UserDefaults.standard.bool(forKey: SidebarPreference.groupByProject)
        let threads = SidebarThread.matching(in: threadProjects, archived: false)
            .filter { $0.isListedByDefault && $0.thread.isDraft != true }
        /// `outside` its folder a row names its project: on a shelf, or as a card.
        func row(_ link: SidebarThread, outside: Bool = false) -> RemoteThread {
            let thread = link.thread
            let project = link.project
            var woke = false
            var wakesAt: Date?
            switch thread.snoozeStatus(at: clock) {
            case .woke: woke = true
            case .snoozed(let until): wakesAt = until
            case nil: break
            }
            let state = SidebarRowState(
                turn: sidebarTurnStatus(of: thread.id, automationApproval: thread.automationRun?.stage == .waitingForApproval),
                result: thread.unseenTurnEnd, worktreeLaunch: thread.worktreeLaunch, woke: woke,
                waiting: isWaitingOnBackgroundWork(thread.id))
            let terminals = TerminalActivity.shared.runningByThread[thread.id] ?? 0
            let subagents = runningSubagentCount(of: thread.id)
            return RemoteThread(
                id: thread.id, title: thread.displayTitle, status: state.badge?.rawValue,
                updatedAt: thread.lastActiveAt?.remoteTime, receded: state.recedes(isActive: false) ? true : nil,
                workingSince: workingSince(thread.id)?.remoteTime,
                project: outside ? project.displayTitle : nil, projectID: outside ? sidebarGroupID(for: project) : nil,
                monogram: outside ? project.remoteMonogram : nil, wakesAt: wakesAt?.remoteTime,
                pinned: thread.threadShelf == .pinned ? true : nil,
                // The thread the Mac shows has its message in the composer, where the row leaves the pen out.
                unsent: conversation?.id != thread.id && thread.hasUnsentMessage ? true : nil,
                terminals: terminals > 0 ? terminals : nil, subagents: subagents > 0 ? subagents : nil,
                pullRequest: SidebarPullRequestBadge(thread.pullRequestLinks).map(RemoteThread.PullRequest.init),
                issues: SidebarIssueBadge(thread.issueLinks).map { .init(text: $0.text, label: $0.label) },
                provider: modelSettings(for: thread, in: project).provider.logo?.remoteName,
                canSnooze: canSnooze(ThreadSnoozeTarget(projectID: project.id, threadID: thread.id)) ? true : nil)
        }
        let awake = threads.filter { $0.thread.snoozeStatus(at: clock)?.isSnoozed != true }
        let active = awake.filter { $0.thread.threadShelf == .active }
        let pinned = SidebarThreadOrder.arrange(awake.filter { $0.thread.threadShelf == .pinned }, on: .pinned)
        let snoozed = threads.compactMap { link -> (Date, SidebarThread)? in
            guard case .snoozed(let until) = link.thread.snoozeStatus(at: clock) else { return nil }
            return (until, link)
        }.sorted { $0.0 < $1.0 }
        let folders = sidebarProjectGroups
        let groups = projectGroups.compactMap { group -> RemoteProjectGroup? in
            let members = group.members(in: folders).map(\.id)
            return members.isEmpty ? nil : RemoteProjectGroup(id: group.id, name: group.name, projects: members)
        }
        // A thread without a project gets a folder of its own when it starts; until one exists, any stands in for
        // the model it would start on.
        let scratch = folders.first(where: \.isScratch) ?? Project(id: UUID(), path: "", title: "No project", kind: .scratch)
        return RemoteThreadList(
            grouped: grouped,
            multiline: UserDefaults.standard.bool(forKey: SidebarPreference.folderRowsMultiline),
            machine: RemoteMachine(.local),
            pinned: pinned.map { row($0, outside: true) },
            active: grouped ? [] : SidebarThreadOrder.arrange(active, on: .active).map { row($0, outside: true) },
            projects: folders.map { group in
                // Ungrouped, the folders still name the projects, for the device's filter and its New thread.
                let rows = grouped ? active.filter { sidebarGroupID(for: $0.project) == group.id }.map { row($0) } : []
                var folder = RemoteProject(id: group.id, title: group.displayTitle, monogram: group.remoteMonogram, threads: rows)
                if group.isScratch {
                    folder.scratch = true
                } else {
                    // What New thread would open here.
                    folder.model = remoteModel(for: workspace.newThreadWorkspace(for: group).newDraft(), in: group)
                }
                return folder
            },
            snoozed: snoozed.map { row($0.1, outside: true) },
            settled: awake.filter { $0.thread.threadShelf == .settled }.map { row($0, outside: true) },
            groups: groups.isEmpty ? nil : groups,
            scratchModel: remoteModel(for: NewThreadWorkspace.local.newDraft(), in: scratch))
    }

    /// The limits the sidebar's rings show, for a paired device: the accounts chosen in Settings › Appearance.
    var remoteLimits: RemoteLimitsList {
        let stored = UserDefaults.standard.string(forKey: SidebarLimitsSelection.storageKey) ?? ""
        return RemoteLimitsList(accounts: SidebarLimitsSelection(stored: stored).shown(in: providerLimits.readings)
            .map(RemoteLimits.init))
    }
}

/// Keeps the server's copy of the thread list, and of each thread a device shows, current with the model. Changes
/// are gathered for a moment and sent as what changed, so a reply that streams does not resend the conversation.
@MainActor
final class RemoteThreadFeed {
    /// What the server holds of a watched thread: the base the next update is cut against.
    private struct Watch {
        /// Tells this watch from an earlier one of the same thread, whose observation of the reply then ends.
        let id = UUID()
        let session: ThreadPanelSession?
        var changes: AnyCancellable?
        var sent: RemoteThreadUpdate?
        var transcript: [ChatMessage] = []
        var sentMessages: [RemoteMessage] = []
        var sentPartial = ""
    }

    static let interval: Duration = .milliseconds(150)

    private weak var model: WorkspaceModel?
    private let send: (any Encodable) -> Void
    private let schedulesFlushes: Bool
    private var modelChanges: AnyCancellable?
    private var limitsChanges: AnyCancellable?
    private var layoutChanges: AnyCancellable?
    private var limitsPending = false
    /// The server starts with no limits, so none are sent until there are some.
    private var sentLimits = RemoteLimitsList(accounts: [])
    private var watched: [UUID: Watch] = [:]
    private var pending: Set<UUID> = []
    private var listening = false
    private var listPending = false
    private var sentList: RemoteThreadList?
    private var flushTask: Task<Void, Never>?
    private var observingStream = false

    /// `schedulesFlushes` off leaves sending to the caller's own `flush()`, for tests.
    init(model: WorkspaceModel, schedulesFlushes: Bool = true, send: @escaping (any Encodable) -> Void) {
        self.model = model
        self.send = send
        self.schedulesFlushes = schedulesFlushes
        // Published values change after their publisher fires: look once the change has landed.
        modelChanges = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.modelChanged() }
        // The accounts the sidebar shows are a setting of this Mac's, kept in its defaults.
        limitsChanges = model.providerLimits.objectWillChange
            .merge(with: NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).map { _ in })
            .receive(on: DispatchQueue.main).sink { [weak self] in self?.limitsChanged() }
        // So is the way the sidebar lays out its threads; a row also says how many of its terminals run something.
        layoutChanges = TerminalActivity.shared.objectWillChange
            .merge(with: NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).map { _ in })
            .receive(on: DispatchQueue.main).sink { [weak self] in self?.listChanged() }
    }

    /// Something the list shows changed outside the model: the sidebar's layout settings, or a terminal's work.
    func listChanged() {
        guard listening else { return }
        listPending = true
        scheduleFlush()
    }

    func stop() {
        modelChanges = nil
        limitsChanges = nil
        layoutChanges = nil
        flushTask?.cancel()
        flushTask = nil
        for id in watched.keys { model?.unwatchRemoteThread(id) }
        watched.removeAll()
        pending.removeAll()
    }

    /// Whether any page is open. The thread list is only worked out while one is.
    func setListening(_ listening: Bool) {
        guard listening != self.listening else { return }
        self.listening = listening
        if listening {
            listPending = true
            limitsPending = true
            scheduleFlush()
        }
    }

    /// The limits were read again, or the accounts the sidebar shows were chosen anew.
    func limitsChanged() {
        guard listening else { return }
        limitsPending = true
        scheduleFlush()
    }

    /// A device opened the thread, or the server lost track of it: send it whole.
    func watch(_ threadID: UUID) {
        guard let model else { return }
        let session = model.watchRemoteThread(threadID)
        var watch = Watch(session: session)
        watch.changes = session?.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.threadChanged(threadID)
        }
        watched[threadID] = watch
        if let session { observeReply(of: session, threadID: threadID, watch: watch.id) }
        sendThread(threadID)
        observeStream()
    }

    func imageSource(for request: RemoteImageRequest) -> RemoteImageSource? {
        let threadID = request.threadID
        guard let model, let watch = watched[threadID], let (project, thread) = model.panelThread(threadID),
              !thread.archived, watch.sentMessages.contains(where: { $0.id == request.messageID }),
              let message = watch.session?.messages.first(where: { $0.id == request.messageID }),
              message.idleCompaction == nil else { return nil }
        switch request.source {
        case .path(let path):
            guard message.role == .assistant,
                  let location = WorkspaceFilesLocation(thread: thread, project: project),
                  location.directory.hasPrefix("/") else { return nil }
            return .workspace(directory: location.directory, path: path, markdown: message.text)
        case .attachment(let id):
            guard message.role == .user, message.attachments?.contains(where: { $0.id == id && $0.hasImage == true }) == true
            else { return nil }
            return .attachment(root: model.root, projectID: project.id, threadID: threadID, messageID: message.id, attachmentID: id)
        }
    }

    func previewSource(for request: RemotePreviewRequest) -> RemotePreviewSource? {
        let threadID = request.threadID
        guard let model, let watch = watched[threadID], let (project, thread) = model.panelThread(threadID),
              !thread.archived, let sent = watch.sentMessages.first(where: { $0.id == request.messageID }),
              let message = watch.session?.messages.first(where: { $0.id == request.messageID }),
              message.role == .assistant, message.idleCompaction == nil else { return nil }
        switch request.selection {
        case .widget:
            guard sent.widget == true, let widget = message.widget,
                  let history = model.historyDirectory(project: project.id, thread: threadID) else { return nil }
            return .widget(history: history, widget: widget)
        case .visualization(let line):
            guard message.widget == nil, sent.visualizations?.contains(where: { $0.line == line }) == true,
                  sent.text == message.text,
                  let location = WorkspaceFilesLocation(thread: thread, project: project) else { return nil }
            return .visualization(directory: location.directory, markdown: message.text, line: line)
        }
    }

    func unwatch(_ threadID: UUID) {
        watched[threadID] = nil
        pending.remove(threadID)
        model?.unwatchRemoteThread(threadID)
    }

    func modelChanged() {
        // The open thread's messages and approval live in the model itself; bring them to its session.
        model?.syncRemoteOpenThread()
        observeStream()
        // A thread's title, queue, model and turn time live in the model, not in its session.
        pending.formUnion(watched.keys)
        if listening { listPending = true }
        if listening || !pending.isEmpty { scheduleFlush() }
    }

    private func threadChanged(_ threadID: UUID) {
        guard watched[threadID] != nil else { return }
        pending.insert(threadID)
        scheduleFlush()
    }

    /// A session's streaming reply and running tool change apart from its published state (`TranscriptStream`):
    /// observed a change at a time for as long as the watch lasts.
    private func observeReply(of session: ThreadPanelSession, threadID: UUID, watch: UUID) {
        withObservationTracking {
            _ = session.stream.partial
            _ = session.stream.activity
        } onChange: { [weak self, weak session] in
            Task { @MainActor [weak self, weak session] in
                guard let self, let session, self.watched[threadID]?.id == watch else { return }
                self.threadChanged(threadID)
                self.observeReply(of: session, threadID: threadID, watch: watch)
            }
        }
    }

    /// The open thread's streaming reply and running tool are observed apart from the model's published state
    /// (`TranscriptStream`), a change at a time, while a device shows that thread.
    private func observeStream() {
        guard !observingStream, let model, model.remoteOpenThread != nil else { return }
        observingStream = true
        withObservationTracking {
            _ = model.stream.partial
            _ = model.stream.activity
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observingStream = false
                self.model?.syncRemoteOpenThread()
                self.observeStream()
            }
        }
    }

    private func scheduleFlush() {
        guard schedulesFlushes, flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.interval)
            guard !Task.isCancelled, let self else { return }
            self.flushTask = nil
            self.flush()
        }
    }

    func flush() {
        if listPending {
            listPending = false
            sendList()
        }
        if limitsPending {
            limitsPending = false
            sendLimits()
        }
        let threads = pending
        pending.removeAll()
        for id in threads { sendThread(id) }
    }

    private func sendList() {
        guard listening, let model else { return }
        let list = model.remoteThreadList
        // A watched thread that left the list may be gone: its next update says so.
        for id in watched.keys where model.panelThread(id) == nil { pending.insert(id) }
        guard list != sentList else { return }
        sentList = list
        send(list)
    }

    private func sendLimits() {
        guard listening, let model else { return }
        let limits = model.remoteLimits
        guard limits != sentLimits else { return }
        sentLimits = limits
        send(limits)
    }

    private func sendThread(_ threadID: UUID) {
        guard var watch = watched[threadID], let model else { return }
        var update = RemoteThreadUpdate(threadID: threadID)
        var messages: [RemoteMessage] = []
        var partial = ""
        if let session = watch.session, let (project, thread) = model.panelThread(threadID) {
            let transcript = session.messages
            messages = watch.transcript == transcript ? watch.sentMessages : transcript.compactMap(RemoteMessage.init)
            watch.transcript = transcript
            partial = session.stream.partial
            update.title = thread.displayTitle
            update.project = project.displayTitle
            update.monogram = project.remoteMonogram
            update.phase = session.phase.remoteName
            update.activity = session.stream.activity.isEmpty ? nil : session.stream.activity
            update.workingSince = model.workingSince(threadID)?.remoteTime
            update.approval = session.approval.map {
                .init(id: $0.requestID, title: $0.heading, directory: thread.workingLocation.directory(in: project),
                      details: $0.details)
            }
            update.question = session.question.map { question in
                let request = question.request
                let asked = request.secret == nil
                    ? request.questions.map { [$0.header, $0.prompt].filter { !$0.isEmpty }.joined(separator: ": ") }
                    : [String(localized: "The agent is asking for a secret.")]
                return .init(questions: asked)
            }
            update.error = session.error
            let queued = model.remoteQueuedMessages(threadID).map { item in
                let names = item.attachments?.map(\.name) ?? []
                return RemoteThreadUpdate.Queued(id: item.id, text: item.text, attachments: names.isEmpty ? nil : names)
            }
            update.queued = queued.isEmpty ? nil : queued
            update.model = model.remoteModel(for: thread, in: project)
            update.permission = model.remotePermission(for: thread, in: project)
            update.readOnly = thread.providerSubagent == nil ? nil : String(localized: "Runs on its own")
        } else {
            watch.transcript = []
            update.missing = true
        }
        // Only what the server does not hold yet: the messages after the common start, and the reply's new end.
        if watch.sent != nil {
            update.from = zip(watch.sentMessages, messages).prefix { $0 == $1 }.count
            let held = watch.sentPartial.utf16
            if partial.utf16.starts(with: held) { update.partialFrom = held.count }
        }
        update.messages = Array(messages[update.from...])
        update.partial = String(decoding: Array(partial.utf16.dropFirst(update.partialFrom)), as: UTF16.self)
        let unchanged = update.from == watch.sentMessages.count && update.messages.isEmpty
            && partial == watch.sentPartial && watch.sent?.hasSameState(as: update) == true
        watch.sentMessages = messages
        watch.sentPartial = partial
        watch.sent = update
        watched[threadID] = watch
        if !unchanged { send(update) }
    }
}
