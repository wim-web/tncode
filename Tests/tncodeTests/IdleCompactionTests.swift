import XCTest
@testable import tncode

/// T3 Code's Compact idle threads for Claude: the settings, the decisions and what the app sends.
@MainActor
final class IdleCompactionTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func reading(_ tokens: Int, at date: Date, ttl: Int? = 3_600_000, expires: Date? = nil) -> ThreadContextRecord {
        ThreadContextRecord(provider: .claude, reading: .init(
            usage: ThreadContextUsage(usedTokens: tokens, maxTokens: 1_000_000, promptCacheTtlMs: ttl,
                                      promptCacheExpiresAt: expires.map { Int($0.timeIntervalSince1970 * 1000) }),
            at: date))
    }

    // MARK: Settings

    func testEachClaudeInstanceOverridesTheDefaultWhichIsWhenYouReturn() throws {
        var workspace = Workspace()
        XCTAssertEqual(workspace.idleCompactionMode(for: .claude), .onReturn)
        workspace.idleCompaction = .beforeCacheExpires
        XCTAssertEqual(workspace.idleCompactionMode(for: .claude), .beforeCacheExpires)
        workspace.providers = [Provider.claude.rawValue: ProviderPreferences(idleCompaction: .off)]
        XCTAssertEqual(workspace.idleCompactionMode(for: .claude), .off)
        // Use default reads the default again.
        workspace.providers = [Provider.claude.rawValue: ProviderPreferences(idleCompaction: nil)]
        XCTAssertEqual(workspace.idleCompactionMode(for: .claude), .beforeCacheExpires)

        // Both are saved as T3 Code's mode names, and an instance's override is one of its customizations.
        workspace.providers = [Provider.claude.rawValue: ProviderPreferences(idleCompaction: .off)]
        workspace.dismissedResumeCompaction = [Provider.claude.rawValue]
        let saved = try JSONEncoder().encode(workspace)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        XCTAssertEqual(json["idleCompaction"] as? String, "beforeCacheExpires")
        XCTAssertEqual((json["providers"] as? [String: [String: Any]])?["claude"]?["idleCompaction"] as? String, "off")
        let decoded = try JSONDecoder().decode(Workspace.self, from: saved)
        XCTAssertEqual(decoded.idleCompactionMode(for: .claude), .off)
        XCTAssertEqual(decoded.dismissedResumeCompaction, ["claude"])
        let override = ProviderPreferences(idleCompaction: .onReturn)
        XCTAssertEqual(override.normalized(enabledByDefault: true).idleCompaction, .onReturn)
        XCTAssertNil(override.withoutCustomizations.idleCompaction)
        XCTAssertEqual(IdleCompactionMode.allCases.map(\.label),
                       ["When you return", "Before the cache expires (beta)", "Never"])
    }

    func testSettingsSaveAtOnceResetToTheDefaultAndReachClaudesResumePrompt() throws {
        let fixture = try IdleCompactionFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        model.connect()
        XCTAssertEqual(try fixture.lastOpen().runtime?.idleCompaction, "onReturn")

        model.setIdleCompaction(.beforeCacheExpires)
        XCTAssertEqual(model.workspace.idleCompaction, .beforeCacheExpires)
        XCTAssertEqual(fixture.savedWorkspace()?["idleCompaction"] as? String, "beforeCacheExpires")
        model.setIdleCompaction(nil)
        XCTAssertNil(model.workspace.idleCompaction)
        XCTAssertNil(fixture.savedWorkspace()?["idleCompaction"])

        try model.updateProviderPreferences(.claude) { $0.idleCompaction = .off }
        XCTAssertEqual(model.workspace.idleCompactionMode(for: .claude), .off)
        // Threads opened from now on answer Claude Code's resume prompt with the instance's mode.
        model.connect()
        XCTAssertEqual(try fixture.lastOpen().runtime?.idleCompaction, "off")

        var search = SettingsSearch()
        search.query = "idle cache"
        let available = SettingsSearchAvailability(hasProjectScope: false, usesCustomSearch: false)
        XCTAssertEqual(search.results(available: available).first?.anchor, .compactIdleThreads)
        XCTAssertEqual(search.results(available: available).first?.page, .model)
        _ = model.terminate()
    }

    // MARK: Decisions

    func testAThreadCompactsTwoMinutesBeforeItsPromptCacheExpires() {
        let expires = start.addingTimeInterval(3_600)
        let record = reading(250_000, at: start, expires: expires)
        let state = IdleCompaction.ThreadState()
        XCTAssertEqual(IdleCompaction.cacheExpiryWindow(record: record, state: state, now: start),
                       DateInterval(start: expires.addingTimeInterval(-120), end: expires))
        XCTAssertNil(IdleCompaction.cacheExpiryWindow(record: record, state: state, now: expires), "The cache already expired.")
        XCTAssertNil(IdleCompaction.cacheExpiryWindow(record: reading(199_999, at: start, expires: expires), state: state, now: start))
        XCTAssertNil(IdleCompaction.cacheExpiryWindow(record: reading(250_000, at: start), state: state, now: start),
                     "A cache whose end is unknown never compacts on its own.")
        var compacted = record
        compacted.compaction = .init(afterTokens: 30_000, at: start.addingTimeInterval(1))
        XCTAssertNil(IdleCompaction.cacheExpiryWindow(record: compacted, state: state, now: start))
        var codex = record
        codex.provider = .codex
        XCTAssertNil(IdleCompaction.cacheExpiryWindow(record: codex, state: state, now: start))

        let blockers: [WritableKeyPath<IdleCompaction.ThreadState, Bool>] = [
            \.archived, \.settled, \.snoozed, \.child, \.busy, \.waitingOnUser, \.pendingMergeBack, \.backgroundWork,
        ]
        for blocker in blockers {
            var blocked = state
            blocked[keyPath: blocker] = true
            XCTAssertNil(IdleCompaction.cacheExpiryWindow(record: record, state: blocked, now: start), "\(blocker)")
        }
        var elsewhere = state
        elsewhere.onClaude = false
        XCTAssertNil(IdleCompaction.cacheExpiryWindow(record: record, state: elsewhere, now: start))
    }

    func testTheNextMessageCompactsFirstOnceTheThreadSatIdlePastItsCache() {
        let record = reading(250_000, at: start)
        XCTAssertNil(IdleCompaction.returnTokens(record: record, mode: .onReturn, now: start.addingTimeInterval(3_599)))
        XCTAssertEqual(IdleCompaction.returnTokens(record: record, mode: .onReturn, now: start.addingTimeInterval(3_600)), 250_000)
        // Before the cache expires also compacts on return once the cache ran out; Never does neither.
        XCTAssertEqual(IdleCompaction.returnTokens(record: record, mode: .beforeCacheExpires, now: start.addingTimeInterval(7_200)),
                       250_000)
        XCTAssertNil(IdleCompaction.returnTokens(record: record, mode: .off, now: start.addingTimeInterval(7_200)))
        // A five-minute cache, and 70 minutes when Claude did not say.
        XCTAssertEqual(IdleCompaction.returnTokens(record: reading(250_000, at: start, ttl: 300_000), mode: .onReturn,
                                                   now: start.addingTimeInterval(300)), 250_000)
        let unknown = reading(250_000, at: start, ttl: nil)
        XCTAssertNil(IdleCompaction.returnTokens(record: unknown, mode: .onReturn, now: start.addingTimeInterval(69 * 60)))
        XCTAssertEqual(IdleCompaction.returnTokens(record: unknown, mode: .onReturn, now: start.addingTimeInterval(70 * 60)), 250_000)
        XCTAssertNil(IdleCompaction.returnTokens(record: reading(199_999, at: start), mode: .onReturn,
                                                 now: start.addingTimeInterval(7_200)))
        var compacted = record
        compacted.compaction = .init(afterTokens: 30_000, at: start.addingTimeInterval(10))
        XCTAssertNil(IdleCompaction.returnTokens(record: compacted, mode: .onReturn, now: start.addingTimeInterval(7_200)))

        XCTAssertTrue(IdleCompaction.isCommand(" /COMPACT "))
        XCTAssertFalse(IdleCompaction.isCommand("/compact", attachments: 1))
        XCTAssertTrue(IdleCompaction.startsWithCommand("/compact keep the tests"))
        XCTAssertFalse(IdleCompaction.startsWithCommand("/compacted"))
    }

    func testTheTranscriptShowsACompactMessageAsItsCompaction() throws {
        let json = #"""
        [{"id":"1","role":"user","text":"/compact","idleCompaction":"beforeCacheExpires",
          "compactions":[{"beforeTokens":250000,"afterTokens":31000}]},
         {"id":"2","role":"user","text":"/compact","idleCompaction":"onReturn"},
         {"id":"3","role":"user","text":"Fix it","compactions":[{"beforeTokens":250431,"afterTokens":28000,"idleAge":"1h 15m"},{}]},
         {"id":"4","role":"user","text":"/compact","compactions":[{"afterTokens":9000}]},
         {"id":"5","role":"user","text":"/compact"}]
        """#
        let messages = try JSONDecoder().decode([ChatMessage].self, from: Data(json.utf8))
        XCTAssertEqual(messages.map(TranscriptCompactionRow.replacesMessage), [true, true, false, true, false])
        XCTAssertEqual(TranscriptCompactionRow.lines(for: messages[0], active: false),
                       ["Auto-compacted before cache expiry 250k → 31k tokens"])
        XCTAssertEqual(TranscriptCompactionRow.lines(for: messages[1], active: true), ["Compacting…"])
        XCTAssertEqual(TranscriptCompactionRow.lines(for: messages[1], active: false), ["Context compaction"])
        XCTAssertEqual(TranscriptCompactionRow.lines(for: messages[2], active: false),
                       ["Context compacted after 1h 15m idle 250k → 28k tokens", "Context compacted"])
        XCTAssertEqual(TranscriptCompactionRow.lines(for: messages[3], active: false), ["Context compacted"])
        XCTAssertEqual(TranscriptCompactionRow.lines(for: messages[4], active: true), [])
        XCTAssertEqual(IdleCompactionReason.beforeCacheExpires.activeTitle, "Compacting before the cache expires…")
        XCTAssertEqual(TranscriptCompaction(beforeTokens: 190_000, afterTokens: 30_000).text(reason: nil),
                       "Context compacted 190k → 30k tokens")
        XCTAssertEqual(TranscriptCompaction(afterTokens: 1).text(reason: .onReturn), "Context compacted before sending")
    }

    // MARK: When you return

    func testComposerCompactsBeforeSendingAndTheMessageWaitsInTheQueue() async throws {
        let fixture = try IdleCompactionFixture()
        defer { fixture.cleanUp() }
        var clock = start
        let model = fixture.open(now: { clock })
        model.connect()
        let worker = fixture.workers[0]
        worker.emit(.ready([]))
        model.draft = "Hello"
        model.send()
        let first = try XCTUnwrap(worker.prompts.last)
        worker.emit(.contextUsage(ThreadContextUsage(usedTokens: 250_000, maxTokens: 1_000_000, promptCacheTtlMs: 300_000)))
        worker.emit(.finished(turnID: first.turnID, [
            ChatMessage(id: "u1", role: .user, text: "Hello"), ChatMessage(id: "a1", role: .assistant, text: "Hi"),
        ], error: nil))
        XCTAssertNil(model.compactBeforeSendTokens(at: clock.addingTimeInterval(299)))
        clock = clock.addingTimeInterval(600)
        XCTAssertEqual(model.compactBeforeSendTokens(at: clock), 250_000)

        model.draft = "Continue"
        model.send()
        let compaction = try XCTUnwrap(worker.prompts.last)
        XCTAssertEqual(compaction.text, "/compact")
        XCTAssertEqual(compaction.idleCompaction, .onReturn)
        XCTAssertEqual(model.queuedMessages.map(\.text), ["Continue"])
        XCTAssertEqual(model.draft, "")
        let threadID = try XCTUnwrap(model.conversation?.id)
        // The compaction runs without showing as work in the sidebar.
        XCTAssertEqual(model.turnStatus(of: threadID), .working)
        XCTAssertNil(model.sidebarTurnStatus(of: threadID))
        worker.emit(.inputMode(turnID: compaction.turnID, .compacting))
        XCTAssertTrue(model.canSkipCompaction)
        XCTAssertFalse(model.canSteer)

        worker.emit(.finished(turnID: compaction.turnID, [
            ChatMessage(id: "u1", role: .user, text: "Hello"), ChatMessage(id: "a1", role: .assistant, text: "Hi"),
            ChatMessage(id: "c1", role: .user, text: "/compact", idleCompaction: .onReturn,
                        compactions: [.init(beforeTokens: 250_000, afterTokens: 30_000)]),
        ], error: nil))
        let sent = try XCTUnwrap(worker.prompts.last)
        XCTAssertEqual(sent.text, "Continue")
        XCTAssertNotNil(sent.queuedID)
        XCTAssertNil(sent.idleCompaction)
        XCTAssertEqual(model.sidebarTurnStatus(of: threadID), .working)
        _ = model.terminate()
    }

    func testKeepNeverDismissedAndCompactMessagesSendAsTheyAre() throws {
        let fixture = try IdleCompactionFixture()
        defer { fixture.cleanUp() }
        var clock = start
        let model = fixture.open(now: { clock })
        model.connect()
        let worker = fixture.workers[0]
        worker.emit(.ready([ChatMessage(id: "u1", role: .user, text: "Hello")]))
        worker.emit(.contextUsage(ThreadContextUsage(usedTokens: 250_000, promptCacheTtlMs: 300_000)))
        clock = clock.addingTimeInterval(3_600)
        XCTAssertEqual(model.compactBeforeSendTokens(at: clock), 250_000)

        // Keep sends with the full history.
        model.toggleKeepFullHistory()
        XCTAssertTrue(model.keepsFullHistory)
        XCTAssertFalse(model.compactsBeforeSending("Next", at: clock))
        model.toggleKeepFullHistory()
        // A message that is a /compact of its own needs none before it.
        XCTAssertFalse(model.compactsBeforeSending("/compact keep the API notes", at: clock))
        XCTAssertTrue(model.compactsBeforeSending("Next", at: clock))

        // Don't ask again at Claude Code's resume prompt stops the offer for the instance, and it stays stopped.
        worker.emit(.resumeCompactionDismissed)
        XCTAssertTrue(model.resumeCompactionDismissed(for: .claude))
        XCTAssertNil(model.compactBeforeSendTokens(at: clock))
        XCTAssertEqual(fixture.savedWorkspace()?["dismissedResumeCompaction"] as? [String], ["claude"])
        _ = model.terminate()
    }

    func testNeverOffersNoCompactionBeforeSending() throws {
        let fixture = try IdleCompactionFixture(providers: #"{"claude": {"idleCompaction": "off"}}"#)
        defer { fixture.cleanUp() }
        var clock = start
        let model = fixture.open(now: { clock })
        model.connect()
        let worker = fixture.workers[0]
        worker.emit(.ready([ChatMessage(id: "u1", role: .user, text: "Hello")]))
        worker.emit(.contextUsage(ThreadContextUsage(usedTokens: 250_000, promptCacheTtlMs: 300_000)))
        clock = clock.addingTimeInterval(3_600)
        XCTAssertNil(model.compactBeforeSendTokens(at: clock))
        model.draft = "Next"
        model.send()
        XCTAssertEqual(worker.prompts.last?.text, "Next")
        _ = model.terminate()
    }

    // MARK: Before the cache expires

    func testTheOpenThreadCompactsBeforeItsCacheExpiresAfterATurn() async throws {
        let fixture = try IdleCompactionFixture(defaultMode: "beforeCacheExpires")
        defer { fixture.cleanUp() }
        let clock = start
        let model = fixture.open(now: { clock })
        model.connect()
        let worker = fixture.workers[0]
        worker.emit(.ready([]))
        model.draft = "Hello"
        model.send()
        let first = try XCTUnwrap(worker.prompts.last)
        // The cache of the last request ends in a minute, inside the two-minute lead.
        worker.emit(.contextUsage(ThreadContextUsage(usedTokens: 250_000, promptCacheTtlMs: 300_000,
                                                     promptCacheExpiresAt: Int(clock.addingTimeInterval(60).timeIntervalSince1970 * 1000))))
        worker.emit(.finished(turnID: first.turnID, [
            ChatMessage(id: "u1", role: .user, text: "Hello"), ChatMessage(id: "a1", role: .assistant, text: "Hi"),
        ], error: nil))
        try await until { worker.prompts.count == 2 }
        let compaction = try XCTUnwrap(worker.prompts.last)
        XCTAssertEqual(compaction.text, "/compact")
        XCTAssertEqual(compaction.idleCompaction, .beforeCacheExpires)

        // The compaction's own end waits for nothing: the latest message is the /compact.
        worker.emit(.finished(turnID: compaction.turnID, [
            ChatMessage(id: "u1", role: .user, text: "Hello"), ChatMessage(id: "a1", role: .assistant, text: "Hi"),
            ChatMessage(id: "c1", role: .user, text: "/compact", idleCompaction: .beforeCacheExpires),
        ], error: nil))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(worker.prompts.count, 2)
        _ = model.terminate()
    }

    func testABackgroundThreadCompactsOnItsOwnWorkerWithoutShowingAsWork() async throws {
        let fixture = try IdleCompactionFixture(defaultMode: "beforeCacheExpires", threads: 2)
        defer { fixture.cleanUp() }
        let clock = start
        let model = fixture.open(now: { clock })
        model.connect()
        let first = fixture.workers[0]
        first.emit(.ready([]))
        model.draft = "Hello"
        model.send()
        let prompt = try XCTUnwrap(first.prompts.last)
        first.emit(.history([ChatMessage(id: "u1", role: .user, text: "Hello")]))
        // The user opens the other thread while the first one works: its turn goes on in the background.
        model.selectConversation(fixture.threads[1], in: fixture.project)
        XCTAssertEqual(model.conversation?.id, fixture.threads[1])
        first.emit(.contextUsage(ThreadContextUsage(usedTokens: 250_000, promptCacheTtlMs: 300_000,
                                                    promptCacheExpiresAt: Int(clock.addingTimeInterval(60).timeIntervalSince1970 * 1000))))
        first.emit(.finished(turnID: prompt.turnID, [
            ChatMessage(id: "u1", role: .user, text: "Hello"), ChatMessage(id: "a1", role: .assistant, text: "Hi"),
        ], error: nil))
        try await until { fixture.workers.count == 3 }
        let background = try XCTUnwrap(fixture.workers.last)
        XCTAssertEqual(background.open?.threadID, fixture.threads[0].uuidString)
        XCTAssertNil(model.sidebarTurnStatus(of: fixture.threads[0]))
        background.emit(.ready([]))
        let compaction = try XCTUnwrap(background.prompts.last)
        XCTAssertEqual(compaction.text, "/compact")
        XCTAssertEqual(compaction.idleCompaction, .beforeCacheExpires)
        XCTAssertNil(model.sidebarTurnStatus(of: fixture.threads[0]))
        let unseen = model.unseenTurnEnd(of: fixture.threads[0])
        background.emit(.finished(turnID: compaction.turnID, [
            ChatMessage(id: "c1", role: .user, text: "/compact", idleCompaction: .beforeCacheExpires),
        ], error: nil))
        XCTAssertTrue(background.closed)
        // A compaction leaves the sidebar's Done as it was.
        XCTAssertEqual(model.unseenTurnEnd(of: fixture.threads[0]), unseen)
        _ = model.terminate()
    }

    func testNothingCompactsOnItsOwnUnderTheDefaultAfterAFailureOrWhileWorkWaits() async throws {
        for (mode, failure, queued) in [("onReturn", nil, false), ("beforeCacheExpires", "Failed", false),
                                        ("beforeCacheExpires", nil, true)] as [(String, String?, Bool)] {
            let fixture = try IdleCompactionFixture(defaultMode: mode)
            defer { fixture.cleanUp() }
            let clock = start
            let model = fixture.open(now: { clock })
            model.connect()
            let worker = fixture.workers[0]
            worker.emit(.ready([]))
            model.draft = "Hello"
            model.send()
            let first = try XCTUnwrap(worker.prompts.last)
            worker.emit(.history([ChatMessage(id: "u1", role: .user, text: "Hello")]))
            if queued {
                model.draft = "Then this"
                model.queueDraft()
            }
            worker.emit(.contextUsage(ThreadContextUsage(usedTokens: 250_000, promptCacheTtlMs: 300_000,
                                                         promptCacheExpiresAt: Int(clock.addingTimeInterval(60).timeIntervalSince1970 * 1000))))
            worker.emit(.finished(turnID: first.turnID, [ChatMessage(id: "u1", role: .user, text: "Hello")], error: failure))
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(worker.prompts.contains { $0.text == "/compact" }, "\(mode) \(failure ?? "") \(queued)")
            if queued { XCTAssertEqual(worker.prompts.last?.text, "Then this") }
            _ = model.terminate()
        }
    }

    // MARK: Messages queued behind a compaction

    /// The message that waits for the compaction before sending, and one queued behind it, go out once the compaction
    /// ends while another thread is open: T3 Code sends a thread's queue wherever the user is.
    func testMessagesQueuedBehindACompactionGoOutWhileAnotherThreadIsOpen() async throws {
        let fixture = try IdleCompactionFixture(threads: 2)
        defer { fixture.cleanUp() }
        var clock = start
        let model = fixture.open(now: { clock })
        model.connect()
        let worker = fixture.workers[0]
        let earlier = [ChatMessage(id: "u1", role: .user, text: "Hello"), ChatMessage(id: "a1", role: .assistant, text: "Hi")]
        worker.emit(.ready(earlier))
        worker.emit(.contextUsage(ThreadContextUsage(usedTokens: 250_000, maxTokens: 1_000_000, promptCacheTtlMs: 300_000)))
        clock = clock.addingTimeInterval(3_600)
        model.draft = "Continue"
        model.send()
        let compaction = try XCTUnwrap(worker.prompts.last)
        XCTAssertEqual(compaction.idleCompaction, .onReturn)
        let compacted = earlier + [ChatMessage(id: "c1", role: .user, text: "/compact", idleCompaction: .onReturn)]
        worker.emit(.history(compacted))
        worker.emit(.inputMode(turnID: compaction.turnID, .compacting))
        model.draft = "And this"
        model.queueDraft()
        let queued = model.queuedMessages
        XCTAssertEqual(queued.map(\.text), ["Continue", "And this"])

        model.selectConversation(fixture.threads[1], in: fixture.project)
        fixture.workers[1].emit(.ready([]))
        worker.emit(.finished(turnID: compaction.turnID, compacted, error: nil))
        XCTAssertTrue(worker.closed)
        // A worker opens the thread again and sends the message that waited for the compaction.
        XCTAssertEqual(fixture.workers.count, 3)
        let next = fixture.workers[2]
        XCTAssertEqual(next.open?.threadID, fixture.threads[0].uuidString)
        XCTAssertEqual(model.turnStatus(of: fixture.threads[0]), .working)
        next.emit(.ready(compacted))
        let sent = try XCTUnwrap(next.prompts.last)
        XCTAssertEqual(sent.text, "Continue")
        XCTAssertEqual(sent.queuedID, queued[0].id)
        XCTAssertNil(sent.idleCompaction)
        let answered = compacted + [ChatMessage(id: "u2", role: .user, text: "Continue", queuedID: queued[0].id),
                                    ChatMessage(id: "a2", role: .assistant, text: "Sure")]
        next.emit(.finished(turnID: sent.turnID, answered, error: nil))

        // Then the one queued behind it, and nothing after that.
        XCTAssertEqual(fixture.workers.count, 4)
        let last = fixture.workers[3]
        last.emit(.ready(answered))
        let second = try XCTUnwrap(last.prompts.last)
        XCTAssertEqual(second.text, "And this")
        XCTAssertEqual(second.queuedID, queued[1].id)
        last.emit(.finished(turnID: second.turnID, answered + [
            ChatMessage(id: "u3", role: .user, text: "And this", queuedID: queued[1].id),
        ], error: nil))
        XCTAssertEqual(fixture.workers.count, 4)
        XCTAssertNil(model.turnStatus(of: fixture.threads[0]))
        XCTAssertEqual(model.unseenTurnEnd(of: fixture.threads[0]), .done)
        XCTAssertEqual(model.conversation?.id, fixture.threads[1])
        let projects = try XCTUnwrap(fixture.savedWorkspace()?["projects"] as? [[String: Any]])
        let threads = try XCTUnwrap(projects.first?["conversations"] as? [[String: Any]])
        let thread = try XCTUnwrap(threads.first { $0["id"] as? String == fixture.threads[0].uuidString })
        XCTAssertNil(thread["queuedMessages"])
        _ = model.terminate()
    }

    /// A compaction the app starts on its own leaves no paused queue behind: what the user queues while it runs goes
    /// out after it, whether the thread was open when it started or opened while it ran.
    func testAMessageQueuedWhileTheAppCompactsGoesOutAfterIt() async throws {
        // The thread was left and opened again, so its queue starts paused, before the compaction starts in it.
        do {
            let fixture = try IdleCompactionFixture(defaultMode: "beforeCacheExpires", threads: 2)
            defer { fixture.cleanUp() }
            var clock = start
            let model = fixture.open(now: { clock })
            model.connect()
            let worker = fixture.workers[0]
            worker.emit(.ready([]))
            model.draft = "Hello"
            model.send()
            let first = try XCTUnwrap(worker.prompts.last)
            // The cache ends just past the two-minute lead, so the compaction waits a moment.
            worker.emit(.contextUsage(ThreadContextUsage(usedTokens: 250_000, promptCacheTtlMs: 300_000,
                                                         promptCacheExpiresAt: Int(clock.addingTimeInterval(120.2).timeIntervalSince1970 * 1000))))
            let earlier = [ChatMessage(id: "u1", role: .user, text: "Hello"), ChatMessage(id: "a1", role: .assistant, text: "Hi")]
            worker.emit(.finished(turnID: first.turnID, earlier, error: nil))
            model.selectConversation(fixture.threads[1], in: fixture.project)
            fixture.workers[1].emit(.ready([]))
            model.selectConversation(fixture.threads[0], in: fixture.project)
            let reopened = try XCTUnwrap(fixture.workers.last)
            reopened.emit(.ready(earlier))
            XCTAssertTrue(model.queuePaused)
            clock = clock.addingTimeInterval(1)
            try await until { reopened.prompts.count == 1 }
            let compaction = try XCTUnwrap(reopened.prompts.last)
            XCTAssertEqual(compaction.idleCompaction, .beforeCacheExpires)
            model.draft = "After the compaction"
            model.queueDraft()
            reopened.emit(.finished(turnID: compaction.turnID, earlier + [
                ChatMessage(id: "c1", role: .user, text: "/compact", idleCompaction: .beforeCacheExpires),
            ], error: nil))
            XCTAssertEqual(reopened.prompts.last?.text, "After the compaction")
            XCTAssertNotNil(reopened.prompts.last?.queuedID)
            _ = model.terminate()
        }
        // The thread compacts in the background, and the user opens it while it does.
        do {
            let fixture = try IdleCompactionFixture(defaultMode: "beforeCacheExpires", threads: 2)
            defer { fixture.cleanUp() }
            let clock = start
            let model = fixture.open(now: { clock })
            model.connect()
            let first = fixture.workers[0]
            first.emit(.ready([]))
            model.draft = "Hello"
            model.send()
            let prompt = try XCTUnwrap(first.prompts.last)
            first.emit(.history([ChatMessage(id: "u1", role: .user, text: "Hello")]))
            model.selectConversation(fixture.threads[1], in: fixture.project)
            fixture.workers[1].emit(.ready([]))
            first.emit(.contextUsage(ThreadContextUsage(usedTokens: 250_000, promptCacheTtlMs: 300_000,
                                                        promptCacheExpiresAt: Int(clock.addingTimeInterval(60).timeIntervalSince1970 * 1000))))
            first.emit(.finished(turnID: prompt.turnID, [
                ChatMessage(id: "u1", role: .user, text: "Hello"), ChatMessage(id: "a1", role: .assistant, text: "Hi"),
            ], error: nil))
            try await until { fixture.workers.count == 3 }
            let background = fixture.workers[2]
            background.emit(.ready([]))
            let compaction = try XCTUnwrap(background.prompts.last)
            XCTAssertEqual(compaction.text, "/compact")

            model.selectConversation(fixture.threads[0], in: fixture.project)
            XCTAssertEqual(model.phase, .running)
            XCTAssertFalse(model.queuePaused)
            model.draft = "After the compaction"
            model.queueDraft()
            background.emit(.finished(turnID: compaction.turnID, [
                ChatMessage(id: "c1", role: .user, text: "/compact", idleCompaction: .beforeCacheExpires),
            ], error: nil))
            XCTAssertEqual(background.prompts.last?.text, "After the compaction")
            XCTAssertNotNil(background.prompts.last?.queuedID)
            _ = model.terminate()
        }
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out")
    }
}

@MainActor
private final class IdleCompactionFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let project = UUID()
    let threads: [UUID]
    private(set) var workers: [IdleCompactionWorker] = []

    init(providers: String = "{}", defaultMode: String? = nil, threads count: Int = 1) throws {
        threads = (0..<count).map { _ in UUID() }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let conversations = threads.enumerated().map { index, id in
            #"{"id": "\#(id)", "title": "Thread \#(index)", "archived": false}"#
        }.joined(separator: ",")
        let mode = defaultMode.map { #""idleCompaction": "\#($0)","# } ?? ""
        try Data("""
        {
          "projects": [{
            "id": "\(project)", "path": "\(root.path)", "title": "Fixture", "permission": "auto", "allowEdits": false,
            "selectedConversation": "\(threads[0])", "conversations": [\(conversations)]
          }],
          "selectedProject": "\(project)",
          \(mode)
          "model": {"provider": "claude", "model": "claude-opus-5-5"},
          "providers": \(providers)
        }
        """.utf8).write(to: root.appendingPathComponent("workspace.json"))
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    func savedWorkspace() -> [String: Any]? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("workspace.json")) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    func lastOpen() throws -> OpenConversation {
        try XCTUnwrap(workers.last?.open)
    }

    func open(now: @escaping () -> Date = Date.init) -> WorkspaceModel {
        WorkspaceModel(root: root, keychainService: "dev.tncode.idle-compaction.fixture", now: now,
                       piAgentDirectory: root.appending(path: "pi"),
                       credentialExists: { _ in false },
                       readCredential: { _ in nil },
                       makeProcess: { _, _ in
            XCTFail("Claude threads must not start Pi.")
            return IdleCompactionWorker()
        }, makeAgentProcess: { _, _ in
            let worker = IdleCompactionWorker()
            self.workers.append(worker)
            return worker
        })
    }
}

private final class IdleCompactionWorker: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private(set) var commands: [any Encodable] = []
    private(set) var closed = false

    var open: OpenConversation? { commands.compactMap { $0 as? OpenConversation }.last }
    var prompts: [SendPrompt] { commands.compactMap { $0 as? SendPrompt } }

    func send(_ command: any Encodable) throws { commands.append(command) }
    func close() {
        closed = true
        onEvent = nil
        onClose = nil
    }
    func emit(_ event: PiEvent) { onEvent?(event) }
}
