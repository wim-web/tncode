import SwiftUI
import XCTest
@testable import tncode

/// Where T3 popups land, which row the keys choose and which days a calendar month shows.
final class T3PopupTests: XCTestCase {
    private let window = CGSize(width: 800, height: 600)
    private let popup = CGSize(width: 200, height: 120)

    private func frame(_ placement: T3PopupPlacement, anchor: CGRect, popup: CGSize? = nil) -> CGRect {
        let ideal = popup ?? self.popup
        return placement.frame(anchor: anchor, in: window) { proposal in
            CGSize(width: min(ideal.width, proposal.width ?? ideal.width),
                   height: min(ideal.height, proposal.height ?? ideal.height))
        }
    }

    func testPopupOpensBelowTheTriggerAtTheChosenEdge() {
        let anchor = CGRect(x: 300, y: 100, width: 160, height: 28)
        XCTAssertEqual(frame(T3PopupPlacement(align: .end), anchor: anchor), CGRect(x: 260, y: 132, width: 200, height: 120))
        XCTAssertEqual(frame(T3PopupPlacement(align: .start), anchor: anchor), CGRect(x: 300, y: 132, width: 200, height: 120))
        XCTAssertEqual(frame(T3PopupPlacement(align: .center), anchor: anchor), CGRect(x: 280, y: 132, width: 200, height: 120))
        let low = CGRect(x: 300, y: 400, width: 160, height: 28)
        XCTAssertEqual(frame(T3PopupPlacement(side: .top, align: .end), anchor: low), CGRect(x: 260, y: 276, width: 200, height: 120))
        XCTAssertEqual(frame(T3PopupPlacement(side: .top, align: .end), anchor: anchor).minY, 132,
                       "Too close to the top to fit above, it opens below.")
    }

    func testPopupFlipsAboveWhenTheWindowEndsBelowTheTrigger() {
        let anchor = CGRect(x: 300, y: 540, width: 160, height: 28)
        XCTAssertEqual(frame(T3PopupPlacement(align: .start), anchor: anchor), CGRect(x: 300, y: 416, width: 200, height: 120))
    }

    func testPopupStaysInsideTheWindowAndShrinksToTheRoomLeft() {
        let nearEdge = CGRect(x: 700, y: 100, width: 80, height: 28)
        XCTAssertEqual(frame(T3PopupPlacement(align: .start), anchor: nearEdge).maxX, 795)
        XCTAssertEqual(frame(T3PopupPlacement(align: .end), anchor: CGRect(x: 0, y: 100, width: 80, height: 28)).minX, 5)
        let tall = frame(T3PopupPlacement(align: .start), anchor: CGRect(x: 300, y: 280, width: 160, height: 28),
                         popup: CGSize(width: 200, height: 900))
        XCTAssertEqual(tall, CGRect(x: 300, y: 312, width: 200, height: 283), "It keeps the side with more room.")
    }

    func testPopupThatCannotShrinkSlidesOverTheTriggerInsteadOfLeavingTheWindow() {
        let rigid = CGSize(width: 552, height: 392)
        let anchor = CGRect(x: 500, y: 380, width: 160, height: 28)
        let frame = T3PopupPlacement(align: .start).frame(anchor: anchor, in: window) { _ in rigid }
        XCTAssertEqual(frame, CGRect(x: 243, y: 5, width: 552, height: 392))
    }

    func testPopupBesideTheTrigger() {
        let anchor = CGRect(x: 300, y: 100, width: 160, height: 28)
        let placement = T3PopupPlacement(side: .trailing, align: .start, sideOffset: 0, alignOffset: -5)
        XCTAssertEqual(frame(placement, anchor: anchor), CGRect(x: 460, y: 95, width: 200, height: 120))
        XCTAssertEqual(frame(placement, anchor: CGRect(x: 600, y: 100, width: 160, height: 28)).maxX, 600,
                       "Without room after the trigger it opens before it.")
    }

    func testSelectPutsTheChosenRowOverTheTrigger() {
        var placement = T3PopupPlacement(align: .start, matchesAnchorWidth: true)
        placement.alignedItem = 2
        let anchor = CGRect(x: 300, y: 300, width: 128, height: 28)
        // Row 2 starts 4 + 2 × 28 below the popup's top and is as tall as the trigger.
        XCTAssertEqual(frame(placement, anchor: anchor), CGRect(x: 297, y: 240, width: 200, height: 120))
        let nearTop = CGRect(x: 300, y: 20, width: 128, height: 28)
        XCTAssertEqual(frame(placement, anchor: nearTop).minY, 52, "Too close to the top, it opens below instead.")
    }

    func testArrowKeysSkipSeparatorsLabelsAndDisabledRowsAndWrap() {
        let items: [T3MenuItem] = [.label("Effort"), .item("Low") {}, .separator, .item("Medium", disabled: true) {},
                                   .item("High") {}]
        XCTAssertEqual(T3MenuNavigation.next(after: nil, in: items, by: 1), 1)
        XCTAssertEqual(T3MenuNavigation.next(after: 1, in: items, by: 1), 4)
        XCTAssertEqual(T3MenuNavigation.next(after: 4, in: items, by: 1), 1)
        XCTAssertEqual(T3MenuNavigation.next(after: nil, in: items, by: -1), 4)
        XCTAssertEqual(T3MenuNavigation.next(after: 1, in: items, by: -1), 4)
        XCTAssertNil(T3MenuNavigation.next(after: nil, in: [.separator, .label("Empty")], by: 1))
    }

    func testTypingMovesToTheRowThatStartsWithIt() {
        let items: [T3MenuItem] = [.item("Later today", verbatim: true) {}, .item("Tomorrow", verbatim: true) {},
                                   .item("This weekend", verbatim: true) {}, .item("Locked", verbatim: true, disabled: true) {}]
        XCTAssertEqual(T3MenuNavigation.match("t", in: items, from: nil), 1)
        XCTAssertEqual(T3MenuNavigation.match("t", in: items, from: 1), 2)
        XCTAssertEqual(T3MenuNavigation.match("tt", in: items, from: 1), 2, "A repeated letter steps on.")
        XCTAssertEqual(T3MenuNavigation.match("th", in: items, from: 1), 2)
        XCTAssertEqual(T3MenuNavigation.match("l", in: items, from: 0), 0, "A disabled row is never chosen.")
        XCTAssertNil(T3MenuNavigation.match("x", in: items, from: nil))
    }

    func testCalendarMonthShowsWholeWeeksWithNeighbouringDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        calendar.firstWeekday = 1
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 30)))
        let weeks = T3CalendarMonth.weeks(of: day, in: calendar)
        // November 2026 starts on a Sunday and ends on a Monday.
        XCTAssertEqual(weeks.count, 5)
        XCTAssertTrue(weeks.allSatisfy { $0.count == 7 })
        XCTAssertEqual(calendar.dateComponents([.month, .day], from: weeks[0][0]), DateComponents(month: 11, day: 1))
        XCTAssertEqual(calendar.dateComponents([.month, .day], from: weeks[4][6]), DateComponents(month: 12, day: 5))
        calendar.firstWeekday = 2
        let mondayFirst = T3CalendarMonth.weeks(of: day, in: calendar)
        XCTAssertEqual(mondayFirst.count, 6)
        XCTAssertEqual(calendar.dateComponents([.month, .day], from: mondayFirst[0][0]), DateComponents(month: 10, day: 26))
    }
}
