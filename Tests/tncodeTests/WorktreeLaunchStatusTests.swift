import XCTest
@testable import tncode

/// What the transcript shows while a thread's first message waits on its worktree or local thread.
final class WorktreeLaunchStatusTests: XCTestCase {
    private let worktree = ThreadLocation.newWorktree(branch: "feature/launch", base: "main")

    private func status(_ launch: WorktreeLaunch, location: ThreadLocation? = nil, checkedOutBranch: String? = nil,
                        context: WorktreeLaunchStatus.Context = .init(preparing: true)) -> WorktreeLaunchStatus {
        WorktreeLaunchStatus(launch: launch, location: location ?? worktree, projectPath: "/repo",
                             checkedOutBranch: checkedOutBranch, context: context)
    }

    func testEachStepUnderWayShowsProgressWithItsTitle() {
        var launch = WorktreeLaunch(prompt: "Start")
        var shown = status(launch)
        XCTAssertEqual(shown.kind, .progress)
        XCTAssertEqual(shown.title, "Creating worktree…")
        XCTAssertEqual(shown.step, 1)
        XCTAssertEqual(shown.steps, [.createCheckout, .openThread, .sendPrompt])
        XCTAssertFalse(shown.unsent)
        XCTAssertFalse(shown.sent)

        launch.stage = .openThread
        shown = status(launch)
        XCTAssertEqual(shown.title, "Opening thread…")
        XCTAssertEqual(shown.step, 2)

        launch.stage = .sendPrompt
        shown = status(launch)
        XCTAssertEqual(shown.kind, .progress)
        XCTAssertEqual(shown.title, "Waiting for Pi to confirm the first message…")
        XCTAssertEqual(shown.step, 3)
        XCTAssertTrue(shown.sent)
    }

    func testALocalThreadSkipsTheWorktreeStep() {
        var launch = WorktreeLaunch(prompt: "Start")
        launch.stage = .openThread
        let shown = status(launch, location: .project, checkedOutBranch: "main")
        XCTAssertEqual(shown.title, "Opening local thread…")
        XCTAssertEqual(shown.steps, [.openThread, .sendPrompt])
        XCTAssertEqual(shown.step, 1)
        XCTAssertEqual(shown.branch, "main")
        XCTAssertNil(shown.base)
        XCTAssertEqual(shown.path, "/repo")
    }

    func testAFailureNamesItsStepAndLeavesTheMessageUnsent() {
        var launch = WorktreeLaunch(prompt: "Start")
        launch.failure = "fatal: a branch named 'feature/launch' already exists"
        let context = WorktreeLaunchStatus.Context(ready: true, canRetry: true, canWorkLocally: true, canCancel: true)
        var shown = status(launch, context: context)
        XCTAssertEqual(shown.kind, .failed)
        XCTAssertEqual(shown.title, "Couldn’t create the worktree")
        XCTAssertEqual(shown.failure, launch.failure)
        XCTAssertTrue(shown.unsent)
        XCTAssertFalse(shown.sent)
        XCTAssertTrue(shown.canRetry)
        XCTAssertTrue(shown.canWorkLocally)
        XCTAssertTrue(shown.canCancel)
        XCTAssertFalse(shown.canDismiss)

        launch.stage = .openThread
        XCTAssertEqual(status(launch, context: context).title, "Couldn’t open the thread")
        launch.stage = .sendPrompt
        shown = status(launch, context: context)
        XCTAssertEqual(shown.title, "Couldn’t send the first message")
        XCTAssertFalse(shown.sent)
        XCTAssertEqual(shown.step, 3)
    }

    func testAnInterruptionShowsProgressThenPausesOrFails() {
        var launch = WorktreeLaunch(prompt: "Start")
        launch.interruption = .cancel
        var shown = status(launch)
        XCTAssertEqual(shown.kind, .progress)
        XCTAssertEqual(shown.title, "Cancelling setup…")
        XCTAssertTrue(shown.interrupting)

        launch.interruption = .workLocally
        XCTAssertEqual(status(launch).title, "Switching to local workspace…")

        shown = status(launch, context: .init(ready: true))
        XCTAssertEqual(shown.kind, .paused)
        XCTAssertEqual(shown.title, "Setup interruption pending")
        XCTAssertTrue(shown.unsent)

        launch.failure = "The checkout is in use."
        shown = status(launch, context: .init(ready: true))
        XCTAssertEqual(shown.kind, .failed)
        XCTAssertEqual(shown.title, "Could not finish setup interruption")
    }

    func testSetupThatStoppedWithoutAnErrorIsPaused() {
        let shown = status(WorktreeLaunch(prompt: "Start"), context: .init(ready: true, canRetry: true))
        XCTAssertEqual(shown.kind, .paused)
        XCTAssertEqual(shown.title, "Setup paused")
        XCTAssertTrue(shown.unsent)
        XCTAssertTrue(shown.canRetry)
    }

    func testAMessageTheAgentNeverRecordedCanBeDismissed() {
        var launch = WorktreeLaunch(prompt: "Start")
        launch.stage = .sendPrompt
        var shown = status(launch, context: .init(ready: true))
        XCTAssertEqual(shown.kind, .unconfirmed)
        XCTAssertEqual(shown.title, "Pi could not confirm that it recorded this message.")
        XCTAssertTrue(shown.sent)
        XCTAssertFalse(shown.unsent)
        XCTAssertTrue(shown.canDismiss)

        shown = status(launch, context: .init(ready: true, archived: true))
        XCTAssertFalse(shown.canDismiss)
        shown = status(launch, context: .init(ready: true, canRetry: true))
        XCTAssertFalse(shown.canDismiss)
    }

    func testDetailsComeFromTheLocationAndTheCheckout() {
        var launch = WorktreeLaunch(prompt: "Start")
        launch.targetPath = "/worktrees/launch"
        var shown = status(launch)
        XCTAssertEqual(shown.branch, "feature/launch")
        XCTAssertEqual(shown.base, "main")
        XCTAssertEqual(shown.path, "/worktrees/launch")

        launch.checkout = .init(path: "/worktrees/created", branch: "feature/launch", head: "abc123", owner: UUID())
        XCTAssertEqual(status(launch).path, "/worktrees/created")

        shown = status(launch, location: .worktree(path: "/worktrees/existing", base: ""), checkedOutBranch: "topic")
        XCTAssertEqual(shown.branch, "feature/launch")
        XCTAssertNil(shown.base)
        XCTAssertEqual(shown.path, "/worktrees/existing")

        launch.checkout = nil
        shown = status(launch, location: .worktree(path: "/worktrees/existing", base: "develop"),
                       checkedOutBranch: "topic")
        XCTAssertEqual(shown.branch, "topic")
        XCTAssertEqual(shown.base, "develop")
    }

    func testTheStatusKeepsTheLaunchPrompt() {
        let launch = WorktreeLaunch(prompt: "Fix the login bug", originalDraft: "Fix the login bug")
        let shown = status(launch)
        XCTAssertEqual(shown.prompt, "Fix the login bug")
        XCTAssertEqual(shown.launchID, launch.id)
        XCTAssertTrue(shown.attachments.isEmpty)
    }
}
