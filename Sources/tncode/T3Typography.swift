import AppKit
import SwiftUI

/// T3 Code's typography (Settings → Appearance → Typography; packages/contracts/src/settings.ts and
/// apps/web/src/appearanceFonts.ts): the interface, prompt, code and terminal families and sizes.
///
/// Views set their text with `t3Font(size:weight:design:)` rather than `.font(.system(...))`. Their sizes are
/// written for T3 Code's 16px root, so the interface size scales them all, as it scales T3 Code's `rem`s.
/// The prompt, code and terminal take their own sizes in points, like T3 Code's pixel sizes.
struct T3Typography: Equatable {
    static let interfaceSizes = 12...20
    static let promptSizes = 12...20
    static let codeSizes = 10...18
    static let terminalSizes = 8...20
    static let defaultInterfaceSize = 16
    static let defaultPromptSize = 14
    static let defaultCodeSize = 13
    static let defaultTerminalSize = 12
    /// The interface size tncode's point sizes are written for.
    static let rootSize: CGFloat = 16
    /// What T3 Code names the families used when none is set, on a Mac.
    static let defaultSansLabel = "SF Pro"
    static let defaultCodeLabel = "SF Mono"

    /// Family names. Empty uses the system font, or the system monospaced font for code and the terminal.
    var sans = ""
    var composer = ""
    var code = ""
    var terminal = ""
    var interfaceSize = defaultInterfaceSize
    var promptSize = defaultPromptSize
    var codeSize = defaultCodeSize
    var terminalSize = defaultTerminalSize
    /// "Separate fonts": the prompt and the terminal take their own family and size. Off, the prompt follows the
    /// interface font and the terminal the code font.
    var separate = false

    var scale: CGFloat { CGFloat(interfaceSize) / Self.rootSize }

    // MARK: Roles

    /// One font row: a family with its size.
    enum Role: CaseIterable {
        case interface, prompt, code, terminal

        var family: WritableKeyPath<T3Typography, String> {
            switch self {
            case .interface: \.sans
            case .prompt: \.composer
            case .code: \.code
            case .terminal: \.terminal
            }
        }

        var size: WritableKeyPath<T3Typography, Int> {
            switch self {
            case .interface: \.interfaceSize
            case .prompt: \.promptSize
            case .code: \.codeSize
            case .terminal: \.terminalSize
            }
        }

        var sizes: ClosedRange<Int> {
            switch self {
            case .interface: T3Typography.interfaceSizes
            case .prompt: T3Typography.promptSizes
            case .code: T3Typography.codeSizes
            case .terminal: T3Typography.terminalSizes
            }
        }

        var defaultSize: Int { T3Typography()[keyPath: size] }

        /// Code and the terminal need a fixed-width family.
        var requiresMonospace: Bool { self == .code || self == .terminal }
    }

    func isDefault(_ role: Role) -> Bool {
        self[keyPath: role.family].isEmpty && self[keyPath: role.size] == role.defaultSize
    }

    /// A row's reset puts back its family and its size.
    mutating func reset(_ role: Role) {
        self[keyPath: role.family] = ""
        self[keyPath: role.size] = role.defaultSize
    }

    // MARK: Fonts

    /// Interface text. `size` is at the 16pt root; monospaced text takes the code family.
    func font(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        let family = design == .monospaced ? code : design == .default ? sans : ""
        return Self.font(family: family, size: size * scale, weight: weight, design: design)
    }

    /// A glyph sized to a fixed box (an icon or a monogram): the family follows the settings, the size does not.
    func glyphFont(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        let family = design == .monospaced ? code : design == .default ? sans : ""
        return Self.font(family: family, size: size, weight: weight, design: design)
    }

    /// Code blocks, diffs and file previews: the code family at the code size.
    func codeFont(weight: Font.Weight = .regular) -> Font {
        Self.font(family: code, size: CGFloat(codeSize), weight: weight, design: .monospaced)
    }

    /// Interface text drawn by AppKit, sized like `font(size:)`.
    func interfaceNSFont(size: CGFloat, weight: Font.Weight = .regular) -> NSFont {
        Self.nsFont(family: sans, size: size * scale, weight: weight)
            ?? .systemFont(ofSize: size * scale, weight: weight.nsWeight)
    }

    /// Monospaced interface text drawn by AppKit, sized like `font(size:design: .monospaced)`.
    func monospacedNSFont(size: CGFloat, weight: Font.Weight = .regular) -> NSFont {
        Self.nsFont(family: code, size: size * scale, weight: weight)
            ?? .monospacedSystemFont(ofSize: size * scale, weight: weight.nsWeight)
    }

    /// The composer: its own family and size with separate fonts, else the interface font at 14pt (`text-sm`).
    var promptFamily: String { separate ? composer : "" }
    var promptPointSize: CGFloat { separate ? CGFloat(promptSize) : 14 * scale }
    var promptNSFont: NSFont {
        Self.nsFont(family: promptFamily, size: promptPointSize) ?? interfaceNSFont(size: promptPointSize / scale)
    }

    var codeNSFont: NSFont {
        Self.nsFont(family: code, size: CGFloat(codeSize)) ?? .monospacedSystemFont(ofSize: CGFloat(codeSize), weight: .regular)
    }

    /// The terminal: its own family and size with separate fonts, else the code font.
    var terminalFamily: String { separate ? terminal : code }
    var terminalPointSize: Int { separate ? terminalSize : codeSize }
    var terminalNSFont: NSFont {
        let size = CGFloat(terminalPointSize)
        return Self.nsFont(family: terminalFamily, size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    static func font(family: String, size: CGFloat, weight: Font.Weight, design: Font.Design) -> Font {
        if let font = nsFont(family: family, size: size, weight: weight) { return Font(font as CTFont) }
        return .system(size: size, weight: weight, design: design)
    }

    // MARK: Line box

    /// The space TextKit leaves under each line of body text, so that a line takes T3 Code's `leading-relaxed`
    /// box (22.75px at the 16px root) in any family. CSS sets the box from the font size alone; TextKit adds
    /// its spacing to the family's own line height, which is 17pt for SF Pro at 14pt and 22pt for HackGen35 at
    /// 14.875pt. A family taller than the box keeps its own height.
    var bodyLineSpacing: CGFloat {
        max(0, T3Type.bodyLineHeight * scale - Self.textKitLineHeight(of: interfaceNSFont(size: T3Type.body)))
    }

    private static var lineHeights: [String: CGFloat] = [:]

    /// The height TextKit gives a line set in `font` alone.
    static func textKitLineHeight(of font: NSFont) -> CGFloat {
        let key = "\(font.fontName)\u{0}\(font.pointSize)"
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = lineHeights[key] { return cached }
        let height = NSLayoutManager().defaultLineHeight(for: font)
        lineHeights[key] = height
        return height
    }

    private static let cacheLock = NSLock()
    private static var cache: [String: NSFont?] = [:]

    /// The installed family's face nearest `weight`, or nil when `family` is empty or not installed.
    /// A comma-separated list (a CSS stack) takes its first installed family.
    static func nsFont(family: String, size: CGFloat, weight: Font.Weight = .regular) -> NSFont? {
        let names = family.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }.filter { !$0.isEmpty }
        guard !names.isEmpty else { return nil }
        let key = "\(family)\u{0}\(size)\u{0}\(weight.managerWeight)"
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = cache[key] { return cached }
        let font = names.lazy.compactMap {
            NSFontManager.shared.font(withFamily: $0, traits: [], weight: weight.managerWeight, size: size)
        }.first
        cache[key] = font
        return font
    }

    // MARK: Families

    /// Installed families for the picker, without the dot-prefixed system faces, sorted by name.
    static let installedFamilies: [String] = NSFontManager.shared.availableFontFamilies
        .filter { !$0.hasPrefix(".") }
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }

    /// Whether `family` draws every glyph the same width (appearanceFonts.ts isMonospaceFamily): its fixed-pitch
    /// flag, or equal advances for a sample of narrow and wide glyphs in the regular and bold faces.
    /// An empty or unknown family counts as monospaced, as the default is.
    static func isMonospaced(_ family: String) -> Bool {
        guard let regular = nsFont(family: family, size: 32) else { return true }
        if regular.isFixedPitch { return true }
        let glyphs = ["i", "M", "W", "0", "@", "#", ".", " "]
        for font in [regular, nsFont(family: family, size: 32, weight: .bold)].compactMap({ $0 }) {
            let advances = glyphs.map { ($0 as NSString).size(withAttributes: [.font: font]).width }
            guard let first = advances.first, first > 0 else { continue }
            if advances.contains(where: { abs($0 - first) >= 0.01 }) { return false }
        }
        return true
    }
}

extension Font.Weight {
    /// NSFontManager's 0–15 weight scale, where 5 is regular and 9 bold.
    fileprivate var managerWeight: Int {
        switch self {
        case .ultraLight: 2
        case .thin: 3
        case .light: 4
        case .medium: 6
        case .semibold: 8
        case .bold: 9
        case .heavy: 10
        case .black: 11
        default: 5
        }
    }

    var nsWeight: NSFont.Weight {
        switch self {
        case .ultraLight: .ultraLight
        case .thin: .thin
        case .light: .light
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        case .black: .black
        default: .regular
        }
    }
}

extension Font.TextStyle {
    /// macOS's size and weight for the style, so text written with one keeps its look at the default size.
    var macSize: (size: CGFloat, weight: Font.Weight) {
        switch self {
        case .largeTitle: (26, .regular)
        case .title: (22, .regular)
        case .title2: (17, .regular)
        case .title3: (15, .regular)
        case .headline: (13, .bold)
        case .subheadline: (11, .regular)
        case .callout: (12, .regular)
        case .footnote, .caption, .caption2: (10, .regular)
        default: (13, .regular)
        }
    }
}

private struct T3TypographyKey: EnvironmentKey {
    static let defaultValue = T3Typography()
}

extension EnvironmentValues {
    var t3Typography: T3Typography {
        get { self[T3TypographyKey.self] }
        set { self[T3TypographyKey.self] = newValue }
    }
}

extension View {
    /// Interface text in the chosen family, scaled by the interface size. `size` is at the 16pt root.
    func t3Font(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        modifier(T3FontModifier(size: size, weight: weight, design: design))
    }

    /// A macOS text style (body 13, callout 12, caption 10…) as interface text.
    func t3Font(_ style: Font.TextStyle, weight: Font.Weight? = nil, design: Font.Design = .default) -> some View {
        let mac = style.macSize
        return t3Font(size: mac.size, weight: weight ?? mac.weight, design: design)
    }

    /// A glyph sized to a fixed box, such as a project icon's letters: the chosen family at an unscaled size.
    func t3GlyphFont(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        modifier(T3GlyphFontModifier(size: size, weight: weight, design: design))
    }

    /// Chat prose: 14pt in a 22.75pt line box (`leading-relaxed`), with CSS half-leading above the first and
    /// below the last line, all scaled by the interface size.
    func t3BodyText() -> some View {
        modifier(T3BodyTextModifier())
    }

    /// Code blocks, diffs and file previews: the code family at the code size.
    func t3CodeFont(weight: Font.Weight = .regular) -> some View {
        modifier(T3CodeFontModifier(weight: weight))
    }

    /// The window root: the typography for every view below, and the interface font for text without its own.
    func t3Typography(_ typography: T3Typography) -> some View {
        environment(\.t3Typography, typography)
            .font(typography.font(size: Font.TextStyle.body.macSize.size))
    }
}

private struct T3FontModifier: ViewModifier {
    let size: CGFloat
    let weight: Font.Weight
    let design: Font.Design
    @Environment(\.t3Typography) private var typography

    func body(content: Content) -> some View {
        content.font(typography.font(size: size, weight: weight, design: design))
    }
}

private struct T3GlyphFontModifier: ViewModifier {
    let size: CGFloat
    let weight: Font.Weight
    let design: Font.Design
    @Environment(\.t3Typography) private var typography

    func body(content: Content) -> some View {
        content.font(typography.glyphFont(size: size, weight: weight, design: design))
    }
}

private struct T3BodyTextModifier: ViewModifier {
    @Environment(\.t3Typography) private var typography

    func body(content: Content) -> some View {
        let spacing = T3Type.bodyLineSpacing * typography.scale
        content
            .font(typography.font(size: T3Type.body))
            .lineSpacing(spacing)
            .padding(.vertical, spacing / 2)
    }
}

private struct T3CodeFontModifier: ViewModifier {
    let weight: Font.Weight
    @Environment(\.t3Typography) private var typography

    func body(content: Content) -> some View {
        content.font(typography.codeFont(weight: weight))
    }
}

/// T3 Code's font smoothing switch (`-webkit-font-smoothing: antialiased`) draws thinner grayscale text. AppKit
/// draws the same when the app's AppleFontSmoothing preference is 0; without it the system's setting applies.
/// CoreText reads the preference when the app starts.
enum FontSmoothing {
    static let preferenceKey = "AppleFontSmoothing"

    static func apply(_ thin: Bool, to defaults: UserDefaults?) {
        if thin {
            defaults?.set(0, forKey: preferenceKey)
        } else {
            defaults?.removeObject(forKey: preferenceKey)
        }
    }
}
