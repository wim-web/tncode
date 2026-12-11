import SwiftUI
import XCTest
@testable import tncode

@MainActor
final class ProviderLimitsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testWindowShareLeftPaceAndCountdownFollowT3Code() {
        // 2 of 5 hours left with 28.4% spent: under pace, 72% left against 40% of the time.
        let session = ProviderLimitWindow(id: "five_hour", kind: .session, usedPercent: 28.4,
                                          resetsAt: now.addingTimeInterval(2 * 3600), windowMinutes: 300)
        XCTAssertEqual(session.remainingPercent, 72)
        XCTAssertEqual(session.paceRemainingPercent(at: now), 40)
        XCTAssertEqual(session.pace(at: now), .under)
        XCTAssertEqual(session.resetsIn(at: now), "resets in 2h")
        XCTAssertEqual(session.resetsIn(at: now, short: true), "in 2h")

        let week = ProviderLimitWindow(id: "seven_day", kind: .weekly, usedPercent: 59,
                                       resetsAt: now.addingTimeInterval(5 * 86_400 + 5 * 3600), windowMinutes: 10_080, model: "Opus")
        XCTAssertEqual(week.pace(at: now), .ahead, "59% spent with a quarter of the week gone")
        XCTAssertEqual(week.resetsIn(at: now), "resets in 5d 5h")
        XCTAssertEqual(week.title, "Weekly · Opus")
        XCTAssertEqual(week.shortTitle, "Week · Opus")
        XCTAssertEqual(session.shortTitle, "5h")
        let summary = session.summary(at: now).split(separator: "\n").map(String.init)
        XCTAssertEqual(summary.first, "72% left")
        XCTAssertEqual(summary.count, 2)
        XCTAssert(summary[1].hasPrefix("Resets ") && summary[1].hasSuffix(" (in 2h)"), summary[1])

        let even = ProviderLimitWindow(id: "primary", kind: .session, usedPercent: 52,
                                       resetsAt: now.addingTimeInterval(150 * 60), windowMinutes: 300)
        XCTAssertEqual(even.pace(at: now), .on)
        XCTAssertEqual(ProviderLimitWindow(id: "x", kind: .monthly, usedPercent: 0.5).remainingPercent, 100)

        let unknown = ProviderLimitWindow(id: "premium", kind: .monthly, usedPercent: 24.5, resetsAt: now.addingTimeInterval(-1))
        XCTAssertNil(unknown.pace(at: now), "A window without a length has no pace")
        XCTAssertNil(unknown.paceRemainingPercent(at: now))
        XCTAssertEqual(unknown.resetsIn(at: now), "Resets momentarily")
        XCTAssertEqual(unknown.title, "Premium requests")
        XCTAssertEqual(ProviderLimitWindow.duration(59), "0m")
        XCTAssertEqual(ProviderLimitWindow.duration(4 * 86_400 + 59), "4d")
        XCTAssertEqual(ProviderLimitWindow.duration(2 * 3600 + 13 * 60), "2h 13m")
    }

    func testHelperLinesDecodeToReadings() throws {
        let lines = [
            #"{"type":"limits","provider":"openai-codex","plan":"pro","windows":[{"id":"primary","kind":"weekly","usedPercent":138,"resetsAt":"2026-12-05T01:36:24.000Z","windowMinutes":10080},{"id":"secondary","kind":"future","usedPercent":3,"resetsAt":"2026-12-01T05:00:00Z"}]}"#,
            #"{"type":"limits","provider":"anthropic","error":"sign_in_again"}"#,
            #"{"type":"limits","provider":"github-copilot","error":"quota_exceeded"}"#,
            #"{"type":"limits","provider":"anthropic","error":"rate_limited","retryAfter":3479}"#,
            #"{"type":"done"}"#,
        ]
        let events = try lines.map { try JSONDecoder().decode(ProviderLimitsEvent.self, from: Data($0.utf8)) }
        guard case let .limits(source, plan, windows, failure, retryAfter) = events[0] else { return XCTFail("Expected limits") }
        XCTAssertEqual(source, "openai-codex")
        XCTAssertEqual(plan, "pro")
        XCTAssertNil(failure)
        XCTAssertNil(retryAfter)
        XCTAssertEqual(windows.map(\.kind), [.weekly, .other])
        XCTAssertEqual(windows[0].usedPercent, 100, "Readings are clamped to 0–100")
        XCTAssertEqual(windows[0].resetsAt, Date(timeIntervalSince1970: 1_796_434_584))
        XCTAssertEqual(windows[1].resetsAt, ISO8601DateFormatter().date(from: "2026-12-01T05:00:00Z"))
        guard case let .limits(_, _, _, rejected, _) = events[1], case let .limits(_, _, _, unknown, _) = events[2],
              case let .limits(_, _, _, limited, wait) = events[3] else {
            return XCTFail("Expected failures")
        }
        XCTAssertEqual(rejected, .signInAgain)
        XCTAssertEqual(unknown, .unavailable)
        XCTAssertEqual(limited, .rateLimited)
        XCTAssertEqual(wait, 3479)
        guard case .done = events[4] else { return XCTFail("Expected done") }
    }

    func testStoreReadsSavedSignInsThroughTheHelperAndSkipsRecentAutomaticChecks() async throws {
        let sidecar = try Self.sidecar()
        let root = FileManager.default.temporaryDirectory.appending(path: "provider-limits-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let login = root.appending(path: "login")
        try FileManager.default.createDirectory(at: login, withIntermediateDirectories: true)
        let expires = Int64(Date.now.timeIntervalSince1970 * 1000) + 3_600_000
        try Data(#"{"openai-codex":{"type":"oauth","access":"codex-access","refresh":"codex-refresh","expires":\#(expires),"accountId":"codex-account"}}"#.utf8)
            .write(to: login.appending(path: "auth.json"))

        var clock = now
        var started = 0
        let store = ProviderLimitsStore(loginDirectory: login, now: { clock }, makeHelper: { directory in
            started += 1
            return try ProviderLimitsStore.Helper(
                config: directory, cwd: directory.path, executable: sidecar.node,
                arguments: ["--import", sidecar.root.appending(path: "fixtures/limits-upstream.mjs").path,
                            sidecar.root.appending(path: "limits.mjs").path],
                loginDirectory: directory)
        })
        store.refresh([.piCodex, .piAnthropic, .openai], automatic: true)
        XCTAssertTrue(store.refreshing)
        try await until("the first reading") { !store.refreshing }
        XCTAssertEqual(started, 1)
        XCTAssertEqual(store.checkedAt, now)
        let codex = try XCTUnwrap(store.limits[.piCodex])
        XCTAssertNil(codex.failure)
        XCTAssertEqual(codex.title, "ChatGPT (Pi) · Pro")
        XCTAssertEqual(codex.windows.map(\.id), ["primary", "secondary"])
        XCTAssertEqual(codex.headline?.id, "primary")
        XCTAssertEqual(store.limits[.piAnthropic]?.failure, .signedOut)
        XCTAssertNil(store.limits[.openai], "API keys have no subscription windows")

        clock = now.addingTimeInterval(ProviderLimitsStore.automaticInterval - 1)
        store.refresh([.piAnthropic, .piCodex], automatic: true)
        XCTAssertFalse(store.refreshing, "A recent check of the same accounts is reused")
        store.refresh([.piCodex], automatic: true)
        XCTAssertTrue(store.refreshing, "A different set of accounts is checked")
        try await until("the second reading") { !store.refreshing }
        XCTAssertEqual(Set(store.limits.keys), [.piCodex], "Accounts no longer listed are dropped")
        store.refresh([.piCodex], automatic: false)
        XCTAssertTrue(store.refreshing, "Refresh checks again right away")
        try await until("the third reading") { !store.refreshing }
        XCTAssertEqual(started, 3)
    }

    func testStoreKeepsTheLastWindowsWhenTheHelperEndsEarly() async throws {
        var run = 0
        let store = ProviderLimitsStore(loginDirectory: FileManager.default.temporaryDirectory, now: { self.now }, makeHelper: { directory in
            run += 1
            let reply = run == 1
                ? #"{"type":"limits","provider":"anthropic","windows":[{"id":"five_hour","kind":"session","usedPercent":10}]}"# + "\n" + #"{"type":"done"}"#
                : ""
            return try Self.helper(replying: reply, in: directory)
        })
        store.refresh([.piAnthropic], automatic: false)
        try await until("the reading") { !store.refreshing }
        XCTAssertEqual(store.limits[.piAnthropic]?.windows.map(\.remainingPercent), [90])
        store.refresh([.piAnthropic, .piCopilot], automatic: false)
        try await until("the helper to close") { !store.refreshing }
        XCTAssertEqual(store.limits[.piAnthropic]?.failure, .unavailable)
        XCTAssertEqual(store.limits[.piAnthropic]?.windows.map(\.remainingPercent), [90], "The last windows stay, marked unreadable")
        XCTAssertEqual(store.limits[.piCopilot]?.failure, .unavailable)
        XCTAssertEqual(store.limits[.piCopilot]?.windows, [])
    }

    func testStoreKeepsTheLastWindowsWhileTheProviderAsksToWait() async throws {
        var run = 0
        let store = ProviderLimitsStore(loginDirectory: FileManager.default.temporaryDirectory, now: { self.now }, makeHelper: { directory in
            run += 1
            let reply = run == 1
                ? #"{"type":"limits","provider":"anthropic","plan":"max","windows":[{"id":"five_hour","kind":"session","usedPercent":10}]}"#
                : #"{"type":"limits","provider":"anthropic","error":"rate_limited","retryAfter":3479}"#
            return try Self.helper(replying: reply + "\n" + #"{"type":"done"}"#, in: directory)
        })
        store.refresh([.piAnthropic], automatic: false)
        try await until("the reading") { !store.refreshing }
        store.refresh([.piAnthropic], automatic: false)
        try await until("the rate-limited reading") { !store.refreshing }
        let reading = try XCTUnwrap(store.limits[.piAnthropic])
        XCTAssertEqual(reading.failure, .rateLimited)
        XCTAssertEqual(reading.plan, "max")
        XCTAssertEqual(reading.windows.map(\.remainingPercent), [90], "The last windows stay, dimmed")
        let retryAt = now.addingTimeInterval(3479)
        XCTAssertEqual(reading.retryAt, retryAt)
        let time = retryAt.formatted(date: .omitted, time: .shortened)
        XCTAssertEqual(reading.failureMessage,
                       "The provider is limiting how often limits are read. They’ll be read again after \(time).")
        XCTAssertEqual(ProviderLimits.Failure.rateLimited.message(for: .codex),
                       "The provider is limiting how often limits are read. Refresh later to try again.",
                       "A wait is no reason to sign in to the CLI again")
        XCTAssertEqual(ProviderLimits.Failure.signInAgain.message(for: .codex), Provider.codex.missingCredentialMessage)
    }

    func testPollIntervalFollowsTheClaudeAppMenuBar() {
        XCTAssertEqual(ProviderLimitsStore.automaticInterval, 120)
        XCTAssertEqual(ProviderLimitsStore.pollInterval(lastActivity: nil, now: now), 15 * 60)
        XCTAssertEqual(ProviderLimitsStore.pollInterval(lastActivity: now.addingTimeInterval(-29 * 60), now: now), 5 * 60)
        XCTAssertEqual(ProviderLimitsStore.pollInterval(lastActivity: now.addingTimeInterval(-30 * 60), now: now), 15 * 60)
    }

    func testSidebarPollReadsEveryFiveMinutesAfterAPromptAndOtherwiseEveryFifteen() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "provider-limits-poll-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let pi = root.appending(path: "pi")
        try FileManager.default.createDirectory(at: pi, withIntermediateDirectories: true)
        try Data(#"{"anthropic":{"type":"oauth","access":"a","refresh":"r","expires":1}}"#.utf8)
            .write(to: pi.appending(path: "auth.json"))
        let older = Conversation(id: UUID(), title: "Older", lastActiveAt: now.addingTimeInterval(-3600))
        let prompted = Conversation(id: UUID(), title: "Prompted", lastActiveAt: now)
        let project = Project(id: UUID(), path: root.path, title: "Fixture",
                              conversations: [older, prompted], selectedConversation: older.id)
        try WorkspaceStore(root: root).save(Workspace(projects: [project], selectedProject: project.id, welcomeCompleted: true))
        var clock = now
        var started = 0
        let store = ProviderLimitsStore(loginDirectory: pi, now: { clock },
                                        makeAgentHelper: { throw WorkspaceError("No agents in this test.") },
                                        makeHelper: { directory in
            started += 1
            return try Self.helper(replying: #"{"type":"done"}"#, in: directory)
        })
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.provider-limits-test", now: { clock },
                                   piAgentDirectory: pi, credentialExists: { _ in false }, readCredential: { _ in nil },
                                   makeProcess: { _, _ in throw WorkspaceError("No Pi helper in this test.") },
                                   makeAgentProcess: { _, _ in throw WorkspaceError("No agents in this test.") },
                                   providerLimits: store)
        defer { _ = model.terminate() }
        XCTAssertEqual(model.limitsProviders, [.piAnthropic])
        XCTAssertEqual(model.limitsActivity, now, "The latest prompt in any thread")

        model.pollProviderLimits()
        try await until("the first reading") { !store.refreshing }
        XCTAssertEqual(started, 1)

        clock = now.addingTimeInterval(4 * 60)
        model.pollProviderLimits()
        XCTAssertFalse(store.refreshing, "A reading newer than 5 minutes is reused")
        clock = now.addingTimeInterval(5 * 60)
        model.pollProviderLimits()
        XCTAssertTrue(store.refreshing, "A prompt in the last 30 minutes polls every 5")
        try await until("the second reading") { !store.refreshing }
        XCTAssertEqual(started, 2)

        clock = now.addingTimeInterval(31 * 60)
        model.pollProviderLimits()
        XCTAssertTrue(store.refreshing, "Without activity, a reading 26 minutes old is read again")
        try await until("the third reading") { !store.refreshing }
        clock = now.addingTimeInterval(45 * 60)
        model.pollProviderLimits()
        XCTAssertFalse(store.refreshing, "Without activity, a reading newer than 15 minutes is reused")
        model.refreshProviderLimits(automatic: true)
        XCTAssertTrue(store.refreshing, "A finished reply still reads a reading older than 2 minutes")
        try await until("the fourth reading") { !store.refreshing }
        XCTAssertEqual(started, 4)
    }

    func testLimitsProvidersAreSignedInAndTurnedOn() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "provider-limits-model-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let pi = root.appending(path: "pi")
        try FileManager.default.createDirectory(at: pi, withIntermediateDirectories: true)
        let entry = #"{"type":"oauth","access":"a","refresh":"r","expires":1}"#
        try Data(#"{"anthropic":\#(entry),"openai-codex":\#(entry),"github-copilot":\#(entry)}"#.utf8)
            .write(to: pi.appending(path: "auth.json"))
        try JSONEncoder().encode(Workspace(model: .chatGPT, welcomeCompleted: true))
            .write(to: root.appending(path: WorkspaceStore.indexName))
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.provider-limits-test", piAgentDirectory: pi,
                                   credentialExists: { _ in false }, readCredential: { _ in nil })
        defer { _ = model.terminate() }
        XCTAssertEqual(model.limitsProviders, [.piCodex, .piAnthropic, .piCopilot])
        try model.updateProviderPreferences(.piCopilot) { $0.enabled = false }
        XCTAssertEqual(model.limitsProviders, [.piCodex, .piAnthropic])
    }

    func testSidebarPicksUpNativeCodexLimitsAfterItsFirstEmptyRefresh() async throws {
        let sidecar = try Self.sidecar()
        let root = FileManager.default.temporaryDirectory.appending(path: "sidebar-codex-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let binary = root.appending(path: "codex")
        try Data("#!/bin/sh\nexec \"$FIXTURE_NODE\" \"$FIXTURE_SERVER\" \"$@\"\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        var workspace = Workspace(model: .init(provider: .codex), welcomeCompleted: true)
        workspace.providers = ["codex": .init(binaryPath: binary.path), "claude": .init(enabled: false),
                               "copilot": .init(enabled: false)]
        try JSONEncoder().encode(workspace).write(to: root.appending(path: WorkspaceStore.indexName))
        let pi = root.appending(path: "no-pi-sign-in")
        let env = ["HOME": root.path, "PATH": "/usr/bin:/bin", "FIXTURE_NODE": sidecar.node.path,
                   "FIXTURE_SERVER": sidecar.root.appending(path: "fixtures/codex-app-server.mjs").path,
                   "CODEX_FIXTURE_LOG": root.appending(path: "requests").path, "CODEX_FIXTURE_ACCOUNT": "chatgpt",
                   "CODEX_FIXTURE_RATE_LIMITS": #"{"rateLimits":{"primary":{"usedPercent":28,"windowDurationMins":300},"secondary":{"usedPercent":59,"windowDurationMins":10080}}}"#]
        let script = sidecar.root.appending(path: "agent-status.mjs").path
        let store = ProviderLimitsStore(loginDirectory: pi, makeAgentHelper: {
            try ProviderLimitsStore.Helper(config: nil, cwd: root.path, executable: sidecar.node,
                                           arguments: [script], environment: env)
        })
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.sidebar-limits-test", piAgentDirectory: pi,
                                   makeAgentProcess: { name, _ in
            XCTAssertEqual(name, "agent-status.mjs")
            return try PiProcess(config: nil, cwd: root.path, executable: sidecar.node, arguments: [script], environment: env)
        }, providerLimits: store)
        defer { _ = model.terminate() }

        model.refreshProviderLimits(automatic: true)
        XCTAssertTrue(store.readings.isEmpty)
        model.checkAgents()
        try await until("the sidebar to receive the CLI reading") { !store.readings.isEmpty && !store.refreshing }
        let shown = SidebarLimitsSelection(stored: "").shown(in: store.readings)
        XCTAssertEqual(shown.map(\.provider), [.codex])
        XCTAssertEqual(shown.first?.ringWindows.outer?.remainingPercent, 72)
        XCTAssertEqual(shown.first?.ringWindows.inner?.remainingPercent, 41)
        XCTAssertTrue(SidebarLimitsSelection(stored: "-").shown(in: store.readings).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pi.path))
        try model.updateProviderPreferences(.codex) { $0.enabled = false }
        XCTAssertTrue(store.readings.isEmpty)
    }

    func testSidebarShowsChosenAccountsAsDoubleRings() throws {
        let readings = Self.sampleReadings(at: now)
        let claude = readings[0]
        XCTAssertEqual(claude.ringWindows.outer?.id, "five_hour")
        XCTAssertEqual(claude.ringWindows.inner?.id, "seven_day", "The Opus allowance stays out of the rings")
        XCTAssertNil(readings[1].ringWindows.outer, "ChatGPT reports no 5-hour window here")
        XCTAssertEqual(readings[1].ringWindows.inner?.id, "primary")
        XCTAssertEqual(claude.ringSummary, "Claude (Pi): 5h 72% · Week 41% · Week · Opus 88%")

        var selection = SidebarLimitsSelection(stored: "")
        XCTAssertEqual(selection.shown(in: readings).map(\.provider), [.piAnthropic, .piCodex], "Every account by default")
        selection.set(.piAnthropic, visible: false, in: readings)
        XCTAssertEqual(selection.stored, "pi:openai-codex")
        // A choice for an account that is not read right now survives changes to the others.
        selection.set(.piAnthropic, visible: true, in: [readings[0]])
        XCTAssertEqual(selection.stored, "pi:anthropic,pi:openai-codex")
        selection.set(.piAnthropic, visible: false, in: readings)
        selection.set(.piCodex, visible: false, in: readings)
        XCTAssertEqual(selection.stored, "-")
        XCTAssertTrue(selection.showsNothing)
        XCTAssertTrue(selection.shown(in: readings).isEmpty, "Turning every account off empties the row")
        XCTAssertEqual(SidebarLimitsSelection(stored: "pi:openai-codex/primary").shown(in: readings).map(\.provider), [.piCodex],
                       "Choices saved per window by earlier builds keep their account")

        var stored = "pi:openai-codex"
        let binding = Binding(get: { stored }, set: { stored = $0 })
        let items = SidebarLimitsSelection.menuItems(binding, readings: readings)
        XCTAssertEqual(items.compactMap(\.identifier),
                       ["sidebar-limit-pi:anthropic", "sidebar-limit-pi:openai-codex", "sidebar-limits-reset"])
        XCTAssertEqual(items.map(\.mark).filter { $0 == .checkbox(true) }.count, 1)
        items.first { $0.identifier == "sidebar-limit-pi:anthropic" }?.action()
        XCTAssertEqual(stored, "pi:anthropic,pi:openai-codex")
        items.first { $0.identifier == "sidebar-limits-reset" }?.action()
        XCTAssertEqual(stored, "")
        XCTAssertEqual(SidebarLimitsSelection.menuItems(binding, readings: []).map(\.title),
                       ["Show in sidebar", "No limits have been read yet.", "", "Reset to default"])
    }

    func testJapaneseLimitsWording() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let bundle = try XCTUnwrap(Bundle(path: package.appending(path: "Localization/ja.lproj").path))
        let ja = Locale(identifier: "ja")
        XCTAssertEqual(String(localized: "\(72)% left", bundle: bundle, locale: ja), "残り 72%")
        XCTAssertEqual(String(localized: "Resets \("12月5日 10:36") (in \("4日0時間"))", bundle: bundle, locale: ja),
                       "12月5日 10:36 にリセット（あと4日0時間）")
        XCTAssertEqual(String(localized: "\("ChatGPT") · \("週") limit", bundle: bundle, locale: ja), "ChatGPT · 週の上限")
        XCTAssertEqual(String(localized: "limits.short.weekly", defaultValue: "Week", bundle: bundle, locale: ja), "週")
        XCTAssertEqual(String(localized: "resets in \("4時間0分")", bundle: bundle, locale: ja), "4時間0分後にリセット")
        XCTAssertEqual(String(localized: "\(3)d \(5)h", bundle: bundle, locale: ja), "3日5時間")
        XCTAssertEqual(String(localized: "limits.session", defaultValue: "Session", bundle: bundle, locale: ja), "5時間")
        XCTAssertEqual(String(localized: "Usage limits", bundle: bundle, locale: ja), "使用上限")
        XCTAssertEqual(String(localized: "The provider is limiting how often limits are read. They’ll be read again after \("20:10").",
                              bundle: bundle, locale: ja),
                       "プロバイダーが上限の読み取りを制限しています。20:10 以降にもう一度読み取ります。")
    }

    /// Renders the limits views without a window. Set TNCODE_LIMITS_SNAPSHOTS to a directory to keep the PNGs.
    func testLimitsViewsRenderOffscreen() async throws {
        let unreadable = ProviderLimitsStore(loginDirectory: FileManager.default.temporaryDirectory, now: { self.now }, makeHelper: { _ in
            throw WorkspaceError("No helper in this test.")
        })
        unreadable.refresh([.piAnthropic, .piCodex], automatic: false)
        XCTAssertEqual(unreadable.limits[.piAnthropic]?.failure, .unavailable)
        // The panel counts down from the clock, so the samples reset from now.
        let current = Date.now
        let readings = Self.sampleReadings(at: current)
        let filled = try await filledStore(readings, now: current)
        XCTAssertEqual(filled.limits[.piAnthropic]?.title, "Claude (Pi) · Max")
        XCTAssertEqual(filled.limits[.piAnthropic]?.windows.map(\.remainingPercent), [72, 41, 88])

        let environment = ProcessInfo.processInfo.environment
        let output = environment["TNCODE_LIMITS_SNAPSHOTS"].map { URL(filePath: $0, directoryHint: .isDirectory) }
        // TNCODE_DESIGN_LOCALE=ja renders with Localization/ja.lproj, as the packaged app does.
        if output != nil, let locale = environment["TNCODE_DESIGN_LOCALE"] {
            let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent()
            DesignLocalizedBundle.override = try XCTUnwrap(Bundle(path: package.appending(path: "Localization/\(locale).lproj").path))
            DesignLocalizedBundle.installOverrides()
            object_setClass(Bundle.main, DesignLocalizedBundle.self)
        }
        for scheme in [ColorScheme.dark, .light] {
            let palette = T3Palette(scheme)
            let usage = ProviderLimitsSection(store: filled, providers: [.piAnthropic, .piCodex], now: current)
            let failed = ProviderLimitsSection(store: unreadable, providers: [.piAnthropic, .piCodex], now: now)
            // As WorkspaceView stacks them: the tabs, the open panel, then the composer card.
            let composer = VStack(spacing: -ComposerShoulder.overlap) {
                HStack(spacing: 6) {
                    ComposerLimitsBadge(store: filled, provider: .piAnthropic, open: true) {}
                    ComposerStashBadge(count: 2, menuOpen: false) {}
                }
                .padding(.trailing, ComposerShoulder.inset * 2)
                .frame(maxWidth: .infinity, alignment: .trailing)
                ComposerLimitsPanel(store: filled, provider: .piAnthropic, refresh: {})
                    .padding(.horizontal, ComposerShoulder.inset)
                    .zIndex(0.5)
                RoundedRectangle(cornerRadius: 20).fill(palette.composerFill).frame(height: 96)
                    .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(palette.composerBorder) }
                    .zIndex(1)
            }
            // The sidebar's limits row above the footer buttons, then the details it opens.
            let sidebar = VStack(alignment: .leading, spacing: 0) {
                SidebarLimitsRow(store: filled, stored: .constant(""), running: false, refresh: {}, poll: {},
                                 openUsage: {}, chooseLimits: {})
                HStack(spacing: 4) {
                    ForEach([LucideGlyph.settings, .gitPullRequestArrow, .circleDot, .chartNoAxesColumn], id: \.self) { glyph in
                        LucideIcon(glyph).foregroundStyle(palette.sidebarIcon).frame(width: 32, height: 32)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                SidebarLimitsDetails(readings: filled.readings)
                    .t3PopupSurface()
                    .padding(.top, 16)
                    .padding(.leading, 8)
            }
            for (name, view, width, background) in [
                ("usage", AnyView(usage), 760.0, palette.canvas), ("usage-unreadable", AnyView(failed), 760, palette.canvas),
                ("composer", AnyView(composer), 640, palette.canvas), ("sidebar", AnyView(sidebar), 260, palette.sidebar),
            ] {
                let content = view.frame(width: width).padding(24).background(background).environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: content)
                renderer.scale = 2
                let image = try XCTUnwrap(renderer.nsImage, "\(name) did not render")
                XCTAssertGreaterThan(image.size.height, 40)
                if let output, let tiff = image.tiffRepresentation,
                   let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    try png.write(to: output.appending(path: "limits-\(name)-\(scheme == .dark ? "dark" : "light").png"))
                }
            }
        }
    }

    /// A store holding `readings`, read through a helper that prints them.
    private func filledStore(_ readings: [ProviderLimits], now: Date) async throws -> ProviderLimitsStore {
        let lines = try readings.map { reading -> String in
            let windows = reading.windows.map { window -> [String: Any] in
                var fields: [String: Any] = ["id": window.id, "kind": window.kind.rawValue, "usedPercent": window.usedPercent]
                if let resetsAt = window.resetsAt { fields["resetsAt"] = ISO8601DateFormatter().string(from: resetsAt) }
                if let minutes = window.windowMinutes { fields["windowMinutes"] = minutes }
                if let model = window.model { fields["model"] = model }
                return fields
            }
            let event: [String: Any] = ["type": "limits", "provider": reading.provider.limitsSource ?? "",
                                        "plan": reading.plan ?? "", "windows": windows]
            return String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
        }
        let store = ProviderLimitsStore(loginDirectory: FileManager.default.temporaryDirectory, now: { now }, makeHelper: { directory in
            try Self.helper(replying: (lines + [#"{"type":"done"}"#]).joined(separator: "\n"), in: directory)
        })
        store.refresh(readings.map(\.provider), automatic: false)
        try await until("the sample readings") { !store.refreshing }
        return store
    }

    // MARK: - Fixtures

    /// A helper that prints `reply` once it has read the request, as limits.mjs does.
    /// One that exits without reading can close the pipe before the store writes the request, and the reply is lost.
    static func helper(replying reply: String, in directory: URL) throws -> ProviderLimitsStore.Helper {
        try ProviderLimitsStore.Helper(config: directory, cwd: directory.path, executable: URL(filePath: "/bin/sh"),
                                       arguments: ["-c", #"read -r request; printf '%s\n' "$1""#, "limits-helper", reply],
                                       loginDirectory: directory)
    }

    private static func sampleReadings(at now: Date) -> [ProviderLimits] {
        [
            ProviderLimits(provider: .piAnthropic, plan: "max", windows: [
                ProviderLimitWindow(id: "five_hour", kind: .session, usedPercent: 28, resetsAt: now.addingTimeInterval(8040), windowMinutes: 300),
                ProviderLimitWindow(id: "seven_day", kind: .weekly, usedPercent: 59, resetsAt: now.addingTimeInterval(4 * 86_400), windowMinutes: 10_080),
                ProviderLimitWindow(id: "seven_day_opus", kind: .weekly, usedPercent: 12, resetsAt: now.addingTimeInterval(4 * 86_400),
                                    windowMinutes: 10_080, model: "Opus"),
            ], checkedAt: now),
            ProviderLimits(provider: .piCodex, plan: "pro", windows: [
                ProviderLimitWindow(id: "primary", kind: .weekly, usedPercent: 38, resetsAt: now.addingTimeInterval(4 * 86_400 + 3600), windowMinutes: 10_080),
            ], checkedAt: now),
        ]
    }

    private static func sidecar() throws -> (root: URL, node: URL) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sidecar")
        let env = ProcessInfo.processInfo.environment
        let node = env["PI_ROUTING_NODE"] ?? (env["PATH"] ?? "").split(separator: ":")
            .map { String($0) + "/node" }.first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let node, FileManager.default.fileExists(atPath: root.appending(path: "node_modules").path) else {
            throw XCTSkip("The limits helper test requires Node and the pinned Sidecar dependencies.")
        }
        return (root, URL(filePath: node))
    }

    private func until(_ description: String, _ matches: () -> Bool) async throws {
        for _ in 0..<500 {
            if matches() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for \(description).")
        throw WorkspaceError("Timed out waiting for \(description).")
    }
}
