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

    init(id: UUID = UUID(), projectID: UUID, title: String = "", prompt: String,
         fixPrompt: String? = nil, trigger: AutomationTrigger, enabled: Bool = true) {
        self.id = id
        self.projectID = projectID
        self.title = title
        self.prompt = prompt
        self.fixPrompt = fixPrompt
        self.trigger = trigger
        self.enabled = enabled
    }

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
        task.lastThreadID = previous?.lastThreadID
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
    }

    let id: UUID
    let taskID: UUID
    let prompt: String
    let fixPrompt: String?
    let context: AutomationGitHubContext?
    var stage: Stage = .queued
    var failure: String?

    init(id: UUID, task: AutomationTask, context: AutomationGitHubContext? = nil) {
        self.id = id
        taskID = task.id
        prompt = task.prompt
        fixPrompt = task.fixPrompt
        self.context = context
    }

    mutating func claim(turnID: UUID) -> String? {
        switch stage {
        case .queued:
            stage = .investigating(turnID)
            return context?.prompt(configured: prompt) ?? prompt
        case .fixQueued:
            guard let fixPrompt else { return nil }
            stage = .fixing(turnID)
            return context.map { fixPrompt + "\n\nGitHub item: " + $0.url.absoluteString } ?? fixPrompt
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
        if let url = context?.url.absoluteString {
            if let issue = GitHubIssueReference(url: url) {
                thread.linkedIssues = [.init(reference: issue, title: context?.title ?? title)]
            } else if let pullRequest = GitHubPullRequestReference(url: url) {
                thread.linkedPullRequests = [.init(reference: pullRequest, title: context?.title ?? title)]
            }
        }
        projects[projectIndex].conversations.append(thread)
        return id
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
