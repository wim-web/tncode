import AppKit
import SwiftUI
import XCTest
@testable import tncode

/// Thread details state and sizing, without windows.
@MainActor
final class ThreadDetailsTests: XCTestCase {
    func testPreviousWorktreeOffersTheMostRecentDifferentCheckout() {
        func thread(_ path: String, at time: TimeInterval, archived: Bool = false) -> Conversation {
            Conversation(id: UUID(), title: path, archived: archived, lastActiveAt: Date(timeIntervalSince1970: time),
                         location: .worktree(path: path, base: nil))
        }
        let current = thread("/current", at: 10)
        var unsent = thread("/unsent", at: 11)
        unsent.isDraft = true
        var project = Project(id: UUID(), path: "/project", title: "Project", conversations: [
            current, thread("/current", at: 9), thread("/archived", at: 8, archived: true), unsent,
        ])
        XCTAssertNil(project.previousWorktreePath(for: current))

        project.conversations += [thread("/older", at: 1), thread("/previous", at: 7)]
        XCTAssertEqual(project.previousWorktreePath(for: current), "/previous")
        let draft = Conversation(id: UUID(), title: "New thread", isDraft: true)
        XCTAssertEqual(project.previousWorktreePath(for: draft), "/current")
    }

    func testReselectingTheWorkspaceDoesNotRequestAMove() {
        let linked = ThreadLocation.worktree(path: "/linked", base: "main")
        let planned = ThreadLocation.newWorktree(branch: "topic", base: "refs/heads/main")
        XCTAssertFalse(ThreadLocationChoice.project.changes(.project))
        XCTAssertFalse(ThreadLocationChoice.existing(path: "/linked").changes(linked))
        XCTAssertFalse(ThreadLocationChoice.newWorktree.changes(planned))
        XCTAssertFalse(ThreadLocationChoice.create(branch: "topic", base: "refs/heads/main").changes(planned))
        XCTAssertTrue(ThreadLocationChoice.project.changes(planned))
        XCTAssertTrue(ThreadLocationChoice.existing(path: "/other").changes(linked))
        XCTAssertTrue(ThreadLocationChoice.create(branch: "topic", base: "refs/heads/stable").changes(planned))
    }

    func testInlineCardStartsOpenAndOnlyClosedThreadsAreStored() {
        let first = UUID(), second = UUID()
        var visibility = ThreadDetailsVisibility()
        XCTAssertTrue(visibility.isOpen(first, .inline))
        XCTAssertFalse(visibility.isOpen(first, .popover))

        visibility.toggle(first, .inline)
        visibility.toggle(second, .popover)
        XCTAssertFalse(visibility.isOpen(first, .inline))
        XCTAssertTrue(visibility.isOpen(second, .inline))
        XCTAssertTrue(visibility.isOpen(second, .popover))
        XCTAssertEqual(visibility.stored, first.uuidString)

        let restored = ThreadDetailsVisibility(stored: visibility.stored)
        XCTAssertFalse(restored.isOpen(first, .inline))
        XCTAssertFalse(restored.isOpen(second, .popover), "A popover never reopens after a launch.")

        visibility.retain([second])
        XCTAssertEqual(visibility.stored, "")
        XCTAssertTrue(visibility.isOpen(second, .popover))
    }

    func testItemsStoreOnlyChoicesThatDifferFromTheDefault() {
        var items = ThreadDetailsItems(stored: "")
        XCTAssertTrue(items.isDefault)
        XCTAssertFalse(items.shows(.usage), "Usage limits start hidden, as in T3 Code.")
        XCTAssertFalse(items.shows(.context), "The context window starts hidden, as in T3 Code.")
        XCTAssertEqual(items.shownCount, ThreadDetailsItem.allCases.count - 2)
        items.set(.openIn, visible: false)
        items.set(.lineage, visible: false)
        items.set(.usage, visible: true)
        XCTAssertEqual(items.stored, "openIn,lineage,+usage")
        let restored = ThreadDetailsItems(stored: items.stored)
        XCTAssertFalse(restored.shows(.openIn))
        XCTAssertTrue(restored.shows(.usage))
        XCTAssertEqual(ThreadDetailsItems(stored: "openIn,unknown,+branch,usage").hidden, [.openIn, .usage, .context],
                       "Entries that match the default are dropped.")
        items.set(.usage, visible: false)
        XCTAssertEqual(items.stored, "openIn,lineage")

        var stored = items.stored
        let binding = Binding(get: { stored }, set: { stored = $0 })
        let menu = ThreadDetailsItems.menuItems(binding)
        XCTAssertEqual(menu.first?.title, "Show in thread details")
        XCTAssertEqual(menu.filter { if case .checkbox = $0.mark { true } else { false } }.count,
                       ThreadDetailsItem.allCases.count)
        menu.first { $0.identifier == "thread-details-item-openIn" }?.action()
        XCTAssertEqual(stored, "lineage")
        menu.first { $0.identifier == "thread-details-item-usage" }?.action()
        XCTAssertEqual(stored, "lineage,+usage")
        menu.first { $0.identifier == "thread-details-items-reset" }?.action()
        XCTAssertEqual(stored, "")
    }

    func testContextWindowItemFollowsUsageInT3Order() {
        XCTAssertEqual(ThreadDetailsItem.allCases.suffix(2), [.usage, .context])
        XCTAssertEqual(ThreadDetailsItem.context.label, "Context window")
        var items = ThreadDetailsItems(stored: "")
        items.set(.context, visible: true)
        XCTAssertEqual(items.stored, "+context")
        XCTAssertTrue(ThreadDetailsItems(stored: "+context").shows(.context))
        XCTAssertFalse(ThreadDetailsItems(stored: "context").shows(.context))
        XCTAssertTrue(ThreadDetailsItems(stored: "context").isDefault, "Hiding a hidden item stores nothing.")
        items.set(.usage, visible: true)
        items.set(.branch, visible: false)
        XCTAssertEqual(items.stored, "branch,+usage,+context")
        items.set(.context, visible: false)
        XCTAssertEqual(items.stored, "branch,+usage")

        var stored = ""
        let binding = Binding(get: { stored }, set: { stored = $0 })
        let menu = ThreadDetailsItems.menuItems(binding)
        XCTAssertEqual(menu.last { if case .checkbox = $0.mark { true } else { false } }?.identifier,
                       "thread-details-item-context")
        menu.first { $0.identifier == "thread-details-item-context" }?.action()
        XCTAssertEqual(stored, "+context")
    }

    func testContextWindowFormatsTokensLikeT3() {
        let cases: [(Int, String)] = [
            (0, "0"), (999, "999"), (1_000, "1k"), (1_250, "1.3k"), (1_249, "1.2k"), (9_960, "10k"), (10_000, "10k"),
            (45_499, "45k"), (45_500, "46k"), (200_000, "200k"), (999_499, "999k"), (999_500, "1m"),
            (1_000_000, "1m"), (1_200_000, "1.2m"), (1_250_000, "1.3m"), (2_000_000, "2m"),
            // JavaScript's toFixed(1) rounds the stored double, which can sit just below or above the tie.
            (1_150, "1.1k"), (1_450, "1.4k"), (1_650, "1.6k"), (1_950, "1.9k"), (2_050, "2k"), (4_350, "4.3k"),
            (8_450, "8.4k"), (9_950, "9.9k"), (9_949, "9.9k"), (9_951, "10k"), (1_050, "1.1k"), (1_149, "1.1k"),
            (1_151, "1.2k"), (1_150_000, "1.1m"), (1_450_000, "1.4m"), (1_950_000, "1.9m"), (2_050_000, "2m"),
            (10_050_000, "10.1m"), (999_999, "1m"), (12_345_678, "12.3m"),
        ]
        for (tokens, text) in cases {
            XCTAssertEqual(ThreadContextUsage.compact(tokens), text, "\(tokens)")
        }
    }

    func testContextWindowShareToneAndAutoCompactTick() {
        let usage = ThreadContextUsage(usedTokens: 84_213, maxTokens: 200_000, autoCompactThreshold: 160_000)
        XCTAssertEqual(usage.usedPercent, 42)
        XCTAssertNil(usage.tone)
        XCTAssertEqual(usage.autoCompactTick, 80)
        XCTAssertEqual(usage.value, "84k / 200k")

        XCTAssertEqual(ThreadContextUsage(usedTokens: 159_000, maxTokens: 200_000).usedPercent, 80)
        XCTAssertEqual(ThreadContextUsage(usedTokens: 159_000, maxTokens: 200_000).tone, .warning)
        XCTAssertEqual(ThreadContextUsage(usedTokens: 158_999, maxTokens: 200_000).tone, nil, "79.4995% rounds to 79.")
        XCTAssertEqual(ThreadContextUsage(usedTokens: 179_000, maxTokens: 200_000).tone, .error, "89.5% rounds to 90.")
        XCTAssertEqual(ThreadContextUsage(usedTokens: 260_000, maxTokens: 200_000).usedPercent, 100)
        XCTAssertEqual(ThreadContextUsage(usedTokens: 0, maxTokens: 200_000).usedPercent, 0)

        XCTAssertNil(ThreadContextUsage(usedTokens: 1, maxTokens: 200_000, autoCompactThreshold: 200_000).autoCompactTick,
                     "A threshold at or past the window has no tick.")
        XCTAssertNil(ThreadContextUsage(usedTokens: 1, autoCompactThreshold: 160_000).autoCompactTick)

        let unknown = ThreadContextUsage(usedTokens: 45_000, maxTokens: 0)
        XCTAssertNil(unknown.usedPercent, "Without a window there is no share and no bar.")
        XCTAssertNil(unknown.tone)
        XCTAssertEqual(unknown.value, "45k")
    }

    func testContextWindowTooltipAndAccessibilityValue() {
        let locale = Locale(identifier: "en_US")
        let usage = ThreadContextUsage(usedTokens: 84_213, maxTokens: 200_000, autoCompactThreshold: 160_000)
        XCTAssertEqual(usage.tooltip(locale: locale), [
            "Context: 42% used", "84,213 of 200,000 tokens", "Compacts automatically at about 160,000 tokens.",
        ])
        XCTAssertEqual(usage.accessibilityValue, "42% used")
        let unknown = ThreadContextUsage(usedTokens: 45_000)
        XCTAssertEqual(unknown.tooltip(locale: locale), ["Context: 45k tokens used"])
        XCTAssertEqual(unknown.accessibilityValue, "45k tokens used")
        XCTAssertEqual(ThreadContextUsage(usedTokens: 1, maxTokens: 1_000, autoCompactThreshold: 2_000)
            .tooltip(locale: locale).last, "Compacts automatically at about 2,000 tokens.",
                       "The threshold line shows even when its tick cannot.")

        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let bundle = try? XCTUnwrap(Bundle(path: package.appending(path: "Localization/ja.lproj").path))
        let ja = Locale(identifier: "ja")
        XCTAssertEqual(usage.tooltip(locale: ja, bundle: bundle), [
            "コンテキスト: 42% 使用", "84,213 / 200,000 トークン", "約 160,000 トークンで自動的に圧縮されます。",
        ])
        XCTAssertEqual(unknown.tooltip(locale: ja, bundle: bundle), ["コンテキスト: 45k トークン使用"])
        XCTAssertEqual(String(localized: "Context", bundle: bundle, locale: ja), "コンテキスト")
        XCTAssertEqual(String(localized: "Context window", bundle: bundle, locale: ja), "コンテキストウィンドウ")
    }

    func testContextUsageDecodesFromTheWorker() throws {
        let decode = { (json: String) in try JSONDecoder().decode(PiEvent.self, from: Data(json.utf8)) }
        guard case let .contextUsage(usage) = try decode(
            #"{"type":"contextUsage","usage":{"usedTokens":84213,"maxTokens":200000,"autoCompactThreshold":160000}}"#
        ) else { return XCTFail("Expected a context usage event.") }
        XCTAssertEqual(usage, ThreadContextUsage(usedTokens: 84_213, maxTokens: 200_000, autoCompactThreshold: 160_000))
        guard case let .contextUsage(cleared) = try decode(#"{"type":"contextUsage","usage":null}"#) else {
            return XCTFail("Expected a context usage event.")
        }
        XCTAssertNil(cleared)
        guard case let .contextUsage(partial) = try decode(#"{"type":"contextUsage","usage":{"usedTokens":12}}"#) else {
            return XCTFail("Expected a context usage event.")
        }
        XCTAssertEqual(partial, ThreadContextUsage(usedTokens: 12))
        guard case let .contextCompaction(after) = try decode(#"{"type":"contextCompaction","afterTokens":30000}"#),
              case let .contextCompaction(uncounted) = try decode(#"{"type":"contextCompaction"}"#),
              case let .contextWindow(model, tokens) = try decode(#"{"type":"contextWindow","model":"claude-next-1","tokens":256000}"#)
        else { return XCTFail("Expected compaction and window events.") }
        XCTAssertEqual(after, 30_000)
        XCTAssertNil(uncounted)
        XCTAssertEqual(model, "claude-next-1")
        XCTAssertEqual(tokens, 256_000)
    }

    /// T3 Code's thread context window: a finished compaction newer than the latest reading wins with the count it
    /// left, against the reading's window and without a threshold; one without a count leaves no row.
    func testContextWindowTakesTheNewerOfReadingAndCompaction() {
        let start = Date(timeIntervalSince1970: 1_000)
        let reading = ThreadContextRecord.Reading(
            usage: ThreadContextUsage(usedTokens: 180_000, maxTokens: 200_000, autoCompactThreshold: 167_000), at: start)
        let later = start.addingTimeInterval(5)
        let counted = ThreadContextRecord.Compaction(afterTokens: 30_000, at: later)
        XCTAssertEqual(ThreadContextRecord.usage(reading: reading, compaction: counted),
                       ThreadContextUsage(usedTokens: 30_000, maxTokens: 200_000))
        XCTAssertNil(ThreadContextRecord.usage(reading: reading, compaction: .init(afterTokens: nil, at: later)))
        // An older compaction, or one at the same moment as the reading, gives way to it.
        XCTAssertEqual(ThreadContextRecord.usage(reading: reading, compaction: .init(afterTokens: 30_000, at: start)),
                       reading.usage)
        XCTAssertEqual(ThreadContextRecord.usage(reading: reading, compaction: nil), reading.usage)
        // Without a reading a counted compaction shows without a window.
        XCTAssertEqual(ThreadContextRecord.usage(reading: nil, compaction: counted), ThreadContextUsage(usedTokens: 30_000))
        XCTAssertNil(ThreadContextRecord.usage(reading: nil, compaction: nil))

        let record = ThreadContextRecord(provider: .claude, reading: reading, compaction: counted)
        XCTAssertEqual(record.nextTime(after: start), later.addingTimeInterval(0.001), "A later report is the newer.")
        XCTAssertEqual(record.nextTime(after: later.addingTimeInterval(60)), later.addingTimeInterval(60))
        XCTAssertEqual(ThreadContextRecord(provider: .claude).nextTime(after: start), start)
    }

    func testLineageSplitsParentsForksAndSubagentsLikeT3() {
        let projectID = UUID()
        let parent = Conversation(id: UUID(), title: "Parent")
        var thread = Conversation(id: UUID(), title: "Thread")
        thread.forkOrigin = .init(threadID: parent.id, messageID: "m1")
        var fork = Conversation(id: UUID(), title: "Fork")
        fork.forkOrigin = .init(threadID: thread.id, messageID: "m2")
        let running = Conversation(id: UUID(), title: "Subagent: Running child")
        let finished = Conversation(id: UUID(), title: "Finished child")
        let broken = Conversation(id: UUID(), title: "Broken child")
        let project = Project(id: projectID, path: "/project", title: "Project",
                              conversations: [parent, thread, fork, running, finished, broken])
        func task(_ child: UUID?, _ status: DelegatedTaskStatus, at time: TimeInterval) -> DelegatedTask {
            var task = DelegatedTask(id: UUID(), projectID: projectID, parentThreadID: thread.id, parentTurnID: nil,
                                     childThreadID: child, clientRequestID: nil, title: "Task", role: nil,
                                     model: ModelSettings(provider: .claude, model: "claude"), permission: .auto,
                                     isolation: .shared, createdAt: Date(timeIntervalSince1970: time), sourceDirectory: nil)
            task.status = status
            return task
        }
        let tasks = [task(running.id, .running, at: 1), task(finished.id, .completed, at: 2),
                     task(broken.id, .failed, at: 3), task(nil, .running, at: 4)]
        let lineage = ThreadLineage(thread: thread, project: project, projects: [project], parentAgent: nil,
                                    subagents: tasks, threadStatus: { _ in .done }, taskStatus: \.status)
        XCTAssertEqual(lineage.related.map(\.kind), [.parent, .fork])
        XCTAssertEqual(lineage.related.map(\.title), ["Parent", "Fork"])
        XCTAssertEqual(lineage.active.map(\.title), ["Running child"])
        XCTAssertEqual(lineage.previous.map(\.title), ["Broken child", "Finished child"], "Newest first.")
        XCTAssertEqual(lineage.previous.map(\.status), [.failed, .done])
        XCTAssertEqual(lineage.runningCount, 2, "A running subagent without a thread yet still counts.")
        XCTAssertTrue(lineage.showsHeading())

        let child = ThreadLineage(thread: running, project: project, projects: [project],
                                  parentAgent: (thread.id, projectID), subagents: [],
                                  threadStatus: { _ in .running }, taskStatus: \.status)
        XCTAssertEqual(child.related.map(\.kind), [.parentAgent])
        XCTAssertEqual(child.related.first?.threadID, thread.id)
        XCTAssertEqual(child.runningCount, 0)

        let onlyPrevious = ThreadLineage(thread: fork, project: Project(id: projectID, path: "/project", title: "Project",
                                                                        conversations: [fork]),
                                         projects: [project], parentAgent: nil, subagents: [tasks[1]],
                                         threadStatus: { _ in .done }, taskStatus: \.status)
        XCTAssertFalse(onlyPrevious.isEmpty)
        XCTAssertFalse(onlyPrevious.showsHeading(), "Previous agents carry their own label.")
        XCTAssertTrue(onlyPrevious.showsHeading(liveSession: true), "A live session shows the heading for its menu.")
    }

    func testSubagentTitlesAndElapsedTimesFollowT3() {
        XCTAssertEqual(ThreadLineage.subagentTitle("Subagent: Fix the build"), "Fix the build")
        XCTAssertEqual(ThreadLineage.subagentTitle("/root/agents/code_reviewer/"), "Code Reviewer")
        XCTAssertEqual(ThreadLineage.subagentTitle("Plain"), "Plain")
        XCTAssertEqual(ThreadLineage.compactElapsed(59), "59s")
        XCTAssertEqual(ThreadLineage.compactElapsed(61), "1m")
        XCTAssertEqual(ThreadLineage.compactElapsed(90 * 60), "1.5h")
        XCTAssertEqual(ThreadLineage.compactElapsed(60 * 60), "1h")
        XCTAssertEqual(ThreadLineage.compactElapsed(11 * 3600), "11h")
        XCTAssertEqual(ThreadLineage.remoteURL("[child](https://example.com/t/1)"), URL(string: "https://example.com/t/1"))
    }

    func testSubagentCardStatusUsesT3LabelsIconsAndColors() {
        let statuses: [DelegatedTaskStatus] = [.queued, .starting, .running, .waiting, .completed, .failed,
                                                .cancelled, .interrupted]
        let card = statuses.map(SubagentCardStatus.init)
        XCTAssertEqual(card, [.pending, .pending, .running, .waiting, .completed, .failed, .cancelled, .interrupted])
        XCTAssertEqual(card.map(\.label), ["Pending", "Pending", "Running", "Waiting", "Completed", "Failed",
                                           "Cancelled", "Interrupted"])
        XCTAssertEqual(SubagentCardStatus.idle.label, "Idle")
        XCTAssertEqual(card.map(\.tone), [.info, .info, .info, .info, .success, .error, .muted, .muted])
        XCTAssertEqual(card.map(\.glyph), [.circleDashed, .circleDashed, .circleDashed, .circleDashed, .circleCheck,
                                           .circleX, .circleDashed, .circleDashed])
        let palette = T3Palette(.light)
        XCTAssertEqual(SubagentCardStatus.running.color(palette), palette.info)
        XCTAssertEqual(SubagentCardStatus.failed.color(palette), palette.destructive)
        XCTAssertEqual(SubagentCardStatus.completed.color(palette), palette.success)
        XCTAssertEqual(SubagentCardStatus.cancelled.color(palette), palette.mutedForeground)
    }

    func testSubagentCardElapsedUsesSecondsThenMinutesThenHours() {
        XCTAssertEqual(ThreadLineage.cardElapsed(-3), "0s")
        XCTAssertEqual(ThreadLineage.cardElapsed(12.9), "12s")
        XCTAssertEqual(ThreadLineage.cardElapsed(185), "3m 05s")
        XCTAssertEqual(ThreadLineage.cardElapsed(59 * 60 + 59), "59m 59s")
        XCTAssertEqual(ThreadLineage.cardElapsed(3720), "1h 02m")
        XCTAssertEqual(ThreadLineage.cardElapsed(25 * 3600 + 600), "25h 10m")
    }

    func testSubagentSnippetPrefersResultOnceSettledAndCollapsesWhitespace() throws {
        XCTAssertEqual(ThreadLineage.snippet(settled: true, result: "  Fixed\n\n the   build ", progress: "Reading"),
                       "Fixed the build")
        XCTAssertEqual(ThreadLineage.snippet(settled: false, result: "Old result", progress: "\tReading files"),
                       "Reading files")
        XCTAssertEqual(ThreadLineage.snippet(settled: false, result: "Partial result", progress: "   "),
                       "Partial result", "Blank progress falls back to the result.")
        XCTAssertEqual(ThreadLineage.snippet(settled: true, result: nil, progress: "Last step"), "Last step")
        XCTAssertNil(ThreadLineage.snippet(settled: true, result: " \n ", progress: nil))
        XCTAssertNil(ThreadLineage.snippet(settled: false, result: nil, progress: nil))

        let long = String(repeating: "word ", count: 80)
        let cut = try XCTUnwrap(ThreadLineage.snippet(settled: true, result: long, progress: nil))
        XCTAssertEqual(cut.count, 280, "280 characters, the trailing space trimmed, then …")
        XCTAssertTrue(cut.hasSuffix("word…"))
        let spaced = String(repeating: "a      ", count: 50)
        XCTAssertEqual(ThreadLineage.snippet(settled: true, result: spaced, progress: nil),
                       Array(repeating: "a", count: 50).joined(separator: " "),
                       "Whitespace collapses before the 280-character limit applies.")
    }

    func testSubagentCardShowsOnlyWorkspaceThatDiffersFromTheParent() {
        let parentID = UUID()
        let parentProject = Project(id: parentID, path: "/repo", title: "Repo")
        let otherProject = Project(id: UUID(), path: "/other", title: "Other")
        XCTAssertEqual(ThreadLineage.workspaceRows(parentProjectID: parentID, parentDirectory: "/repo",
                                                   childProject: parentProject, childDirectory: "/repo",
                                                   childBranch: nil, childInWorktree: false), [])
        XCTAssertEqual(ThreadLineage.workspaceRows(parentProjectID: parentID, parentDirectory: "/repo",
                                                   childProject: parentProject, childDirectory: "/wt/delegate",
                                                   childBranch: "tncode/delegate-1", childInWorktree: true),
                       [.init(kind: .branch, value: "tncode/delegate-1")])
        XCTAssertEqual(ThreadLineage.workspaceRows(parentProjectID: parentID, parentDirectory: "/repo",
                                                   childProject: parentProject, childDirectory: "/wt/delegate",
                                                   childBranch: nil, childInWorktree: true),
                       [.init(kind: .worktree, value: "delegate")])
        let rows = ThreadLineage.workspaceRows(parentProjectID: parentID, parentDirectory: "/repo",
                                               childProject: otherProject, childDirectory: "/other",
                                               childBranch: nil, childInWorktree: false)
        XCTAssertEqual(rows, [.init(kind: .project, value: "Other"), .init(kind: .workspace, value: "other")])
        XCTAssertEqual(rows.map(\.glyph), [.folder, .folder])
        XCTAssertEqual(ThreadLineage.WorkspaceRow(kind: .branch, value: "b").glyph, .gitBranch)
    }

    func testRemoteSubagentLogoFollowsItsDriverElseItsInstance() {
        XCTAssertEqual(ThreadLineage.remoteProvider(driverKind: "claudeAgent", providerInstanceId: "claude-work"), .claude)
        XCTAssertEqual(ThreadLineage.remoteProvider(driverKind: nil, providerInstanceId: "codex"), .codex)
        XCTAssertNil(ThreadLineage.remoteProvider(driverKind: "pi", providerInstanceId: "copilot"),
                     "A reported driver without a logo here keeps the bot.")
        XCTAssertEqual(ThreadLineage.remoteProvider(driverKind: "copilot", providerInstanceId: "work"), .copilot)
        XCTAssertEqual(ThreadLineage.remoteProvider(driverKind: "openai", providerInstanceId: nil), .openai)
        XCTAssertNil(ThreadLineage.remoteProvider(driverKind: "cursor", providerInstanceId: "cursor-box"))
        XCTAssertNil(ThreadLineage.remoteProvider(driverKind: nil, providerInstanceId: nil))
    }

    func testDelegatedFromRowLeadsTheLineageAndShowsTheHeading() throws {
        let projectID = UUID()
        var thread = Conversation(id: UUID(), title: "Child")
        thread.delegatedFrom = .init(environmentID: "build-box", threadID: "parent-1", title: "Plan the release")
        let project = Project(id: projectID, path: "/project", title: "Project", conversations: [thread])
        let linked = ThreadLineage(thread: thread, project: project, projects: [project], parentAgent: nil,
                                   subagents: [], threadStatus: { _ in .done }, taskStatus: \.status,
                                   environmentLabel: { $0 == "build-box" ? "Build box" : nil })
        let row = try XCTUnwrap(linked.delegatedFrom)
        XCTAssertEqual(row.kind, .delegatedFrom)
        XCTAssertEqual(row.title, "Plan the release")
        XCTAssertEqual(row.environmentLabel, "Build box")
        XCTAssertEqual(row.status, .idle, "A muted dot.")
        XCTAssertFalse(linked.isEmpty)
        XCTAssertTrue(linked.showsHeading())

        let unlinked = ThreadLineage(thread: thread, project: project, projects: [project], parentAgent: nil,
                                     subagents: [], threadStatus: { _ in .done }, taskStatus: \.status)
        XCTAssertNil(unlinked.delegatedFrom?.environmentLabel, "Not linked here: nothing to open it with.")

        let plain = ThreadLineage(thread: Conversation(id: UUID(), title: "Plain"), project: project,
                                  projects: [project], parentAgent: nil, subagents: [],
                                  threadStatus: { _ in .done }, taskStatus: \.status)
        XCTAssertTrue(plain.isEmpty)
        XCTAssertFalse(plain.renders(liveSession: true, sideChats: 0))
        XCTAssertFalse(plain.renders(liveSession: false, sideChats: 2))
        XCTAssertTrue(plain.renders(liveSession: true, sideChats: 1), "A live session shows its menu beside side chats.")
        XCTAssertTrue(linked.renders(liveSession: false, sideChats: 0))
    }

    func testRemoteDelegationContractReadsOlderPeersAndKeepsTheirDigest() throws {
        let snapshot = try JSONDecoder().decode(RemoteDelegationSnapshot.self, from: Data("""
        {"taskId": "\(UUID().uuidString)", "status": "running", "hasPendingQuestion": false,
         "providerInstanceId": "codex-box"}
        """.utf8))
        XCTAssertNil(snapshot.driverKind)
        var reported = snapshot
        reported.driverKind = "claudeAgent"
        XCTAssertEqual(try JSONDecoder().decode(RemoteDelegationSnapshot.self,
                                                from: JSONEncoder().encode(reported)).driverKind, "claudeAgent")

        let older = """
        {"address": {"environmentId": "box", "taskId": "\(UUID().uuidString)"}, "providerInstanceId": "codex",
         "model": "m", "task": "Do it", "title": "Do it", "isolation": "shared",
         "runtimeMode": "auto", "interactionMode": "default"}
        """
        let start = try JSONDecoder().decode(RemoteDelegationStart.self, from: Data(older.utf8))
        XCTAssertNil(start.driverKind)
        XCTAssertNil(start.delegatedFrom)
        // Left out when unset, so a task saved before these fields keeps its launch digest.
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(start)) as? [String: Any])
        XCTAssertNil(encoded["driverKind"])
        XCTAssertNil(encoded["delegatedFrom"])
        var current = start
        current.delegatedFrom = .init(threadId: "t1", title: "Parent")
        XCTAssertEqual(try JSONDecoder().decode(RemoteDelegationStart.self, from: JSONEncoder().encode(current))
                           .delegatedFrom, .init(threadId: "t1", title: "Parent"))

        let thread = try JSONDecoder().decode(Conversation.self, from: Data(#"{"id": "\#(UUID().uuidString)", "title": "Old", "archived": false}"#.utf8))
        XCTAssertNil(thread.delegatedFrom)
    }

    func testMachineKindFollowsTheProductName() {
        XCTAssertEqual(ThisMac.kind(fromProductName: "MacBook Pro (14-inch, 2021)"), .laptop)
        XCTAssertEqual(ThisMac.kind(fromProductName: "Mac mini (2023)"), .macMini)
        XCTAssertEqual(ThisMac.kind(fromProductName: "Mac Studio (2022)"), .macStudio)
        XCTAssertEqual(ThisMac.kind(fromProductName: "iMac (24-inch, M1, 2021)"), .desktop)
        XCTAssertEqual(ThisMac.kind(fromProductName: "MacBookAir10,1"), .laptop)
        XCTAssertNil(ThisMac.kind(fromProductName: "Mac14,2"))
    }

    func testPreferredEditorFallsBackToTheFirstInstalledOne() throws {
        let installed = ExternalEditor.installed
        XCTAssertEqual(installed.last?.editor, .fileManager, "Finder is always there and comes last.")
        XCTAssertEqual(ExternalEditor.preferred("no-such-editor")?.editor, installed.first?.editor)
        XCTAssertEqual(ExternalEditor.preferred("file-manager")?.editor, .fileManager)
    }

    func testCardHugsItsRowsAndScrollsPastTheMaximum() {
        func height(rows: Int, maximum: CGFloat) -> CGFloat {
            let card = DetailsCardHeight(maxHeight: maximum) {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(0..<rows, id: \.self) { _ in Color.clear.frame(height: 32) }
                    }
                }
            }
            .frame(width: 280)
            return NSHostingView(rootView: card).fittingSize.height
        }
        XCTAssertEqual(height(rows: 3, maximum: 500), 96, accuracy: 0.5)
        XCTAssertEqual(height(rows: 30, maximum: 500), 500, accuracy: 0.5)
    }

    func testPopoverLeavesRoomUnderTheHeader() {
        let layout = WorkspaceLayout(viewportWidth: 900, workspaceSize: CGSize(width: 640, height: 720),
                                     preferredRightPanelWidth: nil, rightPanelDrag: 0, showingDetails: true)
        XCTAssertFalse(layout.detailsFitInline)
        XCTAssertEqual(layout.detailsPopoverHeight, 720 - 104)
    }
}
