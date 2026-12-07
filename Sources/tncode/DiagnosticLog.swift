import Darwin
import Foundation

/// What the app did, kept so trouble can be worked out afterwards: the threads it opened, the helpers it started,
/// what they sent, wrote to stderr and exited with, and the errors it showed. Any thread may add to it. The latest
/// entries stay in memory, for a report written while the main thread is stuck, and every entry goes to
/// `log.ndjson` once `open` has named the folder.
final class DiagnosticLog: @unchecked Sendable {
    enum Category: String, Codable {
        case app, thread, helper, error, watchdog
    }

    struct Entry: Codable, Equatable {
        var at: Date
        var category: Category
        var message: String
        /// The thread it is about.
        var thread: UUID?
        /// How many times it happened, when the entry stands for a run of the same thing.
        var count: Int?
        /// When the last of the run happened.
        var until: Date?
    }

    static let shared = DiagnosticLog()
    static let fileName = "log.ndjson"
    static let previousFileName = "log.previous.ndjson"
    /// A run is over once nothing has added to it for this long.
    static let runGap: TimeInterval = 10
    /// How often the file hears about a run that is still going.
    static let runWriteInterval: TimeInterval = 5

    /// A helper that is running: its name in the log, such as `agent-worker.mjs [4242]`, and its thread.
    struct Helper: Equatable {
        var source: String
        var thread: UUID?
    }

    private struct Key: Hashable {
        let category: Category
        let message: String
        let thread: UUID?
    }

    private struct Run {
        /// Where its entry sits in `entries`, counted from the first entry ever kept.
        let sequence: Int
        var entry: Entry
        /// The count the file has.
        var written: Int
        var writtenAt: Date
    }

    private let lock = NSLock()
    private var helpers: [Int32: Helper] = [:]
    private var entries: [Entry] = []
    private var dropped = 0
    private var runs: [Key: Run] = [:]
    private let capacity: Int
    private let maximumFileSize: Int
    private let now: () -> Date
    private let queue = DispatchQueue(label: "dev.tncode.diagnostics.log", qos: .utility)
    // The rest is only touched on `queue`.
    private var directory: URL?
    private var file: FileHandle?
    private var fileSize = 0
    private let encoder = DiagnosticLog.makeEncoder(pretty: false)

    init(capacity: Int = 400, maximumFileSize: Int = 2_000_000, now: @escaping () -> Date = Date.init) {
        self.capacity = capacity
        self.maximumFileSize = maximumFileSize
        self.now = now
    }

    /// The latest entries, oldest first.
    var recent: [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    /// The helpers that are running, by process: the watcher says in the log what each one is doing.
    var runningHelpers: [Int32: Helper] {
        lock.lock()
        defer { lock.unlock() }
        return helpers
    }

    /// A helper started (`helper`) or ended (nil).
    func setHelper(_ helper: Helper?, pid: Int32) {
        lock.lock()
        helpers[pid] = helper
        lock.unlock()
    }

    /// Adds an entry. `repeats` is for what happens many times a second, such as a chunk of a streamed reply: the
    /// same message for the same thread becomes one entry that counts them, and the file hears of it every few
    /// seconds, not every time.
    func note(_ category: Category, _ message: String, thread: UUID? = nil, repeats: Bool = false) {
        let time = now()
        var lines: [Entry] = []
        lock.lock()
        for (key, run) in runs where time.timeIntervalSince(run.entry.until ?? run.entry.at) >= Self.runGap {
            if run.written < run.entry.count ?? 1 { lines.append(run.entry) }
            runs[key] = nil
        }
        let key = Key(category: category, message: message, thread: thread)
        if repeats, var run = runs[key] {
            run.entry.count = (run.entry.count ?? 1) + 1
            run.entry.until = time
            if run.sequence >= dropped { entries[run.sequence - dropped] = run.entry }
            if time.timeIntervalSince(run.writtenAt) >= Self.runWriteInterval {
                lines.append(run.entry)
                run.written = run.entry.count ?? 1
                run.writtenAt = time
            }
            runs[key] = run
        } else {
            let entry = Entry(at: time, category: category, message: message, thread: thread, count: repeats ? 1 : nil)
            entries.append(entry)
            if entries.count > capacity {
                dropped += entries.count - capacity
                entries.removeFirst(entries.count - capacity)
            }
            if repeats {
                runs[key] = Run(sequence: dropped + entries.count - 1, entry: entry, written: 1, writtenAt: time)
            }
            lines.append(entry)
        }
        // Queued under the lock, so the file keeps the order the entries were added in.
        queue.async { [self] in append(lines) }
        lock.unlock()
    }

    /// Starts appending to `log.ndjson` in `directory`, beginning with what was added before there was a file.
    func open(_ directory: URL) {
        let time = now()
        lock.lock()
        let earlier = entries
        for (key, run) in runs {
            runs[key]?.written = run.entry.count ?? 1
            runs[key]?.writtenAt = time
        }
        queue.async { [self] in
            guard self.directory != directory else { return }
            try? file?.close()
            file = nil
            self.directory = directory
            append(earlier)
        }
        lock.unlock()
    }

    /// Returns once everything added so far is in the file, with the count of every run brought up to date.
    func flush() {
        var lines: [Entry] = []
        lock.lock()
        for (key, run) in runs where run.written < run.entry.count ?? 1 {
            lines.append(run.entry)
            runs[key]?.written = run.entry.count ?? 1
        }
        lock.unlock()
        queue.sync { append(lines) }
    }

    private func append(_ lines: [Entry]) {
        guard let directory, !lines.isEmpty else { return }
        var data = Data()
        for line in lines {
            guard let encoded = try? encoder.encode(line) else { continue }
            data.append(encoded)
            data.append(10)
        }
        let url = directory.appendingPathComponent(Self.fileName)
        do {
            if file != nil, fileSize > 0, fileSize + data.count > maximumFileSize {
                try file?.close()
                file = nil
                let previous = directory.appendingPathComponent(Self.previousFileName)
                try? FileManager.default.removeItem(at: previous)
                try FileManager.default.moveItem(at: url, to: previous)
            }
            if file == nil {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
                guard descriptor >= 0 else { return }
                let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                fileSize = Int((try? handle.seekToEnd()) ?? 0)
                file = handle
            }
            try file?.write(contentsOf: data)
            fileSize += data.count
        } catch {
            // The log is for working trouble out; it never becomes trouble itself. The next entry tries again.
            try? file?.close()
            file = nil
        }
    }

    /// Times are written with the local offset and milliseconds, such as `2026-12-07T14:13:07.123+09:00`.
    static func makeEncoder(pretty: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
            : [.sortedKeys, .withoutEscapingSlashes]
        let formatter = timeFormatter()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        let formatter = timeFormatter()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            guard let date = formatter.date(from: try container.decode(String.self)) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a time.")
            }
            return date
        }
        return decoder
    }

    private static func timeFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = .current
        return formatter
    }
}

/// An event that says more about itself in the diagnostic log than the name of its case.
protocol DiagnosticSummarizing {
    var diagnosticSummary: String? { get }
}

/// A helper's stderr for the diagnostic log, a line at a time. A helper that keeps writing gets a share of the log,
/// not all of it: lines past the first forty in ten seconds are counted, not kept.
final class DiagnosticErrorOutput: @unchecked Sendable {
    static let lineLimit = 600
    static let linesPerWindow = 40
    static let window: TimeInterval = 10

    private let log: DiagnosticLog
    private let source: String
    private let thread: UUID?
    private let now: () -> Date
    private var pending = Data()
    private var windowStart: Date
    private var kept = 0
    private var skipped = 0

    init(source: String, thread: UUID?, log: DiagnosticLog = .shared, now: @escaping () -> Date = Date.init) {
        self.source = source
        self.thread = thread
        self.log = log
        self.now = now
        windowStart = now()
    }

    /// Takes the bytes as they arrive. Called from one queue at a time.
    func append(_ data: Data) {
        pending.append(data)
        while let newline = pending.firstIndex(of: 10) {
            write(pending[pending.startIndex..<newline])
            pending.removeSubrange(pending.startIndex...newline)
        }
        // A line that never ends is written in pieces.
        if pending.count > 16_384 {
            write(pending)
            pending.removeAll()
        }
    }

    /// The helper closed its stderr: what it wrote without a newline counts as its last line.
    func finish() {
        if !pending.isEmpty { write(pending) }
        pending.removeAll()
        reportSkipped()
    }

    private func write(_ line: Data) {
        let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let time = now()
        if time.timeIntervalSince(windowStart) >= Self.window {
            reportSkipped()
            windowStart = time
            kept = 0
        }
        guard kept < Self.linesPerWindow else {
            skipped += 1
            return
        }
        kept += 1
        log.note(.helper, "\(source) stderr: \(text.prefix(Self.lineLimit))", thread: thread)
    }

    private func reportSkipped() {
        guard skipped > 0 else { return }
        log.note(.helper, "\(source) stderr: \(skipped) more lines not kept", thread: thread)
        skipped = 0
    }
}
