import Foundation

extension AutomationTrigger {
    /// scheduledTasksSettings.logic's schedule summary: "Daily at 9:00 JST", "Every 15 min", "Once, Dec 6, 9:00".
    /// A fixed time names its zone, short for the next run's date when there is one. Dates, times and day names
    /// follow the calendar's locale.
    func summary(nextRunAt: Date?, calendar: Calendar = .current) -> String {
        let locale = calendar.locale ?? .current
        switch self {
        case .once(let date):
            var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
            style.locale = locale
            style.timeZone = calendar.timeZone
            return String(localized: "Once, \(date.formatted(style))")
        case .interval(let seconds):
            let minutes = seconds / 60
            if minutes.rounded() == minutes { return String(localized: "Every \(Int(minutes)) min") }
            return String(localized: "Every \(Int(seconds.rounded())) sec")
        case let .github(kind, label):
            return label.isEmpty ? kind.title : kind.title + " · " + label
        case let .fixedTime(hour, minute, weekdays, identifier):
            let zone = TimeZone(identifier: identifier) ?? calendar.timeZone
            var clock = calendar
            clock.timeZone = zone
            let reference = clock.date(bySettingHour: hour, minute: minute, second: 0, of: nextRunAt ?? .now) ?? .now
            var style = Date.FormatStyle(date: .omitted, time: .shortened)
            style.locale = locale
            style.timeZone = zone
            let time = reference.formatted(style)
            let name = Self.zoneName(zone, at: nextRunAt, locale: locale)
            if weekdays.isEmpty || weekdays.count == 7 {
                return name.map { String(localized: "Daily at \(time) \($0)") } ?? String(localized: "Daily at \(time)")
            }
            if weekdays == Set(1...5) {
                return name.map { String(localized: "Weekdays at \(time) \($0)") } ?? String(localized: "Weekdays at \(time)")
            }
            let symbols = calendar.shortWeekdaySymbols
            let days = weekdays.sorted().map { symbols.indices.contains($0) ? symbols[$0] : "" }.joined(separator: ", ")
            return name.map { String(localized: "\(days) at \(time) \($0)") } ?? String(localized: "\(days) at \(time)")
        }
    }

    /// T3 Code's time zone label: UTC as such, otherwise the zone's short name for the run's date, or its generic one.
    static func zoneName(_ zone: TimeZone, at date: Date?, locale: Locale = .current) -> String? {
        if ["Etc/UTC", "UTC", "GMT"].contains(zone.identifier) { return "UTC" }
        let style: NSTimeZone.NameStyle = date.map {
            zone.isDaylightSavingTime(for: $0) ? .shortDaylightSaving : .shortStandard
        } ?? .shortGeneric
        return zone.localizedName(for: style, locale: locale)
    }
}

enum AutomationTiming {
    /// ScheduledTasksSettings' relative next run: under two minutes, then whole minutes, hours and days.
    static func untilNextRun(_ date: Date, now: Date) -> String {
        let minutes = Int((date.timeIntervalSince(now) / 60).rounded(.up))
        if minutes < 2 { return String(localized: "in under a minute") }
        if minutes < 60 { return String(localized: "in \(minutes)m") }
        let hours = Int((Double(minutes) / 60).rounded())
        if hours < 24 { return String(localized: "in \(hours)h") }
        return String(localized: "in \(Int((Double(hours) / 24).rounded()))d")
    }
}

extension AutomationTask {
    /// The Automations row's second line: the schedule, then when it runs next or that it is paused.
    func subtitle(now: Date, calendar: Calendar = .current) -> String {
        let schedule = trigger.summary(nextRunAt: nextRunAt, calendar: calendar)
        if !enabled { return schedule + " · " + String(localized: "paused") }
        guard let nextRunAt else { return schedule }
        return schedule + " · " + String(localized: "next \(AutomationTiming.untilNextRun(nextRunAt, now: now))")
    }
}

extension Conversation {
    /// Scheduling tools stay out of threads a task started for one run and of delegated subagents. A thread a task
    /// posts into keeps them, so its conversation can still change the schedule, as T3 Code's bindToCurrentThread
    /// updates do.
    var allowsAutomationTools: Bool {
        delegatedPermission == nil && (automationRun == nil || automationRun?.bound == true)
    }

    /// A scheduled run posted into the thread: it moves up the sidebar as a message the user sends does.
    mutating func recordAutomationPrompt(at date: Date) {
        sidebarAnchorAt = sidebarAnchorAt ?? lastActiveAt ?? date
        lastActiveAt = date
        if threadShelf == .settled { shelf = .active }
    }
}

extension Workspace {
    /// The threads a task may post into (T3 Code's destination combobox): the project's unarchived threads that have
    /// started, most recently active first.
    func automationThreadChoices(in projectID: UUID) -> [Conversation] {
        guard let project = projects.first(where: { $0.id == projectID }) else { return [] }
        return project.conversations
            .filter { !$0.archived && $0.isDraft != true && $0.importedPiSessionID == nil }
            .sorted { ($0.lastActiveAt ?? .distantPast) > ($1.lastActiveAt ?? .distantPast) }
    }

    /// Where a thread is, by its id alone.
    func threadIndex(of id: UUID) -> (project: Int, thread: Int)? {
        for project in projects.indices {
            if let thread = projects[project].conversations.firstIndex(where: { $0.id == id }) { return (project, thread) }
        }
        return nil
    }

    /// The run a task started last, while its thread still holds it.
    func latestAutomationRun(of task: AutomationTask) -> AutomationRun? {
        guard let id = task.lastThreadID, let index = threadIndex(of: id),
              let run = projects[index.project].conversations[index.thread].automationRun, run.taskID == task.id else {
            return nil
        }
        return run
    }

    /// A task's status dot. Tasks saved before the status was kept on them read it from their last run.
    func automationRunStatus(of task: AutomationTask) -> AutomationRunStatus {
        task.lastRunStatus ?? latestAutomationRun(of: task)?.stage.runStatus ?? .never
    }

    /// Keeps a task's status with its latest run, the one in its last thread. An older run of a task that starts a
    /// new thread each time, still finishing elsewhere, leaves the status alone.
    mutating func recordAutomationStatus(of run: AutomationRun, in threadID: UUID) {
        guard let index = automationTasks?.firstIndex(where: { $0.id == run.taskID }) else { return }
        let status = run.stage.runStatus
        // The run's own line in the task's history follows it whichever thread is the task's latest.
        if let record = automationTasks?[index].runs?.firstIndex(where: { $0.id == run.id }),
           automationTasks?[index].runs?[record].status != status ||
            automationTasks?[index].runs?[record].failure != run.failure {
            automationTasks?[index].runs?[record].status = status
            automationTasks?[index].runs?[record].failure = run.failure
        }
        guard automationTasks?[index].lastThreadID == threadID, automationTasks?[index].lastRunStatus != status else {
            return
        }
        automationTasks?[index].lastRunStatus = status
    }

    /// T3 Code deletes a task with the thread it posts into: a task whose bound thread is gone goes too.
    mutating func removeAutomationsOfMissingThreads() {
        guard let tasks = automationTasks, tasks.contains(where: { $0.boundThreadID != nil }) else { return }
        let threads = Set(projects.flatMap { $0.conversations.map(\.id) })
        let kept = tasks.filter { $0.boundThreadID.map(threads.contains) ?? true }
        if kept.count != tasks.count { automationTasks = kept }
    }

    /// Queues a run of a task bound to a thread in that thread, which starts it once nothing else runs there.
    /// Returns false, queuing nothing, while the thread's previous scheduled run has not finished: T3 Code skips an
    /// occurrence that would wait behind the last one.
    mutating func queueBoundAutomationRun(for task: AutomationTask, in threadID: UUID, at date: Date) throws -> Bool {
        guard let index = threadIndex(of: threadID), projects[index.project].detached != true else {
            throw WorkspaceError("The scheduled task’s thread is unavailable.")
        }
        let p = index.project, t = index.thread
        guard !projects[p].conversations[t].archived else {
            throw WorkspaceError("The scheduled task’s thread is archived. Unarchive it to run the task there.")
        }
        if let previous = projects[p].conversations[t].automationRun, !previous.stage.isSettled { return false }
        let run = AutomationRun(id: UUID(), task: task)
        projects[p].conversations[t].automationRun = run
        recordAutomationRunStart(run.id, of: task.id, in: threadID, at: date)
        return true
    }
}
