import Foundation

struct AutomationToolCancellation: Decodable {
    let requestID: UUID
    let threadID: UUID
    let turnID: UUID
}

struct AutomationToolRequest: Decodable {
    enum Name: String, Decodable, CaseIterable {
        case save = "schedule_task"
        case list = "list_scheduled_tasks"
        case delete = "delete_scheduled_task"
    }

    let requestID: UUID
    let threadID: UUID
    let turnID: UUID
    let name: Name
    let argumentsJSON: String

    func arguments() throws -> AutomationToolInput {
        do { return try JSONDecoder().decode(AutomationToolInput.self, from: Data(argumentsJSON.utf8)) }
        catch { throw WorkspaceError("The scheduled task arguments are invalid.") }
    }
}

struct AutomationToolResult: Encodable {
    let type = "automationToolResult"
    let requestID: UUID
    let threadID: UUID
    let turnID: UUID
    var resultJSON: String?
    var error: String?

    init(_ request: AutomationToolRequest) {
        requestID = request.requestID
        threadID = request.threadID
        turnID = request.turnID
    }
}

struct AutomationToolInput: Decodable {
    let scheduledTaskId: UUID?
    let projectId: UUID?
    let title: String?
    let prompt: String?
    let fixPrompt: String?
    let enabled: Bool?
    let schedule: AutomationToolSchedule?
    let bindToCurrentThread: Bool?
    let freshSession: Bool?

    /// T3 Code's scheduleTask and updateScheduledTask destination rules. A new task posts into the calling thread
    /// unless told otherwise or scheduled for another project; an update keeps the binding it is not asked to change.
    func destination(existing: AutomationTask?, callerThread: UUID, callerProject: UUID, targetProject: UUID) throws
        -> (mode: AutomationThreadMode, threadID: UUID?) {
        guard let existing else {
            let bind = bindToCurrentThread ?? (callerProject == targetProject)
            if bind && callerProject != targetProject {
                throw WorkspaceError("bindToCurrentThread binds to this thread, which belongs to a different project.")
            }
            return (freshSession == true ? .freshSession : bind ? .continue : .newThread, bind ? callerThread : nil)
        }
        if bindToCurrentThread == true && callerProject != existing.projectID {
            throw WorkspaceError("bindToCurrentThread binds to this thread, which belongs to a different project.")
        }
        if bindToCurrentThread == false && freshSession == true && existing.boundThreadID != nil {
            throw WorkspaceError("To move this task to a new thread with fresh sessions, first unbind it with bindToCurrentThread: false, then set freshSession: true in a second call.")
        }
        let threadID = bindToCurrentThread.map { $0 ? callerThread : nil } ?? existing.boundThreadID
        if freshSession == nil && bindToCurrentThread == nil { return (existing.destination, threadID) }
        if freshSession ?? (bindToCurrentThread != false && existing.destination == .freshSession) {
            return (.freshSession, threadID)
        }
        if threadID == nil && (bindToCurrentThread == false || existing.destination == .newThread) {
            return (.newThread, nil)
        }
        return (.continue, threadID)
    }
}

struct AutomationToolSchedule: Decodable {
    enum Kind: String, Decodable { case once, fixed_time, interval, github }
    let type: Kind
    let runAt: String?
    let timeOfDay: String?
    let weekdays: Set<Int>?
    let timeZone: String?
    let everyMs: Double?
    let event: AutomationGitHubKind?
    let label: String?

    func trigger(defaultTimeZone: TimeZone = .current) throws -> AutomationTrigger {
        switch type {
        case .once:
            let formatter = ISO8601DateFormatter()
            if let runAt, let date = formatter.date(from: runAt) {
                return .once(date)
            }
            formatter.formatOptions.insert(.withFractionalSeconds)
            if let runAt, let date = formatter.date(from: runAt) { return .once(date) }
        case .fixed_time:
            if let time = timeOfDay?.wholeMatch(of: #/^([0-9]{2}):([0-9]{2})$/#),
               let hour = Int(time.1), let minute = Int(time.2) {
                return .fixedTime(hour: hour, minute: minute, weekdays: weekdays ?? [],
                                  timeZone: timeZone ?? defaultTimeZone.identifier)
            }
        case .interval:
            if let everyMs { return .interval(seconds: everyMs / 1000) }
        case .github:
            if let event { return .github(kind: event, label: label ?? "") }
        }
        throw WorkspaceError("Enter a valid schedule.")
    }
}

extension AutomationTrigger {
    var toolFields: [String: Any] {
        switch self {
        case .once(let time):
            ["type": "once", "runAt": ISO8601DateFormatter().string(from: time)]
        case let .fixedTime(hour, minute, weekdays, timeZone):
            ["type": "fixed_time", "timeOfDay": String(format: "%02d:%02d", hour, minute),
             "weekdays": weekdays.sorted(), "timeZone": timeZone]
        case .interval(let seconds):
            ["type": "interval", "everyMs": seconds * 1000]
        case let .github(kind, label):
            ["type": "github", "event": kind.rawValue, "label": label]
        }
    }
}
