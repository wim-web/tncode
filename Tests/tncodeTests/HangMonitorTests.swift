import os
import XCTest
@testable import tncode

final class HangMonitorTests: XCTestCase {
    @MainActor
    func testSavesOneReportPerHangAndKeepsTheLastSuccessfulSample() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        let diagnostics = root.appendingPathComponent("diagnostics", isDirectory: true)
        let report = diagnostics.appendingPathComponent("hang-sample.txt")
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let monitor = HangMonitor(root: root, interval: .milliseconds(25), timeout: .milliseconds(250)) {
            let call = calls.withLock { count in
                count += 1
                return count
            }
            return call == 2 ? nil : Data("Stack sample \(call)".utf8)
        }
        defer { monitor.stop() }

        let first = Data("Stack sample 1".utf8)
        let third = Data("Stack sample 3".utf8)

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.45))
        XCTAssertFalse(files.fileExists(atPath: diagnostics.path))
        XCTAssertTrue(waitWhileBlockingMain { (try? Data(contentsOf: report)) == first })

        Thread.sleep(forTimeInterval: 0.35)
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertEqual(try files.attributesOfItem(atPath: diagnostics.path)[.posixPermissions] as? Int, 0o700)

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertTrue(waitWhileBlockingMain { calls.withLock { $0 } == 2 })
        XCTAssertEqual(try Data(contentsOf: report), first)

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertTrue(waitWhileBlockingMain { (try? Data(contentsOf: report)) == third })
        XCTAssertEqual(try files.contentsOfDirectory(atPath: diagnostics.path), ["hang-sample.txt"])
    }

    @MainActor
    func testStoppingDoesNotWaitForAnInFlightSample() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let monitor = HangMonitor(root: root, interval: .milliseconds(25), timeout: .milliseconds(100)) {
            started.signal()
            _ = resume.wait(timeout: .now() + .seconds(3))
            finished.signal()
            return nil
        }

        XCTAssertEqual(started.wait(timeout: .now() + .seconds(3)), .success)
        monitor.stop()
        XCTAssertEqual(finished.wait(timeout: .now()), .timedOut)
        resume.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + .seconds(3)), .success)
    }

    @MainActor
    private func waitWhileBlockingMain(_ condition: () -> Bool) -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.01)
        } while ContinuousClock.now < deadline
        return false
    }
}
