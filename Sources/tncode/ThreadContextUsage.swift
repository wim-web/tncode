import Foundation

/// How full a thread's context is (Sidecar/context-usage.mjs, T3 Code's thread context window): the tokens in the
/// context, the model's window when the agent reports one, and where the agent compacts on its own when that is known.
struct ThreadContextUsage: Codable, Equatable {
    let usedTokens: Int
    var maxTokens: Int? = nil
    var autoCompactThreshold: Int? = nil
    /// How long Claude keeps the reading's prompt cached, and when that cache runs out in epoch milliseconds (T3 Code's
    /// promptCacheTtlMs and promptCacheExpiresAt), when Claude reported them. Idle compaction reads them.
    var promptCacheTtlMs: Int? = nil
    var promptCacheExpiresAt: Int? = nil

    var promptCacheExpiry: Date? {
        promptCacheExpiresAt.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
    }

    private var window: Int? { maxTokens.flatMap { $0 > 0 ? $0 : nil } }

    /// The share used, rounded and kept within 0–100; nil without a window.
    var usedPercent: Int? {
        guard let window else { return nil }
        return Int(min(100, max(0, Double(usedTokens) / Double(window) * 100)).rounded())
    }

    /// Where the auto-compact tick stands, 0–100: only for a threshold inside the window.
    var autoCompactTick: Double? {
        guard let window, let threshold = autoCompactThreshold, threshold > 0, threshold < window else { return nil }
        return Double(threshold) / Double(window) * 100
    }

    /// An error from 90% used, a warning from 80%.
    var tone: DetailsMeterTone? {
        guard let usedPercent else { return nil }
        return usedPercent >= 90 ? .error : usedPercent >= 80 ? .warning : nil
    }

    /// "45k / 200k", or "45k" without a window.
    var value: String {
        window.map { "\(Self.compact(usedTokens)) / \(Self.compact($0))" } ?? Self.compact(usedTokens)
    }

    var accessibilityValue: String {
        usedPercent.map { String(localized: "\($0)% used") }
            ?? String(localized: "\(Self.compact(usedTokens)) tokens used")
    }

    /// The share used, then the exact counts when the window is known, then where the agent compacts.
    func tooltip(locale: Locale = .current, bundle: Bundle? = nil) -> [String] {
        let exact = { (tokens: Int) in tokens.formatted(.number.locale(locale)) }
        var lines = [usedPercent.map { String(localized: "Context: \($0)% used", bundle: bundle, locale: locale) }
            ?? String(localized: "Context: \(Self.compact(usedTokens)) tokens used", bundle: bundle, locale: locale)]
        if let window {
            lines.append(String(localized: "\(exact(usedTokens)) of \(exact(window)) tokens", bundle: bundle, locale: locale))
        }
        if let threshold = autoCompactThreshold, threshold > 0 {
            lines.append(String(localized: "Compacts automatically at about \(exact(threshold)) tokens.", bundle: bundle,
                                locale: locale))
        }
        return lines
    }

    /// T3 Code's compact token count (formatContextWindowTokens): 950, 1.2k, 45k, 1.2m. The k under 10,000 and the m
    /// round as its `toFixed(1)` does and drop a trailing `.0`.
    static func compact(_ tokens: Int) -> String {
        let tokens = max(0, tokens)
        if tokens < 1_000 { return "\(tokens)" }
        if tokens < 10_000 { return tenths(Double(tokens) / 1_000) + "k" }
        if tokens < 999_500 { return "\((tokens + 500) / 1_000)k" }
        return tenths(Double(tokens) / 1_000_000) + "m"
    }

    /// JavaScript's `value.toFixed(1)` without a trailing `.0`: the tenth nearest the double's exact value, a tie going
    /// up. 1,150 tokens read as 1.1k there, since 1.15 is stored a little below itself.
    private static func tenths(_ value: Double) -> String {
        // Fused multiply-adds give the exact sign of 10 × value − n and 20 × value − (2n + 1).
        var tenths = (value * 10).rounded(.down)
        while (-tenths).addingProduct(value, 10) < 0 { tenths -= 1 }
        while (-(tenths + 1)).addingProduct(value, 10) >= 0 { tenths += 1 }
        if (-(2 * tenths + 1)).addingProduct(value, 20) >= 0 { tenths += 1 }
        let whole = Int(tenths)
        return whole % 10 == 0 ? "\(whole / 10)" : "\(whole / 10).\(whole % 10)"
    }
}

/// What tncode keeps of a thread's context for Thread details, as T3 Code keeps its provider turns and compaction
/// items: the agent's latest reading (a turn's token usage, or GitHub Copilot's session usage) and the latest
/// compaction it finished, each with when it came, on the provider that reported them. Saved per thread, so the row
/// reads the same after the thread or the app opens again (WorkspaceStore's context-usage.json).
struct ThreadContextRecord: Codable, Equatable {
    struct Reading: Codable, Equatable {
        var usage: ThreadContextUsage
        var at: Date
    }

    struct Compaction: Codable, Equatable {
        /// The tokens the compaction left, when the agent counted them.
        var afterTokens: Int?
        var at: Date
    }

    var provider: Provider
    var reading: Reading? = nil
    var compaction: Compaction? = nil

    /// T3 Code's thread context window: a finished compaction newer than the reading reads as the tokens it left
    /// against the reading's window, without a threshold, and as nothing when it left no count; otherwise the reading.
    static func usage(reading: Reading?, compaction: Compaction?) -> ThreadContextUsage? {
        if let compaction, reading.map({ compaction.at > $0.at }) ?? true {
            guard let after = compaction.afterTokens, after >= 0 else { return nil }
            return ThreadContextUsage(usedTokens: after, maxTokens: reading?.usage.maxTokens)
        }
        return reading.map {
            ThreadContextUsage(usedTokens: max(0, $0.usage.usedTokens), maxTokens: $0.usage.maxTokens,
                               autoCompactThreshold: $0.usage.autoCompactThreshold)
        }
    }

    /// When the context `usage(reading:compaction:)` reads was reported: the compaction's time when it is the newer.
    var usageTime: Date? {
        if let compaction, reading.map({ compaction.at > $0.at }) ?? true { return compaction.at }
        return reading?.at
    }

    /// The next time this record notes something: now, or just after its latest note, so a later report is the newer.
    func nextTime(after now: Date) -> Date {
        let latest = [reading?.at, compaction?.at].compactMap { $0 }.max()
        return latest.map { max(now, $0.addingTimeInterval(0.001)) } ?? now
    }
}
