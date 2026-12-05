import Foundation

/// SidebarDraftBlock freezes the open draft: it is listed, and titled, as it was when it opened, so typing
/// in it doesn't move the sidebar.
struct OpenDraftListing {
    private let threadID: UUID
    let listed: Bool
    let title: String
    let isFirstDraftOfAddedProject: Bool

    init?(_ thread: Conversation?, newlyAttached: Bool = false) {
        guard let thread, thread.canDiscardDraft else { return nil }
        threadID = thread.id
        listed = thread.hasSidebarContent
        title = thread.sidebarDraftTitle
        isFirstDraftOfAddedProject = newlyAttached
    }

    func applies(to thread: Conversation) -> Bool {
        thread.id == threadID && thread.canDiscardDraft
    }
}

extension Conversation {
    fileprivate var hasSidebarContent: Bool {
        isDraft != true || hasDraftContent || worktreeLaunch != nil
    }

    var sidebarDraftTitle: String {
        let text = composerText ?? ""
        if let line = text.split(whereSeparator: \.isNewline).lazy
            .map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) {
            return line
        }
        let count = composerAttachments?.count ?? 0
        return count > 0 ? String(localized: "\(count) attachments") : displayTitle
    }
}

extension SidebarThread {
    /// A provider's own subagent is reached from its parent, as T3 Code lists no subagent thread in the sidebar.
    var isListedByDefault: Bool {
        thread.providerSubagent?.nativeID == nil && (project.isScratch || thread.hasSidebarContent)
    }
}

struct SnoozedRow: Identifiable {
    let link: SidebarThread
    let deadline: Date
    var id: String { "snoozed-\(link.id)" }
}

struct SidebarShelves {
    let hasThreads: Bool
    /// SidebarDraftBlock: unsent new threads, newest first, above everything else.
    let drafts: [SidebarThread]
    let pinned: [SidebarThread]
    let active: [SidebarThread]
    let emptyProjects: [Project]
    let groups: [SidebarProjectGroup]
    /// The project groups' headings over `groups`, while the grouped sidebar shows every project.
    let sections: [SidebarGroupSection]
    let snoozed: [SnoozedRow]
    let settled: [SidebarThread]

    @MainActor
    init(model: WorkspaceModel, grouped: Bool) {
        let orderedProjects = model.sidebarProjectGroups
        let filteredProjects = model.sidebarProjectFilter.projects(in: orderedProjects)
        let allThreads = model.sidebarThreads
        let emptyDraftProjectID: UUID?
        if !model.showArchive, let project = model.project, !project.isScratch, let draft = model.conversation,
           model.openDraftListing(for: draft)?.isFirstDraftOfAddedProject == true,
           !allThreads.contains(where: { $0.project.id == project.id }) {
            emptyDraftProjectID = project.id
        } else {
            emptyDraftProjectID = nil
        }
        hasThreads = !allThreads.isEmpty
        drafts = model.showArchive ? [] : allThreads.filter { $0.thread.isDraft == true }
        let draftIDs = Set(drafts.map(\.id))
        let threads = allThreads.filter { !draftIDs.contains($0.id) }
        let awake = threads.filter { $0.thread.snoozeStatus(at: model.snoozeClock)?.isSnoozed != true }
        let activeRows = model.showArchive ? threads : awake.filter { $0.thread.threadShelf == .active }
        pinned = model.showArchive ? [] : SidebarThreadOrder.arrange(
            awake.filter { $0.thread.threadShelf == .pinned }, on: .pinned)
        settled = model.showArchive ? [] : awake.filter { $0.thread.threadShelf == .settled }
        snoozed = threads.compactMap { link -> SnoozedRow? in
            guard case let .snoozed(until: deadline) = link.thread.snoozeStatus(at: model.snoozeClock) else { return nil }
            return SnoozedRow(link: link, deadline: deadline)
        }.sorted { $0.deadline < $1.deadline }

        if grouped {
            let scratchID = orderedProjects.first(where: \.isScratch)?.id
            let threadsByProject = Dictionary(grouping: activeRows) {
                $0.project.isScratch ? scratchID ?? $0.project.id : $0.project.id
            }
            groups = filteredProjects.compactMap { project in
                let items = threadsByProject[project.id, default: []]
                let showEmpty = project.id == emptyDraftProjectID ||
                    (!model.showArchive && (project.pinned == true || project.inSidebarScope == true))
                guard !items.isEmpty || showEmpty else { return nil }
                let collapsed = project.sidebarFolderCollapsed == true
                return SidebarProjectGroup(project: project, rows: collapsed ? [] : items, hidden: collapsed ? items : [])
            }
            sections = Self.groupSections(groups, model: model, grouped: grouped)
            active = []
            emptyProjects = []
        } else {
            groups = []
            sections = []
            active = model.showArchive ? activeRows : SidebarThreadOrder.arrange(activeRows, on: .active)
            emptyProjects = filteredProjects.filter { $0.id == emptyDraftProjectID }
        }
    }

    /// Project group headings, shown only while the grouped sidebar lists every project.
    @MainActor
    static func showsGroupSections(model: WorkspaceModel, grouped: Bool) -> Bool {
        grouped && !model.showArchive && model.sidebarProjectFilter.selection.isEmpty && !model.projectGroups.isEmpty
    }

    @MainActor
    private static func groupSections(_ folders: [SidebarProjectGroup], model: WorkspaceModel,
                                      grouped: Bool) -> [SidebarGroupSection] {
        guard showsGroupSections(model: model, grouped: grouped) else { return [] }
        let groups = model.projectGroups
        return SidebarGroupSections.arrange(folders, groups: groups, project: \.project).map { section in
            switch section.kind {
            case .group(let id):
                let group = groups.first { $0.id == id }
                return SidebarGroupSection(kind: section.kind, title: group?.name ?? "", folders: section.folders,
                                           collapsed: group?.sidebarCollapsed == true)
            case .ungrouped:
                return SidebarGroupSection(kind: section.kind, title: String(localized: "No group"),
                                           folders: section.folders,
                                           collapsed: model.workspace.ungroupedProjectsCollapsed == true)
            }
        }
    }

    /// The folders' rows in the order the sidebar shows them, each thread once.
    var folderRows: [SidebarThread] {
        guard !sections.isEmpty else { return groups.flatMap(\.rows) }
        var seen = Set<UUID>()
        return sections.filter { !$0.collapsed }.flatMap { $0.folders.flatMap(\.rows) }
            .filter { seen.insert($0.id).inserted }
    }
}

struct SidebarProjectGroup: Identifiable {
    let project: Project
    let rows: [SidebarThread]
    /// The threads a closed folder hides; its header counts them and shows their most urgent state.
    var hidden: [SidebarThread] = []
    var id: UUID { project.id }
}

/// A project group's heading and its folders, or the projects in no group.
struct SidebarGroupSection: Identifiable {
    let kind: SidebarGroupSections.Kind
    let title: String
    let folders: [SidebarProjectGroup]
    let collapsed: Bool
    var id: SidebarGroupSections.Kind { kind }
    var threads: [SidebarThread] { folders.flatMap { $0.rows + $0.hidden } }
}
