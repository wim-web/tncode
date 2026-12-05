import Foundation

/// T3 Code's Compact idle threads (IDLE_COMPACTION_MODES): when a Claude thread whose context holds more than 200,000
/// tokens compacts while it sits idle. When you return, the next message compacts first; Before the cache expires, the
/// app compacts on its own shortly before Claude's prompt cache runs out; Never, neither, and Claude Code's own resume
/// prompt is answered with the full history.
enum IdleCompactionMode: String, Codable, CaseIterable, Hashable {
    case onReturn, beforeCacheExpires, off

    /// T3 Code's default for Settings › Providers › Advanced.
    static let standard = IdleCompactionMode.onReturn

    var label: String {
        switch self {
        case .onReturn: "When you return"
        case .beforeCacheExpires: "Before the cache expires (beta)"
        case .off: "Never"
        }
    }
}

/// Why the app sent a `/compact` on its own (T3 Code's OrchestrationV2IdleCompaction), kept on the message.
enum IdleCompactionReason: String, Codable, Equatable {
    case beforeCacheExpires, onReturn

    /// The compaction row while the compaction runs.
    var activeTitle: String {
        switch self {
        case .beforeCacheExpires: String(localized: "Compacting before the cache expires…")
        case .onReturn: String(localized: "Compacting…")
        }
    }

    /// The compaction row once the compaction finished.
    var finishedTitle: String {
        switch self {
        case .beforeCacheExpires: String(localized: "Auto-compacted before cache expiry")
        case .onReturn: String(localized: "Context compacted before sending")
        }
    }
}

/// A compaction an agent finished in a turn, as the transcript keeps it (agent-transcript.mjs, T3 Code's compaction
/// turn item): the tokens before and after when the agent counted them, and how long the thread sat idle when the
/// compaction answered Claude Code's resume prompt.
struct TranscriptCompaction: Codable, Equatable {
    var beforeTokens: Int? = nil
    var afterTokens: Int? = nil
    var idleAge: String? = nil

    /// T3 Code's compaction row text (ContextCompactionRow): its title with the counts when the compaction has a title,
    /// else Context compacted with them.
    func text(reason: IdleCompactionReason?) -> String {
        let title = reason?.finishedTitle ?? idleAge.map { String(localized: "Context compacted after \($0) idle") }
        guard let before = beforeTokens, let after = afterTokens else {
            return title ?? String(localized: "Context compacted")
        }
        let from = ThreadContextUsage.compact(before)
        let to = ThreadContextUsage.compact(after)
        if let title { return String(localized: "\(title) \(from) → \(to) tokens") }
        return String(localized: "Context compacted \(from) → \(to) tokens")
    }
}

/// T3 Code's idle compaction decisions (IdleCompaction.ts, the composer's stale-thread compaction): pure, so the app's
/// timers and composer ask the same questions the tests do.
enum IdleCompaction {
    static let command = "/compact"
    /// COMPACTION_SUGGESTION_MIN_TOKENS: Claude Code's own idle compaction threshold.
    static let minimumTokens = 200_000
    /// How long before the prompt cache expires the compaction starts (LEAD_MS).
    static let lead: TimeInterval = 120
    /// How long a thread sits idle before the next message compacts first when the cache lifetime is unknown (70 min).
    static let unknownCacheLifetime: TimeInterval = 70 * 60

    /// A message that only asks the agent to compact (isCompactionCommandMessage).
    static func isCommand(_ text: String, attachments: Int = 0) -> Bool {
        attachments == 0 && text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == command
    }

    /// A message that starts with `/compact`, which compacts as it is and needs no compaction before it.
    static func startsWithCommand(_ text: String) -> Bool {
        text.range(of: #"^/compact(?:\s|$)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// What keeps an idle thread from compacting on its own (idleCompactionWindow and the dispatch's queue check).
    struct ThreadState: Equatable {
        var archived = false
        var settled = false
        var snoozed = false
        /// A subagent's thread, which its parent drives.
        var child = false
        /// A turn runs, or work waits to start: queued messages, scheduled runs, wakes, deliveries.
        var busy = false
        /// An approval, a question or a scheduled run's approval waits on the user.
        var waitingOnUser = false
        /// A fork's merge-back waits for the thread's next turn.
        var pendingMergeBack = false
        /// The agent's own subagents still work in the background.
        var backgroundWork = false
        /// The thread runs on Claude and on the provider its context reading came from.
        var onClaude = true

        var allows: Bool {
            !archived && !settled && !snoozed && !child && !busy && !waitingOnUser && !pendingMergeBack &&
                !backgroundWork && onClaude
        }
    }

    /// When an idle Claude thread compacts before its prompt cache expires, or nil when it does not: from two minutes
    /// before the cache of Claude's last request runs out until it does, while that request's context holds at least
    /// 200,000 tokens and no compaction followed it.
    static func cacheExpiryWindow(record: ThreadContextRecord?, state: ThreadState, now: Date) -> DateInterval? {
        guard state.allows, let record, record.provider == .claude, let reading = record.reading else { return nil }
        if let compaction = record.compaction, compaction.at > reading.at { return nil }
        guard reading.usage.usedTokens >= minimumTokens, let end = reading.usage.promptCacheExpiry, now < end else {
            return nil
        }
        return DateInterval(start: end.addingTimeInterval(-lead), end: end)
    }

    /// The tokens the next message compacts first (T3 Code's resumeCompactionTokens), or nil: a Claude thread whose
    /// context holds at least 200,000 tokens and has sat idle at least as long as Claude keeps the prompt cached
    /// (70 minutes when that is unknown), unless the instance compacts Never.
    static func returnTokens(record: ThreadContextRecord?, mode: IdleCompactionMode, now: Date) -> Int? {
        guard mode != .off, let record, record.provider == .claude,
              let usage = ThreadContextRecord.usage(reading: record.reading, compaction: record.compaction),
              usage.usedTokens >= minimumTokens, let updated = record.usageTime else { return nil }
        let lifetime = record.reading?.usage.promptCacheTtlMs.map { TimeInterval($0) / 1000 } ?? unknownCacheLifetime
        return now.timeIntervalSince(updated) >= lifetime ? usage.usedTokens : nil
    }
}

extension Workspace {
    /// The instance's Compact idle threads, else the default in Settings › Providers › Advanced (T3 Code's
    /// resolveIdleCompaction).
    func idleCompactionMode(for provider: Provider) -> IdleCompactionMode {
        preferences(for: provider).idleCompaction ?? idleCompaction ?? .standard
    }
}
