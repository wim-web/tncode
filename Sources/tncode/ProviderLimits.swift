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
        case unavailable

        var message: String {
            switch self {
            case .signedOut: String(localized: "Sign in to this account in Settings › Providers to see its limits.")
            case .signInAgain: String(localized: "The saved sign-in was rejected. Sign in again in Settings › Providers.")
            case .unavailable: String(localized: "Couldn’t read limits. Refresh to try again.")
            }
        }
    }

    let provider: Provider
    var plan: String?
    var windows: [ProviderLimitWindow]
    var failure: Failure?
    var checkedAt: Date

    /// "ChatGPT · Pro". Plans come from the provider in lower case.
    var title: String {
        guard let plan, !plan.isEmpty else { return provider.label }
        return provider.label + " · " + plan.prefix(1).uppercased() + plan.dropFirst()
    }

    /// The window that runs out first: the 5-hour window while it has a reading, else the tightest one.
    var headline: ProviderLimitWindow? {
        windows.first { $0.kind == .session && $0.model == nil } ?? windows.min { $0.remainingPercent < $1.remainingPercent }
    }
}

enum ProviderLimitsEvent: Decodable {
    case limits(provider: String, plan: String?, windows: [ProviderLimitWindow], failure: ProviderLimits.Failure?)
    case done

    private enum Field: String, CodingKey { case type, provider, plan, windows, error }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        switch try fields.decode(String.self, forKey: .type) {
        case "limits":
            let failure = try fields.decodeIfPresent(String.self, forKey: .error)
            self = .limits(provider: try fields.decode(String.self, forKey: .provider),
                           plan: try? fields.decodeIfPresent(String.self, forKey: .plan),
                           windows: (try? fields.decodeIfPresent([ProviderLimitWindow].self, forKey: .windows)) ?? [],
                           failure: failure.map { ProviderLimits.Failure(rawValue: $0) ?? .unavailable })
        case "done": self = .done
        default: throw DecodingError.dataCorruptedError(forKey: .type, in: fields, debugDescription: "Unknown limits event")
        }
    }
}

extension Provider {
    /// The saved Pi sign-in whose subscription windows the limits helper reads. API keys and the
    /// local endpoint have no subscription windows.
    var limitsSource: String? {
        switch self {
        case .piAnthropic: "anthropic"
        case .piCodex: "openai-codex"
        case .piCopilot: "github-copilot"
        default: nil
        }
    }
}

/// Reads subscription limits for saved Pi sign-ins through `Sidecar/limits.mjs` and keeps the last reading,
/// shared by Usage › Limits and the composer's limits panel.
@MainActor
final class ProviderLimitsStore: ObservableObject {
    typealias Helper = PiJSONProcess<ProviderLimitsEvent>

    /// Automatic checks (opening a view, a finished reply) wait this long after the last check.
    static let automaticInterval: TimeInterval = 60

    @Published private(set) var limits: [Provider: ProviderLimits] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var checkedAt: Date?

    private let loginDirectory: URL
    private let makeHelper: @MainActor (URL) throws -> Helper
    private let now: () -> Date
    private var helper: Helper?
    private var pending: Set<Provider> = []
    private var requested: Set<Provider> = []

    init(loginDirectory: URL, now: @escaping () -> Date = Date.init,
         makeHelper: @escaping @MainActor (URL) throws -> Helper = { directory in
             try Helper(config: directory, cwd: directory.path, loginDirectory: directory, script: "limits.mjs")
         }) {
        self.loginDirectory = loginDirectory
        self.now = now
        self.makeHelper = makeHelper
    }

    /// Reads `providers`' limits. An automatic check is skipped while the last one is recent and covered them.
    func refresh(_ providers: [Provider], automatic: Bool) {
        let providers = providers.filter { $0.limitsSource != nil }
        guard helper == nil else { return }
        if automatic, let checkedAt, now().timeIntervalSince(checkedAt) < Self.automaticInterval,
           Set(providers) == requested {
            return
        }
        requested = Set(providers)
        guard !providers.isEmpty else {
            limits = [:]
            checkedAt = now()
            return
        }
        pending = requested
        refreshing = true
        do {
            let helper = try makeHelper(loginDirectory)
            self.helper = helper
            helper.onEvent = { [weak self, weak helper] event in
                guard let self, let helper, self.helper === helper else { return }
                switch event {
                case let .limits(source, plan, windows, failure):
                    guard let provider = providers.first(where: { $0.limitsSource == source }) else { return }
                    pending.remove(provider)
                    limits[provider] = ProviderLimits(provider: provider, plan: plan, windows: windows, failure: failure,
                                                      checkedAt: now())
                case .done:
                    finish()
                }
            }
            helper.onClose = { [weak self, weak helper] in
                guard let self, let helper, self.helper === helper else { return }
                finish()
            }
            try helper.send(Request(providers: providers.compactMap(\.limitsSource)))
        } catch {
            finish()
        }
    }

    private struct Request: Encodable {
        let type = "limits"
        let providers: [String]
    }

    private func finish() {
        helper?.close()
        helper = nil
        let time = now()
        // A provider the helper did not answer keeps its last windows, marked unreadable.
        for provider in pending {
            var reading = limits[provider] ?? ProviderLimits(provider: provider, windows: [], checkedAt: time)
            reading.failure = .unavailable
            limits[provider] = reading
        }
        pending = []
        limits = limits.filter { requested.contains($0.key) }
        checkedAt = time
        refreshing = false
    }

    func cancel() {
        guard helper != nil else { return }
        pending = []
        finish()
    }
}
