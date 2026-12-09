import Foundation

enum AutomationGitHubKind: String, Codable, CaseIterable, Identifiable {
    case issue, pullRequest

    var id: Self { self }
    var title: String {
        switch self {
        case .issue: String(localized: "New GitHub issue")
        case .pullRequest: String(localized: "New GitHub pull request")
        }
    }
}

/// T3 Code's ScheduledTaskThreadMode: where each run posts its prompt.
enum AutomationThreadMode: String, Codable, CaseIterable, Identifiable {
    case newThread = "new_thread"
    /// One thread, and each run continues its conversation.
    case `continue`
    /// One thread, and each run starts a new provider session there without the earlier context.
    case freshSession = "fresh_session"

    var id: Self { self }
    var title: String {
        switch self {
        case .newThread: String(localized: "New thread each run")
        case .continue: String(localized: "One thread, continuing the conversation")
        case .freshSession: String(localized: "One thread, fresh session each run")
        }
    }
}

/// T3 Code's ScheduledTaskRunStatus: how a task's latest run went.
enum AutomationRunStatus: String, Codable {
    case never, running, succeeded, failed
}

/// One run of a task, kept on the task for the Scheduled tasks page's run history: the thread it ran in, when it
/// started and how it went.
struct AutomationRunRecord: Codable, Equatable, Identifiable {
    /// The newest runs a task keeps.
    static let limit = 50

    /// `AutomationRun.id`.
    let id: UUID
    let threadID: UUID
    let startedAt: Date
    var status: AutomationRunStatus
    var failure: String?
}

enum AutomationTrigger: Codable, Equatable {
    case once(Date)
    case fixedTime(hour: Int, minute: Int, weekdays: Set<Int>, timeZone: String)
    case interval(seconds: TimeInterval)
    case github(kind: AutomationGitHubKind, label: String)

    var isGitHub: Bool {
        if case .github = self { return true }
        return false
    }

    func firstRun(after date: Date) -> Date? {
        switch self {
        case .once(let time): return time
        case .interval(let seconds): return date.addingTimeInterval(seconds)
        case .github: return nil
        case let .fixedTime(hour, minute, weekdays, timeZone):
            guard let zone = TimeZone(identifier: timeZone) else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let days = weekdays.isEmpty ? Set(0...6) : weekdays
            return days.compactMap { day in
                calendar.nextDate(after: date, matching: DateComponents(hour: hour, minute: minute, weekday: day + 1),
                                  matchingPolicy: .nextTime, repeatedTimePolicy: .first)
            }.min()
        }
    }

    func nextRun(after date: Date, since scheduled: Date) -> Date? {
        switch self {
        case .once, .github: nil
        case .interval(let seconds):
            scheduled.addingTimeInterval((floor(date.timeIntervalSince(scheduled) / seconds) + 1) * seconds)
        case .fixedTime: firstRun(after: date)
        }
    }

    func validated() throws -> Self {
        switch self {
        case .once(let date) where date.timeIntervalSinceReferenceDate.isFinite: return self
        case .fixedTime(let hour, let minute, let weekdays, let zone)
            where (0...23).contains(hour) && (0...59).contains(minute) &&
                weekdays.allSatisfy({ (0...6).contains($0) }) && TimeZone(identifier: zone) != nil:
            return self
        case .interval(let seconds) where seconds.isFinite && (60...31_536_000).contains(seconds): return self
        case .github(let kind, let label):
            return .github(kind: kind, label: label.trimmingCharacters(in: .whitespacesAndNewlines))
        default: throw WorkspaceError("Enter a valid schedule.")
        }
    }
}

struct AutomationTask: Codable, Equatable, Identifiable {
    let id: UUID
    var projectID: UUID
    var title: String
    var prompt: String
    var fixPrompt: String?
    var trigger: AutomationTrigger
    var enabled: Bool
    var nextRunAt: Date?
    var cursor: AutomationGitHubCursor?
    var lastThreadID: UUID?
    /// Where runs post. Tasks saved before runs could post into one thread have none and start a new thread each run.
    var threadMode: AutomationThreadMode?
    /// The thread a `continue` or `freshSession` task posts into: chosen in the editor, the agent's own thread, or the
    /// thread its first run started.
    var threadID: UUID?
    /// Kept on the task, as T3 Code keeps it, so a later run of another task in the same thread does not hide it.
    var lastRunStatus: AutomationRunStatus?
    /// The model and effort runs use. Nil follows the destination: a new thread starts on its project's model, and a
    /// thread the task is bound to keeps its own.
    var modelSelection: ModelSettings?
    /// The task's runs, newest first, up to `AutomationRunRecord.limit`.
    var runs: [AutomationRunRecord]?

    init(id: UUID = UUID(), projectID: UUID, title: String = "", prompt: String,
         fixPrompt: String? = nil, trigger: AutomationTrigger, enabled: Bool = true,
         threadMode: AutomationThreadMode = .newThread, threadID: UUID? = nil) {
        self.id = id
        self.projectID = projectID
        self.title = title
        self.prompt = prompt
        self.fixPrompt = fixPrompt
        self.trigger = trigger
        self.enabled = enabled
        self.threadMode = threadMode == .newThread ? nil : threadMode
        self.threadID = threadID
    }

    var destination: AutomationThreadMode { threadMode ?? .newThread }
    /// The thread runs post into, for a task bound to one.
    var boundThreadID: UUID? { destination == .newThread ? nil : threadID }

    func configured(replacing previous: Self?, at date: Date) throws -> Self {
        var task = self
        task.trigger = try trigger.validated()
        task.prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        task.fixPrompt = fixPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        if task.fixPrompt?.isEmpty == true { task.fixPrompt = nil }
        task.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.prompt.isEmpty, task.prompt.utf8.count <= 100_000, (task.fixPrompt?.utf8.count ?? 0) <= 100_000,
              task.title.count <= 200 else {
            throw WorkspaceError("Enter a prompt and keep the task name and prompts within their limits.")
        }
        if task.title.isEmpty {
            task.title = String(task.prompt.prefix(54)).components(separatedBy: .newlines).first ?? task.prompt
        }
        // GitHub tasks run each item in its own restricted thread, with the item linked and a fix that waits for
        // approval there, so they always start a new thread.
        if task.trigger.isGitHub || task.destination == .newThread {
            task.threadMode = nil
            task.threadID = nil
        }
        task.lastThreadID = previous?.lastThreadID
        task.lastRunStatus = previous?.lastRunStatus
        task.runs = previous?.runs
        task.modelSelection = try modelSelection.map { try $0.validated() }
        if previous?.trigger == task.trigger, previous?.projectID == task.projectID {
            task.nextRunAt = previous?.nextRunAt
            task.cursor = previous?.cursor
            if task.enabled, previous?.enabled == false, task.trigger.isGitHub {
                task.cursor = AutomationGitHubCursor(date: date, repository: task.cursor?.repository)
            }
            return task
        }
        task.nextRunAt = task.trigger.firstRun(after: date)
        if let next = task.nextRunAt, next < date { throw WorkspaceError("Choose a time in the future.") }
        task.cursor = task.trigger.isGitHub ? AutomationGitHubCursor(date: date) : nil
        return task
    }
}

struct AutomationRun: Codable {
    enum Stage: Codable, Equatable {
        case queued, investigating(UUID), waitingForInvestigationChildren, waitingForApproval
        case fixQueued, fixing(UUID), waitingForFixChildren, finished, declined, failed

        var isQueued: Bool { self == .queued || self == .fixQueued }
        var turnID: UUID? {
            switch self {
            case .investigating(let id), .fixing(let id): id
            default: nil
            }
        }
        /// Nothing more happens in this run: a thread the task is bound to takes the next one.
        var isSettled: Bool { self == .finished || self == .declined || self == .failed }
        /// The task's status dot. An investigation that waits for the user to approve its fix has done its part.
        var runStatus: AutomationRunStatus {
            switch self {
            case .finished, .declined, .waitingForApproval: .succeeded
            case .failed: .failed
            default: .running
            }
        }
    }

    let id: UUID
    let taskID: UUID
    let prompt: String
    let fixPrompt: String?
    let context: AutomationGitHubContext?
    var stage: Stage = .queued
    var failure: String?
    /// The run posts into a thread the task is bound to, which also holds the user's own turns.
    var bound: Bool?
    /// The run's prompt starts a new provider session in its thread, without the earlier context.
    var freshSession: Bool?
    /// The model the task chose when the run was queued; nil is its project's. A run in a thread the task is bound to
    /// moves the thread to it as the run starts; a new thread is created on it.
    var model: ModelSettings?

    init(id: UUID, task: AutomationTask, context: AutomationGitHubContext? = nil) {
        self.id = id
        taskID = task.id
        prompt = task.prompt
        fixPrompt = task.fixPrompt
        self.context = context
        model = task.modelSelection
        if task.destination != .newThread { bound = true }
        if task.destination == .freshSession { freshSession = true }
    }

    /// The prompt a claimed turn sends, and whether it opens a new provider session first.
    struct Delivery: Equatable {
        let text: String
        let freshContext: Bool
    }

    mutating func claim(turnID: UUID) -> Delivery? {
        switch stage {
        case .queued:
            stage = .investigating(turnID)
            return Delivery(text: context?.prompt(configured: prompt) ?? prompt, freshContext: freshSession == true)
        case .fixQueued:
            // The approved fix continues the session its investigation ran in.
            guard let fixPrompt else { return nil }
            stage = .fixing(turnID)
            return Delivery(text: context.map { fixPrompt + "\n\nGitHub item: " + $0.url.absoluteString } ?? fixPrompt,
                            freshContext: false)
        default: return nil
        }
    }

    mutating func conclude(turnID: UUID, failure: String?, waitingForChildren: Bool = false) {
        guard stage.turnID == turnID else { return }
        self.failure = failure
        if failure != nil { stage = .failed }
        else if waitingForChildren {
            if case .investigating = stage { stage = .waitingForInvestigationChildren }
            else { stage = .waitingForFixChildren }
        }
        else if case .investigating = stage, fixPrompt != nil { stage = .waitingForApproval }
        else { stage = .finished }
    }

    mutating func decide(_ decision: ToolApprovalDecision) {
        guard stage == .waitingForApproval else { return }
        stage = decision == .approve ? .fixQueued : .declined
    }
}

extension Workspace {
    mutating func addAutomationRun(for task: AutomationTask, projectIndex: Int, at date: Date,
                                   context: AutomationGitHubContext? = nil) -> UUID {
        let id = UUID()
        let title = context.map { task.title + " · #" + $0.url.lastPathComponent } ?? task.title
        var thread = Conversation(id: id, title: title, lastActiveAt: date)
        thread.automationRun = AutomationRun(id: id, task: task, context: context)
        thread.modelSelection = task.modelSelection
        if let url = context?.url.absoluteString {
            if let issue = GitHubIssueReference(url: url) {
                thread.linkedIssues = [.init(reference: issue, title: context?.title ?? title)]
            } else if let pullRequest = GitHubPullRequestReference(url: url) {
                thread.linkedPullRequests = [.init(reference: pullRequest, title: context?.title ?? title)]
            }
        }
        projects[projectIndex].conversations.append(thread)
        recordAutomationRunStart(id, of: task.id, in: id, at: date)
        return id
    }

    /// Adds a run to its task's history, newest first.
    mutating func recordAutomationRunStart(_ runID: UUID, of taskID: UUID, in threadID: UUID, at date: Date) {
        guard let index = automationTasks?.firstIndex(where: { $0.id == taskID }) else { return }
        let record = AutomationRunRecord(id: runID, threadID: threadID, startedAt: date, status: .running)
        let earlier = automationTasks?[index].runs ?? []
        automationTasks?[index].runs = Array(([record] + earlier).prefix(AutomationRunRecord.limit))
    }
}

extension AutomationRun {
    var statusTitle: String {
        switch stage {
        case .queued, .fixQueued: String(localized: "Queued")
        case .investigating, .fixing: String(localized: "Running")
        case .waitingForInvestigationChildren, .waitingForFixChildren: String(localized: "Waiting for subagents")
        case .waitingForApproval: String(localized: "Waiting for approval…")
        case .finished: String(localized: "Finished")
        case .declined: String(localized: "Fix declined")
        case .failed: String(localized: "Failed")
        }
    }
}
