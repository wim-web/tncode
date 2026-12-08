import Foundation
import XCTest
@testable import tncode

@MainActor
final class ThreadTitleSettingsTests: XCTestCase {
    func testSettingsPersistAndRestoreDeviceDefaults() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            let legacy = try WorkspaceStore(root: folder)
            try legacy.save(Workspace(model: .chatGPT, welcomeCompleted: true))
        }

        let defaults = ThreadTitleSettings()
        let writer = ModelSettings(provider: .openai, model: "title-model", thinkingLevel: .low)
        let configured = ThreadTitleSettings(enabled: true, interval: 2, model: writer)
        do {
            let model = makeModel(in: folder)
            defer { model.terminate() }
            XCTAssertNil(model.startupFailure)
            XCTAssertEqual(model.threadTitleSettings, defaults)
            XCTAssertFalse(defaults.enabled)
            XCTAssertEqual(defaults.interval, 0)
            XCTAssertNil(defaults.model)

            try model.saveThreadTitleSettings(configured)
            XCTAssertEqual(model.threadTitleSettings, configured)
            XCTAssertTrue(model.defaultModelUses(.openai))
            XCTAssertThrowsError(try model.removePiProvider(.openai))
            XCTAssertThrowsError(try model.saveThreadTitleSettings(.init(enabled: true, interval: -1)))
            XCTAssertThrowsError(try model.saveThreadTitleSettings(.init(model: .init(provider: .copilot))))
            XCTAssertEqual(model.threadTitleSettings, configured)
        }
        do {
            let model = makeModel(in: folder)
            defer { model.terminate() }
            XCTAssertEqual(model.threadTitleSettings, configured)
            try model.restoreDeviceWorkspaceDefaults()
            XCTAssertEqual(model.threadTitleSettings, defaults)
            XCTAssertFalse(model.defaultModelUses(.openai))
        }
        let reloaded = makeModel(in: folder)
        defer { reloaded.terminate() }
        XCTAssertEqual(reloaded.threadTitleSettings, defaults)
    }

    func testSearchOpensThreadTitleSettingsInAllProjects() {
        let projectID = UUID()
        let availability = SettingsSearchAvailability(hasProjectScope: true, usesCustomSearch: false)
        let queries: [(String, SettingsAnchor)] = [
            ("automatic thread titles", .automaticThreadTitles),
            ("thread title update interval", .threadTitleInterval),
            ("thread title model", .threadTitleModel),
        ]
        for (query, anchor) in queries {
            var search = SettingsSearch()
            search.query = query
            let result = search.results(available: availability).first
            XCTAssertEqual(result?.page, .threads)
            XCTAssertEqual(result?.anchor, anchor)
            let request = SettingsRequest(page: .threads, anchor: nil, projectID: projectID)
            request.navigate(to: .threads, anchor: anchor, projectID: nil)
            XCTAssertEqual(request.destination.anchor, anchor)
            XCTAssertNil(request.projectID)
        }
    }

    private func makeModel(in folder: URL) -> WorkspaceModel {
        WorkspaceModel(root: folder, keychainService: "unused-\(folder.lastPathComponent)", piAgentDirectory: folder,
                       credentialExists: { _ in false },
                       makeCatalogHelper: { throw WorkspaceError("No catalog helper in this test.") })
    }
}
