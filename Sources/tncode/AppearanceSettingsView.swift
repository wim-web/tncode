import SwiftUI

/// Settings → Appearance (T3 Code's AppearanceSettingsPanel): the theme library under one untitled section,
/// then Interface and Typography (`TypographySettingsSection`).
struct AppearanceSettingsView: View {
    @ObservedObject var settings: AppearanceSettings
    var settingsFocus: FocusState<SettingsFocus?>.Binding
    /// Subscription limits, for choosing which show in the sidebar.
    @ObservedObject var limits: ProviderLimitsStore
    let refreshLimits: () -> Void
    @AppStorage(SidebarLimitsSelection.storageKey) private var sidebarLimits = ""
    @AppStorage(ThreadDetailsItems.storageKey) private var hiddenDetailsItems = ""
    @AppStorage(SidebarPreference.groupByProject) private var groupByProject = false
    @AppStorage(SidebarPreference.folderRowsMultiline) private var folderRowsMultiline = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("AppearanceSettingsView.body")
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(alignment: .leading, spacing: 32) {
            // "Colors & themes": its title is for screen readers only.
            VStack(alignment: .leading, spacing: 12) {
                heading("Color scheme")
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 12) {
                    ForEach(AppColorScheme.allCases, id: \.self) { scheme in
                        AppearanceModeTile(scheme: scheme, active: settings.colorScheme == scheme,
                                           themes: settings.themes) {
                            settings.colorScheme = scheme
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Appearance mode")
                .settingsTarget(.colorScheme, focus: settingsFocus)
                heading("Themes")
                    .padding(.top, 20)
                    .frame(minHeight: 32)
                    .settingsTarget(.theme, focus: settingsFocus)
                ThemeGrid(settings: settings)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Colors & themes")
            SettingsSection("Interface") {
                SettingsRow("Chat width", description: "Set how wide messages and the composer can grow on large screens.",
                            reset: settings.chatWidth == .comfortable ? nil :
                                SettingsResetButton("Reset chat width to default", id: "reset-chat-width") {
                                    settings.chatWidth = .comfortable
                                }) {
                    T3Select("Chat width", selection: $settings.chatWidth,
                             options: ChatWidth.allCases.map { ($0, $0.title) }, defaultValue: .comfortable)
                        .settingsTarget(.chatWidth, focus: settingsFocus)
                }
                SettingsDivider()
                threadDetailsRow
                SettingsDivider()
                sidebarLimitsRow
                SettingsDivider()
                groupByProjectRow(palette)
                SettingsDivider()
                SettingsAdvancedGroup(targets: [.environmentIdentification]) {
                    environmentIdentificationRow
                }
            }
            TypographySettingsSection(settings: settings, settingsFocus: settingsFocus)
        }
        .foregroundStyle(palette.foreground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("appearance-settings")
    }

    /// T3 Code's Environment identification: a Dev build's sidebar artwork, version pill, or nothing.
    private var environmentIdentificationRow: some View {
        let _ = DiagnosticActivity.shared.count("AppearanceSettingsView.environmentIdentificationRow")
        var options = EnvironmentIdentification.options(for: settings.stage)
        if !options.contains(where: { $0.0 == settings.environmentIdentification }) {
            options.append((settings.environmentIdentification, settings.environmentIdentification.fallbackTitle))
        }
        return SettingsRow("Environment identification",
                           description: EnvironmentIdentification.description(for: settings.stage),
                           reset: settings.environmentIdentification == .defaultValue ? nil :
                               SettingsResetButton("Reset environment identification to default",
                                                   id: "reset-environment-identification") {
                                   settings.environmentIdentification = .defaultValue
                               }) {
            T3Select("Environment identification", selection: $settings.environmentIdentification, options: options)
                .settingsTarget(.environmentIdentification, focus: settingsFocus)
        }
    }

    /// ThreadDetailsItemsRow: how many card items are on, opening the same menu as the card's right-click.
    private var threadDetailsRow: some View {
        let _ = DiagnosticActivity.shared.count("AppearanceSettingsView.threadDetailsRow")
        let items = ThreadDetailsItems(stored: hiddenDetailsItems)
        let total = ThreadDetailsItem.allCases.count
        return SettingsRow("Thread details",
                           description: "Choose what the thread details card shows. You can also right-click the card.",
                           reset: items.isDefault ? nil :
                               SettingsResetButton("Reset thread details to default", id: "reset-thread-details") {
                                   hiddenDetailsItems = ""
                               }) {
            T3MenuButton(placement: T3PopupPlacement(align: .end),
                         items: { ThreadDetailsItems.menuItems($hiddenDetailsItems) }) { _ in
                HStack(spacing: 6) {
                    Text("\(items.shownCount) of \(total) on").lineLimit(1)
                    Spacer(minLength: 0)
                    LucideIcon(.chevronDown, size: 16)
                }
                .frame(width: 141)
            }
            .buttonStyle(T3ButtonStyle(kind: .outline))
            .accessibilityLabel(Text("Thread details: \(items.shownCount) of \(total) on"))
            .accessibilityIdentifier("thread-details-items")
            .settingsTarget(.threadDetailsItems, focus: settingsFocus)
        }
    }

    /// Sidebar project folders, with the two-line rows switch nested under it while it is on.
    private func groupByProjectRow(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("AppearanceSettingsView.groupByProjectRow")
        return SettingsRow("Group sidebar by project",
                    description: "Group sidebar threads into project folders. Pinned threads stay on top, and Snoozed and Settled stay below the folders.") {
            SettingsSwitch("Group sidebar by project", isOn: $groupByProject)
                .settingsTarget(.groupByProject, focus: settingsFocus)
        } detail: {
            if groupByProject {
                SettingsRow("Two-line folder rows",
                            description: "Show folder threads on two lines: the title, then the agent.",
                            nested: true) {
                    SettingsSwitch("Two-line folder rows", isOn: $folderRowsMultiline)
                        .settingsTarget(.folderRowsMultiline, focus: settingsFocus)
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle().fill(palette.border.opacity(0.6)).frame(width: 2)
                }
                // The detail slot already sits 12 below the row; T3 Code leaves 8.
                .padding(.top, -4)
                .padding(.bottom, 8)
            }
        }
    }

    /// Which accounts' limits show above the sidebar's footer buttons. Beyond T3 Code, after the ChatGPT app.
    private var sidebarLimitsRow: some View {
        let _ = DiagnosticActivity.shared.count("AppearanceSettingsView.sidebarLimitsRow")
        let readings = limits.readings
        let selection = SidebarLimitsSelection(stored: sidebarLimits)
        let total = readings.count
        let shown = selection.shown(in: readings).count
        return SettingsRow("Usage limits in sidebar",
                           description: "Choose which accounts' limits show above the buttons at the bottom of the sidebar.",
                           reset: selection.isDefault ? nil :
                               SettingsResetButton("Reset usage limits in sidebar to default", id: "reset-sidebar-limits") {
                                   sidebarLimits = ""
                               }) {
            T3MenuButton(placement: T3PopupPlacement(align: .end),
                         items: { SidebarLimitsSelection.menuItems($sidebarLimits, readings: limits.readings) }) { _ in
                HStack(spacing: 6) {
                    Text("\(shown) of \(total) on").lineLimit(1)
                    Spacer(minLength: 0)
                    LucideIcon(.chevronDown, size: 16)
                }
                .frame(width: 141)
            }
            .buttonStyle(T3ButtonStyle(kind: .outline))
            .accessibilityLabel(Text("Usage limits in sidebar: \(shown) of \(total) on"))
            .accessibilityIdentifier("sidebar-limits")
            .settingsTarget(.sidebarLimits, focus: settingsFocus)
        }
        .task { refreshLimits() }
    }

    private func heading(_ title: String) -> some View {
        let _ = DiagnosticActivity.shared.count("AppearanceSettingsView.heading")
        return Text(localized: title)
            .t3Font(size: 16, weight: .semibold)
            .frame(minHeight: 28)
            .padding(.horizontal, 16)
    }
}

extension ChatWidth {
    var title: String {
        switch self {
        case .comfortable: String(localized: "Comfortable")
        case .wide: String(localized: "Wide")
        case .full: String(localized: "Full")
        }
    }
}

/// The seven preview roles a theme card and wireframe draw with (packages/shared/src/themePreview.ts).
struct ThemePreviewColors {
    let sidebar: Color
    let canvas: Color
    let surface: Color
    let accentSurface: Color
    let accent: Color
    let messageSurface: Color
    let messageAction: Color

    init(theme: T3ThemeID, dark: Bool) {
        if let c = theme.colors(dark: dark) {
            self.init(sidebar: c.sidebar, canvas: c.canvas, surface: c.surface, accentSurface: c.accentSurface,
                      accent: c.accent, messageSurface: c.messageSurface, messageAction: c.messageAction)
        } else if dark {
            self.init(sidebar: Color(hex: 0x0F0F10), canvas: Color(hex: 0x0A0A0A), surface: Color(hex: 0x121212),
                      accentSurface: Color(hex: 0x27272A), accent: Color(hex: 0x1C1C1F),
                      messageSurface: Color(hex: 0x27272A), messageAction: Color(hex: 0x8B9CFF))
        } else {
            self.init(sidebar: Color(hex: 0xFAFAFA), canvas: Color(hex: 0xFCFCFC), surface: Color(hex: 0xFFFFFF),
                      accentSurface: Color(hex: 0xF4F4F5), accent: Color(hex: 0xF4F4F5),
                      messageSurface: Color(hex: 0xE4E4E7), messageAction: Color(hex: 0x4F46E5))
        }
    }

    private init(sidebar: Color, canvas: Color, surface: Color, accentSurface: Color, accent: Color,
                 messageSurface: Color, messageAction: Color) {
        self.sidebar = sidebar
        self.canvas = canvas
        self.surface = surface
        self.accentSurface = accentSurface
        self.accent = accent
        self.messageSurface = messageSurface
        self.messageAction = messageAction
    }
}

/// System / Light / Dark tile: a 140pt wireframe of the theme for that mode and a centered label.
private struct AppearanceModeTile: View {
    let scheme: AppColorScheme
    let active: Bool
    let themes: T3ThemeChoice
    let select: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var hovering = false

    private var label: String {
        switch scheme {
        case .system: String(localized: "System")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        }
    }

    private var accessibility: String {
        switch scheme {
        case .system: String(localized: "Follow the system appearance")
        case .light: String(localized: "Use light mode")
        case .dark: String(localized: "Use dark mode")
        }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("AppearanceModeTile.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Button(action: select) {
            VStack(spacing: 6) {
                Group {
                    switch scheme {
                    case .system:
                        ThemeWireframe(light: ThemePreviewColors(theme: themes.light, dark: false),
                                       dark: ThemePreviewColors(theme: themes.dark, dark: true))
                    case .light:
                        ThemeWireframe(single: ThemePreviewColors(theme: themes.light, dark: false))
                    case .dark:
                        ThemeWireframe(single: ThemePreviewColors(theme: themes.dark, dark: true))
                    }
                }
                .frame(height: 140)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border.opacity(0.6)) }
                Text(verbatim: label)
                    .t3Font(size: 12, weight: .medium)
                    .foregroundStyle(active ? palette.foreground : palette.mutedForeground)
                    .frame(maxWidth: .infinity)
            }
            .padding(8)
            .background(active ? palette.accentFill.opacity(0.3)
                               : hovering ? palette.accentFill.opacity(0.1) : palette.card.opacity(0.6),
                        in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(palette.ring, lineWidth: 2)
                } else {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border.opacity(0.7))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(Text(verbatim: accessibility))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("appearance-color-scheme-\(scheme.rawValue)")
    }
}

/// T3 Code's ThemeWireframe: sidebar with four items, a message bubble, two text lines, the composer and a
/// floating panel, all placed by percentage of the box. Drawn in a single Canvas to avoid layer and mask trees.
private struct ThemeWireframe: View {
    private enum Mode {
        case single(ThemePreviewColors)
        case split(light: ThemePreviewColors, dark: ThemePreviewColors)
    }

    private let mode: Mode
    private let line = Color(red: 127 / 255, green: 127 / 255, blue: 127 / 255).opacity(0.25)

    init(single colors: ThemePreviewColors) {
        self.mode = .single(colors)
    }

    init(light: ThemePreviewColors, dark: ThemePreviewColors) {
        self.mode = .split(light: light, dark: dark)
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThemeWireframe.body")
        Canvas { context, size in
            switch mode {
            case .single(let colors):
                draw(colors, in: &context, size: size)
            case .split(let light, let dark):
                // One wireframe split down the middle with a 2pt gap.
                let half = size.width / 2
                let leftWidth = max(0, half - 1)
                let rightX = half + 1
                let rightWidth = max(0, size.width - rightX)
                var left = context
                left.clip(to: Path(CGRect(x: 0, y: 0, width: leftWidth, height: size.height)))
                draw(light, in: &left, size: size)
                var right = context
                right.clip(to: Path(CGRect(x: rightX, y: 0, width: rightWidth, height: size.height)))
                draw(dark, in: &right, size: size)
            }
        }
        .accessibilityHidden(true)
    }

    private func draw(_ colors: ThemePreviewColors, in context: inout GraphicsContext, size: CGSize) {
        let w = size.width, h = size.height
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(colors.canvas))

        let sidebarWidth = w * 0.22
        context.fill(Path(CGRect(x: 0, y: 0, width: sidebarWidth, height: h)), with: .color(colors.sidebar))
        context.fill(Path(CGRect(x: sidebarWidth - 1, y: 0, width: 1, height: h)), with: .color(line))

        drawBox(in: &context, size: size, x: 0.03, y: 0.08, width: 0.16, height: 0.08, radius: 6,
                fill: colors.surface, stroke: true)
        drawBox(in: &context, size: size, x: 0.03, y: 0.22, width: 0.16, height: 0.07, radius: 6,
                fill: colors.accentSurface)
        drawBox(in: &context, size: size, x: 0.03, y: 0.32, width: 0.16, height: 0.07, radius: 6,
                fill: colors.messageSurface.opacity(0.7))
        drawBox(in: &context, size: size, x: 0.03, y: 0.42, width: 0.16, height: 0.07, radius: 6,
                fill: colors.messageSurface.opacity(0.5))
        drawBox(in: &context, size: size, x: 1 - 0.28 - 0.24, y: 0.11, width: 0.24, height: 0.09, radius: 8,
                fill: colors.messageSurface)
        drawBox(in: &context, size: size, x: 0.27, y: 0.28, width: 0.34, height: 0.05, radius: 4, fill: line)
        drawBox(in: &context, size: size, x: 0.27, y: 0.38, width: 0.26, height: 0.05, radius: 4, fill: line)

        // Composer: bottom 8%, left 26%, right 6%, 15% tall.
        let composerRect = CGRect(x: w * 0.26, y: h * (1 - 0.08 - 0.15),
                                  width: w * (1 - 0.26 - 0.06), height: h * 0.15)
        let composerPath = Path(roundedRect: composerRect, cornerRadius: 6)
        context.fill(composerPath, with: .color(colors.surface))
        context.stroke(Path(roundedRect: composerRect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 5.5),
                       with: .color(line), lineWidth: 1)

        let pillWidth = composerRect.width * 0.34
        let pillHeight = composerRect.height * 0.26
        let pillRect = CGRect(x: composerRect.minX + 4, y: composerRect.midY - pillHeight / 2,
                              width: pillWidth, height: pillHeight)
        context.fill(Path(roundedRect: pillRect, cornerRadius: pillHeight / 2), with: .color(line.opacity(0.7)))

        let actionSize = composerRect.height * 0.58
        let actionRect = CGRect(x: composerRect.maxX - 4 - actionSize, y: composerRect.midY - actionSize / 2,
                                width: actionSize, height: actionSize)
        context.fill(Path(ellipseIn: actionRect), with: .color(colors.messageAction))

        // Floating panel: right 5%, top 8%, 20% wide, 46% tall, three rows.
        let panelRect = CGRect(x: w * (1 - 0.05 - 0.20), y: h * 0.08, width: w * 0.20, height: h * 0.46)
        // Soft stacked shadow without triggering per-frame CoreAnimation Gaussian blur layers.
        context.fill(Path(roundedRect: panelRect.insetBy(dx: -1.5, dy: -1.5).offsetBy(dx: 0, dy: 2), cornerRadius: 9.5),
                     with: .color(.black.opacity(0.05)))
        context.fill(Path(roundedRect: panelRect.insetBy(dx: -0.5, dy: -0.5).offsetBy(dx: 0, dy: 1.5), cornerRadius: 8.5),
                     with: .color(.black.opacity(0.07)))
        context.fill(Path(roundedRect: panelRect, cornerRadius: 8), with: .color(colors.surface))
        context.stroke(Path(roundedRect: panelRect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 7.5),
                       with: .color(line), lineWidth: 1)

        let dots: [Color] = [Color(hex: 0x34D399), colors.messageAction, Color(hex: 0xFBBF24)]
        let rowOffsets: [CGFloat] = [0.10, 0.40, 0.70]
        let rowHeight = panelRect.height * 0.2
        let dotSize = rowHeight * 0.26
        let barWidth = panelRect.width * 0.78 * 0.52
        let barHeight = rowHeight * 0.30
        for (index, dot) in dots.enumerated() {
            let rowMidY = panelRect.minY + panelRect.height * rowOffsets[index] + rowHeight / 2
            let dotX = panelRect.minX + panelRect.width * 0.11
            context.fill(Path(ellipseIn: CGRect(x: dotX, y: rowMidY - dotSize / 2, width: dotSize, height: dotSize)),
                         with: .color(dot.opacity(0.55)))
            let barRect = CGRect(x: dotX + dotSize + 4, y: rowMidY - barHeight / 2,
                                 width: barWidth, height: barHeight)
            context.fill(Path(roundedRect: barRect, cornerRadius: min(4, barHeight / 2)), with: .color(line))
        }
    }

    private func drawBox(in context: inout GraphicsContext, size: CGSize, x: CGFloat, y: CGFloat,
                         width: CGFloat, height: CGFloat, radius: CGFloat, fill: Color, stroke: Bool = false) {
        let rect = CGRect(x: size.width * x, y: size.height * y, width: size.width * width, height: size.height * height)
        let r = min(radius, min(rect.width, rect.height) / 2)
        context.fill(Path(roundedRect: rect, cornerRadius: r), with: .color(fill))
        if stroke {
            context.stroke(Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: max(0, r - 0.5)),
                           with: .color(line), lineWidth: 1)
        }
    }
}

/// Theme cards in columns at least 256pt wide, 8pt apart.
private struct ThemeGrid: View {
    @ObservedObject var settings: AppearanceSettings
    @State private var width: CGFloat = 0

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThemeGrid.body")
        let columns = max(1, Int((width + 8) / (256 + 8)))
        let themes = T3ThemeID.allCases
        let rowCount = (themes.count + columns - 1) / columns
        VStack(alignment: .leading, spacing: 8) {
            ForEach(0..<rowCount, id: \.self) { row in
                let start = row * columns
                HStack(spacing: 8) {
                    ForEach(0..<columns, id: \.self) { column in
                        let index = start + column
                        if index < themes.count {
                            let theme = themes[index]
                            ThemeLibraryCard(theme: theme, lightActive: settings.lightTheme == theme,
                                             darkActive: settings.darkTheme == theme) { mode in
                                switch mode {
                                case .light: settings.lightTheme = theme
                                case .dark: settings.darkTheme = theme
                                default:
                                    settings.lightTheme = theme
                                    settings.darkTheme = theme
                                }
                            }
                            .frame(maxWidth: .infinity)
                        } else {
                            Color.clear.frame(maxWidth: .infinity)
                        }
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("appearance-theme-library")
    }
}

/// Theme card: light and dark preview circles (each picks the theme for that mode) above the name.
/// Clicking anywhere else uses the theme for both modes. Cards never show a selected state of their own.
private struct ThemeLibraryCard: View {
    let theme: T3ThemeID
    let lightActive: Bool
    let darkActive: Bool
    /// nil applies the theme to both modes.
    let use: (ColorScheme?) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var hovering = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThemeLibraryCard.body")
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                circle(.light, picked: lightActive)
                circle(.dark, picked: darkActive)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .frame(minHeight: 80)
            HStack(spacing: 8) {
                Text(verbatim: theme.label)
                    .t3Font(size: 14, weight: .medium)
                    .foregroundStyle(palette.foreground)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
        .background(hovering ? palette.accentFill.opacity(0.1) : palette.card.opacity(0.6),
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border.opacity(0.7)) }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture { use(nil) }
        .onHover { hovering = $0 }
        .help("Use for both light and dark")
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("Use \(theme.label) theme")) { use(nil) }
        .accessibilityLabel(Text(verbatim: theme.label))
        .accessibilityIdentifier("appearance-theme-\(theme.rawValue)")
    }

    private func circle(_ mode: ColorScheme, picked: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("ThemeLibraryCard.circle")
        let palette = T3Palette(colorScheme, t3Themes)
        let preview = ThemePreviewColors(theme: theme, dark: mode == .dark)
        return ThemePreviewCircle(colors: preview, dark: mode == .dark, picked: picked, palette: palette) { use(mode) }
            .help(mode == .light ? "Use for light mode only" : "Use for dark mode only")
            .accessibilityLabel(mode == .light ? Text("Use \(theme.label) light mode") : Text("Use \(theme.label) dark mode"))
            .accessibilityAddTraits(picked ? .isSelected : [])
            .accessibilityIdentifier("appearance-theme-\(theme.rawValue)-\(mode == .light ? "light" : "dark")")
    }
}

/// 68pt button holding a 56pt blurred-gradient circle; picked adds a 2pt ring and a sun or moon badge.
private struct ThemePreviewCircle: View {
    let colors: ThemePreviewColors
    let dark: Bool
    let picked: Bool
    let palette: T3Palette
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThemePreviewCircle.body")
        Button(action: action) {
            ZStack {
                ZStack {
                    colors.canvas
                    (dark ? Color(hex: 0x09090B) : Color.white).opacity(0.2)
                    RadialGradient(stops: [.init(color: colors.accent, location: 0),
                                           .init(color: colors.accent.opacity(dark ? 0.62 : 0.72), location: 0.30),
                                           .init(color: .clear, location: 0.68)],
                                   center: dark ? UnitPoint(x: 0.28, y: 0.78) : UnitPoint(x: 0.72, y: 0.22),
                                   startRadius: 0, endRadius: 46)
                    RadialGradient(stops: [.init(color: colors.messageAction.opacity(0.45), location: 0),
                                           .init(color: .clear, location: 0.64)],
                                   center: dark ? UnitPoint(x: 0.82, y: 0.18) : UnitPoint(x: 0.18, y: 0.82),
                                   startRadius: 0, endRadius: 46)
                }
                .frame(width: 56, height: 56)
                .clipShape(Circle())
                .overlay { Circle().strokeBorder(palette.canvas, lineWidth: 2) }
                .overlay {
                    Circle().strokeBorder(dark ? Color.white.opacity(0.14) : Color.black.opacity(0.1), lineWidth: 1)
                        .padding(2)
                }
                .background {
                    ZStack {
                        Circle()
                            .fill(Color.black.opacity(dark ? 0.14 : 0.06))
                            .offset(y: 1)
                        Circle().fill(palette.canvas)
                    }
                }
                if picked {
                    Circle().strokeBorder(palette.ring, lineWidth: 2)
                }
            }
            .frame(width: 68, height: 68)
            .overlay(alignment: .bottomTrailing) {
                if picked {
                    Image(systemName: dark ? "moon" : "sun.max")
                        .t3Font(size: 10, weight: .medium)
                        .foregroundStyle(palette.foreground)
                        .frame(width: 20, height: 20)
                        .background {
                            ZStack {
                                Circle()
                                    .fill(Color.black.opacity(0.08))
                                    .offset(y: 1)
                                Circle().fill(palette.canvas)
                            }
                        }
                        .overlay { Circle().strokeBorder(palette.border.opacity(0.7)) }
                        .padding(2)
                }
            }
            .scaleEffect(hovering && !picked ? 1.05 : 1)
            .animation(.easeOut(duration: 0.15), value: hovering)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
