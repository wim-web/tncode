import Combine
import Foundation

/// One subscription window a provider reports, after T3 Code's `ServerProviderUsageWindow`.
struct ProviderLimitWindow: Decodable, Equatable, Identifiable, Sendable {
    enum Kind: String, Decodable, Sendable { case session, weekly, monthly, other }

    /// Spending against the time that has passed in the window, as T3 Code's `paceOf`.
    enum Pace: Equatable {
        case ahead, on, under

        var title: String {
            switch self {
            case .ahead: String(localized: "Ahead of pace: spending faster than the window elapses")
            case .on: String(localized: "On pace with the window")
            case .under: String(localized: "Under pace: headroom left for the rest of the window")
            }
        }
    }

    let id: String
    let kind: Kind
    let usedPercent: Double
    let resetsAt: Date?
    let windowMinutes: Int?
    /// The model a weekly allowance counts, such as Claude's Opus allowance.
    let model: String?

    private enum Field: String, CodingKey { case id, kind, usedPercent, resetsAt, windowMinutes, model }

    init(id: String, kind: Kind, usedPercent: Double, resetsAt: Date? = nil, windowMinutes: Int? = nil, model: String? = nil) {
        self.id = id
        self.kind = kind
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.windowMinutes = windowMinutes
        self.model = model
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        id = try fields.decode(String.self, forKey: .id)
        kind = (try? fields.decode(Kind.self, forKey: .kind)) ?? .other
        usedPercent = min(100, max(0, try fields.decode(Double.self, forKey: .usedPercent)))
        resetsAt = (try? fields.decodeIfPresent(String.self, forKey: .resetsAt)).flatMap(Self.date)
        windowMinutes = try? fields.decodeIfPresent(Int.self, forKey: .windowMinutes)
        model = try? fields.decodeIfPresent(String.self, forKey: .model)
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    var title: String {
        let name = switch (id, kind) {
        case ("premium", _): String(localized: "Premium requests")
        case ("chat", _): String(localized: "limits.chat", defaultValue: "Chat")
        case (_, .session): String(localized: "limits.session", defaultValue: "Session")
        case (_, .weekly): String(localized: "limits.weekly", defaultValue: "Weekly")
        case (_, .monthly): String(localized: "limits.monthly", defaultValue: "Monthly")
        case (_, .other): String(localized: "limits.other", defaultValue: "Other")
        }
        guard let model else { return name }
        return String(localized: "\(name) · \(model)")
    }

    /// The short name the composer tab and the sidebar use: "5h", "Week", "Week · Opus".
    var shortTitle: String {
        let name = switch (id, kind) {
        case ("premium", _), ("chat", _): title
        case (_, .session): String(localized: "limits.short.session", defaultValue: "5h")
        case (_, .weekly): String(localized: "limits.short.weekly", defaultValue: "Week")
        case (_, .monthly): String(localized: "limits.short.monthly", defaultValue: "Month")
        case (_, .other): String(localized: "limits.other", defaultValue: "Other")
        }
        guard let model, id != "premium", id != "chat" else { return name }
        return String(localized: "\(name) · \(model)")
    }

    /// The share left, rounded as T3 Code's `remainingPercent`.
    var remainingPercent: Int { Int((100 - usedPercent).rounded()) }

    private func elapsedShare(at now: Date) -> Double? {
        guard let resetsAt, let windowMinutes, windowMinutes > 0 else { return nil }
        let length = Double(windowMinutes) * 60
        return min(1, max(0, (length - resetsAt.timeIntervalSince(now)) / length))
    }

    /// How much of the window's time is left: the remaining share an even pace would leave now.
    func paceRemainingPercent(at now: Date) -> Int? {
        elapsedShare(at: now).map { Int(((1 - $0) * 100).rounded()) }
    }

    func pace(at now: Date) -> Pace? {
        guard let elapsed = elapsedShare(at: now) else { return nil }
        let gap = usedPercent - elapsed * 100
        return gap > 5 ? .ahead : gap < -5 ? .under : .on
    }

    /// "resets in 2h 5m", or "in 2h 5m" where the row already says it is a reset.
    func resetsIn(at now: Date, short: Bool = false) -> String? {
        guard let resetsAt else { return nil }
        let seconds = resetsAt.timeIntervalSince(now)
        guard seconds > 0 else { return String(localized: "Resets momentarily") }
        let duration = Self.duration(seconds)
        return short ? String(localized: "in \(duration)") : String(localized: "resets in \(duration)")
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(max(0, seconds) / 60)
        let days = minutes / 1440, hours = minutes % 1440 / 60, rest = minutes % 60
        // A zero second unit is left out: "4d", not "4d 0h".
        if days > 0 { return hours > 0 ? String(localized: "\(days)d \(hours)h") : String(localized: "\(days)d") }
        if hours > 0 { return rest > 0 ? String(localized: "\(hours)h \(rest)m") : String(localized: "\(hours)h") }
        return String(localized: "\(rest)m")
    }
}

/// What the limits helper last read for one signed-in provider.
struct ProviderLimits: Equatable {
    enum Failure: String, Decodable {
        case signedOut = "signed_out"
        case signInAgain = "sign_in_again"
        /// The provider answered 429. The helper keeps away from it until the wait it asked for has passed.
        case rateLimited = "rate_limited"
        case unavailable

        func message(for provider: Provider) -> String {
            if provider.isAgent, self == .signedOut || self == .signInAgain { return provider.missingCredentialMessage }
            return switch self {
            case .signedOut: String(localized: "Sign in to this account in Settings › Providers to see its limits.")
            case .signInAgain: String(localized: "The saved sign-in was rejected. Sign in again in Settings › Providers.")
            case .rateLimited: String(localized: "The provider is limiting how often limits are read. Refresh later to try again.")
            case .unavailable: String(localized: "Couldn’t read limits. Refresh to try again.")
            }
        }
    }

    let provider: Provider
    var plan: String?
    var windows: [ProviderLimitWindow]
    var failure: Failure?
    var checkedAt: Date
    var displayName: String? = nil
    /// When a rate-limited provider is asked again.
    var retryAt: Date? = nil

    var accountName: String { provider.instanceTitle(displayName: displayName) }

    var failureMessage: String? {
        guard let failure else { return nil }
        if failure == .rateLimited, let retryAt {
            let time = retryAt.formatted(date: .omitted, time: .shortened)
            return String(localized: "The provider is limiting how often limits are read. They’ll be read again after \(time).")
        }
        return failure.message(for: provider)
    }

    /// "ChatGPT · Pro". Plans come from the provider in lower case.
    var title: String {
        let name = accountName
        guard let plan, !plan.isEmpty else { return name }
        return name + " · " + plan.prefix(1).uppercased() + plan.dropFirst()
    }

    /// The window that runs out first: the 5-hour window while it has a reading, else the tightest one.
    var headline: ProviderLimitWindow? {
        windows.first { $0.kind == .session && $0.model == nil } ?? windows.min { $0.remainingPercent < $1.remainingPercent }
    }
}

enum ProviderLimitsEvent: Decodable {
    case limits(provider: String, plan: String?, windows: [ProviderLimitWindow], failure: ProviderLimits.Failure?,
                retryAfter: TimeInterval?)
    case done

    private enum Field: String, CodingKey { case type, provider, plan, windows, error, retryAfter }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        switch try fields.decode(String.self, forKey: .type) {
        case "limits":
            let failure = try fields.decodeIfPresent(String.self, forKey: .error)
            self = .limits(provider: try fields.decode(String.self, forKey: .provider),
                           plan: try? fields.decodeIfPresent(String.self, forKey: .plan),
                           windows: (try? fields.decodeIfPresent([ProviderLimitWindow].self, forKey: .windows)) ?? [],
                           failure: failure.map { ProviderLimits.Failure(rawValue: $0) ?? .unavailable },
                           retryAfter: (try? fields.decodeIfPresent(TimeInterval.self, forKey: .retryAfter)).flatMap { $0 })
        case "done": self = .done
        default: throw DecodingError.dataCorruptedError(forKey: .type, in: fields, debugDescription: "Unknown limits event")
        }
    }
}

extension Provider {
    /// The provider ID on a limits event from either sidecar.
    var limitsSource: String? {
        if isAgent { return rawValue }
        return switch self {
        case .piCodex, .piAnthropic, .piCopilot: piProviderID
        default: nil
        }
    }
}

/// The sidebar, composer and Usage settings share the latest reading for each provider instance.
@MainActor
final class ProviderLimitsStore: ObservableObject {
    typealias Helper = PiJSONProcess<ProviderLimitsEvent>
    /// A view or a finished reply reuses a reading this recent.
    static let automaticInterval: TimeInterval = 120
    /// The sidebar polls as the Claude app's menu bar does: every 15 minutes, or every 5 after activity in the last 30.
    static let idlePollInterval: TimeInterval = 15 * 60
    static let activePollInterval: TimeInterval = 5 * 60
    static let activityWindow: TimeInterval = 30 * 60
    /// How often the sidebar asks whether a poll is due. The poll itself goes out only once its interval has passed.
    static let pollTick: Duration = .seconds(60)
    /// How long a native agent's status stands before a limits refresh checks it again.
    static let agentRecheckInterval: TimeInterval = 5 * 60

    static func pollInterval(lastActivity: Date?, now: Date) -> TimeInterval {
        guard let lastActivity, now.timeIntervalSince(lastActivity) < activityWindow else { return idlePollInterval }
        return activePollInterval
    }

    @Published private(set) var limits: [Provider: ProviderLimits] = [:]
    @Published private var helpers: [Source: Helper] = [:]
    @Published private var lastChecks: [Source: Date] = [:]
    var refreshing: Bool { !helpers.isEmpty }
    var checkedAt: Date? { lastChecks.values.max() }

    private enum Source: Hashable { case pi, agent(Provider) }
    private enum Accounts: Equatable {
        case pi([Provider])
        case agent(AgentProbeRequest.Agent)

        var providers: [Provider] {
            switch self {
            case let .pi(providers): providers
            case let .agent(agent): [agent.provider]
            }
        }

        var displayName: String? {
            if case .agent(let agent) = self { agent.displayName } else { nil }
        }
    }

    private let makePiHelper: @MainActor () throws -> Helper
    private let makeAgentHelper: @MainActor () throws -> Helper
    private let now: () -> Date
    private var requested: [Source: Accounts] = [:]

    init(loginDirectory: URL, now: @escaping () -> Date = Date.init,
         makeAgentHelper: @escaping @MainActor () throws -> Helper = {
             try Helper(agentScript: "agent-status.mjs", cwd: FileManager.default.homeDirectoryForCurrentUser.path)
         },
         makeHelper: @escaping @MainActor (URL) throws -> Helper = { directory in
             try Helper(config: directory, cwd: directory.path, loginDirectory: directory, script: "limits.mjs")
         }) {
        self.makePiHelper = { try makeHelper(loginDirectory) }
        self.makeAgentHelper = makeAgentHelper
        self.now = now
    }

    /// An automatic refresh reuses each source's reading from within `reuseWithin`; a manual one reads again.
    func refresh(_ piProviders: [Provider], agents: [AgentProbeRequest.Agent] = [], automatic: Bool,
                 reuseWithin: TimeInterval = ProviderLimitsStore.automaticInterval) {
        let pi = Provider.legacyPiInstances.filter { $0.limitsSource != nil && piProviders.contains($0) }
        let previous = requested
        requested = [.pi: .pi(pi)]
        for agent in agents { requested[.agent(agent.provider)] = .agent(agent) }

        for (source, accounts) in previous where accounts != requested[source] {
            let kept = source == .pi ? Set(pi) : []
            for provider in accounts.providers where !kept.contains(provider) { limits[provider] = nil }
            lastChecks[source] = nil
        }
        for (source, accounts) in requested where helpers[source] == nil {
            if automatic, let checked = lastChecks[source], now().timeIntervalSince(checked) < reuseWithin {
                continue
            }
            read(accounts, from: source)
        }
    }

    private func read(_ accounts: Accounts, from source: Source) {
        let providers = accounts.providers
        guard !providers.isEmpty else {
            lastChecks[source] = now()
            return
        }
        var pending = Set(providers)
        do {
            let helper: Helper
            let command: any Encodable
            switch accounts {
            case .pi:
                helper = try makePiHelper()
                command = PiRequest(providers: providers.compactMap(\.limitsSource))
            case let .agent(agent):
                helper = try makeAgentHelper()
                command = AgentProbeRequest(type: .limits, agents: [agent])
            }
            helpers[source] = helper
            helper.onClose = { [weak self, weak helper] in
                guard let self, let helper, helpers[source] === helper else { return }
                finish(accounts, from: source, missing: pending)
            }
            helper.onEvent = { [weak self, weak helper] event in
                guard let self, let helper, helpers[source] === helper else { return }
                switch event {
                case let .limits(id, plan, windows, failure, retryAfter):
                    guard requested[source] == accounts,
                          let provider = providers.first(where: { $0.limitsSource == id }) else { return }
                    pending.remove(provider)
                    let time = now()
                    var reading = ProviderLimits(provider: provider, plan: plan, windows: windows, failure: failure,
                                                 checkedAt: time, displayName: accounts.displayName)
                    if failure == .rateLimited {
                        // The last windows stand, dimmed, until the provider answers again.
                        let last = limits[provider]
                        reading.plan = plan ?? last?.plan
                        if windows.isEmpty { reading.windows = last?.windows ?? [] }
                        reading.retryAt = retryAfter.map { time.addingTimeInterval($0) }
                    }
                    limits[provider] = reading
                case .done:
                    finish(accounts, from: source, missing: pending)
                }
            }
            try helper.send(command)
        } catch {
            finish(accounts, from: source, missing: pending)
        }
    }

    private struct PiRequest: Encodable {
        let type = "limits"
        let providers: [String]
    }

    private func finish(_ accounts: Accounts, from source: Source, missing: Set<Provider>) {
        helpers.removeValue(forKey: source)?.close()
        guard let wanted = requested[source] else { return }
        guard wanted == accounts else {
            // The configuration changed during the read. Only publish results for the current account.
            read(wanted, from: source)
            return
        }
        let time = now()
        for provider in missing {
            var reading = limits[provider] ?? ProviderLimits(provider: provider, windows: [], checkedAt: time,
                                                             displayName: accounts.displayName)
            reading.failure = .unavailable
            limits[provider] = reading
        }
        lastChecks[source] = time
    }

    func cancel() {
        for helper in helpers.values { helper.close() }
        helpers.removeAll()
        lastChecks.removeAll()
    }
}
