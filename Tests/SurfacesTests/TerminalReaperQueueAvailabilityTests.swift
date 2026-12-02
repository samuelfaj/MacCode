import Darwin
import XCTest

@testable import Surfaces

/// `resumeOwnedLiveChild` (and `suspendOwnedLiveChild`) poll a child's state for
/// up to one second. That poll must not hold `childReapQueue`: the same serial
/// reaper serves every terminal's close, EOF and restart, so a single surface's
/// wait used to make unrelated terminals wait it out.
final class TerminalReaperQueueAvailabilityTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int

        init(_ value: Int) {
            self.value = value
        }

        var current: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func decrement() {
            lock.lock()
            value -= 1
            lock.unlock()
        }
    }

    func testResumePollDoesNotHoldTheGlobalReaperQueue() throws {
        try withSuspendedChild { pid in
            let pollStarted = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            // ~500 ms of polling: ten times the availability budget asserted below.
            let remaining = Counter(1_000)

            DispatchQueue.global(qos: .userInitiated).async {
                _ = TerminalPTYProcessRuntime.resumeOwnedLiveChild(
                    pid: pid,
                    processStatusReader: { _ in
                        pollStarted.signal()
                        remaining.decrement()
                        if remaining.current > 0 {
                            return .snapshot(
                                parentPID: UInt32(getpid()),
                                status: UInt32(SSTOP)
                            )
                        }
                        return .snapshot(
                            parentPID: UInt32(getpid()),
                            status: UInt32(SRUN)
                        )
                    }
                )
                finished.signal()
            }

            XCTAssertEqual(pollStarted.wait(timeout: .now() + 2), .success)

            // Another terminal's reaper-queue probe while this surface is still
            // polling for SIGCONT.
            let startedAt = DispatchTime.now().uptimeNanoseconds
            _ = TerminalPTYProcessRuntime.ownsLiveChild(pid: pid)
            let elapsedMs =
                Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
            XCTAssertLessThan(
                elapsedMs,
                100,
                "the global child reaper stayed unavailable for \(elapsedMs) ms while one surface polled for SIGCONT"
            )

            XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(remaining.current, 0, "the poll must still honour its own deadline budget")
        }
    }

    private func withSuspendedChild(_ body: (pid_t) throws -> Void) throws {
        let child = TerminalPTYProcessRuntime.spawn(
            cwd: NSTemporaryDirectory(),
            executable: "/bin/sleep",
            arguments: ["sleep", "30"],
            environment: ["PATH": "/usr/bin:/bin"],
            suspendedBeforeExec: true
        )
        guard child.pid > 0, child.masterFD >= 0 else {
            if child.masterFD >= 0 { Darwin.close(child.masterFD) }
            XCTFail("suspended PTY child fixture failed errno=\(errno)")
            return
        }
        defer {
            Darwin.close(child.masterFD)
            _ = Darwin.kill(child.pid, SIGKILL)
            var status: Int32 = 0
            while Darwin.waitpid(child.pid, &status, 0) < 0, errno == EINTR {}
        }

        try body(child.pid)
    }
}
