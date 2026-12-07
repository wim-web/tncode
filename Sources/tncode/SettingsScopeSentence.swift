import SwiftUI

/// "Applying settings for [project ▾] on [machine ▾]" at the top of scoped settings pages (T3 Code's
/// SettingsScopeSentence). tncode has one machine, so its menu holds only this Mac.
struct SettingsScopeSentence: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var request: SettingsRequest
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SettingsScopeSentence.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let projects = model.projects
        let selected = projects.first { $0.id == request.projectID }
        // Word order differs by language (Japanese reads "[project]の設定を [machine]に適用中").
        let parts = (beforeProject: String(localized: "settings.scope.beforeProject", defaultValue: "Applying settings for"),
                     afterProject: String(localized: "settings.scope.afterProject", defaultValue: ""),
                     beforeEnvironment: String(localized: "settings.scope.beforeEnvironment", defaultValue: "on"),
                     afterEnvironment: String(localized: "settings.scope.afterEnvironment", defaultValue: ""))
        HStack(spacing: 6) {
            if !parts.beforeProject.isEmpty { Text(verbatim: parts.beforeProject) }
            SettingsScopeMenu(
                label: selected?.title ?? (request.projectID == nil ? String(localized: "All projects")
                                                                   : String(localized: "Unavailable project")),
                accessibility: "Project scope", search: "Search projects",
                icon: { if let selected { ProjectIconView(icon: selected.icon, size: 14, projectName: selected.title) } },
                options: [.init(value: nil, label: String(localized: "All projects"))] + projects.map { project in
                    .init(value: project.id, label: project.title,
                          icon: .view(AnyView(ProjectIconView(icon: project.icon, size: 14, projectName: project.title))))
                },
                selection: request.projectID,
                separatorAfterFirst: true
            ) { request.selectProject($0) }
            .accessibilityIdentifier("settings-scope-project")
            if !parts.afterProject.isEmpty { Text(verbatim: parts.afterProject) }
            if !parts.beforeEnvironment.isEmpty { Text(verbatim: parts.beforeEnvironment) }
            SettingsScopeMenu(
                label: ProviderEnvironment.label, accessibility: "Environment scope", search: "Search environments",
                icon: { LucideIcon(.laptop, size: 14) },
                options: [.init(value: nil, label: ProviderEnvironment.label, icon: .lucide(.laptop))],
                selection: nil, separatorAfterFirst: false
            ) { _ in }
            .accessibilityIdentifier("settings-scope-environment")
            if !parts.afterEnvironment.isEmpty { Text(verbatim: parts.afterEnvironment) }
            Spacer(minLength: 0)
        }
        .t3Font(size: 14)
        .foregroundStyle(palette.mutedForeground)
        .padding(.horizontal, 16)
    }
}

/// ScopeMenu: an outline sm trigger (28pt, max 288pt) with a chevron. It opens a 288pt radio menu whose chosen
/// row carries a check, or, past six choices, a 320pt searchable list.
private struct SettingsScopeMenu<Icon: View>: View {
    struct Option {
        let value: UUID?
        let label: String
        var icon: T3MenuItem.Icon?
    }

    let label: String
    let accessibility: String
    let search: String
    @ViewBuilder let icon: Icon
    let options: [Option]
    let selection: UUID?
    let separatorAfterFirst: Bool
    let choose: (UUID?) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    init(label: String, accessibility: String, search: String, @ViewBuilder icon: () -> Icon, options: [Option],
         selection: UUID?, separatorAfterFirst: Bool, choose: @escaping (UUID?) -> Void) {
        self.label = label
        self.accessibility = accessibility
        self.search = search
        self.icon = icon()
        self.options = options
        self.selection = selection
        self.separatorAfterFirst = separatorAfterFirst
        self.choose = choose
    }

    private var searchable: Bool { options.count - (separatorAfterFirst ? 1 : 0) > 6 }

    private var items: [T3MenuItem] {
        var items: [T3MenuItem] = []
        for (index, option) in options.enumerated() {
            items.append(.radio(option.label, verbatim: true, icon: option.icon, selected: option.value == selection,
                                check: true) { choose(option.value) })
            if index == 0 && separatorAfterFirst && options.count > 1 && !searchable { items.append(.separator) }
        }
        return items
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SettingsScopeMenu.body")
        let palette = T3Palette(colorScheme, t3Themes)
        T3MenuButton(placement: T3PopupPlacement(align: .start), style: searchable ? .combobox : .menu,
                     width: searchable ? 320 : 296, searchPrompt: searchable ? search : nil, items: { items }) { open in
            HStack(spacing: 6) {
                icon
                Text(verbatim: label).lineLimit(1).truncationMode(.tail)
                LucideIcon(.chevronDown, size: 14)
                    .foregroundStyle(palette.mutedForeground.opacity(0.7))
                    .padding(.trailing, -2)
            }
            .t3Font(size: 14, weight: .medium)
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, 9)
            .frame(height: 28)
            .frame(maxWidth: 288)
            .background(open ? palette.accentFill : palette.outlineFill, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.outlineBorder) }
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(Text("\(NSLocalizedString(accessibility, comment: "")): \(label)"))
    }
}
