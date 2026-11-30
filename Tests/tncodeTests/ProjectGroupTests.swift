import XCTest
@testable import tncode

/// Named project groups for the sidebar's project filter. tncode adds these; T3 Code has no such thing.
@MainActor
final class ProjectGroupTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func open() -> WorkspaceModel {
        WorkspaceModel(root: root, keychainService: UUID().uuidString, readCredential: { _ in nil })
    }

    private func project(_ title: String, scratch: Bool = false) -> Project {
        Project(id: UUID(), path: root.appendingPathComponent(title).path, title: title,
                kind: scratch ? .scratch : nil)
    }

    private func saved() throws -> Workspace {
        try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: root.appendingPathComponent("workspace.json")))
    }

    func testGroupSwitchesTheSidebarToItsProjectsAndFollowsEdits() throws {
        let alpha = project("Alpha"), beta = project("Beta"), gamma = project("Gamma")
        try WorkspaceStore(root: root).save(Workspace(projects: [alpha, beta, gamma], welcomeCompleted: true))
        let home = try groupsAndScope(alpha: alpha, beta: beta, gamma: gamma)

        let reopened = open()
        defer { reopened.terminate() }
        XCTAssertEqual(reopened.projectGroups.map(\.name), ["New group 2"])
        XCTAssertEqual(reopened.activeProjectGroup?.id, home, "Groups and the shown group survive reopening.")
    }

    /// Edits groups and the scope in one open workspace, which holds the folder until it closes.
    private func groupsAndScope(alpha: Project, beta: Project, gamma: Project) throws -> UUID {
        let model = open()
        defer { model.terminate() }

        model.updateSidebarScope { $0.select([alpha.id, beta.id]) }
        let work = try XCTUnwrap(model.createProjectGroup(with: model.sidebarProjectFilter.selection))
        XCTAssertEqual(model.projectGroups.map(\.name), ["New group"])
        XCTAssertEqual(model.activeProjectGroup?.id, work, "A group made from the picked projects is the one shown.")

        let home = try XCTUnwrap(model.createProjectGroup())
        XCTAssertEqual(model.projectGroups.map(\.name), ["New group", "New group 2"], "New groups get unused names.")
        model.renameProjectGroup(work, to: "  Work ")
        model.renameProjectGroup(home, to: "   ")
        XCTAssertEqual(model.projectGroups.map(\.name), ["Work", "New group 2"], "A blank name keeps the old one.")

        model.showProjectGroup(home)
        XCTAssertEqual(model.sidebarProjectFilter.selection, [alpha.id, beta.id],
                       "A group with no projects leaves the sidebar as it is.")
        model.setProjectGroupMember(home, project: gamma.id, included: true)
        model.setProjectGroupMember(home, project: alpha.id, included: true)
        XCTAssertEqual(model.activeProjectGroup?.id, work, "Editing a group the sidebar doesn't show leaves the scope.")
        model.showProjectGroup(home)
        XCTAssertEqual(model.sidebarProjectFilter.selection, [alpha.id, gamma.id],
                       "A project can belong to several groups.")
        XCTAssertEqual(model.activeProjectGroup?.id, home)

        model.setProjectGroupMember(home, project: beta.id, included: true)
        XCTAssertEqual(model.sidebarProjectFilter.selection, [alpha.id, beta.id, gamma.id],
                       "The shown group's edits reach the sidebar.")
        XCTAssertEqual(model.activeProjectGroup?.id, home)

        model.updateSidebarScope { $0.setSelected(gamma.id, false) }
        XCTAssertEqual(model.activeProjectGroup?.id, work,
                       "Picking projects by hand shows whichever group has exactly those projects.")
        model.updateSidebarScope { $0.setSelected(alpha.id, false) }
        XCTAssertNil(model.activeProjectGroup, "Projects no group has exactly are shown without a group name.")

        model.showProjectGroup(work)
        model.deleteProjectGroup(work)
        XCTAssertEqual(model.projectGroups.map(\.id), [home])
        XCTAssertEqual(model.sidebarProjectFilter.selection, [alpha.id, beta.id],
                       "Deleting the shown group keeps its projects in view.")
        XCTAssertNil(model.activeProjectGroup)

        model.showProjectGroup(home)
        model.removeProject(gamma.id)
        XCTAssertEqual(model.projectGroupMembers(model.projectGroups[0]).map(\.id), [alpha.id, beta.id],
                       "A removed project drops out of the group's projects.")
        XCTAssertEqual(model.projectGroups[0].projectIDs.count, 3, "Its membership stays for when it is relinked.")
        return home
    }

    func testThreadsWithoutAProjectJoinAGroupAsOneEntry() throws {
        let alpha = project("Alpha")
        let first = project("No project", scratch: true), second = project("No project", scratch: true)
        try WorkspaceStore(root: root).save(Workspace(projects: [alpha, first, second], welcomeCompleted: true))
        let model = open()
        defer { model.terminate() }
        let scratchID = model.sidebarGroupID(for: second)

        let id = try XCTUnwrap(model.createProjectGroup(with: [scratchID]))
        let group = try XCTUnwrap(model.projectGroups.first)
        XCTAssertEqual(group.includesScratch, true)
        XCTAssertEqual(group.projectIDs, [], "The scratch folder's id is not stored, since it changes.")
        model.showProjectGroup(id)
        XCTAssertEqual(model.sidebarProjectFilter.selection, [scratchID])
        XCTAssertEqual(Set(try saved().projects.filter { $0.inSidebarScope == true }.map(\.id)), [first.id, second.id],
                       "Every scratch thread's folder is in scope.")

        model.setProjectGroupMember(id, project: alpha.id, included: true)
        model.setProjectGroupMember(id, project: scratchID, included: false)
        XCTAssertEqual(model.sidebarProjectFilter.selection, [alpha.id])
        XCTAssertEqual(Set(try saved().projects.filter { $0.inSidebarScope == true }.map(\.id)), [alpha.id])

        model.setProjectGroupMember(id, project: alpha.id, included: false)
        XCTAssertTrue(model.sidebarProjectFilter.selection.isEmpty,
                      "Taking the shown group's last project out shows every project.")
    }

    func testHeadingsAndTheirClosedState() throws {
        let alpha = project("Alpha"), beta = project("Beta"), gamma = project("Gamma"), delta = project("Delta")
        let work = ProjectGroup(id: UUID(), name: "Work", projectIDs: [alpha.id, beta.id])
        let home = ProjectGroup(id: UUID(), name: "Home", projectIDs: [beta.id, gamma.id])
        let empty = ProjectGroup(id: UUID(), name: "Empty")
        let folders = [alpha, beta, gamma, delta]

        let sections = SidebarGroupSections.arrange(folders, groups: [work, empty, home], project: { $0 })
        XCTAssertEqual(sections.map(\.kind), [.group(work.id), .group(home.id), .ungrouped],
                       "Groups keep their order, groups with nothing to show are left out, and the rest come last.")
        XCTAssertEqual(sections.map { $0.folders.map(\.title) }, [["Alpha", "Beta"], ["Beta", "Gamma"], ["Delta"]],
                       "A project in two groups has a folder under each.")
        XCTAssertEqual(SidebarGroupSections.arrange([alpha, beta], groups: [work], project: { $0 }).map(\.kind),
                       [.group(work.id)], "No heading for projects in no group when there are none.")
        XCTAssertTrue(SidebarGroupSections.arrange(folders, groups: [], project: { $0 }).isEmpty,
                      "Without groups the sidebar keeps its plain folders.")

        try WorkspaceStore(root: root).save(Workspace(projects: folders, welcomeCompleted: true, projectGroups: [work]))
        let model = open()
        defer { model.terminate() }
        model.setProjectGroupCollapsed(work.id, collapsed: true)
        model.setProjectGroupCollapsed(nil, collapsed: true)
        XCTAssertEqual(try saved().projectGroups?.first?.sidebarCollapsed, true)
        XCTAssertEqual(try saved().ungroupedProjectsCollapsed, true)
        model.setProjectGroupCollapsed(work.id, collapsed: false)
        model.setProjectGroupCollapsed(nil, collapsed: false)
        XCTAssertNil(try saved().projectGroups?.first?.sidebarCollapsed)
        XCTAssertNil(try saved().ungroupedProjectsCollapsed)
    }
}
