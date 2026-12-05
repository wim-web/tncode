import XCTest
@testable import tncode

@MainActor
final class ToastTests: XCTestCase {
    private final class Clock {
        var now = Date(timeIntervalSinceReferenceDate: 0)
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    private func center(_ clock: Clock) -> ToastCenter {
        ToastCenter(now: { clock.now }, schedulesWakeups: false)
    }

    func testNewestToastComesFirstAndClosesAfterFiveSeconds() {
        let clock = Clock()
        let toasts = center(clock)
        let first = toasts.add(.info, title: "First")
        clock.advance(1)
        let second = toasts.add(.error, title: "Second", description: "Detail")
        XCTAssertEqual(toasts.toasts.map(\.id), [second, first])

        clock.advance(3.9)
        toasts.expire()
        XCTAssertEqual(toasts.toasts.map(\.id), [second, first])
        clock.advance(0.1)
        toasts.expire()
        XCTAssertEqual(toasts.toasts.map(\.id), [second], "Base UI's default timeout is five seconds.")
        clock.advance(1)
        toasts.expire()
        XCTAssertTrue(toasts.toasts.isEmpty)
    }

    func testStickyAndLoadingToastsStayUntilClosed() {
        let clock = Clock()
        let toasts = center(clock)
        let sticky = toasts.add(.error, title: "Action failed", timeout: 0)
        let loading = toasts.add(.loading, title: "Loading")
        let custom = toasts.add(.success, title: "Copied", timeout: 1.5)
        clock.advance(1.5)
        toasts.expire()
        XCTAssertEqual(toasts.toasts.map(\.id), [loading, sticky])
        clock.advance(3600)
        toasts.expire()
        XCTAssertEqual(toasts.toasts.map(\.id), [loading, sticky])
        XCTAssertFalse(toasts.toasts.contains { $0.id == custom })

        toasts.close(sticky)
        XCTAssertEqual(toasts.toasts.map(\.id), [loading])
    }

    func testHoverAndABackgroundWindowPauseTheCountdown() {
        let clock = Clock()
        let toasts = center(clock)
        let id = toasts.add(.info, title: "Paused")
        clock.advance(3)
        toasts.setHovering(true)
        clock.advance(60)
        toasts.expire()
        XCTAssertEqual(toasts.toasts.map(\.id), [id], "Nothing counts down while the pointer is over the toasts.")
        toasts.setHovering(false)
        clock.advance(1.9)
        toasts.expire()
        XCTAssertEqual(toasts.toasts.map(\.id), [id], "The countdown resumes with the time that was left.")

        toasts.setWindowActive(false)
        clock.advance(60)
        toasts.expire()
        XCTAssertEqual(toasts.toasts.map(\.id), [id])
        let added = toasts.add(.success, title: "Added while away")
        clock.advance(60)
        toasts.expire()
        XCTAssertEqual(toasts.toasts.map(\.id), [added, id], "A toast that arrives in the background waits too.")
        toasts.setWindowActive(true)
        clock.advance(0.1)
        toasts.expire()
        XCTAssertEqual(toasts.toasts.map(\.id), [added])
        clock.advance(4.9)
        toasts.expire()
        XCTAssertTrue(toasts.toasts.isEmpty)
    }

    func testAddingWithAnOpenIdUpdatesItInPlace() {
        let clock = Clock()
        let toasts = center(clock)
        let loading = toasts.add(.loading, title: "Preparing…")
        let other = toasts.add(.info, title: "Other")
        clock.advance(4)
        XCTAssertEqual(toasts.add(.success, title: "Ready", description: "Done", id: loading), loading)
        XCTAssertEqual(toasts.toasts.map(\.id), [other, loading], "An update keeps the toast's place.")
        XCTAssertEqual(toasts.toasts.last?.title, "Ready")
        XCTAssertEqual(toasts.toasts.last?.kind, .success)
        XCTAssertEqual(toasts.toasts.last?.updateKey, 1)
        clock.advance(1)
        toasts.expire()
        XCTAssertEqual(toasts.toasts.map(\.id), [loading], "A loading toast that settles starts its countdown then.")
        clock.advance(4)
        toasts.expire()
        XCTAssertTrue(toasts.toasts.isEmpty)
    }

    func testUpdateChangesAnOpenToastAndIgnoresAClosedOne() {
        let clock = Clock()
        let toasts = center(clock)
        let id = toasts.add(.loading, title: "Merging stack...")
        toasts.update(id) { toast in
            toast.kind = .error
            toast.title = "Could not merge the stack"
            toast.timeout = 0
        }
        clock.advance(60)
        toasts.expire()
        XCTAssertEqual(toasts.toasts.first?.title, "Could not merge the stack")
        toasts.close(id)
        toasts.update(id) { $0.title = "Gone" }
        XCTAssertTrue(toasts.toasts.isEmpty)
    }

    func testThreadToastsShowOnlyInTheirThread() {
        let toasts = center(Clock())
        let thread = UUID()
        let scoped = toasts.add(.error, title: "Action failed", timeout: 0, threadID: thread)
        let global = toasts.add(.info, title: "Everywhere")
        XCTAssertEqual(toasts.visible(in: thread).map(\.id), [global, scoped])
        XCTAssertEqual(toasts.visible(in: UUID()).map(\.id), [global])
        XCTAssertEqual(toasts.visible(in: nil).map(\.id), [global])
    }

    func testErrorToastDescribesTheErrorAndOffersToCopyIt() {
        let toasts = center(Clock())
        toasts.error("Could not stop server", WorkspaceError("Operation not permitted"))
        toasts.error("Pull failed", WorkspaceError(""))
        toasts.add(.error, title: "Message not sent", description: "Your new draft was kept.", hideCopyButton: true)
        toasts.add(.info, title: "Info", description: "Not an error")
        XCTAssertEqual(toasts.toasts.map(\.copyableError),
                       [nil, nil, String(localized: "An error occurred."), "Operation not permitted"])
    }

    func testCollapsedStackPeeksTheCardsBehindAndHidesThoseAfterTheLimit() {
        let layout = ToastStackLayout(heights: [60, 80, 40, 50], expanded: false)
        XCTAssertEqual(layout.placements.map(\.offsetY), [0, 12 + 6, 24 + 12, 36 + 18].map { CGFloat($0) })
        XCTAssertEqual(layout.placements.map(\.scale), [1, 0.9, 0.8, 0.7].map { CGFloat($0) })
        XCTAssertEqual(layout.placements.map(\.height), [nil, 60, 60, 60])
        XCTAssertEqual(layout.placements.map(\.showsContent), [true, false, false, false])
        XCTAssertEqual(layout.placements.map(\.hidden), [false, false, false, true])
        XCTAssertEqual(layout.height, 60 + 24, "Each card behind peeks 12pt below the front card.")
        for (index, placement) in layout.placements.enumerated().dropFirst() {
            XCTAssertEqual(placement.offsetY + placement.scale * 60, 60 + CGFloat(index) * 12, accuracy: 0.001)
        }
    }

    func testExpandedStackShowsEveryCardTwelvePointsApart() {
        let layout = ToastStackLayout(heights: [60, 80, 40, 50], expanded: true)
        XCTAssertEqual(layout.placements.map(\.offsetY), [0, 72, 164, 216])
        XCTAssertEqual(layout.placements.map(\.scale), [1, 1, 1, 1])
        XCTAssertEqual(layout.placements.map(\.height), [nil, nil, nil, nil])
        XCTAssertEqual(layout.placements.map(\.showsContent), [true, true, true, true])
        XCTAssertEqual(layout.height, 60 + 80 + 40 + 24)
        XCTAssertEqual(ToastStackLayout(heights: [], expanded: true).height, 0)
        XCTAssertEqual(ToastStackLayout(heights: [44], expanded: false).height, 44)
    }
}
