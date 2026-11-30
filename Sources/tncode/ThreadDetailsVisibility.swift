import Foundation

/// T3 Code's ThreadPanelVisibility (rightPanelStore.ts): each thread keeps its own inline and popover state.
/// The inline card starts open on every thread and the popover starts closed. Like T3 Code, only the threads
/// that closed their inline card are remembered across launches.
struct ThreadDetailsVisibility: Equatable {
    enum Presentation: Equatable { case inline, popover }

    static let storageKey = "threadDetailsClosedThreads"

    private(set) var closedInline: Set<UUID>
    private(set) var openPopovers: Set<UUID> = []

    init(stored: String = "", openPopovers: Set<UUID> = []) {
        closedInline = Set(stored.split(separator: ",").compactMap { UUID(uuidString: String($0)) })
        self.openPopovers = openPopovers
    }

    /// The value for `storageKey`: the threads whose inline card is closed.
    var stored: String { closedInline.map(\.uuidString).sorted().joined(separator: ",") }

    func isOpen(_ thread: UUID, _ presentation: Presentation) -> Bool {
        switch presentation {
        case .inline: !closedInline.contains(thread)
        case .popover: openPopovers.contains(thread)
        }
    }

    mutating func setOpen(_ thread: UUID, _ presentation: Presentation, _ open: Bool) {
        switch presentation {
        case .inline:
            if open { closedInline.remove(thread) } else { closedInline.insert(thread) }
        case .popover:
            if open { openPopovers.insert(thread) } else { openPopovers.remove(thread) }
        }
    }

    mutating func toggle(_ thread: UUID, _ presentation: Presentation) {
        setOpen(thread, presentation, !isOpen(thread, presentation))
    }

    /// rightPanelStore's removeThread: deleted threads leave nothing behind.
    mutating func retain(_ threads: Set<UUID>) {
        closedInline.formIntersection(threads)
        openPopovers.formIntersection(threads)
    }
}
