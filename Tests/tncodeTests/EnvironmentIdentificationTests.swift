import SwiftUI
import XCTest
@testable import tncode

@MainActor
final class EnvironmentIdentificationTests: XCTestCase {
    func testOnlyADevBuildShowsArtworkByDefault() {
        XCTAssertEqual(EnvironmentIdentification.artwork.display(for: .dev), .init(artwork: .dev))
        XCTAssertEqual(EnvironmentIdentification.artwork.display(for: .release), .init())
        XCTAssertEqual(EnvironmentIdentification.pill.display(for: .dev), .init(pill: "Dev"))
        XCTAssertEqual(EnvironmentIdentification.pill.display(for: .release), .init())
        XCTAssertEqual(EnvironmentIdentification.none.display(for: .dev), .init())
        for stage in [AppEdition.Stage.dev, .release] {
            XCTAssertEqual(EnvironmentIdentification.nightlyArtwork.display(for: stage), .init(artwork: .nightly))
            XCTAssertEqual(EnvironmentIdentification.devArtwork.display(for: stage), .init(artwork: .dev))
        }
    }

    func testOptionsMatchT3CodeForEachBuild() {
        XCTAssertEqual(EnvironmentIdentification.options(for: .dev).map(\.0), [.artwork, .nightlyArtwork, .pill, .none])
        XCTAssertEqual(EnvironmentIdentification.options(for: .dev).map(\.1),
                       ["Dev artwork", "Nightly artwork", "Version pill", "None"])
        XCTAssertEqual(EnvironmentIdentification.options(for: .release).map(\.0), [.artwork, .nightlyArtwork, .devArtwork])
        XCTAssertEqual(EnvironmentIdentification.options(for: .release).map(\.1), ["None", "Nightly artwork", "Dev artwork"])
    }

    func testTheChoiceIsSavedAndRestoredToArtwork() throws {
        let suite = "EnvironmentIdentificationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppearanceSettings(defaults: defaults, stage: .dev)
        XCTAssertEqual(settings.environmentIdentification, .artwork)
        XCTAssertEqual(settings.identification, .init(artwork: .dev))
        settings.environmentIdentification = .pill
        let reloaded = AppearanceSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), stage: .dev)
        XCTAssertEqual(reloaded.environmentIdentification, .pill)
        XCTAssertEqual(reloaded.identification, .init(pill: "Dev"))

        reloaded.restoreDefaults()
        XCTAssertEqual(AppearanceSettings(defaults: defaults, stage: .dev).environmentIdentification, .artwork)
        defaults.set("bogus", forKey: EnvironmentIdentification.storageKey)
        XCTAssertEqual(AppearanceSettings(defaults: defaults, stage: .release).environmentIdentification, .artwork)
    }

    func testDevInfoMarksTheStage() {
        XCTAssertEqual(AppEdition(info: ["TNCodeStage": "Dev"]).stage, .dev)
        XCTAssertEqual(AppEdition(info: [:]).stage, .release)
    }

    func testOKLCHMatchesCSSColors() {
        func assertSRGB(_ color: OKLCH, _ expected: (Double, Double, Double), file: StaticString = #filePath,
                        line: UInt = #line) {
            let (r, g, b) = color.linearSRGB
            func encode(_ v: Double) -> Double { v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055 }
            XCTAssertEqual(encode(r), expected.0, accuracy: 0.002, file: file, line: line)
            XCTAssertEqual(encode(g), expected.1, accuracy: 0.002, file: file, line: line)
            XCTAssertEqual(encode(b), expected.2, accuracy: 0.002, file: file, line: line)
        }
        assertSRGB(.white, (1, 1, 1))
        assertSRGB(OKLCH(0.627955, 0.257683, 29.2339), (1, 0, 0))
        assertSRGB(OKLCH(0.452014, 0.313214, 264.052), (0, 0, 1))
        let white = OKLCH.white.displayP3
        XCTAssertEqual(white.r, 1, accuracy: 0.0005)
        XCTAssertEqual(white.g, 1, accuracy: 0.0005)
        XCTAssertEqual(white.b, 1, accuracy: 0.0005)
    }

    func testColorMixTakesTheShorterHueAndIgnoresAnAchromaticHue() {
        let mixed = OKLCH(0.5, 0.1, 350).mixed(0.5, with: OKLCH(0.7, 0.2, 30))
        XCTAssertEqual(mixed.l, 0.6, accuracy: 1e-9)
        XCTAssertEqual(mixed.c, 0.15, accuracy: 1e-9)
        XCTAssertEqual(mixed.h, 10, accuracy: 1e-9)
        let line = OKLCH(0.952158, 0.034194, 336.179).mixed(0.82, with: .white)
        XCTAssertEqual(line.h, 336.179, accuracy: 1e-9)
        XCTAssertEqual(line.l, 0.952158 * 0.82 + 0.18, accuracy: 1e-9)
    }

    func testThemesPaintTheirOwnPigments() {
        let code = StageArtColors(theme: .t3Code, dark: false)
        XCTAssertEqual(code.art.top, OKLCH(0.782169, 0.123386, 240.226))
        XCTAssertEqual(code.gridLine, OKLCH(0.966822, 0.01757, 239.99))
        XCTAssertEqual(StageArtColors(theme: .t3Code, dark: true).art.top, OKLCH(0.581473, 0.149124, 256.9))
        XCTAssertEqual(StageArtColors(theme: .t3Code, dark: true).art.line, code.art.line)

        let chat = StageArtColors(theme: .t3Chat, dark: false)
        XCTAssertEqual(chat.art.top, OKLCH(0.760675, 0.141361, 348.019))
        XCTAssertEqual(chat.gridLine, chat.art.line)
        XCTAssertEqual(chat.night.top, chat.art.top.mixed(0.38, with: OKLCH(0.283792, 0.117327, 297.201)))
        XCTAssertEqual(chat.night.highlight, chat.art.highlight)
        XCTAssertEqual(chat.nightSparkle, chat.night.line)

        let grove = StageArtColors(theme: .grove, dark: true)
        XCTAssertEqual(grove.night.top, OKLCH(0.398632, 0.065534, 158.601))
        XCTAssertEqual(grove.nightGlowSecondary, grove.night.secondary)
        for theme in T3ThemeID.allCases {
            XCTAssertNotEqual(StageArtColors(theme: theme, dark: false), StageArtColors(theme: theme, dark: true), "\(theme)")
        }
    }

    /// Set TNCODE_STAGE_SNAPSHOTS to a folder to write PNGs of the artwork, the sidebar backdrop and the send button
    /// for each built-in theme. It renders offscreen with ImageRenderer; no window is made.
    func testRenderStageArtworkSnapshots() throws {
        guard let output = ProcessInfo.processInfo.environment["TNCODE_STAGE_SNAPSHOTS"] else {
            throw XCTSkip("Set TNCODE_STAGE_SNAPSHOTS to render the stage artwork.")
        }
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for theme in T3ThemeID.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let palette = T3Palette(scheme, T3ThemeChoice(light: theme, dark: theme))
                let sheet = VStack(alignment: .leading, spacing: 12) {
                    ForEach([StageArtwork.dev, .nightly], id: \.self) { artwork in
                        HStack(alignment: .top, spacing: 12) {
                            ZStack(alignment: .topLeading) {
                                palette.sidebar
                                SidebarStageBackdrop(artwork: artwork, fade: palette.sidebar)
                                HStack(alignment: .firstTextBaseline, spacing: 0) {
                                    Text(verbatim: "tn").font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                                    Text(verbatim: "code").font(.system(size: 14, weight: .medium)).tracking(-0.35)
                                        .foregroundStyle(.white.opacity(0.7))
                                }
                                .padding(.leading, 130)
                                .frame(height: 52)
                            }
                            .frame(width: 300, height: 120)
                            VStack(spacing: 8) {
                                Button {} label: { T3SendGlyph() }.buttonStyle(T3SendButtonStyle())
                                Button {} label: { T3SendGlyph() }.buttonStyle(T3SendButtonStyle()).disabled(true)
                            }
                            .environment(\.environmentIdentification, .init(artwork: artwork))
                        }
                    }
                    HStack {
                        Text(verbatim: "tncode").foregroundStyle(palette.foreground)
                        EnvironmentPill(label: "Dev")
                    }
                    .padding(.leading, 8)
                }
                .padding(12)
                .background(palette.sidebar)
                .environment(\.colorScheme, scheme)
                .environment(\.t3Themes, T3ThemeChoice(light: theme, dark: theme))
                let renderer = ImageRenderer(content: sheet)
                renderer.scale = 2
                let image = try XCTUnwrap(renderer.nsImage)
                let data = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))?
                    .representation(using: .png, properties: [:]))
                try data.write(to: folder.appendingPathComponent("stage-\(theme.rawValue)-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
    }
}
