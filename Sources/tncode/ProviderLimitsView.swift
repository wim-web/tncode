import SwiftUI

/// Usage › Limits: each signed-in account's windows, after T3 Code's UsageLimitsPooled with one account per provider.
struct ProviderLimitsSection: View {
    @ObservedObject var store: ProviderLimitsStore
    let providers: [Provider]
    let now: Date
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ProviderLimitsSection.body")
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(alignment: .leading, spacing: 32) {
            if providers.isEmpty {
                Text("No signed-in account reports subscription limits. Sign in with your agent’s CLI or connect a Pi account in Settings › Providers.")
                    .t3Font(size: 13)
                    .foregroundStyle(palette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("usage-limits-empty")
            }
            ForEach(providers, id: \.self) { provider in
                section(provider, palette: palette)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section(_ provider: Provider, palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("ProviderLimitsSection.section")
        let reading = store.limits[provider]
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ProviderLogoMark(provider: provider).frame(width: 16, height: 16)
                Text(verbatim: reading?.title ?? provider.instanceTitle())
                    .t3Font(size: 13, weight: .medium)
                    .accessibilityAddTraits(.isHeader)
            }
            if let reading {
                if let failure = reading.failure {
                    Text(failure.message(for: provider))
                        .t3Font(size: 13)
                        .foregroundStyle(palette.mutedForeground)
                        .accessibilityIdentifier("usage-limits-failure-\(provider.rawValue)")
                } else if reading.windows.isEmpty {
                    Text("This account reports no limits.")
                        .t3Font(size: 13)
                        .foregroundStyle(palette.mutedForeground)
                }
                ForEach(reading.windows) { window in
                    LimitWindowCard(window: window, color: provider.limitsColor(palette), now: now)
                        .opacity(reading.failure == nil ? 1 : 0.5)
                        .accessibilityIdentifier("usage-limit-\(provider.rawValue)-\(window.id)")
                }
            } else {
                Text("Reading limits…")
                    .t3Font(size: 13)
                    .foregroundStyle(palette.mutedForeground)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("usage-limits-\(provider.rawValue)")
    }
}

extension Provider {
    /// T3 Code's `barColor`: Claude keeps its brand color, the others draw in the text color.
    func limitsColor(_ palette: T3Palette) -> Color { logo?.brandColor ?? palette.foreground }
}

/// One window as T3 Code's PoolWindowCard: the share left with the pace icon, then the bar.
private struct LimitWindowCard: View {
    let window: ProviderLimitWindow
    let color: Color
    let now: Date
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("LimitWindowCard.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: window.title)
                    .t3Font(size: 13, weight: .medium)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: "\(window.remainingPercent)%")
                        .t3Font(size: 30, weight: .semibold)
                        .monospacedDigit()
                    Text("left", comment: "Remaining usage percentage")
                        .t3Font(size: 13)
                        .foregroundStyle(palette.mutedForeground)
                    if let pace = window.pace(at: now) {
                        LimitPaceIcon(pace: pace)
                    }
                }
            }
            .frame(width: 176, alignment: .leading)
            LimitBar(window: window, color: color, now: now, height: 32, showsReset: true)
        }
        .padding(16)
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border.opacity(0.6)) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: window.title))
        .accessibilityValue(Text(verbatim: window.summary(at: now)))
    }
}

extension ProviderLimitWindow {
    /// The tooltip and accessibility value: the share left, then when it resets.
    func summary(at now: Date) -> String {
        var lines = [String(localized: "\(remainingPercent)% left")]
        if let resetsAt {
            let seconds = resetsAt.timeIntervalSince(now)
            let date = resetsAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())
            lines.append(seconds > 0 ? String(localized: "Resets \(date) (in \(Self.duration(seconds)))")
                                     : String(localized: "Resets momentarily"))
        }
        return lines.joined(separator: "\n")
    }
}

/// T3 Code's PaceIcon: trending up ahead of pace, a gauge on pace, trending down under it.
struct LimitPaceIcon: View {
    let pace: ProviderLimitWindow.Pace
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("LimitPaceIcon.body")
        Group {
            switch pace {
            case .ahead: Image(systemName: "chart.line.uptrend.xyaxis").t3Font(size: 11, weight: .medium)
            case .on: LucideIcon(.gauge, size: 14)
            case .under: Image(systemName: "chart.line.downtrend.xyaxis").t3Font(size: 11, weight: .medium)
            }
        }
        .foregroundStyle(pace == .ahead ? T3Palette(colorScheme, t3Themes).warning : T3Palette(colorScheme, t3Themes).mutedForeground)
        .frame(width: 14, height: 14)
        .help(pace.title)
        .accessibilityLabel(Text(pace.title))
    }
}

/// The share left as a filled bar, with a tick where even spending would be (T3 Code's WindowBar and PoolBar).
struct LimitBar: View {
    let window: ProviderLimitWindow
    let color: Color
    let now: Date
    let height: CGFloat
    var showsReset = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("LimitBar.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let radius = height >= 24 ? 6 : height / 2
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: radius).fill(palette.muted)
                if window.remainingPercent > 0 {
                    RoundedRectangle(cornerRadius: radius)
                        .fill(color.opacity(height >= 24 ? 0.35 : 1))
                        .frame(width: width * CGFloat(window.remainingPercent) / 100)
                }
                if let timeLeft = window.paceRemainingPercent(at: now), width >= 6 {
                    Capsule()
                        .fill(palette.foreground)
                        .frame(width: 2, height: max(4, height - 4))
                        .offset(x: min(max(3, width * CGFloat(timeLeft) / 100), width - 3) - 1)
                }
                if showsReset, let reset = window.resetsIn(at: now) {
                    Text(verbatim: reset)
                        .t3Font(size: 11)
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(palette.foreground)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.canvas.opacity(0.85), in: RoundedRectangle(cornerRadius: 3))
                        .padding(.trailing, 6)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .frame(height: height)
        .help(window.summary(at: now))
        .accessibilityHidden(true)
    }
}

/// The composer's "Limits" tab on the card's top edge, beside Stash. It opens and closes the limits panel.
struct ComposerLimitsBadge: View {
    @ObservedObject var store: ProviderLimitsStore
    let provider: Provider
    let open: Bool
    let toggle: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ComposerLimitsBadge.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let windows = store.limits[provider].flatMap { $0.failure == nil ? $0.windows : nil } ?? []
        Button(action: toggle) {
            HStack(spacing: 4) {
                ComposerShoulderIcon(glyph: .gauge)
                if windows.isEmpty {
                    Text("Limits")
                } else {
                    // Every window, so the tab says which number is which: "5h 72% · Week 41%".
                    ForEach(Array(windows.enumerated()), id: \.element.id) { index, window in
                        if index > 0 {
                            Text(verbatim: "·").foregroundStyle(palette.mutedForeground)
                        }
                        Text(verbatim: window.shortTitle).foregroundStyle(palette.mutedForeground)
                        Text(verbatim: "\(window.remainingPercent)%")
                            .fontWeight(.medium)
                            .monospacedDigit()
                    }
                }
                LucideIcon(open ? .chevronDown : .chevronUp, size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .frame(width: 24, height: 24)
            }
        }
        .buttonStyle(ComposerShoulderRowStyle(open: open))
        .accessibilityLabel(open ? Text("Close usage limits") : Text("Open usage limits"))
        .accessibilityValue(Text(verbatim: windows.map { String(localized: "\($0.title): \($0.remainingPercent)% left") }
            .joined(separator: ", ")))
        .accessibilityIdentifier("composer-limits-toggle")
        .padding(.horizontal, 4)
        .padding(.vertical, 5)
        .modifier(ComposerShoulderSurface())
        .fixedSize()
    }
}

/// The open limits panel above the composer card: the current provider's windows, after T3 Code's
/// usage-limits composer banner. It stays open until its tab closes it.
struct ComposerLimitsPanel: View {
    @ObservedObject var store: ProviderLimitsStore
    let provider: Provider
    let refresh: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ComposerLimitsPanel.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let reading = store.limits[provider]
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                ComposerShoulderIcon(glyph: .gauge)
                Text("Usage limits")
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: reading?.title ?? provider.instanceTitle())
                    .foregroundStyle(palette.mutedForeground)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: refresh) {
                    LucideIcon(.refreshCw, size: 12)
                }
                .buttonStyle(T3IconButtonStyle(size: 24, foreground: palette.mutedForeground))
                .disabled(store.refreshing)
                .help("Refresh limits")
                .accessibilityLabel("Refresh limits")
                .accessibilityIdentifier("refresh-composer-limits")
            }
            .frame(minHeight: 24)
            TimelineView(.periodic(from: .now, by: 30)) { context in
                content(reading, now: context.date, palette: palette)
                    .padding(.leading, 28)
                    .padding(.trailing, 8)
                    .padding(.bottom, 4)
            }
        }
        .padding(4)
        .modifier(ComposerShoulderSurface())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer-limits")
    }

    @ViewBuilder
    private func content(_ reading: ProviderLimits?, now: Date, palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("ComposerLimitsPanel.content")
        if let reading, reading.failure == nil, !reading.windows.isEmpty {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                ForEach(reading.windows) { window in
                    GridRow {
                        HStack(spacing: 8) {
                            Text(verbatim: window.title)
                                .foregroundStyle(palette.mutedForeground)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Text("\(window.remainingPercent)% left")
                                .fontWeight(.medium)
                                .monospacedDigit()
                        }
                        .frame(width: 150)
                        LimitBar(window: window, color: provider.limitsColor(palette), now: now, height: 12)
                            .frame(minWidth: 48)
                        HStack(spacing: 6) {
                            if let pace = window.pace(at: now) { LimitPaceIcon(pace: pace) }
                            Text(verbatim: window.resetsIn(at: now, short: true) ?? "")
                                .monospacedDigit()
                                .foregroundStyle(palette.mutedForeground)
                        }
                        .frame(minWidth: 72, alignment: .trailing)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: window.title))
                    .accessibilityValue(Text(verbatim: window.summary(at: now)))
                    .accessibilityIdentifier("composer-limit-\(window.id)")
                }
            }
        } else {
            Text(message(reading))
                .foregroundStyle(palette.mutedForeground)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                .accessibilityIdentifier("composer-limits-message")
        }
    }

    private func message(_ reading: ProviderLimits?) -> String {
        if let failure = reading?.failure { return failure.message(for: provider) }
        if reading != nil { return String(localized: "This account reports no limits.") }
        if store.refreshing || store.checkedAt == nil { return String(localized: "Reading limits…") }
        return ProviderLimits.Failure.signedOut.message(for: provider)
    }
}

/// ThreadDetailsUsageSection: the thread's provider windows, each a label, a 3pt bar of the share left with a tick
/// where even spending would be, and the percentage. A row opens Settings › Usage. The section shows nothing until
/// the provider has reported, and a provider whose limits cannot be read shows one Limits · Unavailable row.
struct DetailsUsageLimits: View {
    @ObservedObject var store: ProviderLimitsStore
    let provider: Provider
    let separated: Bool
    let openUsage: () -> Void
    @State private var labelWidth: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("DetailsUsageLimits.body")
        let palette = T3Palette(colorScheme, t3Themes)
        if let reading = store.limits[provider], reading.failure != nil || !reading.windows.isEmpty {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(spacing: 0) {
                    if let failure = reading.failure {
                        DetailsMeterRow(label: String(localized: "Limits"), fill: nil,
                                        value: String(localized: "Unavailable"),
                                        tooltip: [failure.message(for: provider)], labelWidth: labelWidth,
                                        action: openUsage)
                    } else {
                        ForEach(reading.windows) { window in
                            DetailsMeterRow(label: window.title, fill: Double(window.remainingPercent),
                                            tone: DetailsMeterTone(remainingPercent: window.remainingPercent),
                                            tick: window.paceRemainingPercent(at: context.date).map(Double.init),
                                            value: "\(window.remainingPercent)%",
                                            tooltip: [window.title + ": " + window.summary(at: context.date)],
                                            labelWidth: labelWidth, action: openUsage)
                                .accessibilityIdentifier("details-limit-\(window.id)")
                        }
                    }
                }
            }
            .modifier(DetailsMeterSection(separated: separated, palette: palette))
            .onPreferenceChange(DetailsMeterLabelWidth.self) { labelWidth = $0 }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Usage limits"))
        }
    }
}

/// ThreadDetailsContextWindow: how full the thread's context is, as one meter row under no heading. The bar fills in
/// the muted color, turns to a warning at 80% and an error at 90%, and marks where the agent compacts on its own. A
/// window the agent did not report leaves the bar out. The row opens nothing.
struct DetailsContextWindow: View {
    let usage: ThreadContextUsage
    let separated: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("DetailsContextWindow.body")
        DetailsMeterRow(label: String(localized: "Context", comment: "Context window row label"),
                        fill: usage.usedPercent.map(Double.init), tone: usage.tone, tick: usage.autoCompactTick,
                        muted: true, value: usage.value, accessibilityValue: usage.accessibilityValue,
                        tooltip: usage.tooltip())
            .modifier(DetailsMeterSection(separated: separated, palette: T3Palette(colorScheme, t3Themes)))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Context window"))
    }
}

/// T3 Code's usage tones: the bar and the value turn to an error or a warning.
enum DetailsMeterTone {
    case error, warning

    /// usageTone: an error at 10% left or less, a warning at 20% or less.
    init?(remainingPercent: Int) {
        if remainingPercent <= 10 { self = .error } else if remainingPercent <= 20 { self = .warning } else { return nil }
    }
}

/// ThreadDetailsSection without a heading: 8pt around the rows, 10pt below, and a hairline above after another section.
private struct DetailsMeterSection: ViewModifier {
    let separated: Bool
    let palette: T3Palette

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("DetailsMeterSection.body")
        content
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .padding(.bottom, 10)
            .overlay(alignment: .top) {
                if separated { Rectangle().fill(palette.border.opacity(0.65)).frame(height: 1) }
            }
    }
}

/// The widest label in a section, so the rows' bars start together as in T3 Code's subgrid.
struct DetailsMeterLabelWidth: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        DiagnosticActivity.shared.count("DetailsMeterLabelWidth.reduce")
        value = max(value, nextValue())
    }
}

/// The usage and context meter row (T3 Code's ThreadDetailsMeterRow): a muted label of up to 112pt, a 3pt bar filled
/// to at least 6pt with an optional 1×9 tick, and the value, 12pt in a 24pt row with radius 8 and the details rows'
/// hover fill. Without `fill` there is no bar and the muted value takes its place. A row with `action` opens it and
/// says so under its tooltip; one without stays put.
struct DetailsMeterRow: View {
    let label: String
    /// The filled share, 0–100.
    let fill: Double?
    var tone: DetailsMeterTone? = nil
    /// Where the tick stands, 0–100.
    var tick: Double? = nil
    /// The context row fills in the muted color; usage rows in the text color.
    var muted = false
    let value: String
    var accessibilityValue: String? = nil
    let tooltip: [String]
    var labelWidth: CGFloat = 0
    var action: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("DetailsMeterRow.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let fillColor = switch tone {
        case .error: palette.destructive
        case .warning: palette.warningFill
        case nil: muted ? palette.mutedForeground : palette.foreground.opacity(0.8)
        }
        let valueColor = switch tone {
        case .error: palette.destructiveForeground
        case .warning: palette.warning
        case nil: fill == nil ? palette.mutedForeground : palette.foreground.opacity(0.8)
        }
        let row = HStack(spacing: 12) {
            Text(verbatim: label)
                .foregroundStyle(palette.mutedForeground)
                .lineLimit(1)
                .frame(maxWidth: 112, alignment: .leading)
                .fixedSize()
                .background(GeometryReader { Color.clear.preference(key: DetailsMeterLabelWidth.self, value: $0.size.width) })
                .frame(width: labelWidth > 0 ? labelWidth : nil, alignment: .leading)
            if let fill {
                DetailsMeterBar(fill: fill, tick: tick, color: fillColor, palette: palette)
                    .frame(minWidth: 48)
            } else {
                Spacer(minLength: 0)
            }
            Text(verbatim: value)
                .fontWeight(.medium)
                .monospacedDigit()
                .foregroundStyle(valueColor)
        }
        .t3Font(size: 12)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 24)
        .contentShape(RoundedRectangle(cornerRadius: 8))
        let lines = tooltip + (action == nil ? [] : [String(localized: "Open usage")])
        Group {
            if let action {
                Button(action: action) { row }
                    .buttonStyle(DetailsMeterRowStyle())
            } else {
                row.modifier(DetailsMeterHover())
                    .accessibilityElement(children: .ignore)
            }
        }
        .help(Text(verbatim: lines.joined(separator: "\n")))
        .accessibilityLabel(Text(verbatim: "\(label): \(accessibilityValue ?? value)"))
    }
}

private struct DetailsMeterBar: View {
    let fill: Double
    let tick: Double?
    let color: Color
    let palette: T3Palette

    var body: some View {
        let _ = DiagnosticActivity.shared.count("DetailsMeterBar.body")
        // The 3pt track and fill sit in the middle of the tick's 9pt, so the tick reaches 3pt past each edge.
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(palette.mutedForeground.opacity(palette.isDark ? 0.2 : 0.3))
                    .frame(width: width, height: 3)
                if fill > 0 {
                    Capsule().fill(color).frame(width: min(width, max(width * CGFloat(fill) / 100, 6)), height: 3)
                }
                if let tick {
                    Rectangle()
                        .fill(palette.foreground.opacity(0.75))
                        .frame(width: 1, height: 9)
                        .offset(x: min(max(0.5, width * CGFloat(tick) / 100), width - 0.5) - 0.5)
                }
            }
            .frame(width: width, height: geometry.size.height, alignment: .leading)
        }
        .frame(height: 9)
        .accessibilityHidden(true)
    }
}

/// `hover:bg-black/[0.035]` on a row that opens nothing.
private struct DetailsMeterHover: ViewModifier {
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("DetailsMeterHover.body")
        content
            .background(hovering ? T3Palette(colorScheme, t3Themes).detailsRowFill : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .onHover { hovering = $0 }
    }
}

/// `hover:bg-black/[0.035]` and a darker fill while pressed, without the details rows' shrink.
private struct DetailsMeterRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("DetailsMeterRowStyle.makeBody")
        RowBody(configuration: configuration)
    }

    private struct RowBody: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.t3Themes) private var t3Themes

        var body: some View {
            let _ = DiagnosticActivity.shared.count("RowBody.body")
            let palette = T3Palette(colorScheme, t3Themes)
            let pressed = palette.isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.06)
            configuration.label
                .background(configuration.isPressed ? pressed : hovering ? palette.detailsRowFill : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
                .onHover { hovering = $0 }
        }
    }
}
