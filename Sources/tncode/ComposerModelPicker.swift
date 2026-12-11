import AppKit
import Carbon
import SwiftUI

struct ComposerModelButton: View {
    @ObservedObject var model: WorkspaceModel
    let settings: ModelSettings
    let active: Bool
    let canChoose: Bool
    var identifier = "active-model"
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let provider = settings.provider
        let accountName = model.providerTitle(provider)
        let fullName = model.modelName(settings)
        let shortName = ComposerModelName.short(fullName, provider: provider)
        let current = (try? settings.validated()) ?? settings
        // As T3 Code's trigger: the level it runs at (or Thinking on or off), a lightning bolt for a faster speed,
        // Ultracode's icon while it is on, and the context window.
        let effort = model.effort(for: current)
        let options = model.modelOptions(for: current)
        let level = effort.isChoosable ? effort.selected.label : options.thinking.map { thinking in
            thinking.isOn ? String(localized: "\(thinking.label) On") : String(localized: "\(thinking.label) Off")
        }
        let mark = options.speed?.selected.mark
        let speedNote = mark.map { $0 == .ultrafast ? String(localized: "Ultrafast mode on") : String(localized: "Fast mode on") }
        let ultracode = options.ultracode?.isOn == true
        let contextWindow = options.all.first { $0.id == "contextWindow" }?.valueLabel
        let title = ([accountName, fullName, level, speedNote, ultracode ? String(localized: "Ultracode") : nil, contextWindow] as [String?])
            .compactMap { $0 }.joined(separator: " ")
        return Button(action: action) {
            HStack(spacing: 6) {
                ProviderLogoMark(provider: settings.provider)
                    .frame(width: 14, height: 14)
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
                HStack(spacing: 4) {
                    Text(verbatim: accountName)
                        .t3Font(size: 12)
                        .frame(maxWidth: 80, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                    Text(verbatim: shortName)
                        .foregroundStyle(palette.foreground.opacity(0.8))
                        .layoutPriority(1)
                    if let level {
                        Text(verbatim: level)
                    }
                    if let mark { SpeedMark(mark: mark) }
                    if ultracode { LucideIcon(.workflow, size: 12) }
                    if let contextWindow {
                        Text(verbatim: contextWindow).t3Font(size: 12, weight: .medium)
                    }
                }
                .lineLimit(1)
                .truncationMode(.tail)
            }
            .t3Font(size: 14, weight: .medium)
        }
        .accessibilityLabel("Choose model, \(title)")
        .accessibilityIdentifier(identifier)
        .buttonStyle(T3ChipButtonStyle(active: active))
        .disabled(!canChoose)
    }
}

/// The composer's model picker, laid out as T3 Code's docked picker (ProviderModelPicker with an effort
/// column): a provider rail, the searchable model list, the current model's effort levels and other options, and a
/// footer with its speeds, Ultracode and the permission mode.
struct ComposerModelPicker: View {
    static let width: CGFloat = 552
    static let height: CGFloat = 346 + footerHeight
    private static let listWidth: CGFloat = 360
    private static let effortWidth: CGFloat = 192
    private static let footerHeight: CGFloat = 45

    let providers: [ComposerModelProvider]
    let favorites: Set<ModelSettings.Identity>
    let current: ModelSettings
    let currentName: String
    let effort: ModelEffort
    /// The current model's options besides its effort.
    let options: ModelOptions
    let disabled: Bool
    let permission: ToolPermissionResolution?
    let delegatedPermissionModes: [ToolPermission]
    let permissionDisabled: Bool
    let choose: (ComposerModelOption) -> Void
    let chooseLevel: (ModelSettings.ThinkingLevel) -> Void
    let chooseOption: (String, ModelOptionValue) -> Void
    let toggleFavorite: (ModelSettings.Identity) -> Void
    let setDelegatedPermission: (ToolPermission) -> Void
    let openPermissionSettings: () -> Void
    let openSetup: (Provider) -> Void
    let close: () -> Void

    private enum Tab: Hashable {
        case favorites
        case provider(String)
    }

    @State private var query = ""
    @State private var tab: Tab
    @State private var highlight: ModelSettings.Identity?
    @FocusState private var searchFocused: Bool
    @Namespace private var rail
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.keybindings) private var keybindings

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    init(providers: [ComposerModelProvider], favorites: Set<ModelSettings.Identity>, current: ModelSettings,
         currentName: String, effort: ModelEffort, options: ModelOptions = .none, disabled: Bool,
         permission: ToolPermissionResolution? = nil, delegatedPermissionModes: [ToolPermission] = [],
         permissionDisabled: Bool = false,
         choose: @escaping (ComposerModelOption) -> Void,
         chooseLevel: @escaping (ModelSettings.ThinkingLevel) -> Void,
         chooseOption: @escaping (String, ModelOptionValue) -> Void = { _, _ in },
         toggleFavorite: @escaping (ModelSettings.Identity) -> Void,
         setDelegatedPermission: @escaping (ToolPermission) -> Void = { _ in },
         openPermissionSettings: @escaping () -> Void = {},
         openSetup: @escaping (Provider) -> Void, close: @escaping () -> Void) {
        self.providers = providers
        self.favorites = favorites
        self.current = current
        self.currentName = currentName
        self.effort = effort
        self.options = options
        self.disabled = disabled
        self.permission = permission
        self.delegatedPermissionModes = delegatedPermissionModes
        self.permissionDisabled = permissionDisabled
        self.choose = choose
        self.chooseLevel = chooseLevel
        self.chooseOption = chooseOption
        self.toggleFavorite = toggleFavorite
        self.setDelegatedPermission = setDelegatedPermission
        self.openPermissionSettings = openPermissionSettings
        self.openSetup = openSetup
        self.close = close
        // An account that still needs setup opens on its own provider.
        let active = providers.first { $0.account == current.account }
        let pickableFavorite = providers.contains { provider in
            provider.setupReason == nil && provider.options.contains { favorites.contains($0.id) }
        }
        let opensOnActive = active?.setupReason != nil || !pickableFavorite
        _tab = State(initialValue: opensOnActive ? .provider(current.account) : .favorites)
    }

    var body: some View {
        let searching = !query.trimmingCharacters(in: .whitespaces).isEmpty
        let rows = rows(searching: searching)
        let selectable = rows.filter { $0.unavailableReason == nil && !disabled }
        let highlighted = selectable.first { $0.id == highlight } ?? selectable.first
        let jumps = Dictionary(uniqueKeysWithValues: selectable.prefix(9).enumerated().compactMap { index, row in
            keybindings.label(for: KeybindingCommand.modelPickerJumps[index], in: Self.keybindingContext).map { (row.id, $0) }
        })
        let setup = searching ? nil : selectedProvider?.setupReason
        let showsRail = !searching && !providers.isEmpty
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if showsRail { providerRail }
                VStack(spacing: 0) {
                    searchField
                    if !searching, let provider = selectedProvider, let family = provider.provider.accountFamily,
                       accounts(of: family).count > 1 {
                        accountSelect(provider, family: family)
                    }
                    if !rows.isEmpty {
                        modelList(rows, highlighted: highlighted?.id, jumps: jumps, searching: searching)
                    } else if setup == nil {
                        Text(localized: emptyLabel(searching: searching))
                            .t3Font(size: 14)
                            .foregroundStyle(palette.mutedForeground)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(8)
                            .accessibilityIdentifier("composer-model-no-results")
                    }
                    if let setup, let provider = selectedProvider?.provider { setupNotice(setup, provider: provider) }
                    if rows.isEmpty { Spacer(minLength: 0) }
                }
                .frame(width: Self.listWidth - (showsRail ? 44 : 0))
                .frame(maxHeight: .infinity)
                .background(palette.muted.opacity(0.4))
                .overlay(alignment: .leading) { if showsRail { divider(vertical: true) } }
                effortColumn
            }
            .frame(maxHeight: .infinity)
            footer
        }
        .frame(width: Self.width)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
        .background(palette.dropdownGlass, in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.dropdownBorder).allowsHitTesting(false) }
        .shadow(color: .black.opacity(palette.isDark ? 0.8 : 0.55), radius: 22, y: 17)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Choose model")
        .accessibilityIdentifier("composer-model-picker")
        .defaultFocus($searchFocused, true)
        .onAppear { searchFocused = true }
        .onChange(of: query) { highlight = nil }
        .onChange(of: tab) { highlight = nil }
        .background {
            WindowKeyMonitor { event, window in
                handleKey(event, in: window, selectable: selectable, highlighted: highlighted)
            }
        }
    }

    // MARK: Rows

    private var selectedProvider: ComposerModelProvider? {
        guard case let .provider(account) = tab else { return nil }
        return providers.first { $0.account == account }
    }

    /// An account that still needs setup lists only the model the thread already uses.
    private func listed(_ provider: ComposerModelProvider) -> [ComposerModelOption] {
        provider.setupReason == nil ? provider.options : provider.options.filter { $0.id == current.identity }
    }

    private func rows(searching: Bool) -> [ComposerModelOption] {
        if searching {
            return providers.flatMap(listed).filter { $0.matches(query) }
        }
        switch tab {
        case .favorites:
            return providers.flatMap(listed).filter { favorites.contains($0.id) }
        case .provider:
            guard let provider = selectedProvider else { return [] }
            let options = listed(provider)
            return options.filter { favorites.contains($0.id) } + options.filter { !favorites.contains($0.id) }
        }
    }

    private func emptyLabel(searching: Bool) -> String {
        tab == .favorites && !searching ? "No favorites yet" : "No models found"
    }

    // MARK: Provider rail

    /// The accounts of Claude or Codex (`family`): the agent's own and the ones added in Settings › Providers.
    private func accounts(of family: Provider) -> [ComposerModelProvider] {
        providers.filter { $0.provider.accountFamily == family }
    }

    /// The account an agent's one rail button opens: the one shown, else the thread's, else the first that is ready.
    private func railTarget(in accounts: [ComposerModelProvider], family: Provider) -> ComposerModelProvider? {
        if let selectedProvider, selectedProvider.provider.accountFamily == family { return selectedProvider }
        return accounts.first { $0.account == current.account }
            ?? accounts.first { $0.setupReason == nil }
            ?? accounts.first
    }

    /// The agents, then Pi's accounts, as Settings → Providers groups them.
    private var railGroups: [[ComposerModelProvider]] {
        let entries = providers.compactMap { provider -> ComposerModelProvider? in
            guard let family = provider.provider.accountFamily else { return provider }
            let accounts = accounts(of: family)
            return provider.account == accounts.first?.account ? railTarget(in: accounts, family: family) : nil
        }
        return [entries.filter { $0.provider.isAgent }, entries.filter { !$0.provider.isAgent }].filter { !$0.isEmpty }
    }

    private var providerRail: some View {
        ScrollView(.vertical) {
            VStack(spacing: 4) {
                railButton(.favorites, help: "Favorites", identifier: "composer-model-favorites") {
                    Image(systemName: "star.fill")
                        .t3Font(size: 16)
                        .foregroundStyle(palette.foreground)
                }
                ForEach(Array(railGroups.enumerated()), id: \.offset) { _, group in
                    Rectangle().fill(palette.border.opacity(0.7)).frame(height: 1).accessibilityHidden(true)
                    ForEach(group, id: \.railID) { provider in
                        railButton(.provider(provider.account), help: railHelp(provider),
                                   identifier: "composer-model-provider-\(provider.railID)") {
                            ProviderGlyph(provider: provider.provider, size: 20)
                                .foregroundStyle(palette.foreground)
                        }
                    }
                }
            }
            .padding(4)
            .animation(.easeOut(duration: 0.2), value: tab)
        }
        .scrollIndicators(.never)
        .frame(width: 44)
        .frame(maxHeight: .infinity)
        .background(palette.muted.opacity(0.3))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Providers")
    }

    private func railHelp(_ provider: ComposerModelProvider) -> String {
        let title = provider.provider.accountFamily.flatMap { accounts(of: $0).count > 1 ? $0.label : nil } ?? provider.title
        if let reason = provider.setupReason {
            return String(localized: "\(title): Not ready. \(reason)")
        }
        return title
    }

    private func railButton(_ target: Tab, help: String, identifier: String, disabled: Bool = false,
                            @ViewBuilder icon: () -> some View) -> some View {
        let selected = tab == target
        return Button {
            tab = target
            searchFocused = true
        } label: {
            icon()
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(RailButtonStyle(palette: palette))
        .overlay(alignment: .trailing) {
            if selected {
                Capsule().fill(palette.primary)
                    .frame(width: 3, height: 20)
                    .matchedGeometryEffect(id: "selected-provider", in: rail)
                    .allowsHitTesting(false)
            }
        }
        .opacity(disabled ? 0.5 : 1)
        .disabled(disabled)
        .help(Text(localized: help))
        .accessibilityLabel(Text(localized: help))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    // MARK: Search and list

    private func accountSelect(_ provider: ComposerModelProvider, family: Provider) -> some View {
        let accounts = accounts(of: family)
        let selection = Binding(get: { provider.account }, set: { account in
            tab = .provider(account)
            searchFocused = true
        })
        return HStack(spacing: 8) {
            Text("Account")
                .t3Font(size: 12)
                .foregroundStyle(palette.mutedForeground)
                .accessibilityHidden(true)
            T3Select("Account", selection: selection, options: accounts.map { ($0.account, $0.title) },
                     align: .start, expands: true, verbatim: true, nativeAccessibility: false,
                     optionIdentifier: { "composer-model-\(family.rawValue)-account-\($0)" })
                .disabled(accounts.count < 2)
                .accessibilityIdentifier("composer-model-\(family.rawValue)-account")
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    private var searchField: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .t3Font(size: 13)
                .foregroundStyle(palette.mutedForeground.opacity(0.55))
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            TextField("Search models…", text: $query)
                .textFieldStyle(.plain)
                .t3Font(size: 14)
                .focused($searchFocused)
                .accessibilityIdentifier("composer-model-search")
                .submitScope()
        }
        .frame(height: 26)
        .padding(.bottom, 6)
        .overlay(alignment: .bottom) {
            Rectangle().fill(searchFocused ? palette.ring : palette.border.opacity(0.7)).frame(height: 1)
        }
        .offset(y: -1)
        .padding(.horizontal, 12)
        .padding(.top, 10)
    }

    private func modelList(_ rows: [ComposerModelOption], highlighted: ModelSettings.Identity?,
                           jumps: [ModelSettings.Identity: String], searching: Bool) -> some View {
        // Across providers, a model of an agent with several accounts says which account it is on.
        let severalAccounts = searching || tab == .favorites
            ? [Provider.claude, .codex].filter { accounts(of: $0).count > 1 } : []
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(rows) { option in
                        row(option, highlighted: highlighted == option.id, jump: jumps[option.id],
                            starOnHover: tab == .favorites && !searching,
                            accountName: option.settings.provider.accountFamily.map(severalAccounts.contains) == true
                                ? option.detail : nil)
                            .id(option.id)
                    }
                }
                .padding(.vertical, 6)
                .padding(.leading, 8)
                .padding(.trailing, 1)
            }
            .scrollIndicators(.automatic)
            .onChange(of: highlight) { _, id in
                if let id { reader.scrollTo(id) }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func row(_ option: ComposerModelOption, highlighted: Bool, jump: String?, starOnHover: Bool,
                     accountName: String?) -> some View {
        let favorite = favorites.contains(option.id)
        let selected = option.id == current.identity
        let reason = disabled ? String(localized: "Model picker is disabled") : option.unavailableReason
        return ZStack(alignment: .trailing) {
            Button { choose(option) } label: {
                HStack(spacing: 8) {
                    ProviderGlyph(provider: option.settings.provider, size: 16)
                        .foregroundStyle(palette.foreground)
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(option.name)
                                .t3Font(size: 14)
                                .foregroundStyle(palette.foreground)
                            if let accountName {
                                Text(verbatim: accountName)
                                    .t3Font(size: 12)
                                    .foregroundStyle(palette.mutedForeground)
                            }
                        }
                        .lineLimit(1)
                        .truncationMode(.tail)
                        if selected {
                            Image(systemName: "checkmark")
                                .t3Font(size: 10, weight: .semibold)
                                .foregroundStyle(palette.mutedForeground)
                                .frame(width: 14, height: 14)
                                .accessibilityHidden(true)
                        }
                        if option.unavailableReason != nil { UnavailableBadge(palette: palette) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Room for the star and shortcut that sit over the row.
                    Color.clear.frame(width: jump == nil ? 24 : 54, height: 1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, accountName == nil ? 0 : 2)
                .frame(minHeight: 32)
                .background(highlighted ? palette.itemHighlight : .clear, in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(reason != nil)
            .opacity(reason != nil ? 0.64 : 1)
            .help(reason.map { Text(localized: $0) } ?? Text(verbatim: ""))
            .accessibilityLabel(Text(verbatim: "\(option.name), \(accountName ?? option.settings.provider.label)"))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier(option.accessibilityID)
            HStack(spacing: 6) {
                let label = favorite ? "Remove from favorites" : "Add to favorites"
                Button { toggleFavorite(option.id) } label: {
                    Image(systemName: favorite ? "star.fill" : "star")
                        .t3Font(size: 11)
                        .foregroundStyle(favorite ? palette.warning : palette.mutedForeground)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(favorite && !starOnHover || highlighted ? 1 : 0)
                .disabled(reason != nil)
                .help(Text(localized: label))
                .accessibilityLabel(Text(localized: label))
                .accessibilityIdentifier("composer-model-favorite-\(option.settings.provider.rawValue)-\(option.settings.model)")
                if let jump { T3Kbd(jump).accessibilityHidden(true) }
            }
            .padding(.trailing, 8)
        }
        .onHover { if $0, reason == nil { highlight = option.id } }
    }

    private func setupNotice(_ reason: String, provider: Provider) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(localized: reason)
                .foregroundStyle(palette.mutedForeground)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open provider setup") { openSetup(provider) }
                .buttonStyle(InlineLinkButtonStyle(palette: palette))
                .accessibilityIdentifier("composer-model-provider-setup")
        }
        .t3Font(size: 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
        .padding(8)
        .overlay(alignment: .top) { divider(vertical: false) }
    }

    // MARK: Effort column

    /// T3 Code's heading: the effort's own name, Options when the model has only other options.
    private var effortTitle: String {
        if !effort.isChoosable, let thinking = options.thinking { return thinking.label }
        return !effort.isChoosable && !options.others.isEmpty ? String(localized: "Options") : String(localized: "Effort")
    }

    private var effortColumn: some View {
        let hasEffort = effort.isChoosable || options.thinking != nil
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(verbatim: effortTitle).foregroundStyle(palette.mutedForeground)
                Spacer(minLength: 0)
                Text(currentName)
                    .t3Font(size: 12)
                    .foregroundStyle(palette.mutedForeground)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .t3Font(size: 14)
            .frame(height: 26)
            .padding(.bottom, 6)
            .overlay(alignment: .bottom) { divider(vertical: false) }
            .offset(y: -1)
            .padding(.horizontal, 12)
            .padding(.top, 10)
            ScrollView {
                VStack(spacing: 2) {
                    if effort.isChoosable {
                        ForEach(effort.levels) { level in
                            columnRow(level.label, selected: effort.selected == level, isDefault: effort.defaultLevel == level,
                                      identifier: "composer-model-effort-\(level.rawValue)") { chooseLevel(level) }
                            .help(level == .persistent
                                  ? Text("Codex can work for hours on one request and may use more tokens.")
                                  : Text(verbatim: ""))
                        }
                    } else if let thinking = options.thinking {
                        // A model whose effort is Thinking on or off, as T3 Code lists it.
                        ForEach([true, false], id: \.self) { on in
                            columnRow(on ? String(localized: "On") : String(localized: "Off"), selected: thinking.isOn == on,
                                      isDefault: false, identifier: "composer-model-option-\(thinking.id)-\(on)") {
                                chooseOption(thinking.id, .flag(on))
                            }
                        }
                    } else if options.others.isEmpty {
                        Text("No effort levels")
                            .t3Font(size: 14)
                            .foregroundStyle(palette.mutedForeground)
                            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                            .padding(.horizontal, 8)
                    }
                    if !options.others.isEmpty {
                        VStack(spacing: 2) {
                            ForEach(options.others) { option in
                                if option.isSwitch { switchRow(option) } else { selectRow(option) }
                            }
                        }
                        .padding(.top, hasEffort ? 4 : 0)
                        .overlay(alignment: .top) { if hasEffort { divider(vertical: false) } }
                        .padding(.top, hasEffort ? 4 : 0)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 10)
                .padding(.bottom, 6)
            }
            .scrollIndicators(.never)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Effort")
        }
        .frame(width: Self.effortWidth)
        .frame(maxHeight: .infinity)
        .background(palette.muted.opacity(0.4))
        .overlay(alignment: .leading) { divider(vertical: true) }
    }

    private func columnRow(_ label: String, selected: Bool, isDefault: Bool, identifier: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(verbatim: label)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if selected {
                    Image(systemName: "checkmark")
                        .t3Font(size: 10, weight: .semibold)
                        .frame(width: 14, height: 14)
                        .accessibilityHidden(true)
                } else if isDefault {
                    // T3 Code marks the default level only while another one is chosen.
                    Text("Default")
                        .t3Font(size: 12)
                        .foregroundStyle(palette.mutedForeground.opacity(0.7))
                        .lineLimit(1)
                }
            }
            .t3Font(size: 14)
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, 8)
            .frame(height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(ColumnRowStyle(palette: palette))
        .disabled(disabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    /// T3 Code's option label: the option's name over its value.
    private func optionLabel(_ option: ModelOptions.Option) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: option.label)
                .t3Font(size: 12)
                .foregroundStyle(palette.mutedForeground)
            Text(verbatim: option.valueLabel)
                .t3Font(size: 14)
                .foregroundStyle(palette.foreground)
        }
        .lineLimit(1)
        .truncationMode(.tail)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// An option turned on or off with a switch, under the effort levels. The whole row flips it, as T3 Code's label
    /// around the switch does.
    private func switchRow(_ option: ModelOptions.Option) -> some View {
        Button { chooseOption(option.id, .flag(!option.isOn)) } label: {
            HStack(spacing: 8) {
                optionLabel(option)
                Toggle("", isOn: .constant(option.isOn))
                    .toggleStyle(T3SwitchStyle(small: true))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(ColumnRowStyle(palette: palette))
        .disabled(disabled)
        .help(option.descriptor.description.map { Text(verbatim: $0) } ?? Text(verbatim: ""))
        .accessibilityLabel(Text(verbatim: "\(option.label): \(option.valueLabel)"))
        .accessibilityAddTraits(option.isOn ? [.isToggle, .isSelected] : .isToggle)
        .accessibilityIdentifier("composer-model-option-\(option.id)")
    }

    /// An option with several values, under the effort levels; its values open beside the picker.
    private func selectRow(_ option: ModelOptions.Option) -> some View {
        T3MenuButton(placement: T3PopupPlacement(side: .trailing, align: .start, sideOffset: 6), items: {
            option.choices.map { choice in
                .radio(choice.label, verbatim: true, subtitle: choice.detail,
                       badge: choice.isDefault ? String(localized: "Default") : nil,
                       selected: option.value == .choice(choice.id), check: true,
                       identifier: "composer-model-option-\(option.id)-\(choice.id)") {
                    chooseOption(option.id, .choice(choice.id))
                }
            }
        }) { open in
            HStack(spacing: 8) {
                optionLabel(option)
                LucideIcon(.chevronRight, size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .padding(.trailing, -4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(minHeight: 32)
            .background(open ? palette.itemHighlight : .clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(ColumnRowStyle(palette: palette))
        .disabled(disabled)
        .help(option.descriptor.description.map { Text(verbatim: $0) } ?? Text(verbatim: ""))
        .accessibilityLabel(Text(verbatim: "\(option.label): \(option.valueLabel)"))
        .accessibilityIdentifier("composer-model-option-\(option.id)")
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            if let speed = options.speed { speedControl(speed) }
            if let ultracode = options.ultracode { ultracodeToggle(ultracode) }
            Spacer(minLength: 0)
            if let permission {
                permissionControl(permission)
                    .buttonStyle(.plain)
                    .fixedSize()
                    .disabled(permissionDisabled)
                    .accessibilityLabel(Text("Permissions: \(permission.label)"))
                    .accessibilityIdentifier("composer-model-permissions")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: Self.footerHeight)
        .background(palette.muted.opacity(0.4))
        .overlay(alignment: .top) { divider(vertical: false) }
    }

    @ViewBuilder
    private func permissionControl(_ permission: ToolPermissionResolution) -> some View {
        if permission.source == .delegated {
            T3MenuButton(placement: T3PopupPlacement(side: .top, align: .end), items: {
                [.label(permission.source.title)] + delegatedPermissionModes.map { mode in
                    .radio(mode.title, verbatim: true, icon: .lucide(mode.t3Glyph), selected: mode == permission.mode,
                           check: true, identifier: "composer-model-permission-\(mode.rawValue)") {
                        setDelegatedPermission(mode)
                    }
                }
            }) { open in
                permissionLabel(permission, open: open)
            }
        } else {
            Button(action: openPermissionSettings) {
                permissionLabel(permission, open: false)
            }
        }
    }

    private func permissionLabel(_ permission: ToolPermissionResolution, open: Bool) -> some View {
        HStack(spacing: 6) {
            LucideIcon(permission.mode.t3Glyph, size: 14)
            Text(verbatim: permission.label)
            if permission.source == .delegated { LucideIcon(.chevronUp, size: 12) }
        }
        .t3Font(size: 12)
        .foregroundStyle(open ? palette.foreground : palette.mutedForeground)
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(open ? palette.accentFill : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(RoundedRectangle(cornerRadius: 6))
    }

    /// T3 Code's speed radio group: Standard and the model's faster tiers, each described in its tooltip.
    private func speedControl(_ speed: ModelSpeed) -> some View {
        HStack(spacing: 0) {
            ForEach(speed.tiers) { tier in
                let checked = tier.id == speed.selected.id
                Button { chooseOption(speed.optionID, tier.value) } label: {
                    HStack(spacing: 4) {
                        if let mark = tier.mark { SpeedMark(mark: mark) }
                        Text(verbatim: tier.label).lineLimit(1)
                    }
                    .t3Font(size: 12)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(FooterSegmentStyle(palette: palette, checked: checked,
                                                first: tier.id == speed.tiers.first?.id,
                                                last: tier.id == speed.tiers.last?.id))
                .disabled(disabled)
                .help(tier.detail.map { Text(verbatim: $0) } ?? Text(verbatim: ""))
                .accessibilityLabel(Text(verbatim: tier.label))
                .accessibilityAddTraits(checked ? .isSelected : [])
                .accessibilityIdentifier("composer-model-speed-\(tier.id)")
            }
        }
        .padding(2)
        .background(palette.input.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Speed")
        .accessibilityIdentifier("composer-model-speed")
    }

    /// T3 Code's Ultracode button beside the speeds: pressed while it is on.
    private func ultracodeToggle(_ option: ModelOptions.Option) -> some View {
        Button { chooseOption(option.id, .flag(!option.isOn)) } label: {
            HStack(spacing: 4) {
                LucideIcon(.workflow, size: 12)
                Text(verbatim: option.label).lineLimit(1)
            }
            .t3Font(size: 12)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(FooterSegmentStyle(palette: palette, checked: option.isOn, first: true, last: true))
        .padding(2)
        .background(palette.input.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        .fixedSize()
        .disabled(disabled)
        .accessibilityAddTraits(option.isOn ? .isSelected : [])
        .accessibilityIdentifier("composer-model-option-\(option.id)")
    }

    private func divider(vertical: Bool) -> some View {
        Rectangle()
            .fill(palette.border.opacity(0.7))
            .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
            .allowsHitTesting(false)
    }

    // MARK: Keyboard

    /// What keybindings' `when` clauses see while the picker has the keys.
    static let keybindingContext = KeybindingContext(modelPickerOpen: true)

    private func handleKey(_ event: NSEvent, in window: NSWindow, selectable: [ComposerModelOption],
                           highlighted: ComposerModelOption?) -> Bool {
        guard (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        switch keybindings.command(for: event, in: Self.keybindingContext) {
        case .modelPickerPreviousProvider?:
            switchProvider(by: -1)
            return true
        case .modelPickerNextProvider?:
            switchProvider(by: 1)
            return true
        case let command? where command.isModelPickerJump:
            guard let index = command.jumpIndex else { return false }
            if index < selectable.count, !event.isARepeat { choose(selectable[index]) }
            return true
        default: break
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch Int(event.keyCode) {
        case kVK_Escape where modifiers.isEmpty:
            if !event.isARepeat { close() }
            return true
        case kVK_UpArrow, kVK_DownArrow:
            let step = Int(event.keyCode) == kVK_UpArrow ? -1 : 1
            guard modifiers.isEmpty, searchFocused, let highlighted,
                  let index = selectable.firstIndex(where: { $0.id == highlighted.id }) else { return false }
            highlight = selectable[(index + step + selectable.count) % selectable.count].id
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            guard modifiers.isEmpty, searchFocused else { return false }
            if let highlighted, !event.isARepeat { choose(highlighted) }
            return true
        default:
            return false
        }
    }

    private func switchProvider(by step: Int) {
        let tabs = [Tab.favorites] + railGroups.flatMap { $0 }.map { .provider($0.account) }
        let index = tabs.firstIndex(of: tab).map { ($0 + step + tabs.count) % tabs.count } ?? (step > 0 ? 0 : tabs.count - 1)
        query = ""
        tab = tabs[index]
        searchFocused = true
    }
}

private extension ComposerModelProvider {
    var railID: String { provider.accountFamily?.rawValue ?? account }
}

/// The provider's logo, as T3 Code's picker shows it.
private struct ProviderGlyph: View {
    let provider: Provider
    let size: CGFloat

    var body: some View {
        ProviderLogoMark(provider: provider)
            .frame(width: size * 0.8, height: size * 0.8)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// T3 Code's speed mark: a filled lightning bolt for Fast, and a second one behind it for Ultrafast.
struct SpeedMark: View {
    let mark: ModelSpeed.Tier.Mark
    var size: CGFloat = 12

    var body: some View {
        switch mark {
        case .fast:
            bolt(outlined: true)
        case .ultrafast:
            ZStack(alignment: .leading) {
                LucideIcon(.zap, size: size).offset(x: size / 4)
                // The front bolt cuts a gap into the one behind it.
                LucideShape(glyph: .zap)
                    .stroke(style: StrokeStyle(lineWidth: size / 6, lineCap: .round, lineJoin: .round))
                    .frame(width: size, height: size)
                    .blendMode(.destinationOut)
                bolt(outlined: false)
            }
            .frame(width: size * 1.25, height: size, alignment: .leading)
            .compositingGroup()
            .accessibilityHidden(true)
        }
    }

    private func bolt(outlined: Bool) -> some View {
        ZStack {
            LucideShape(glyph: .zap).fill()
            if outlined { LucideIcon(.zap, size: size) }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct FooterSegmentStyle: ButtonStyle {
    let palette: T3Palette
    let checked: Bool
    let first: Bool
    let last: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: first ? 6 : 0, bottomLeadingRadius: first ? 6 : 0,
                                           bottomTrailingRadius: last ? 6 : 0, topTrailingRadius: last ? 6 : 0)
        configuration.label
            .foregroundStyle(checked || hovering && isEnabled ? palette.foreground : palette.mutedForeground)
            .background(checked ? palette.input.opacity(0.72) : .clear, in: shape)
            .opacity(isEnabled ? 1 : 0.64)
            .onHover { hovering = $0 }
    }
}

private struct UnavailableBadge: View {
    let palette: T3Palette

    var body: some View {
        Text("Unavailable")
            .t3Font(size: 10, weight: .medium)
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, 3)
            .frame(minHeight: 16)
            .background(palette.isDark ? palette.input.opacity(0.32) : palette.canvas, in: RoundedRectangle(cornerRadius: 4))
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(palette.input) }
            .fixedSize()
    }
}

private struct RailButtonStyle: ButtonStyle {
    let palette: T3Palette
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(hovering && isEnabled ? palette.foreground.opacity(0.1) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .onHover { hovering = $0 }
    }
}

private struct ColumnRowStyle: ButtonStyle {
    let palette: T3Palette
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(hovering && isEnabled ? palette.itemHighlight : .clear, in: RoundedRectangle(cornerRadius: 4))
            .opacity(isEnabled ? 1 : 0.64)
            .onHover { hovering = $0 }
    }
}

/// T3 Code's InlineButton: medium text that underlines on hover.
private struct InlineLinkButtonStyle: ButtonStyle {
    let palette: T3Palette
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .t3Font(size: 12, weight: .medium)
            .foregroundStyle(palette.foreground)
            .underline(hovering)
            .onHover { hovering = $0 }
    }
}
