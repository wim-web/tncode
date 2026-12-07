import SwiftUI

/// T3 Code's toast types: the icon before the title and its colour.
enum ToastKind: String {
    case error, success, info, warning, loading
}

/// A link after a toast's description, such as the "Read more" of T3 Code's update toast.
struct ToastLink: Equatable {
    let title: String
    let url: URL
}

/// One toast in T3 Code's stacked viewport (Base UI's Toast with T3 Code's `toastManager`).
struct ToastItem: Identifiable, Equatable {
    let id: UUID
    /// Nil shows the title without an icon, as T3 Code's untyped toasts do.
    var kind: ToastKind?
    var title: String
    var description: String?
    var link: ToastLink?
    /// Seconds before it closes: nil uses the provider's five seconds, 0 keeps it until it is closed. A loading toast
    /// never closes on its own.
    var timeout: TimeInterval?
    /// T3 Code's `data.threadRef`: shown only while this thread is open, and kept for when it opens again.
    var threadID: UUID?
    /// `data.hideCopyButton`: an error toast with a description offers "Copy error" unless this is set.
    var hideCopyButton = false
    /// Bumped by each update, so the card can replay its announcement.
    var updateKey = 0

    /// Base UI's `copyErrorText`: the description of an error toast that offers to copy it.
    var copyableError: String? {
        kind == .error && !hideCopyButton ? description : nil
    }
}

/// T3 Code's toast manager for one window (Base UI's ToastProvider with its defaults): newest first, five seconds
/// each unless a toast asks otherwise, three at most in the stack, and every countdown paused while the pointer is
/// over the toasts or the window is in the background. A toast added with the id of one that is still open
/// updates it in place.
@MainActor
final class ToastCenter: ObservableObject {
    /// Base UI ToastProvider's `timeout`.
    nonisolated static let defaultTimeout: TimeInterval = 5
    /// Base UI ToastProvider's `limit`: toasts after the third wait, hidden, until one in front closes.
    nonisolated static let limit = 3

    @Published private(set) var toasts: [ToastItem] = []

    private struct Countdown {
        var remaining: TimeInterval
        /// When the current stretch started; nil while paused.
        var startedAt: Date?
    }

    private var countdowns: [UUID: Countdown] = [:]
    private var hovering = false
    private var windowActive = true
    private let now: () -> Date
    private let schedulesWakeups: Bool
    private var wakeup: Task<Void, Never>?

    /// `now` and `schedulesWakeups: false` let tests drive the clock and call `expire()` themselves.
    init(now: @escaping () -> Date = Date.init, schedulesWakeups: Bool = true) {
        self.now = now
        self.schedulesWakeups = schedulesWakeups
        countChanges(as: "ToastCenter change")
    }

    private var paused: Bool { hovering || !windowActive }

    /// `toastManager.add`. Returns the toast's id, for `update` and `close`.
    @discardableResult
    func add(_ kind: ToastKind?, title: String, description: String? = nil, link: ToastLink? = nil,
             timeout: TimeInterval? = nil, threadID: UUID? = nil, hideCopyButton: Bool = false,
             id: UUID? = nil) -> UUID {
        if kind == .error || kind == .warning {
            DiagnosticLog.shared.note(.error, "Toast: " + [title, description].compactMap { $0 }.joined(separator: " — "),
                                      thread: threadID)
        }
        if let id, let index = toasts.firstIndex(where: { $0.id == id }) {
            var toast = toasts[index]
            toast.kind = kind
            toast.title = title
            toast.description = description
            toast.link = link
            toast.timeout = timeout
            toast.threadID = threadID
            toast.hideCopyButton = hideCopyButton
            replace(toast, at: index, restart: true)
            return id
        }
        let toast = ToastItem(id: id ?? UUID(), kind: kind, title: title, description: description, link: link,
                              timeout: timeout, threadID: threadID, hideCopyButton: hideCopyButton)
        toasts.insert(toast, at: 0)
        startCountdown(for: toast)
        scheduleWakeup()
        return toast.id
    }

    /// An error toast whose description is the error's message, or "An error occurred." without one (T3 Code's
    /// `description: message ?? "An error occurred."`).
    @discardableResult
    func error(_ title: String, _ error: Error? = nil, timeout: TimeInterval? = nil, threadID: UUID? = nil) -> UUID {
        add(.error, title: title, description: error.map(Self.describe), timeout: timeout, threadID: threadID)
    }

    /// `toastManager.update`: changes a toast that is still open. Its countdown starts again when the update gives
    /// a timeout or when a loading toast becomes another type.
    func update(_ id: UUID, _ change: (inout ToastItem) -> Void) {
        guard let index = toasts.firstIndex(where: { $0.id == id }) else { return }
        var toast = toasts[index]
        let before = toast
        change(&toast)
        replace(toast, at: index, restart: toast.timeout != before.timeout || before.kind == .loading)
    }

    /// `toastManager.close`.
    func close(_ id: UUID) {
        guard let index = toasts.firstIndex(where: { $0.id == id }) else { return }
        toasts.remove(at: index)
        countdowns[id] = nil
        if toasts.isEmpty { hovering = false }
        scheduleWakeup()
    }

    /// The toasts to draw for the open thread, front first: every toast without a thread, and those of this thread.
    func visible(in threadID: UUID?) -> [ToastItem] {
        toasts.filter { $0.threadID == nil || $0.threadID == threadID }
    }

    /// The pointer entered or left the toasts: the stack expands and every countdown waits meanwhile.
    func setHovering(_ hovering: Bool) {
        guard self.hovering != hovering else { return }
        self.hovering = hovering && !toasts.isEmpty
        updatePause()
    }

    /// The window became key or stopped being key; countdowns wait while it is in the background.
    func setWindowActive(_ active: Bool) {
        guard windowActive != active else { return }
        windowActive = active
        updatePause()
    }

    /// Closes the toasts whose time ran out.
    func expire() {
        let date = now()
        let due = countdowns.filter { _, countdown in
            guard let start = countdown.startedAt else { return false }
            return date.timeIntervalSince(start) >= countdown.remaining
        }
        for id in due.keys { close(id) }
        scheduleWakeup()
    }

    static func describe(_ error: Error) -> String {
        let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? String(localized: "An error occurred.") : message
    }

    // MARK: Countdowns

    private func replace(_ toast: ToastItem, at index: Int, restart: Bool) {
        var toast = toast
        toast.updateKey = toasts[index].updateKey + 1
        toasts[index] = toast
        if !counts(toast) {
            countdowns[toast.id] = nil
        } else if restart || countdowns[toast.id] == nil {
            startCountdown(for: toast)
        }
        scheduleWakeup()
    }

    private func counts(_ toast: ToastItem) -> Bool {
        toast.kind != .loading && (toast.timeout ?? Self.defaultTimeout) > 0
    }

    private func startCountdown(for toast: ToastItem) {
        guard counts(toast) else {
            countdowns[toast.id] = nil
            return
        }
        countdowns[toast.id] = Countdown(remaining: toast.timeout ?? Self.defaultTimeout,
                                         startedAt: paused ? nil : now())
    }

    private func updatePause() {
        let date = now()
        for (id, countdown) in countdowns {
            var countdown = countdown
            if paused, let start = countdown.startedAt {
                countdown.remaining = max(0, countdown.remaining - date.timeIntervalSince(start))
                countdown.startedAt = nil
            } else if !paused, countdown.startedAt == nil {
                countdown.startedAt = date
            }
            countdowns[id] = countdown
        }
        scheduleWakeup()
    }

    private func scheduleWakeup() {
        guard schedulesWakeups else { return }
        wakeup?.cancel()
        let date = now()
        let next = countdowns.values.compactMap { countdown in
            countdown.startedAt.map { countdown.remaining - date.timeIntervalSince($0) }
        }.min()
        guard let next else {
            wakeup = nil
            return
        }
        wakeup = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next)))
            guard !Task.isCancelled else { return }
            self?.expire()
        }
    }
}

private struct ToastCenterKey: EnvironmentKey {
    static let defaultValue: ToastCenter? = nil
}

extension EnvironmentValues {
    /// The window's toasts, for views far from the model such as the pull request panel.
    var toasts: ToastCenter? {
        get { self[ToastCenterKey.self] }
        set { self[ToastCenterKey.self] = newValue }
    }
}
