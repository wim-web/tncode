import Combine
import Foundation
import ObjectiveC
import os

/// What the app's own code is doing, counted where it runs: how often each kind of work ran, how long it took, and
/// how long the main thread went without a break. The diagnostic log gets a line for every ten seconds with enough
/// work in them to matter, and one for each long stretch of the main thread. Work that repeats without end then
/// shows in the log as what it is: one kind of work run tens of thousands of times while the main thread never
/// rests.
///
/// Nothing here runs on a schedule. A summary is written ten seconds after the work it covers began, and no work
/// means no summary.
final class DiagnosticActivity: @unchecked Sendable {
    /// A piece of work under way, from `begin` to `end`.
    struct Span {
        fileprivate let id: Int
    }

    static let shared = DiagnosticActivity()
    /// Seconds one summary covers.
    static let window = 10.0
    /// Seconds the main thread works without a break before the log has a line for that stretch.
    static let longStretch = 0.25
    /// The long stretches one window has a line each for. The summary counts the rest.
    static let stretchLines = 5
    /// What makes a window worth its summary: the seconds the main thread was busy, the times one kind of work ran,
    /// or the seconds one kind took.
    static let busyWorthNoting = 1.0
    static let countWorthNoting = 500
    static let secondsWorthNoting = 0.25

    private struct Tally {
        var count = 0
        var seconds = 0.0
        /// The stretch the next two are for.
        var stretch = -1
        var stretchCount = 0
        var stretchSeconds = 0.0

        mutating func add(seconds taken: Double, stretch current: Int) {
            count += 1
            seconds += taken
            if stretch != current {
                stretch = current
                stretchCount = 0
                stretchSeconds = 0
            }
            stretchCount += 1
            stretchSeconds += taken
        }
    }

    private struct Open {
        let id: Int
        let name: String
        let since: Double
        let onMainThread: Bool
    }

    private struct State {
        /// When the window began. Nil until some work opens one.
        var windowStart: Double?
        var tallies: [String: Tally] = [:]
        var open: [Open] = []
        var nextSpan = 0
        /// Counts the main thread's stretches, so a tally knows which one it last ran in.
        var stretch = 0
        /// When the main thread last stopped waiting. Nil while it waits.
        var stretchStart: Double?
        /// The window's busy seconds, from the stretches that ended in it.
        var busy = 0.0
        var longest = 0.0
        var longStretches = 0
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let watching = OSAllocatedUnfairLock(initialState: false)
    private let log: DiagnosticLog
    private let uptime: () -> Double
    private let later: (TimeInterval, @escaping @Sendable () -> Void) -> Void

    /// `later` runs a block after that many seconds, off the main thread: a window's summary is written then even
    /// when the main thread is stuck.
    init(log: DiagnosticLog = .shared,
         uptime: @escaping () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 },
         later: @escaping (TimeInterval, @escaping @Sendable () -> Void) -> Void = { seconds, block in
             DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: block)
         }) {
        self.log = log
        self.uptime = uptime
        self.later = later
    }

    /// One kind of work ran once. For work too short or too frequent to time, such as a view's update.
    func count(_ name: String) {
        let time = uptime()
        finish(state.withLockUnchecked { state in
            let turned = Self.turn(&state, at: time, for: .work)
            state.tallies[name, default: Tally()].add(seconds: 0, stretch: state.stretch)
            return turned
        })
    }

    /// A piece of work begins. While it runs, a line about a main thread that does not answer names it.
    func begin(_ name: String) -> Span {
        let time = uptime()
        let onMainThread = pthread_main_np() != 0
        var span = Span(id: 0)
        finish(state.withLockUnchecked { state in
            let turned = Self.turn(&state, at: time, for: .work)
            state.nextSpan += 1
            span = Span(id: state.nextSpan)
            state.open.append(Open(id: span.id, name: name, since: time, onMainThread: onMainThread))
            return turned
        })
        return span
    }

    func end(_ span: Span) {
        let time = uptime()
        finish(state.withLockUnchecked { state in
            let turned = Self.turn(&state, at: time, for: .work)
            guard let index = state.open.lastIndex(where: { $0.id == span.id }) else { return turned }
            let open = state.open.remove(at: index)
            state.tallies[open.name, default: Tally()].add(seconds: time - open.since, stretch: state.stretch)
            return turned
        })
    }

    /// Runs the work and counts it with the time it took.
    func measure<Value>(_ name: String, _ work: () throws -> Value) rethrows -> Value {
        let span = begin(name)
        defer { end(span) }
        return try work()
    }

    /// Follows the main thread through its run loop, so the log knows how long it worked without a break. Once.
    func watchMainThread() {
        guard watching.withLock({ watching -> Bool in
            defer { watching = true }
            return !watching
        }) else { return }
        let activities: CFRunLoopActivity = [.entry, .afterWaiting, .beforeWaiting]
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, 0) { [weak self] _, activity in
            if activity == .beforeWaiting { self?.stretchEnded() } else { self?.stretchBegan() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    /// The main thread stopped waiting and has work to do.
    func stretchBegan() {
        let time = uptime()
        finish(state.withLockUnchecked { state in
            let turned = Self.turn(&state, at: time, for: .work)
            if state.stretchStart == nil {
                state.stretch += 1
                state.stretchStart = time
            }
            return turned
        })
    }

    /// The main thread has nothing left to do and waits.
    func stretchEnded() {
        let time = uptime()
        finish(state.withLockUnchecked { state in
            var turned = Self.turn(&state, at: time, for: .work)
            guard let start = state.stretchStart else { return turned }
            state.stretchStart = nil
            let lasted = time - start
            state.busy += time - max(start, state.windowStart ?? start)
            state.longest = max(state.longest, lasted)
            guard lasted >= Self.longStretch else { return turned }
            state.longStretches += 1
            guard state.longStretches <= Self.stretchLines else { return turned }
            let ran = state.tallies.filter { $0.value.stretch == state.stretch }
                .map { Ran(name: $0.key, count: $0.value.stretchCount, seconds: $0.value.stretchSeconds) }
            turned.lines.append(Line(lead: "The main thread worked for \(Self.seconds(lasted)) seconds without a break. ",
                                     ran: ran))
            return turned
        })
    }

    /// What the main thread is in the middle of, for a line about it not answering. Nil while it waits, and when
    /// nothing follows it.
    func current() -> String? {
        let time = uptime()
        let line = state.withLockUnchecked { state -> Line? in
            guard let start = state.stretchStart else { return nil }
            var text = "It has worked for \(Self.seconds(time - start)) seconds without a break"
            let inside = state.open.filter(\.onMainThread)
                .map { "\($0.name) (\(Self.seconds(time - $0.since)) s)" }
            if !inside.isEmpty { text += ", inside " + inside.joined(separator: ", then ") }
            let ran = state.tallies.filter { $0.value.stretch == state.stretch }
                .map { Ran(name: $0.key, count: $0.value.stretchCount, seconds: $0.value.stretchSeconds) }
            return Line(lead: text + ". ", ran: ran)
        }
        return line.map { $0.lead + Self.describe($0.ran) }
    }

    /// Writes the summary of the window now, whatever its age. Before a report, and when the app quits.
    func flush() {
        let time = uptime()
        finish(state.withLockUnchecked { Self.turn(&$0, at: time, for: .flush) })
    }

    /// The window is ten seconds old. Called off the main thread, by `later`.
    func windowIsDue() {
        let time = uptime()
        finish(state.withLockUnchecked { Self.turn(&$0, at: time, for: .due) })
    }

    /// A line for the log, before what ran is put in order: that is done once the lock is given back, so that
    /// work the main thread counts meanwhile does not wait for it.
    private struct Line {
        var lead: String
        var ran: [Ran]
    }

    private struct Turned {
        var lines: [Line] = []
        /// A window opened: its summary is due in ten seconds.
        var opened = false
    }

    private struct Ran {
        let name: String
        let count: Int
        let seconds: Double
    }

    private func finish(_ turned: Turned) {
        for line in turned.lines { log.note(.activity, line.lead + Self.describe(line.ran)) }
        if turned.opened { later(Self.window) { [weak self] in self?.windowIsDue() } }
    }

    private enum Caller {
        /// Work that ran: it belongs to a window, so one is open afterwards.
        case work
        /// Ten seconds after a window opened.
        case due
        case flush
    }

    /// Closes the window when it is ten seconds old, with its summary when it is worth one, and opens the next
    /// when there is work for it.
    private static func turn(_ state: inout State, at time: Double, for caller: Caller) -> Turned {
        var turned = Turned()
        if let start = state.windowStart {
            // A millisecond early is on time: the clock `later` goes by is not this one to the last digit.
            guard caller == .flush || time - start >= window - 0.001 else { return turned }
            var busy = state.busy
            if let stretch = state.stretchStart { busy += time - max(stretch, start) }
            let ran = state.tallies.map { Ran(name: $0.key, count: $0.value.count, seconds: $0.value.seconds) }
                .filter { $0.count > 0 }
            if busy >= busyWorthNoting || ran.contains(where: {
                $0.count >= countWorthNoting || $0.seconds >= secondsWorthNoting
            }) {
                var text = "In \(seconds(time - start)) seconds the main thread was busy for \(seconds(busy))"
                if state.longStretches > stretchLines {
                    text += ", with \(state.longStretches) long stretches"
                }
                if let stretch = state.stretchStart, time - stretch >= longStretch {
                    text += ", and it is still in a stretch that began \(seconds(time - stretch)) seconds ago"
                } else if state.longest >= longStretch {
                    text += ", \(seconds(state.longest)) at the longest"
                }
                turned.lines.append(Line(lead: text + ". ", ran: ran))
            }
            // What ran in a stretch that is still going stays, for the line about that stretch.
            let going = state.stretchStart == nil ? -1 : state.stretch
            state.tallies = state.tallies.filter { $0.value.stretch == going }.mapValues { tally in
                var tally = tally
                tally.count = 0
                tally.seconds = 0
                return tally
            }
            state.busy = 0
            state.longest = 0
            state.longStretches = 0
            state.windowStart = nil
        }
        let goesOn: Bool
        switch caller {
        case .work: goesOn = true
        // A main thread still at work, or work still under way, is the next window's first work.
        case .due: goesOn = state.stretchStart != nil || !state.open.isEmpty
        case .flush: goesOn = false
        }
        if goesOn {
            state.windowStart = time
            turned.opened = true
        }
        return turned
    }

    /// `Ran: A 48211 times (2.1 s), B 300 times.` The most frequent first, then what took the longest.
    private static func describe(_ ran: [Ran]) -> String {
        guard !ran.isEmpty else { return "Nothing the app counts ran." }
        let frequent = ran.sorted { ($0.count, $1.name) > ($1.count, $0.name) }.prefix(6)
        let slow = ran.filter { $0.seconds >= 0.05 && !frequent.map(\.name).contains($0.name) }
            .sorted { ($0.seconds, $1.name) > ($1.seconds, $0.name) }.prefix(3)
        return "Ran: " + (frequent + slow).map { item in
            "\(item.name) \(item.count) \(item.count == 1 ? "time" : "times")"
                + (item.seconds >= 0.05 ? " (\(seconds(item.seconds)) s)" : "")
        }.joined(separator: ", ") + "."
    }

    private static func seconds(_ value: Double) -> String {
        String(format: "%.1f", value)
    }
}

private var countedChangesKey: UInt8 = 0

extension ObservableObject where ObjectWillChangePublisher == ObservableObjectPublisher {
    /// Counts every change the object announces, for as long as it lives. Each change redraws what reads the object,
    /// so one that keeps causing itself shows in the log by its count. Called once, at the end of `init`.
    func countChanges(as name: String) {
        let changes = objectWillChange.sink { _ in DiagnosticActivity.shared.count(name) }
        objc_setAssociatedObject(self, &countedChangesKey, changes, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}
