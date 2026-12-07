import SwiftUI

/// Which accounts show in the sidebar's limits row, kept in one `@AppStorage` string: "" shows every
/// signed-in account, "-" shows none, and anything else lists provider raw values separated by commas.
struct SidebarLimitsSelection: Equatable {
    static let storageKey = "sidebarLimits"
    private static let none = "-"

    private(set) var stored: String

    init(stored: String) { self.stored = stored }

    var isDefault: Bool { stored.isEmpty }
    var showsNothing: Bool { stored == Self.none }

    /// Earlier builds stored "provider/window" keys; the provider part still names the account.
    private var providers: Set<String> {
        showsNothing ? [] : Set(stored.split(separator: ",").map { String($0.split(separator: "/").first ?? $0) })
    }

    /// The accounts to show, in Settings › Providers order.
    func shown(in readings: [ProviderLimits]) -> [ProviderLimits] {
        isDefault ? readings : readings.filter { providers.contains($0.provider.rawValue) }
    }

    func shows(_ provider: Provider, in readings: [ProviderLimits]) -> Bool {
        shown(in: readings).contains { $0.provider == provider }
    }

    /// Changes one account. Choices for accounts that are not read right now are kept.
    mutating func set(_ provider: Provider, visible: Bool, in readings: [ProviderLimits]) {
        var next = Set(shown(in: readings).map(\.provider.rawValue)).union(isDefault ? [] : providers)
        if visible { next.insert(provider.rawValue) } else { next.remove(provider.rawValue) }
        stored = next.isEmpty ? Self.none : next.sorted().joined(separator: ",")
    }

    /// The checkbox menu shared by Settings › Appearance and the row's right-click.
    static func menuItems(_ stored: Binding<String>, readings: [ProviderLimits]) -> [T3MenuItem] {
        let selection = SidebarLimitsSelection(stored: stored.wrappedValue)
        let rows: [T3MenuItem] = readings.map { reading in
            .checkbox(reading.accountName, verbatim: true, checked: selection.shows(reading.provider, in: readings),
                      identifier: "sidebar-limit-\(reading.provider.rawValue)") {
                var next = SidebarLimitsSelection(stored: stored.wrappedValue)
                next.set(reading.provider, visible: !next.shows(reading.provider, in: readings), in: readings)
                stored.wrappedValue = next.stored
            }
        }
        return [.label("Show in sidebar")]
            + (rows.isEmpty ? [.item("No limits have been read yet.", disabled: true) {}] : rows)
            + [.separator, .item("Reset to default", disabled: selection.isDefault, identifier: "sidebar-limits-reset") {
                stored.wrappedValue = ""
            }]
    }
}

extension ProviderLimitsStore {
    /// The readings in Settings › Providers order.
    var readings: [ProviderLimits] {
        let named = limits.values.filter { $0.provider.isNamedClaudeAccount }.sorted {
            let order = $0.accountName.localizedStandardCompare($1.accountName)
            return order == .orderedSame ? $0.provider.rawValue < $1.provider.rawValue : order == .orderedAscending
        }
        let order = Provider.agentInstances.flatMap { $0 == .claude ? [$0] + named.map(\.provider) : [$0] }
        return (order + Provider.legacyPiInstances).compactMap { limits[$0] }
    }
}

extension ProviderLimits {
    /// The double ring's windows: the 5-hour window outside, the weekly allowance (or the monthly one) inside.
    var ringWindows: (outer: ProviderLimitWindow?, inner: ProviderLimitWindow?) {
        let general = windows.filter { $0.model == nil }
        let outer = general.first { $0.kind == .session }
        let inner = general.first { $0.kind == .weekly } ?? general.first { $0.kind == .monthly }
            ?? general.first { $0.id != outer?.id }
        return (outer, inner)
    }

    /// "Claude: 5h 72% · Week 41%", for the row's tooltip.
    var ringSummary: String {
        let parts = windows.map { "\($0.shortTitle) \($0.remainingPercent)%" }
        return accountName + ": " + (failure?.message(for: provider) ?? parts.joined(separator: " · "))
    }
}

/// The limits row above the sidebar footer: one double ring per chosen account (5 hours outside, the week
/// inside). Selecting it shows every window with the time until it resets; right-click chooses the accounts.
/// While it shows, the limits are checked every five minutes, after a reply and when the details open.
struct SidebarLimitsRow: View {
    @ObservedObject var store: ProviderLimitsStore
    @Binding var stored: String
    let running: Bool
    let refresh: () -> Void
    let openUsage: () -> Void
    let chooseLimits: () -> Void
    @State private var showingDetails = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarLimitsRow.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let selection = SidebarLimitsSelection(stored: stored)
        let shown = selection.shown(in: store.readings)
        // The container stays when nothing shows, so the first reading still starts.
        VStack(spacing: 0) {
            if !shown.isEmpty {
                Rectangle().fill(palette.border).frame(height: 1)
                Button { showingDetails.toggle() } label: {
                    HStack(spacing: 4) {
                        ForEach(shown, id: \.provider) { reading in
                            SidebarLimitDoubleRing(reading: reading)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(T3SidebarRowButtonStyle())
                .help(shown.map(\.ringSummary).joined(separator: "\n"))
                .accessibilityLabel("Usage limits")
                .accessibilityValue(Text(verbatim: shown.map(\.ringSummary).joined(separator: ", ")))
                .accessibilityAddTraits(showingDetails ? .isSelected : [])
                .accessibilityIdentifier("sidebar-limits-row")
                .t3Popup(isPresented: $showingDetails, placement: T3PopupPlacement(side: .top, align: .start)) {
                    SidebarLimitsDetails(readings: shown)
                        .t3PopupSurface()
                }
                .contextMenu {
                    Button("Choose limits…", action: chooseLimits)
                    Button("Open Usage", action: openUsage)
                }
                .padding(.horizontal, 8)
                .padding(.top, 4)
            }
        }
        .task(id: selection.showsNothing) {
            guard !selection.showsNothing else { return }
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .seconds(ProviderLimitsStore.pollInterval))
            }
        }
        .onChange(of: running) { _, running in
            if !running, !selection.showsNothing { refresh() }
        }
        .onChange(of: showingDetails) { _, open in
            if open { refresh() }
        }
    }
}

/// The details above the limits row: per account, each window's share left and the time until it resets.
struct SidebarLimitsDetails: View {
    let readings: [ProviderLimits]
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarLimitsDetails.body")
        let palette = T3Palette(colorScheme, t3Themes)
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 10) {
                ForEach(readings, id: \.provider) { reading in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            ProviderLogoMark(provider: reading.provider).frame(width: 12, height: 12)
                            Text(verbatim: reading.title)
                                .fontWeight(.semibold)
                        }
                        if let failure = reading.failure {
                            Text(failure.message(for: reading.provider))
                                .foregroundStyle(palette.mutedForeground)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(reading.windows) { window in
                            HStack(spacing: 6) {
                                SidebarLimitRing(window: window, color: reading.provider.limitsColor(palette))
                                Text(verbatim: window.shortTitle)
                                    .foregroundStyle(palette.mutedForeground)
                                Text(verbatim: "\(window.remainingPercent)%")
                                    .fontWeight(.semibold)
                                    .monospacedDigit()
                                Spacer(minLength: 12)
                                if let resetsAt = window.resetsAt {
                                    let seconds = resetsAt.timeIntervalSince(context.date)
                                    Text(seconds > 0 ? String(localized: "\(ProviderLimitWindow.duration(seconds)) to reset")
                                                     : String(localized: "Resets momentarily"))
                                        .foregroundStyle(palette.mutedForeground)
                                        .monospacedDigit()
                                }
                            }
                            .opacity(reading.failure == nil ? 1 : 0.5)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Text(verbatim: reading.accountName + " · " + window.title))
                            .accessibilityValue(Text(verbatim: window.summary(at: context.date)))
                            .accessibilityIdentifier("sidebar-limit-\(reading.provider.rawValue)-\(window.id)")
                        }
                    }
                }
            }
            .t3Font(size: 12)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: 248, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sidebar-limits-details")
    }
}

/// One account as two rings: the 5-hour window outside and the weekly (or monthly) allowance inside, with
/// the provider's mark in the middle. A window the account does not report shows as a dotted track.
struct SidebarLimitDoubleRing: View {
    let reading: ProviderLimits
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarLimitDoubleRing.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let (outer, inner) = reading.ringWindows
        ZStack {
            arc(outer, palette: palette)
            arc(inner, palette: palette).padding(4.5)
            ProviderLogoMark(provider: reading.provider)
                .frame(width: 6, height: 6)
                .foregroundStyle(palette.sidebarIcon)
        }
        .frame(width: 22, height: 22)
        .padding(.horizontal, 3)
        .opacity(reading.failure == nil ? 1 : 0.5)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func arc(_ window: ProviderLimitWindow?, palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarLimitDoubleRing.arc")
        let width: CGFloat = 2
        if let window {
            let share = CGFloat(window.remainingPercent) / 100
            ZStack {
                Circle().inset(by: width / 2).stroke(palette.sidebarMuted.opacity(0.25), lineWidth: width)
                if share > 0 {
                    Circle().inset(by: width / 2)
                        .trim(from: 0, to: share)
                        .stroke(window.remainingPercent <= 10 ? palette.destructive : reading.provider.limitsColor(palette),
                                style: StrokeStyle(lineWidth: width, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
        } else {
            Circle().inset(by: width / 2)
                .stroke(palette.sidebarMuted.opacity(0.18), style: StrokeStyle(lineWidth: width, dash: [1.5, 2]))
        }
    }
}

/// A single small ring for one window, as the details list draws it.
struct SidebarLimitRing: View {
    let window: ProviderLimitWindow
    let color: Color
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarLimitRing.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let share = CGFloat(window.remainingPercent) / 100
        ZStack {
            Circle().inset(by: 1).stroke(palette.mutedForeground.opacity(0.25), lineWidth: 2)
            if share > 0 {
                Circle().inset(by: 1)
                    .trim(from: 0, to: share)
                    .stroke(window.remainingPercent <= 10 ? palette.destructive : color,
                            style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
        .frame(width: 14, height: 14)
        .accessibilityHidden(true)
    }
}
