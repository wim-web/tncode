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

enum SidebarThreadShortcut: Equatable {
    case previous, next, number(Int)

    /// thread.previous, thread.next and thread.jump.1 to thread.jump.9.
    init?(_ command: KeybindingCommand?) {
        switch command {
        case .threadPrevious?: self = .previous
        case .threadNext?: self = .next
        case let command? where command.isThreadJump:
            guard let index = command.jumpIndex else { return nil }
            self = .number(index)
        default: return nil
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
