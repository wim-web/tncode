import XCTest
@testable import tncode

/// The sidebar row's status follows T3 Code's Sidebar.logic.ts and the `topStatus` of SidebarThreadRow.tsx.
final class SidebarRowStateTests: XCTestCase {
    private func state(turn: WorkspaceModel.BackgroundTurnStatus? = nil,
                       result: UnseenTurnEnd? = nil,
                       launch: WorktreeLaunch? = nil, woke: Bool = false, waiting: Bool = false) -> SidebarRowState {
        SidebarRowState(turn: turn, result: result, worktreeLaunch: launch, woke: woke, waiting: waiting)
    }

    /// T3 Code's Waiting: no turn runs, but the agent's subagents still work. A turn and anything that needs the user
    /// come first; Waiting comes before an unopened result, and recedes as Working does.
    func testAThreadWaitingOnBackgroundWorkShowsWaitingAfterAnythingRunningOrAsking() {
        XCTAssertEqual(state(waiting: true).badge, .waiting)
        XCTAssertEqual(state(turn: .working, waiting: true).badge, .working)
        XCTAssertEqual(state(turn: .awaitingInput, waiting: true).badge, .input)
        XCTAssertEqual(state(result: .failed, waiting: true).badge, .waiting)
        XCTAssertEqual(state(result: .done, waiting: true).badge, .waiting)
        XCTAssertFalse(state(waiting: true).isWorking)
        XCTAssertTrue(state(waiting: true).recedes(isActive: false))
        XCTAssertFalse(state(waiting: true).recedes(isActive: true))
        XCTAssertEqual(SidebarRowState.Badge.waiting.label, "Waiting")
    }

    func testBadgesFollowT3CodesPriority() {
        XCTAssertNil(state().badge)
        XCTAssertEqual(state(turn: .working).badge, .working)
        XCTAssertEqual(state(turn: .pendingApproval).badge, .approval)
        XCTAssertEqual(state(turn: .awaitingInput).badge, .input)
        XCTAssertEqual(state(result: .done).badge, .done)
        XCTAssertEqual(state(result: .failed).badge, .failed)
        XCTAssertEqual(state(woke: true).badge, .woke)
        // Woke outranks Done; Failed outranks both; a running turn outranks an unopened result.
        XCTAssertEqual(state(result: .done, woke: true).badge, .woke)
        XCTAssertEqual(state(result: .failed, woke: true).badge, .failed)
        XCTAssertEqual(state(turn: .working, result: .done).badge, .working)
        XCTAssertEqual(state(turn: .awaitingInput, result: .failed).badge, .input)
    }

    func testAWorktreeBeingCreatedIsSettingUpUntilItFails() {
        var launch = WorktreeLaunch(prompt: "Start")
        XCTAssertEqual(state(launch: launch).badge, .preparing)
        XCTAssertEqual(state(turn: .pendingApproval, launch: launch).badge, .approval)
        launch.failure = "The checkout failed."
        XCTAssertEqual(state(launch: launch).badge, .failed)
    }

    func testQuietRowsRecedeAndRowsThatNeedTheUserDoNot() {
        XCTAssertTrue(state().recedes(isActive: false))
        XCTAssertFalse(state().recedes(isActive: true))
        XCTAssertTrue(state(turn: .working).recedes(isActive: false))
        XCTAssertTrue(state(turn: .pendingApproval).recedes(isActive: false))
        XCTAssertFalse(state(turn: .awaitingInput).recedes(isActive: false))
        XCTAssertFalse(state(result: .done).recedes(isActive: false))
        XCTAssertFalse(state(result: .failed).recedes(isActive: false))
        XCTAssertFalse(state(woke: true).recedes(isActive: false))
    }

    func testWorkingTimeUsesSecondsThenMinutesThenHours() {
        XCTAssertEqual(SidebarRowState.workingDuration(-3), "0s")
        XCTAssertEqual(SidebarRowState.workingDuration(59.9), "59s")
        XCTAssertEqual(SidebarRowState.workingDuration(60), "1m")
        XCTAssertEqual(SidebarRowState.workingDuration(3599), "59m")
        XCTAssertEqual(SidebarRowState.workingDuration(3600 + 5 * 60 + 9), "1h 5m")
        XCTAssertEqual(SidebarRowState.workingDuration(.infinity), "0s")
    }

    func testOnlySentThreadsWithTypedContentHaveAnUnsentMessage() {
        var thread = Conversation(id: UUID(), title: "Thread")
        XCTAssertFalse(thread.hasUnsentMessage)
        thread.composerText = "  \n"
        XCTAssertFalse(thread.hasUnsentMessage)
        thread.composerText = "Follow up"
        XCTAssertTrue(thread.hasUnsentMessage)
        thread.composerSubmission = .init(previousUserMessageID: nil, id: UUID())
        XCTAssertFalse(thread.hasUnsentMessage)
        thread.composerSubmission = nil
        thread.isDraft = true
        XCTAssertFalse(thread.hasUnsentMessage)
    }
}
