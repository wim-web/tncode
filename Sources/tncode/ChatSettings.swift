import AppKit

enum ComposerSendShortcut: String, CaseIterable {
    case enter
    case commandForMultiline = "mod-enter-multiline"
    case commandAlways = "mod-enter"

    static let key = "chat.sendShortcut"
    static let initial: Self = .enter

    var title: String {
        switch self {
        case .enter: String(localized: "Enter")
        case .commandForMultiline: String(localized: "⌘ + Enter for multiline prompts")
        case .commandAlways: String(localized: "⌘ + Enter always")
        }
    }

    var alternateShortcutDescription: String {
        switch self {
        case .enter: String(localized: "⌘ + Enter")
        case .commandForMultiline: String(localized: "⌘ + Enter for one line or ⌘ + Shift + Enter for multiple lines")
        case .commandAlways: String(localized: "⌘ + Shift + Enter")
        }
    }

    /// Settings → Chat → Follow-up behavior, by send shortcut (T3 Code's wording).
    var followUpDescription: String {
        switch self {
        case .enter:
            String(localized: "Queue follow-ups while the agent runs or steer the current run. Press ⌘ + Enter to do the opposite for one message.")
        case .commandForMultiline:
            String(localized: "Queue follow-ups while the agent runs or steer the current run. Press ⌘ + Enter for single-line prompts or ⌘ + Shift + Enter for multiline prompts to do the opposite for one message.")
        case .commandAlways:
            String(localized: "Queue follow-ups while the agent runs or steer the current run. Press ⌘ + Shift + Enter to do the opposite for one message.")
        }
    }

    func requiresModifier(for text: String) -> Bool {
        self == .commandAlways || (self == .commandForMultiline && text.unicodeScalars.contains { $0 == "\n" || $0 == "\r" })
    }
}

enum ComposerFollowUp: String, CaseIterable {
    case queue, steer

    static let key = "chat.followUpBehavior"
    static let initial: Self = .steer

    var title: String {
        switch self {
        case .queue: String(localized: "Queue")
        case .steer: String(localized: "Steer")
        }
    }

    var alternate: Self { self == .steer ? .queue : .steer }
}

/// Settings → Chat → Subagents and side chats (T3 Code's `sideThreadOpenTarget`): where a click opens a subagent's
/// thread. ⌘-click or a middle click opens it in the other place.
enum SideThreadOpenTarget: String, CaseIterable {
    case panel, main

    static let key = "chat.sideThreadOpenTarget"
    static let initial: Self = .panel

    var title: String {
        switch self {
        case .panel: String(localized: "Side panel")
        case .main: String(localized: "Main view")
        }
    }

    /// The setting's hint, naming the place a ⌘-click or middle click opens instead.
    var description: String {
        switch self {
        case .panel:
            String(localized: "Where a click opens a subagent, a side chat, or a thread on a linked environment. ⌘-click or middle-click opens it in the main view instead.")
        case .main:
            String(localized: "Where a click opens a subagent, a side chat, or a thread on a linked environment. ⌘-click or middle-click opens it in the side panel instead.")
        }
    }

    var alternate: Self { self == .panel ? .main : .panel }

    /// Where a click opens a thread: the setting, or the other place when the click asks for it. The thread the main
    /// view already shows stays there instead of opening beside itself.
    static func resolve(_ setting: Self, flipped: Bool, targetIsCurrent: Bool) -> Self {
        if targetIsCurrent { return .main }
        return flipped ? setting.alternate : setting
    }

    /// A ⌘-click or a middle click asks for the place the setting does not name.
    static func flips(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        switch event.type {
        case .leftMouseDown, .leftMouseUp: return event.modifierFlags.contains(.command)
        case .otherMouseDown, .otherMouseUp: return event.buttonNumber == 2
        default: return false
        }
    }
}
