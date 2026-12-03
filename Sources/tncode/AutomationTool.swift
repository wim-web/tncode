import Foundation

struct AutomationToolCancellation: Decodable {
    let requestID: UUID
    let threadID: UUID
    let turnID: UUID
}

struct AutomationToolRequest: Decodable {
    enum Name: String, Decodable {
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
