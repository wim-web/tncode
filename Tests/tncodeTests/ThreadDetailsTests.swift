import AppKit
import SwiftUI
import XCTest
@testable import tncode

/// Thread details state and sizing, without windows.
@MainActor
final class ThreadDetailsTests: XCTestCase {
    func testInlineCardStartsOpenAndOnlyClosedThreadsAreStored() {
        let first = UUID(), second = UUID()
        var visibility = ThreadDetailsVisibility()
        XCTAssertTrue(visibility.isOpen(first, .inline))
        XCTAssertFalse(visibility.isOpen(first, .popover))

        visibility.toggle(first, .inline)
        visibility.toggle(second, .popover)
        XCTAssertFalse(visibility.isOpen(first, .inline))
        XCTAssertTrue(visibility.isOpen(second, .inline))
        XCTAssertTrue(visibility.isOpen(second, .popover))
        XCTAssertEqual(visibility.stored, first.uuidString)

        let restored = ThreadDetailsVisibility(stored: visibility.stored)
        XCTAssertFalse(restored.isOpen(first, .inline))
        XCTAssertFalse(restored.isOpen(second, .popover), "A popover never reopens after a launch.")

        visibility.retain([second])
        XCTAssertEqual(visibility.stored, "")
        XCTAssertTrue(visibility.isOpen(second, .popover))
    }

    func testItemsStoreOnlyHiddenOnesAndReset() {
        var items = ThreadDetailsItems(stored: "")
        XCTAssertTrue(items.isDefault)
        XCTAssertEqual(items.shownCount, ThreadDetailsItem.allCases.count)
        items.set(.openIn, visible: false)
        items.set(.lineage, visible: false)
        XCTAssertEqual(items.stored, "openIn,lineage")
        XCTAssertFalse(ThreadDetailsItems(stored: items.stored).shows(.openIn))
        XCTAssertEqual(ThreadDetailsItems(stored: "openIn,unknown").hidden, [.openIn])

        var stored = items.stored
        let binding = Binding(get: { stored }, set: { stored = $0 })
        let menu = ThreadDetailsItems.menuItems(binding)
        XCTAssertEqual(menu.first?.title, "Show in thread details")
        XCTAssertEqual(menu.filter { if case .checkbox = $0.mark { true } else { false } }.count,
                       ThreadDetailsItem.allCases.count)
        menu.first { $0.identifier == "thread-details-item-openIn" }?.action()
        XCTAssertEqual(stored, "lineage")
        menu.first { $0.identifier == "thread-details-items-reset" }?.action()
        XCTAssertEqual(stored, "")
    }

    func testMachineKindFollowsTheProductName() {
        XCTAssertEqual(ThisMac.kind(fromProductName: "MacBook Pro (14-inch, 2021)"), .laptop)
        XCTAssertEqual(ThisMac.kind(fromProductName: "Mac mini (2023)"), .macMini)
        XCTAssertEqual(ThisMac.kind(fromProductName: "Mac Studio (2022)"), .macStudio)
        XCTAssertEqual(ThisMac.kind(fromProductName: "iMac (24-inch, M1, 2021)"), .desktop)
        XCTAssertEqual(ThisMac.kind(fromProductName: "MacBookAir10,1"), .laptop)
        XCTAssertNil(ThisMac.kind(fromProductName: "Mac14,2"))
    }

    func testPreferredEditorFallsBackToTheFirstInstalledOne() throws {
        let installed = ExternalEditor.installed
        XCTAssertEqual(installed.last?.editor, .fileManager, "Finder is always there and comes last.")
        XCTAssertEqual(ExternalEditor.preferred("no-such-editor")?.editor, installed.first?.editor)
        XCTAssertEqual(ExternalEditor.preferred("file-manager")?.editor, .fileManager)
    }

    func testCardHugsItsRowsAndScrollsPastTheMaximum() {
        func height(rows: Int, maximum: CGFloat) -> CGFloat {
            let card = DetailsCardHeight(maxHeight: maximum) {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(0..<rows, id: \.self) { _ in Color.clear.frame(height: 32) }
                    }
                }
            }
            .frame(width: 280)
            return NSHostingView(rootView: card).fittingSize.height
        }
        XCTAssertEqual(height(rows: 3, maximum: 500), 96, accuracy: 0.5)
        XCTAssertEqual(height(rows: 30, maximum: 500), 500, accuracy: 0.5)
    }

    func testPopoverLeavesRoomUnderTheHeader() {
        let layout = WorkspaceLayout(viewportWidth: 900, workspaceSize: CGSize(width: 640, height: 720),
                                     preferredRightPanelWidth: nil, rightPanelDrag: 0, showingDetails: true)
        XCTAssertFalse(layout.detailsFitInline)
        XCTAssertEqual(layout.detailsPopoverHeight, 720 - 104)
    }
}
