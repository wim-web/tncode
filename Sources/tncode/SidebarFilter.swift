import AppKit
import Carbon

struct SidebarProjectFilter {
    private(set) var selection: Set<UUID> = []

    init(selection: Set<UUID> = []) { self.selection = selection }

    static func orderedProjects(_ projects: [Project]) -> [Project] {
        projects.sorted { $0.pinned == true && $1.pinned != true }
    }

    func projects(in projects: [Project]) -> [Project] {
        let selected = projects.filter { selection.contains($0.id) }
        return selected.isEmpty ? projects : selected
    }

    mutating func setSelected(_ id: UUID, _ selected: Bool) {
        if selected { selection.insert(id) }
        else { selection.remove(id) }
    }

    mutating func selectOnly(_ id: UUID) {
        selection = [id]
    }

    mutating func select(_ ids: Set<UUID>) {
        selection = ids
    }

    mutating func clear() {
        selection.removeAll()
    }
}

/// The headings of the grouped sidebar while it shows every project: one per project group, then the projects
/// in no group. A project in several groups has a folder under each.
enum SidebarGroupSections {
    enum Kind: Hashable {
        case group(UUID)
        case ungrouped
    }

    struct Section<Folder> {
        let kind: Kind
        let folders: [Folder]
    }

    /// Groups without a folder to show are left out, and so is the ungrouped heading when no project needs it.
    static func arrange<Folder>(_ folders: [Folder], groups: [ProjectGroup],
                                project: (Folder) -> Project) -> [Section<Folder>] {
        guard !groups.isEmpty else { return [] }
        var sections = groups.compactMap { group -> Section<Folder>? in
            let members = folders.filter { group.contains(project($0)) }
            return members.isEmpty ? nil : Section(kind: .group(group.id), folders: members)
        }
        let ungrouped = folders.filter { folder in !groups.contains { $0.contains(project(folder)) } }
        if !ungrouped.isEmpty { sections.append(Section(kind: .ungrouped, folders: ungrouped)) }
        return sections
    }
}

struct SidebarThread: Identifiable {
    let project: Project
    let thread: Conversation
    var id: UUID { thread.id }

    static func matching(in projects: [Project], archived: Bool) -> [Self] {
        projects.flatMap { project in
            project.conversations.filter {
                $0.archived == archived
            }.map { Self(project: project, thread: $0) }
        }.sorted { ($0.thread.lastActiveAt ?? .distantPast) > ($1.thread.lastActiveAt ?? .distantPast) }
    }
}

enum SidebarThreadShortcut {
    case previous, next, number(Int)

    init?(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch modifiers {
        case [.command, .shift]:
            switch Int(event.keyCode) {
            case kVK_ANSI_LeftBracket: self = .previous
            case kVK_ANSI_RightBracket: self = .next
            default:
                switch event.charactersIgnoringModifiers {
                case "[": self = .previous
                case "]": self = .next
                default: return nil
                }
            }
        case .command:
            let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                          kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
            if let index = digits.firstIndex(of: Int(event.keyCode)) {
                self = .number(index)
            } else if let text = event.charactersIgnoringModifiers, let digit = Int(text), (1...9).contains(digit) {
                self = .number(digit - 1)
            } else {
                return nil
            }
        default:
            return nil
        }
    }

    func targetIndex(count: Int, current: Int?, hasSelection: Bool) -> Int? {
        let index: Int
        switch self {
        case .number(let position): index = position
        case .previous:
            guard !hasSelection || current != nil else { return nil }
            index = current.map { $0 - 1 } ?? count - 1
        case .next:
            guard !hasSelection || current != nil else { return nil }
            index = current.map { $0 + 1 } ?? 0
        }
        return (0..<count).contains(index) ? index : nil
    }
}
