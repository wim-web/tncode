import CoreFoundation
import Darwin
import Foundation

final class HangMonitor: @unchecked Sendable {
    private enum Ping {
        case ready
        case waiting(SuspendingClock.Instant)
        case sampled
    }

    private let queue = DispatchQueue(label: "dev.tncode.hang-monitor", qos: .utility)
    private let timer: DispatchSourceTimer
    private let root: URL
    private let timeout: Duration
    private let sample: @Sendable () -> Data?

    // Only the monitoring queue reads or changes the outstanding ping.
    private var ping = Ping.ready

    init(root: URL, interval: DispatchTimeInterval = .seconds(1), timeout: Duration = .seconds(5),
         sample: @escaping @Sendable () -> Data? = { HangMonitor.sample() }) {
        self.root = root
        self.timeout = timeout
        self.sample = sample
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.check() }
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(10))
        timer.activate()
    }

    deinit { stop() }

    func stop() { timer.cancel() }

    private func check() {
        guard !timer.isCancelled else { return }
        let now = SuspendingClock.now
        switch ping {
        case .ready:
            ping = .waiting(now)
            let runLoop = CFRunLoopGetMain()
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
                self?.queue.async { [weak self] in self?.ping = .ready }
            }
            CFRunLoopWakeUp(runLoop)
        case .waiting(let sentAt) where sentAt.duration(to: now) >= timeout:
            ping = .sampled
            if let report = sample() { Self.save(report, in: root) }
        case .waiting, .sampled:
            break
        }
    }

    private static func sample() -> Data? {
        let output = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        process.arguments = [String(getpid()), "3", "10", "-file", "/dev/stdout"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            defer { if process.isRunning { process.terminate() } }
            let report = try output.fileHandleForReading.readToEnd()
            process.waitUntilExit()
            guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
            return report
        } catch {
            return nil
        }
    }

    private static func save(_ report: Data, in root: URL) {
        guard !report.isEmpty else { return }
        let folder = root.appendingPathComponent("diagnostics", isDirectory: true)
        let files = FileManager.default
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            let attributes = try files.attributesOfItem(atPath: folder.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  attributes[.ownerAccountID] as? uid_t == geteuid(),
                  let permissions = attributes[.posixPermissions] as? Int, permissions & 0o077 == 0 else { return }
            try report.write(to: folder.appendingPathComponent("hang-sample.txt"), options: .atomic)
        } catch {
            return
        }
    }
}
