import Charts
import Carbon.HIToolbox
import SwiftUI

struct UsageSettingsView: View {
    let root: URL
    let projects: [Project]
    @ObservedObject var limits: ProviderLimitsStore
    /// Signed-in accounts with subscription limits, in Settings › Providers order.
    let limitsProviders: [Provider]
    /// Reads limits again; `true` skips a check while the last one is recent.
    let refreshLimits: (_ automatic: Bool) -> Void
    @Environment(\.closeSettings) private var dismiss
    @Environment(\.keybindings) private var keybindings

    @AppStorage("usagePeriod") private var period = UsagePeriod.month
    @AppStorage(Self.metricKey) private var metric = UsageMetric.tokens
    @AppStorage("usageHiddenProviders") private var savedHiddenProviders = Data()
    @State private var project: UsageProject?
    @State private var breakdown = Breakdown.model
    @State private var selectedModel: UsageModel?
    @State private var snapshot: WorkspaceUsage?
    @State private var scanFailed = false
    @State private var refreshing = true
    @State private var refresh = 0

    private enum Breakdown: Hashable { case model, time }

    private static let metricKey = "usageMetric"

    /// Usage opens on Limits next time, as from a sidebar limit ring.
    static func showLimitsNext() {
        UserDefaults.standard.set(UsageMetric.limits.rawValue, forKey: metricKey)
    }

    private var hiddenProviders: Set<String?> {
        (try? JSONDecoder().decode(Set<String?>.self, from: savedHiddenProviders)) ?? []
    }

    private var projectOptions: [(id: UsageProject, title: String)] {
        let folders = projects.filter { !$0.isScratch }.map {
            (UsageProject.project($0.id), $0.title + ($0.detached == true ? String(localized: " (Detached)") : ""))
        }
        return projects.contains(where: \.isScratch) ? folders + [(.scratch, "No project")] : folders
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("UsageSettingsView.body")
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("Local workspace").t3Font(size: 16, weight: .semibold)
                Spacer()
                T3SegmentedControl("Usage metric", selection: $metric,
                                   options: UsageMetric.allCases.map { ($0, $0.title, nil) }, nativeAccessibility: true)
                    .accessibilityIdentifier("usage-metric")
            }

            if metric == .limits {
                limitsResults
            } else {
                filters
                if refreshing && snapshot == nil {
                    ProgressView("Reading saved usage…")
                }
                if scanFailed {
                    Text("Could not read saved usage. Refresh to try again.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("usage-read-error")
                }
                if let snapshot {
                    results(snapshot)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            WindowKeyMonitor(handle: handleShortcut)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .task(id: metric) {
            // Opening Limits checks the accounts, as T3 Code does; a recent check is reused.
            if metric == .limits { refreshLimits(true) }
        }
        .task(id: refresh) {
            refreshing = true
            scanFailed = false
            do {
                snapshot = try await WorkspaceUsage.load(root: root, projects: projects)
            } catch is CancellationError {
                return
            } catch {
                scanFailed = true
            }
            refreshing = false
        }
    }

    private func handleShortcut(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard !event.isARepeat, window.attachedSheet == nil,
              !(window.firstResponder is NSText), !(window.firstResponder is NSTextField),
              !(window.firstResponder is NSPopUpButton) else { return false }
        let selected: UsagePeriod
        switch keybindings.command(for: event, in: KeybindingContext(usagePageOpen: true)) {
        case .usageOpen?:
            dismiss()
            return true
        case .usageCost?:
            metric = .cost
            return true
        case .usageTokens?:
            metric = .tokens
            return true
        case .usageLimits?:
            metric = .limits
            return true
        case .usagePeriodDay?: selected = .pastDay
        case .usagePeriodWeek?: selected = .week
        case .usagePeriodMonth?: selected = .month
        case .usagePeriodQuarter?: selected = .quarter
        default: return false
        }
        if metric != .limits { period = selected }
        return true
    }

    private var limitsResults: some View {
        let _ = DiagnosticActivity.shared.count("UsageSettingsView.limitsResults")
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Spacer()
                if limits.refreshing {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Refreshing limits")
                }
                Button {
                    refreshLimits(false)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise").t3Font(size: 11)
                        Text("Refresh limits")
                    }
                }
                .buttonStyle(T3SmallButtonStyle(kind: .ghost, height: 24))
                .disabled(limits.refreshing)
                .accessibilityIdentifier("usage-limits-refresh")
            }
            ScrollView {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    ProviderLimitsSection(store: limits, providers: limitsProviders, now: context.date)
                }
                .padding(.bottom, 16)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("usage-limits")
    }

    private var filters: some View {
        let _ = DiagnosticActivity.shared.count("UsageSettingsView.filters")
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                T3SegmentedControl("Usage period", selection: $period,
                                   options: UsagePeriod.allCases.map { ($0, $0.title, nil) }, nativeAccessibility: true)
                    .accessibilityIdentifier("usage-period")

                Spacer()
                Button {
                    refresh += 1
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise").t3Font(size: 11)
                        Text("Refresh usage")
                    }
                }
                .buttonStyle(T3SmallButtonStyle(kind: .ghost, height: 24))
                .disabled(refreshing)
                .accessibilityIdentifier("usage-refresh")
            }
            HStack {
                T3Select("Project", selection: $project,
                         options: [(nil as UsageProject?, "All projects")] + projectOptions.map { (Optional($0.id), $0.title) },
                         width: 176)
                    .accessibilityIdentifier("usage-project")

                // UsageProviderFilter: an inline trigger and a menu of checkbox rows that stays open.
                T3MenuButton(placement: T3PopupPlacement(align: .start), items: {
                    let providers = (snapshot?.providers ?? []).sorted(by: providerOrder)
                    return [.checkbox("All providers", checked: hiddenProviders.isEmpty, identifier: "usage-provider-all") {
                        saveHiddenProviders(hiddenProviders.isEmpty ? Set(providers) : [])
                    }, .separator] + providers.map { provider in
                        .checkbox(providerName(provider), verbatim: true, checked: !hiddenProviders.contains(provider),
                                  identifier: "usage-provider-\(provider ?? "unidentified")") {
                            var hidden = hiddenProviders
                            if hidden.contains(provider) { hidden.remove(provider) } else { hidden.insert(provider) }
                            saveHiddenProviders(hidden)
                        }
                    }
                }) { open in
                    UsageInlineTrigger(title: providerFilterTitle, open: open)
                }
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("Usage providers")
                .accessibilityValue(providerFilterTitle)
                .accessibilityIdentifier("usage-providers")
                .disabled(snapshot?.providers.isEmpty != false)
                Spacer()
                if refreshing && snapshot != nil {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Refreshing usage")
                }
            }
        }
        .onChange(of: project) { selectedModel = nil }
        .onChange(of: savedHiddenProviders) { selectedModel = nil }
    }

    private var providerFilterTitle: String {
        guard let snapshot else { return String(localized: "All providers") }
        let visible = snapshot.providers.subtracting(hiddenProviders)
        if visible.count == snapshot.providers.count { return String(localized: "All providers") }
        if visible.count == 1, let provider = visible.first { return providerName(provider) }
        return visible.isEmpty ? String(localized: "No providers") : String(localized: "\(visible.count) providers")
    }

    private func providerName(_ provider: String?) -> String {
        UsageModel(provider: provider, model: nil).providerTitle
    }

    private func providerOrder(_ a: String?, _ b: String?) -> Bool {
        providerName(a).localizedStandardCompare(providerName(b)) == .orderedAscending
    }

    private func saveHiddenProviders(_ providers: Set<String?>) {
        if let data = try? JSONEncoder().encode(providers) { savedHiddenProviders = data }
    }

    private func results(_ snapshot: WorkspaceUsage) -> some View {
        let _ = DiagnosticActivity.shared.count("UsageSettingsView.results")
        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if snapshot.incompleteHistories(in: project) > 0 {
                        Text("Some saved histories could not be fully read.")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("usage-incomplete-histories")
                    }
                    if let selectedModel {
                        modelDetail(selectedModel, snapshot: snapshot)
                    } else {
                        overview(snapshot)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .id("usage-results-start")
            }
            .onChange(of: selectedModel) { reader.scrollTo("usage-results-start", anchor: .top) }
        }
    }

    @ViewBuilder
    private func overview(_ snapshot: WorkspaceUsage) -> some View {
        let _ = DiagnosticActivity.shared.count("UsageSettingsView.overview")
        let readout = snapshot.readout(period: period, project: project, hiddenProviders: hiddenProviders)
        if readout.total.responses == 0 {
            Text("No saved assistant messages for these filters and period.")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("usage-empty")
        } else {
            summary(readout.total, id: "usage")
            timelineChart(readout, snapshot: snapshot)
            T3SegmentedControl("Usage breakdown", selection: $breakdown,
                               options: [(Breakdown.model, "Model", nil), (Breakdown.time, period == .pastDay ? "Hour" : "Day", nil)],
                               nativeAccessibility: true)
                .accessibilityIdentifier("usage-breakdown")

            if breakdown == .model {
                let models = readout.models.sorted { lhs, rhs in
                    let a = metric.amount(in: lhs.value).sum
                    let b = metric.amount(in: rhs.value).sum
                    if a != b { return a > b }
                    return (lhs.key.title, lhs.key.providerTitle, lhs.key.provider ?? "")
                        < (rhs.key.title, rhs.key.providerTitle, rhs.key.provider ?? "")
                }
                VStack(spacing: 0) {
                    ForEach(models, id: \.key) { row in
                        Button { selectedModel = row.key } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.key.title)
                                    Text(row.key.providerTitle).t3Font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(metric.formatted(row.value)).monospacedDigit()
                                Image(systemName: "chevron.right").t3Font(.caption).foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 7)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(row.key.title), \(row.key.providerTitle)")
                        .accessibilityValue(metric.formatted(row.value))
                        .accessibilityIdentifier("usage-model-\(row.key.provider ?? "unidentified")-\(row.key.model ?? "unidentified")")
                        SettingsDivider()
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("usage-model-list")
            } else {
                timelineRows(readout)
            }
        }
    }

    private func modelDetail(_ model: UsageModel, snapshot: WorkspaceUsage) -> some View {
        let _ = DiagnosticActivity.shared.count("UsageSettingsView.modelDetail")
        let readout = snapshot.readout(period: period, project: project, hiddenProviders: hiddenProviders, model: model)
        return VStack(alignment: .leading, spacing: 12) {
            Button { selectedModel = nil } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").t3Font(size: 11)
                    Text("Back to usage")
                }
            }
            .buttonStyle(T3SmallButtonStyle(kind: .ghost, height: 24))
            .accessibilityIdentifier("usage-model-back")
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                    .t3Font(size: 16, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("usage-model-heading")
                Text(model.providerTitle).foregroundStyle(.secondary)
            }
            summary(readout.total, id: "usage-detail")
            VStack(spacing: 0) {
                ForEach(UsageToken.allCases, id: \.self) { category in
                    let amount = readout.total.tokens[category, default: .init()]
                    detailRow(category.title, value: UsageMetric.tokens.formatted(amount, responses: readout.total.responses),
                              id: "usage-detail-\(category.rawValue)")
                }
                detailRow(String(localized: "Saved USD cost"), value: UsageMetric.cost.formatted(readout.total),
                          id: "usage-detail-cost")
                if let basis = costBasis(readout.total), metric != .cost {
                    Text(basis)
                        .t3Font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 5)
                }
            }
            timelineChart(readout, snapshot: snapshot)
            timelineRows(readout)
        }
    }

    private func summary(_ totals: UsageTotals, id: String) -> some View {
        let _ = DiagnosticActivity.shared.count("UsageSettingsView.summary")
        return VStack(alignment: .leading, spacing: 4) {
            Text(metric.formatted(totals))
                .t3Font(size: 36, weight: .semibold)
                .monospacedDigit()
                .accessibilityIdentifier("\(id)-total")
            Text(totals.responses == 1 ? "1 assistant message" : "\(totals.responses.formatted()) assistant messages")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("\(id)-responses")
            if metric == .cost, let basis = costBasis(totals) {
                Text(basis).t3Font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("\(id)-cost-basis")
            }
        }
    }

    private func costBasis(_ totals: UsageTotals) -> String? {
        guard totals.cost.recorded > 0 else { return nil }
        if totals.reportedCosts == 0 { return String(localized: "Pi estimates in USD") }
        if totals.reportedCosts == totals.cost.recorded { return String(localized: "Provider-reported cost in USD") }
        return String(localized: "Provider-reported cost and Pi estimates in USD")
    }

    @ViewBuilder
    private func timelineChart(_ readout: UsageReadout, snapshot: WorkspaceUsage) -> some View {
        let _ = DiagnosticActivity.shared.count("UsageSettingsView.timelineChart")
        if metric.amount(in: readout.total).sum > 0 {
            let unit: Calendar.Component = period == .pastDay ? .hour : .day
            let window = period.window(at: snapshot.readAt, calendar: snapshot.calendar)
            let start = period.bucket(for: window.lowerBound, calendar: snapshot.calendar)
            let lastBucket = period.bucket(for: window.upperBound.addingTimeInterval(-1), calendar: snapshot.calendar)
            let end = snapshot.calendar.date(byAdding: unit, value: 1, to: lastBucket) ?? snapshot.readAt
            let reported = readout.times.filter { metric.amount(in: $0.value).recorded > 0 }
            Chart(reported.sorted { $0.key < $1.key }, id: \.key) { row in
                BarMark(x: .value("Time", row.key, unit: unit, calendar: snapshot.calendar),
                        y: .value(metric.title, NSDecimalNumber(decimal: metric.amount(in: row.value).sum).doubleValue))
            }
            .chartXScale(domain: start...end)
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) }
            .frame(height: 104)
            .accessibilityHidden(true)
        }
    }

    private func timelineRows(_ readout: UsageReadout) -> some View {
        let _ = DiagnosticActivity.shared.count("UsageSettingsView.timelineRows")
        return VStack(spacing: 0) {
            ForEach(readout.times.sorted { $0.key > $1.key }, id: \.key) { row in
                let date = period == .pastDay
                    ? row.key.formatted(.dateTime.month(.abbreviated).day().hour().minute().timeZone())
                    : row.key.formatted(.dateTime.month(.abbreviated).day().year())
                detailRow(date, value: metric.formatted(row.value), id: "usage-time-\(Int(row.key.timeIntervalSince1970))")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("usage-time-list")
    }

    private func detailRow(_ label: String, value: String, id: String) -> some View {
        let _ = DiagnosticActivity.shared.count("UsageSettingsView.detailRow")
        return VStack(spacing: 0) {
            HStack {
                Text(label)
                Spacer()
                Text(value)
                    .monospacedDigit()
                    .accessibilityIdentifier(id)
            }
            .t3Font(size: 14)
            .padding(.vertical, 6)
            SettingsDivider()
        }
    }
}

private enum UsageMetric: String, CaseIterable, Identifiable {
    case tokens, cost, limits

    var id: Self { self }
    var title: String {
        switch self {
        case .tokens: String(localized: "Tokens")
        case .cost: String(localized: "Cost")
        case .limits: String(localized: "Limits")
        }
    }

    func amount(in totals: UsageTotals) -> UsageTotals.Amount {
        self == .cost ? totals.cost : totals.tokens[.total, default: .init()]
    }

    func formatted(_ totals: UsageTotals) -> String {
        formatted(amount(in: totals), responses: totals.responses)
    }

    func formatted(_ amount: UsageTotals.Amount, responses: Int) -> String {
        guard amount.recorded > 0 else {
            return self == .cost ? String(localized: "Unknown cost") : String(localized: "Unknown tokens")
        }
        let value = self == .cost
            ? amount.sum.formatted(.currency(code: "USD").precision(.fractionLength(2...8)))
            : String(localized: "\(amount.sum.formatted(.number.precision(.fractionLength(0)))) tokens")
        return amount.recorded < responses ? String(localized: "\(value) + unreported") : value
    }
}

/// T3 Code's InlineButton as a menu trigger: 14pt medium text that underlines on hover and while its menu is
/// open, with a 14pt chevron that brightens with it.
private struct UsageInlineTrigger: View {
    let title: String
    let open: Bool
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let _ = DiagnosticActivity.shared.count("UsageInlineTrigger.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 2) {
            Text(verbatim: title)
                .t3Font(size: 14, weight: .medium)
                .underline(hovering || open)
                .foregroundStyle(palette.foreground)
                .lineLimit(1)
            LucideIcon(.chevronDown, size: 14)
                .foregroundStyle(palette.mutedForeground.opacity(hovering || open ? 1 : 0.6))
        }
        .frame(height: 28)
        .contentShape(Rectangle())
        .opacity(isEnabled ? 1 : 0.64)
        .onHover { hovering = $0 && isEnabled }
    }
}
