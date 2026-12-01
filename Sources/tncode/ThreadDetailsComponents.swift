import AppKit
import IOKit
import SwiftUI
import SystemConfiguration

// MARK: Items

/// threadDetailsItems.ts: the parts of the card people can show or hide. T3 Code also lists Project scripts,
/// Git actions, Servers, Automations, Usage limits and Context window; tncode has none of those, so they are left out.
enum ThreadDetailsItem: String, CaseIterable {
    case environment, openIn, branch, changes, lineage, sideChats

    var label: String {
        switch self {
        case .environment: "Environment and worktree"
        case .openIn: "Open in editor"
        case .branch: "Branch and pull request"
        case .changes: "Changes"
        case .lineage: "Lineage"
        case .sideChats: "Side chats"
        }
    }
}

/// Which items the card shows. Like T3 Code's `threadDetailsItems`, only choices that differ from the default
/// (every item on) are stored, so a later default change still reaches everyone else.
struct ThreadDetailsItems: Equatable {
    static let storageKey = "threadDetailsHiddenItems"

    private(set) var hidden: Set<ThreadDetailsItem>

    init(stored: String) {
        hidden = Set(stored.split(separator: ",").compactMap { ThreadDetailsItem(rawValue: String($0)) })
    }

    var stored: String { ThreadDetailsItem.allCases.filter(hidden.contains).map(\.rawValue).joined(separator: ",") }
    var isDefault: Bool { hidden.isEmpty }
    var shownCount: Int { ThreadDetailsItem.allCases.count - hidden.count }

    func shows(_ item: ThreadDetailsItem) -> Bool { !hidden.contains(item) }

    mutating func set(_ item: ThreadDetailsItem, visible: Bool) {
        if visible { hidden.remove(item) } else { hidden.insert(item) }
    }

    /// ThreadDetailsItemsMenuItems: the card's menu and Settings → Appearance share it.
    static func menuItems(_ stored: Binding<String>) -> [T3MenuItem] {
        let items = ThreadDetailsItems(stored: stored.wrappedValue)
        return [.label("Show in thread details")] + ThreadDetailsItem.allCases.map { item in
            .checkbox(item.label, checked: items.shows(item), identifier: "thread-details-item-\(item.rawValue)") {
                var next = ThreadDetailsItems(stored: stored.wrappedValue)
                next.set(item, visible: !next.shows(item))
                stored.wrappedValue = next.stored
            }
        } + [.separator, .item("Reset to default", disabled: items.isDefault, identifier: "thread-details-items-reset") {
            stored.wrappedValue = ""
        }]
    }
}

// MARK: Machine

/// The Mac the threads run on, as T3 Code's Run context row names it: the computer name and an icon for its kind
/// (ServerEnvironmentLabel.ts and ServerEnvironmentMachine.ts).
enum ThisMac {
    enum Kind { case laptop, desktop, macMini, macStudio, server }

    static let name: String = (SCDynamicStoreCopyComputerName(nil, nil) as String?)
        ?? Host.current().localizedName ?? ProcessInfo.processInfo.hostName

    /// Apple silicon names its model in IOKit's `product-name`; Intel Macs fall back to `hw.model`.
    static let kind: Kind = {
        if let product = productName(), let kind = kind(fromProductName: product) { return kind }
        if let model = hardwareModel(), let kind = kind(fromProductName: model) { return kind }
        return .server
    }()

    static func kind(fromProductName name: String) -> Kind? {
        let normalized = name.lowercased().filter { !$0.isWhitespace }
        if normalized.hasPrefix("macmini") { return .macMini }
        if normalized.hasPrefix("macstudio") { return .macStudio }
        if normalized.hasPrefix("macbook") { return .laptop }
        if normalized.hasPrefix("imac") || normalized.hasPrefix("macpro") { return .desktop }
        return nil
    }

    private static func productName() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("product"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let data = IORegistryEntryCreateCFProperty(service, "product-name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Data else { return nil }
        return String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func hardwareModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return nil }
        return String(cString: bytes)
    }
}

/// EnvironmentMachineIcon at the panel's size: 18pt, 1pt into the gap on each side so labels keep their edge.
struct ThisMacIcon: View {
    var kind = ThisMac.kind

    var body: some View {
        Group {
            switch kind {
            case .laptop: LucideIcon(.laptop, size: 18)
            case .desktop: LucideIcon(.monitor, size: 18)
            case .server: LucideIcon(.server, size: 18)
            case .macMini:
                MacGlyph { path, unit in
                    path.addRoundedRect(in: CGRect(x: 3 * unit, y: 6 * unit, width: 18 * unit, height: 12 * unit),
                                        cornerSize: CGSize(width: 2.5 * unit, height: 2.5 * unit))
                } dots: { unit in [CGPoint(x: 7.5 * unit, y: 12 * unit)] }
            case .macStudio:
                MacGlyph { path, unit in
                    path.addRoundedRect(in: CGRect(x: 3 * unit, y: 5 * unit, width: 18 * unit, height: 14 * unit),
                                        cornerSize: CGSize(width: 2 * unit, height: 2 * unit))
                } dots: { unit in [7, 11, 15].map { CGPoint(x: $0 * unit, y: 15 * unit) } }
            }
        }
        .frame(width: 16, height: 18)
        .accessibilityHidden(true)
    }

    /// EnvironmentMachineIcon's own Mac mini and Mac Studio outlines, stroked at 1.75 on a 24pt grid.
    private struct MacGlyph: View {
        let outline: (inout Path, CGFloat) -> Void
        let dots: (CGFloat) -> [CGPoint]

        var body: some View {
            Canvas { context, size in
                let unit = 18.0 / 24
                let origin = CGPoint(x: (size.width - 18) / 2, y: (size.height - 18) / 2)
                var path = Path()
                outline(&path, unit)
                let moved = path.offsetBy(dx: origin.x, dy: origin.y)
                context.stroke(moved, with: .foreground, style: StrokeStyle(lineWidth: 1.75 * unit, lineCap: .round,
                                                                            lineJoin: .round))
                for dot in dots(unit) {
                    let radius = dot.x == 7.5 * unit ? 1 * unit : 0.9 * unit
                    context.fill(Path(ellipseIn: CGRect(x: origin.x + dot.x - radius, y: origin.y + dot.y - radius,
                                                        width: radius * 2, height: radius * 2)), with: .foreground)
                }
            }
            .frame(width: 18, height: 18)
        }
    }
}

// MARK: Editors

/// T3 Code's EDITORS (contracts/editor.ts) in its order, found here by their apps instead of their commands.
/// The file manager comes last and is always there.
struct ExternalEditor: Identifiable, Equatable {
    static let storageKey = "preferredEditor"

    let id: String
    let label: String
    let bundleIDs: [String]
    let appNames: [String]

    static let all: [ExternalEditor] = [
        .init(id: "cursor", label: "Cursor", bundleIDs: ["com.todesktop.230313mzl4w4u92"], appNames: ["Cursor"]),
        .init(id: "trae", label: "Trae", bundleIDs: ["com.trae.app"], appNames: ["Trae"]),
        .init(id: "kiro", label: "Kiro", bundleIDs: ["dev.kiro.desktop"], appNames: ["Kiro"]),
        .init(id: "vscode", label: "VS Code", bundleIDs: ["com.microsoft.VSCode"], appNames: ["Visual Studio Code"]),
        .init(id: "vscode-insiders", label: "VS Code Insiders", bundleIDs: ["com.microsoft.VSCodeInsiders"],
              appNames: ["Visual Studio Code - Insiders"]),
        .init(id: "vscodium", label: "VSCodium", bundleIDs: ["com.vscodium"], appNames: ["VSCodium"]),
        .init(id: "zed", label: "Zed", bundleIDs: ["dev.zed.Zed"], appNames: ["Zed"]),
        .init(id: "antigravity", label: "Antigravity", bundleIDs: ["com.google.antigravity"], appNames: ["Antigravity"]),
        .init(id: "idea", label: "IntelliJ IDEA", bundleIDs: ["com.jetbrains.intellij", "com.jetbrains.intellij.ce"],
              appNames: ["IntelliJ IDEA", "IntelliJ IDEA Ultimate", "IntelliJ IDEA CE"]),
        .init(id: "aqua", label: "Aqua", bundleIDs: ["com.jetbrains.aqua"], appNames: ["Aqua"]),
        .init(id: "clion", label: "CLion", bundleIDs: ["com.jetbrains.CLion"], appNames: ["CLion"]),
        .init(id: "datagrip", label: "DataGrip", bundleIDs: ["com.jetbrains.datagrip"], appNames: ["DataGrip"]),
        .init(id: "dataspell", label: "DataSpell", bundleIDs: ["com.jetbrains.dataspell"], appNames: ["DataSpell"]),
        .init(id: "goland", label: "GoLand", bundleIDs: ["com.jetbrains.goland"], appNames: ["GoLand"]),
        .init(id: "phpstorm", label: "PhpStorm", bundleIDs: ["com.jetbrains.PhpStorm"], appNames: ["PhpStorm"]),
        .init(id: "pycharm", label: "PyCharm", bundleIDs: ["com.jetbrains.pycharm", "com.jetbrains.pycharm.ce"],
              appNames: ["PyCharm", "PyCharm Professional Edition", "PyCharm CE", "PyCharm Community Edition"]),
        .init(id: "rider", label: "Rider", bundleIDs: ["com.jetbrains.rider"], appNames: ["Rider"]),
        .init(id: "rubymine", label: "RubyMine", bundleIDs: ["com.jetbrains.rubymine"], appNames: ["RubyMine"]),
        .init(id: "rustrover", label: "RustRover", bundleIDs: ["com.jetbrains.rustrover"], appNames: ["RustRover"]),
        .init(id: "webstorm", label: "WebStorm", bundleIDs: ["com.jetbrains.WebStorm"], appNames: ["WebStorm"]),
        .fileManager,
    ]

    static let fileManager = ExternalEditor(id: "file-manager", label: "Finder", bundleIDs: ["com.apple.finder"],
                                            appNames: [])

    /// The app that opens folders for this editor, if it is installed.
    var appURL: URL? {
        if self == .fileManager { return URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app") }
        for bundleID in bundleIDs {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) { return url }
        }
        let folders = [URL(fileURLWithPath: "/Applications"),
                       FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications")]
        for folder in folders {
            for name in appNames {
                let url = folder.appending(path: "\(name).app")
                if FileManager.default.fileExists(atPath: url.path) { return url }
            }
        }
        return nil
    }

    /// The installed editors, looked up once per launch like T3 Code's server does.
    static let installed: [(editor: ExternalEditor, app: URL)] = all.compactMap { editor in
        editor.appURL.map { (editor, $0) }
    }

    /// editorPreferences.ts: the editor last chosen while it is still installed, otherwise the first installed one.
    static func preferred(_ stored: String) -> (editor: ExternalEditor, app: URL)? {
        installed.first { $0.editor.id == stored } ?? installed.first
    }

    /// Opens `folder` in the editor; the file manager shows the folder itself.
    func open(_ folder: String, with app: URL) {
        let url = URL(fileURLWithPath: folder, isDirectory: true)
        if self == .fileManager {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

/// An editor's app icon at the row's 16pt.
struct ExternalEditorIcon: View {
    let app: URL

    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
            .resizable()
            .interpolation(.high)
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }
}

// MARK: Rows

extension T3Palette {
    /// threadDetailsPanelStyles.ts: `hover:!bg-black/[0.035] dark:hover:!bg-white/[0.08]`.
    var detailsRowFill: Color { isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.035) }
    /// `text-foreground/80`: the rows' text.
    var detailsRowText: Color { foreground.opacity(0.8) }
}

/// THREAD_DETAILS_PANEL_ROW_CLASS as a button style: a 32pt row with radius 8, 10pt insets, 13pt medium text at
/// 80% and a faint fill on hover. It shrinks to 97% while pressed. The muted tone (Show more) brightens on hover.
struct ThreadDetailsRowStyle: ButtonStyle {
    var muted = false
    /// `part="title"`: the row grows for a two-line title and its icon stays on the first line.
    var multiline = false

    func makeBody(configuration: Configuration) -> some View {
        ThreadDetailsRowBody(configuration: configuration, muted: muted, multiline: multiline)
    }
}

private struct ThreadDetailsRowBody: View {
    let configuration: ButtonStyleConfiguration
    let muted: Bool
    let multiline: Bool
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        configuration.label
            .t3Font(size: 13, weight: .medium)
            .foregroundStyle(muted && !hovering ? palette.mutedForeground : palette.detailsRowText)
            .padding(.horizontal, 10)
            .padding(.vertical, multiline ? 6 : 0)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: multiline ? .topLeading : .leading)
            .background(enabled && (hovering || configuration.isPressed) ? palette.detailsRowFill : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(enabled ? 1 : 0.64)
            .onHover { hovering = $0 }
    }
}

/// A row's icon and one-line label, 10pt apart.
struct ThreadDetailsRowLabel<Icon: View>: View {
    let title: String
    var verbatim = false
    var truncation = Text.TruncationMode.tail
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        HStack(spacing: 10) {
            icon().frame(width: 16)
            Group { if verbatim { Text(verbatim: title) } else { Text(localized: title) } }
                .lineLimit(1)
                .truncationMode(truncation)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension ThreadDetailsRowLabel where Icon == AnyView {
    init(_ title: String, verbatim: Bool = false, truncation: Text.TruncationMode = .tail, lucide: LucideGlyph) {
        self.init(title: title, verbatim: verbatim, truncation: truncation) {
            AnyView(ThreadDetailsIcon(glyph: lucide))
        }
    }
}

/// THREAD_DETAILS_PANEL_ICON_CLASS: 16pt and muted.
struct ThreadDetailsIcon: View {
    let glyph: LucideGlyph
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        LucideIcon(glyph).foregroundStyle(T3Palette(colorScheme, t3Themes).mutedForeground)
    }
}

/// THREAD_DETAILS_PANEL_LOCKED_ROW_CLASS: the Run context row once the thread can no longer move. Nothing
/// happens on hover; in dark mode the label is muted.
struct ThreadDetailsLockedRow<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 10) { content() }
            .t3Font(size: 13, weight: .medium)
            .foregroundStyle(palette.isDark ? palette.mutedForeground : palette.detailsRowText)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(Rectangle())
    }
}

/// ThreadDetailsControl `part="select"`: the label half and a 32pt chevron half. Each half adds its own fill over
/// the row's, and a hairline between them shows while the row is hovered or its menu is open.
struct ThreadDetailsSelectRow<Content: View>: View {
    let open: Bool
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var hoveringRow = false
    @State private var hoveringLabel = false
    @State private var hoveringChevron = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let fill = palette.detailsRowFill
        Button(action: action) {
            HStack(spacing: 0) {
                HStack(spacing: 10) { content() }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .background(enabled && hoveringLabel ? fill : .clear,
                                in: UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 8))
                    .onHover { hoveringLabel = $0 }
                LucideIcon(.chevronDown)
                    .foregroundStyle(palette.mutedForeground)
                    .frame(width: 32)
                    .frame(maxHeight: .infinity)
                    .background(enabled && hoveringChevron ? fill : .clear,
                                in: UnevenRoundedRectangle(bottomTrailingRadius: 8, topTrailingRadius: 8))
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(enabled && (hoveringRow || open) ? palette.border.opacity(0.65) : .clear)
                            .frame(width: 1, height: 16)
                            .offset(x: -1)
                    }
                    .onHover { hoveringChevron = $0 }
            }
            .t3Font(size: 13, weight: .medium)
            .foregroundStyle(palette.detailsRowText)
            .frame(maxWidth: .infinity)
            .frame(height: 32)
            .background(enabled && hoveringRow ? fill : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .opacity(enabled ? 1 : 0.64)
            .onHover { hoveringRow = $0 }
        }
        .buttonStyle(.plain)
    }
}

/// THREAD_DETAILS_PANEL_SPLIT_*: a primary button, a hairline and a 32pt chevron that opens a menu. The pair
/// fills on hover, each half adds its own fill, and the hairline shows while the pair is in use.
struct ThreadDetailsSplitRow<Primary: View>: View {
    let menuOpen: Bool
    let secondaryLabel: String
    let primaryAction: () -> Void
    let secondaryAction: () -> Void
    @ViewBuilder let primary: () -> Primary
    @State private var hoveringGroup = false
    @State private var hoveringPrimary = false
    @State private var hoveringSecondary = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let fill = palette.detailsRowFill
        HStack(spacing: 0) {
            Button(action: primaryAction) {
                HStack(spacing: 10) { primary() }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .background(hoveringPrimary ? fill : .clear,
                                in: UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 8))
                    .contentShape(Rectangle())
            }
            .buttonStyle(ThreadDetailsPressStyle())
            .onHover { hoveringPrimary = $0 }
            Rectangle()
                .fill(hoveringGroup || menuOpen ? palette.border.opacity(0.65) : .clear)
                .frame(width: 1, height: 16)
                .accessibilityHidden(true)
            Button(action: secondaryAction) {
                LucideIcon(.chevronDown)
                    .foregroundStyle(palette.mutedForeground)
                    .frame(width: 32)
                    .frame(maxHeight: .infinity)
                    .background(hoveringSecondary || menuOpen ? fill : .clear,
                                in: UnevenRoundedRectangle(bottomTrailingRadius: 8, topTrailingRadius: 8))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text(localized: secondaryLabel))
            .accessibilityLabel(Text(localized: secondaryLabel))
            .onHover { hoveringSecondary = $0 }
        }
        .t3Font(size: 13, weight: .medium)
        .foregroundStyle(palette.detailsRowText)
        .frame(height: 32)
        .background(hoveringGroup || menuOpen ? fill : .clear, in: RoundedRectangle(cornerRadius: 8))
        .onHover { hoveringGroup = $0 }
    }
}

/// The 97% press of ThreadDetailsControl, for halves that draw their own fill.
private struct ThreadDetailsPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

/// ThreadDetailsMoreButton: a muted full-width row, "Show N more" or "Show less" after a chevron.
struct ThreadDetailsMoreButton: View {
    let expanded: Bool
    let remaining: Int
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 10) {
                LucideIcon(expanded ? .chevronUp : .chevronDown)
                if expanded { Text("Show less") } else { Text("Show \(remaining) more") }
            }
        }
        .buttonStyle(ThreadDetailsRowStyle(muted: true))
        .accessibilityAddTraits(expanded ? .isSelected : [])
    }
}

/// ThreadDetailsSection's heading: 11pt medium muted text in a 32pt line, 4pt above the rows.
struct ThreadDetailsHeading: View {
    let title: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        Text(verbatim: title)
            .t3Font(size: 11, weight: .medium)
            .foregroundStyle(T3Palette(colorScheme, t3Themes).mutedForeground)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

/// ThreadRelationshipIcon: a 16pt icon with an 8pt status dot ringed in the card's color at its lower right.
struct ThreadRelationshipIcon: View {
    enum Status { case running, done, failed, other }

    let glyph: LucideGlyph
    let status: Status
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let dot: Color = switch status {
        case .running: palette.info
        case .done: palette.success
        case .failed: palette.destructive
        case .other: palette.mutedForeground.opacity(0.45)
        }
        LucideIcon(glyph)
            .foregroundStyle(palette.mutedForeground)
            .overlay(alignment: .bottomTrailing) {
                Circle()
                    .fill(dot)
                    .frame(width: 8, height: 8)
                    .overlay { Circle().strokeBorder(palette.popover, lineWidth: 2) }
                    .offset(x: 4, y: 4)
            }
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }
}

/// renderRelationshipRow's content: the icon, the title in 14pt medium at 85%, an arrow on hover, then the status.
struct ThreadRelationshipRow: View {
    let glyph: LucideGlyph
    let title: String
    let status: ThreadRelationshipIcon.Status
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var statusLabel: String {
        switch status {
        case .running: String(localized: "Running")
        case .done: String(localized: "Done")
        case .failed: String(localized: "Failed")
        case .other: String(localized: "Idle")
        }
    }

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 10) {
            ThreadRelationshipIcon(glyph: glyph, status: status)
            Text(verbatim: title)
                .t3Font(size: 14, weight: .medium)
                .foregroundStyle(palette.foreground.opacity(0.85))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            LucideIcon(.arrowRight, size: 12)
                .foregroundStyle(palette.mutedForeground)
                .opacity(hovering ? 1 : 0)
            Text(verbatim: statusLabel)
                .t3Font(size: 11)
                .foregroundStyle(status == .failed ? palette.destructiveForeground : palette.mutedForeground)
                .fixedSize()
        }
        .onHover { hovering = $0 }
    }
}

/// ThreadLineageRowList's Show N more: a plus and 14pt medium text at 70% of the muted color.
struct ThreadLineageShowMore: View {
    let count: Int
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        Button(action: action) {
            HStack(spacing: 10) {
                LucideIcon(.plus)
                Text("Show \(count) more")
            }
            .t3Font(size: 14, weight: .medium)
            .foregroundStyle(hovering ? palette.detailsRowText : palette.mutedForeground.opacity(0.7))
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .background(hovering ? (palette.isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.055)) : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// Sizes a scroll view to its content, up to `maxHeight`, like a ScrollArea inside a `max-height` box.
struct DetailsCardHeight: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let ideal = view.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

extension ThreadLocation {
    func workspaceLabel(unlocked: Bool) -> String {
        switch self {
        case .newWorktree: String(localized: "New worktree")
        case let .worktree(path, _):
            unlocked ? String(localized: "Current worktree") : URL(fileURLWithPath: path).lastPathComponent
        case .project: unlocked ? String(localized: "Current checkout") : String(localized: "Local checkout")
        }
    }

    var workspaceGlyph: LucideGlyph {
        switch self {
        case .project: .folder
        case .worktree: .folderGit
        case .newWorktree: .folderGit2
        }
    }

    /// A worktree the thread already runs in, as opposed to one it will create.
    var isExistingWorktree: Bool {
        if case .worktree = self { return true }
        return false
    }
}
