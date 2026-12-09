import AppKit
import SwiftUI
import XCTest
@testable import tncode

@MainActor
final class T3TypographyTests: XCTestCase {
    func testDefaultsAndRangesMatchT3Code() {
        let typography = T3Typography()
        XCTAssertEqual(typography.interfaceSize, 16)
        XCTAssertEqual(typography.promptSize, 14)
        XCTAssertEqual(typography.codeSize, 13)
        XCTAssertEqual(typography.terminalSize, 12)
        XCTAssertEqual(T3Typography.interfaceSizes, 12...20)
        XCTAssertEqual(T3Typography.promptSizes, 12...20)
        XCTAssertEqual(T3Typography.codeSizes, 10...18)
        XCTAssertEqual(T3Typography.terminalSizes, 8...20)
        XCTAssertEqual(typography.scale, 1)
        XCTAssertFalse(typography.separate)
        for role in T3Typography.Role.allCases {
            XCTAssertTrue(typography.isDefault(role), "\(role) starts at its default.")
            XCTAssertTrue(role.sizes.contains(role.defaultSize))
        }
    }

    func testInterfaceSizeScalesInterfaceTextButNotCodeOrTerminal() {
        var typography = T3Typography(interfaceSize: 20, codeSize: 15, terminalSize: 9)
        XCTAssertEqual(typography.interfaceNSFont(size: 14).pointSize, 17.5)
        XCTAssertEqual(typography.monospacedNSFont(size: 12).pointSize, 15)
        XCTAssertEqual(typography.codeNSFont.pointSize, 15)
        // Without separate fonts the prompt is the interface's text-sm and the terminal follows the code font.
        XCTAssertEqual(typography.promptNSFont.pointSize, 17.5)
        XCTAssertEqual(typography.terminalNSFont.pointSize, 15)

        typography.separate = true
        typography.promptSize = 18
        XCTAssertEqual(typography.promptNSFont.pointSize, 18)
        XCTAssertEqual(typography.terminalNSFont.pointSize, 9)
    }

    func testFamiliesResolveToInstalledFacesAndFallBackToTheSystem() throws {
        var typography = T3Typography(sans: "Helvetica", composer: "Courier New", code: "Menlo", terminal: "Courier New")
        XCTAssertEqual(typography.interfaceNSFont(size: 14).familyName, "Helvetica")
        XCTAssertEqual(typography.monospacedNSFont(size: 12).familyName, "Menlo")
        XCTAssertEqual(typography.codeNSFont.familyName, "Menlo")
        XCTAssertEqual(typography.terminalNSFont.familyName, "Menlo", "The terminal follows the code font.")
        XCTAssertEqual(typography.promptNSFont.familyName, "Helvetica", "The prompt follows the interface font.")

        typography.separate = true
        XCTAssertEqual(typography.terminalNSFont.familyName, "Courier New")
        XCTAssertEqual(typography.promptNSFont.familyName, "Courier New")

        let system = NSFont.systemFont(ofSize: 14)
        XCTAssertEqual(T3Typography(sans: "No Such Family 7f3a").interfaceNSFont(size: 14).fontName, system.fontName)
        XCTAssertNil(T3Typography.nsFont(family: "", size: 12))
        XCTAssertEqual(T3Typography.nsFont(family: "No Such Family 7f3a, \"Menlo\"", size: 12)?.familyName, "Menlo")

        let bold = try XCTUnwrap(T3Typography.nsFont(family: "Helvetica", size: 12, weight: .bold))
        XCTAssertTrue(bold.fontDescriptor.symbolicTraits.contains(.bold))
    }

    func testMonospaceDetection() {
        XCTAssertTrue(T3Typography.isMonospaced("Menlo"))
        XCTAssertTrue(T3Typography.isMonospaced("Courier New"))
        XCTAssertFalse(T3Typography.isMonospaced("Helvetica"))
        XCTAssertTrue(T3Typography.isMonospaced(""), "The default is the system monospaced font.")
        XCTAssertFalse(T3Typography.installedFamilies.contains { $0.hasPrefix(".") })
        XCTAssertEqual(T3Typography.installedFamilies,
                       T3Typography.installedFamilies.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
    }

    func testRoleResetPutsBackFamilyAndSize() {
        for role in T3Typography.Role.allCases {
            var typography = T3Typography()
            typography[keyPath: role.family] = "Menlo"
            XCTAssertFalse(typography.isDefault(role))
            typography.reset(role)
            XCTAssertTrue(typography.isDefault(role))

            typography[keyPath: role.size] = role.sizes.upperBound
            XCTAssertFalse(typography.isDefault(role))
            typography.reset(role)
            XCTAssertEqual(typography, T3Typography(), "Resetting \(role) touches only its own fields.")
        }
    }

    /// T3 Code's `leading-relaxed` sets the line box from the font size alone, so body lines are 22.75px apart at
    /// the 16px root in any family. TextKit starts from the family's own line height, which differs by family.
    func testBodyLinesKeepT3CodesLineBoxInAnyFamily() {
        XCTAssertEqual(T3Typography().bodyLineSpacing, 5.75, "SF Pro at the default size keeps its spacing.")
        for family in ["", "Helvetica", "Menlo"] {
            for size in [12, 16, 17, 20] {
                let typography = T3Typography(sans: family, interfaceSize: size)
                let font = typography.interfaceNSFont(size: T3Type.body)
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = typography.bodyLineSpacing
                let storage = NSTextStorage(string: "first line\nsecond line",
                                            attributes: [.font: font, .paragraphStyle: paragraph])
                let layout = NSLayoutManager()
                let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
                layout.addTextContainer(container)
                storage.addLayoutManager(layout)
                layout.ensureLayout(for: container)
                let first = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
                let second = layout.lineFragmentRect(forGlyphAt: layout.numberOfGlyphs - 1, effectiveRange: nil)
                XCTAssertEqual(second.minY - first.minY, 22.75 * typography.scale, accuracy: 0.01,
                               "\(family.isEmpty ? "the system font" : family) at size \(size)")
            }
        }
    }

    func testViewsTakeTheEnvironmentsTypography() {
        func height<Content: View>(_ content: Content, _ typography: T3Typography) -> CGFloat {
            NSHostingView(rootView: content.environment(\.t3Typography, typography)).fittingSize.height
        }
        let small = T3Typography(interfaceSize: 12, codeSize: 10)
        let large = T3Typography(interfaceSize: 20, codeSize: 18)
        XCTAssertLessThan(height(Text(verbatim: "Ag").t3Font(size: 14), small),
                          height(Text(verbatim: "Ag").t3Font(size: 14), large))
        XCTAssertLessThan(height(Text(verbatim: "Ag").t3Font(.callout), small),
                          height(Text(verbatim: "Ag").t3Font(.callout), large))
        XCTAssertLessThan(height(Text(verbatim: "Ag").t3CodeFont(), small),
                          height(Text(verbatim: "Ag").t3CodeFont(), large))
        XCTAssertLessThan(height(Text(verbatim: "Ag").t3BodyText(), small),
                          height(Text(verbatim: "Ag").t3BodyText(), large))
        // The root's default font reaches text that sets none.
        XCTAssertLessThan(NSHostingView(rootView: Text(verbatim: "Ag").t3Typography(small)).fittingSize.height,
                          NSHostingView(rootView: Text(verbatim: "Ag").t3Typography(large)).fittingSize.height)
    }
}
