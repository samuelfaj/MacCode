import XCTest
@testable import AgentRuntime

/// The reaper's whole safety story is the pure selection: it must never stop a
/// process that is not provably an abandoned agent child. WHY: a false positive
/// kills a user shell or a live run; these tests pin every exclusion.
final class AgentResourceReaperTests: XCTestCase {
    private let threadA = "11111111-1111-1111-1111-111111111111"
    private let threadB = "22222222-2222-2222-2222-222222222222"

    private func row(
        _ pid: Int32,
        ppid: Int32 = 1,
        pgid: Int32? = nil,
        start: Int64 = 100,
        thread: String? = nil,
        userTerminal: Bool = false,
        command: String = "sleep 600"
    ) -> AgentResourceReaper.AgentProcessRow {
        var env: [String: String] = [:]
        if let thread { env[AgentResourceReaper.threadMarkerKey] = thread }
        if userTerminal { env[AgentResourceReaper.userTerminalKey] = "1" }
        return .init(
            pid: pid,
            ppid: ppid,
            pgid: pgid ?? pid,
            startTimeSec: start,
            command: command,
            env: env
        )
    }

    private func select(
        _ rows: [AgentResourceReaper.AgentProcessRow],
        inUse: Set<String> = [],
        ended: [String: Date] = [:],
        now: Date = Date(timeIntervalSince1970: 10_000),
        grace: TimeInterval = 300,
        kept: [(pid: Int32, start: Int64)] = [],
        protected: Set<Int32> = []
    ) -> [AgentResourceReaper.ReapTarget] {
        AgentResourceReaper.select(
            rows: rows,
            threadsInUse: inUse,
            endedThreads: ended,
            now: now,
            graceFor: { _ in grace },
            kept: kept,
            protectedPIDs: protected
        )
    }

    // MARK: - Thread state

    func test_threadInUseIsNeverReaped() {
        let targets = select([row(501, thread: threadA)], inUse: [threadA], ended: [threadA: .distantPast])
        XCTAssertTrue(targets.isEmpty)
    }

    func test_endedThreadPastGraceIsReaped() {
        let targets = select(
            [row(502, thread: threadA)],
            ended: [threadA: Date(timeIntervalSince1970: 9_000)],
            grace: 300
        )
        XCTAssertEqual(targets.flatMap(\.pids), [502])
    }

    func test_endedThreadWithinGraceIsNotReaped() {
        let targets = select(
            [row(503, thread: threadA)],
            ended: [threadA: Date(timeIntervalSince1970: 9_900)],
            grace: 300
        )
        XCTAssertTrue(targets.isEmpty)
    }

    func test_unknownThreadOrphanIsReaped() {
        let targets = select([row(504, thread: threadB)])
        XCTAssertEqual(targets.first?.threadId, threadB)
        XCTAssertEqual(targets.first?.reason, AgentResourceReaper.Reason.unknownThread)
    }

    func test_unmarkedProcessIsNeverReaped() {
        XCTAssertTrue(select([row(505)]).isEmpty)
    }

    func test_userTerminalIsNeverReaped() {
        XCTAssertTrue(select([row(506, thread: threadA, userTerminal: true)]).isEmpty)
    }

    // MARK: - Protections

    func test_keptProcessAndItsGroupAndDescendantsAreUntouched() {
        let keptRow = row(600, ppid: 1, pgid: 600, start: 7)
        let sameGroup = row(601, pgid: 600, thread: threadA)
        let descendant = row(602, ppid: 600, pgid: 602, thread: threadA)
        let unrelated = row(603, ppid: 1, pgid: 603, thread: threadA)
        let targets = select([keptRow, sameGroup, descendant, unrelated], kept: [(600, 7)])
        XCTAssertEqual(targets.flatMap(\.pids), [603])
    }

    func test_protectedPIDAndDescendantsAreUntouched() {
        let app = row(700, ppid: 1, pgid: 700, start: 9)
        let sidecar = row(701, ppid: 700, pgid: 701, thread: threadA)
        let other = row(702, ppid: 1, pgid: 702, thread: threadA)
        let targets = select([app, sidecar, other], protected: [700])
        XCTAssertEqual(targets.flatMap(\.pids), [702])
    }

    // MARK: - Grouping

    func test_fullyOwnedProcessGroupBecomesOneGroupTarget() {
        let leader = row(800, pgid: 800, thread: threadA)
        let child = row(801, ppid: 800, pgid: 800, thread: threadA)
        let targets = select([leader, child])
        XCTAssertEqual(targets.count, 1)
        XCTAssertEqual(targets.first?.pgid, 800)
        XCTAssertEqual(targets.first?.pids, [800, 801])
    }

    func testMixedGroupFallsBackToPerPIDTargets() {
        let candidate = row(900, pgid: 900, thread: threadA)
        let protectedMember = row(901, pgid: 900, thread: threadB)
        let targets = select([candidate, protectedMember], inUse: [threadB])
        XCTAssertEqual(targets.count, 1)
        XCTAssertEqual(targets.first?.pids, [900])
        XCTAssertNil(targets.first?.pgid)
    }

    // MARK: - Grace policy

    func test_graceValues() {
        XCTAssertEqual(AgentResourceReaper.grace(onBattery: false, awaiting: false, immediate: true), 0)
        XCTAssertEqual(AgentResourceReaper.grace(onBattery: true, awaiting: false, immediate: true), 0)
        XCTAssertEqual(AgentResourceReaper.grace(onBattery: false, awaiting: true, immediate: false), 7200)
        XCTAssertEqual(AgentResourceReaper.grace(onBattery: true, awaiting: false, immediate: false), 120)
        XCTAssertEqual(AgentResourceReaper.grace(onBattery: false, awaiting: false, immediate: false), 300)
    }

    // MARK: - KERN_PROCARGS2 parsing

    func test_parseProcArgsReadsArgvAndFiltersEnvironment() {
        var bytes: [UInt8] = []
        func append(_ value: Int32) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        func appendCString(_ value: String) {
            bytes.append(contentsOf: Array(value.utf8))
            bytes.append(0)
        }
        append(2)
        appendCString("/usr/bin/env")
        bytes.append(0) // padding before argv[0]
        appendCString("/usr/bin/env")
        appendCString("bash")
        appendCString("RC_REMOTE_CODE_SUBAGENT_THREAD_ID=\(threadA)")
        appendCString("RC_REMOTE_CODE_USER_TERMINAL=1")
        appendCString("GROK_SESSION_ID=session-1")
        appendCString("HOME=/Users/someone")

        let parsed = AgentResourceReaper.parseProcArgs(bytes)
        XCTAssertEqual(parsed?.command, "/usr/bin/env bash")
        XCTAssertEqual(parsed?.env[AgentResourceReaper.threadMarkerKey], threadA)
        XCTAssertEqual(parsed?.env["GROK_SESSION_ID"], "session-1")
        XCTAssertNil(parsed?.env["HOME"])
        XCTAssertEqual(parsed?.env.count, 3)
    }

    // MARK: - Real processes

    private func launchSleep(marker: String?) throws -> (process: Process, pid: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "nohup /bin/sleep 600 >/dev/null 2>&1 & echo $!"]
        var environment = ProcessInfo.processInfo.environment
        if let marker {
            environment[AgentResourceReaper.threadMarkerKey] = marker
        } else {
            environment.removeValue(forKey: AgentResourceReaper.threadMarkerKey)
        }
        process.environment = environment
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = Int32(text) else { throw XCTSkip("shell did not report a pid: \(text)") }
        return (process, pid)
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return condition()
    }

    /// macOS 27 hides KERN_PROCARGS2 environments of other processes, so the
    /// env-marker half only runs when the OS still exposes them; the executor
    /// half always runs against real spawned processes.
    func test_orphanedMarkedProcessIsReapedAndUnmarkedSurvives() throws {
        let marker = UUID().uuidString
        let marked = try launchSleep(marker: marker)
        let unmarked = try launchSleep(marker: nil)
        addTeardownBlock {
            _ = kill(marked.pid, SIGKILL)
            _ = kill(unmarked.pid, SIGKILL)
        }

        XCTAssertTrue(waitUntil { AgentResourceReaper.snapshot().contains { $0.pid == marked.pid } })
        XCTAssertTrue(waitUntil { AgentResourceReaper.snapshot().contains { $0.pid == unmarked.pid } })

        let rows = AgentResourceReaper.snapshot()
        guard let markedRow = rows.first(where: { $0.pid == marked.pid }) else {
            return XCTFail("marked process missing from snapshot")
        }
        guard rows.contains(where: { $0.pid == unmarked.pid }) else {
            return XCTFail("unmarked process missing from snapshot")
        }

        let targets = AgentResourceReaper.select(
            rows: rows,
            threadsInUse: [],
            endedThreads: [:],
            now: Date(),
            graceFor: { _ in 0 },
            kept: [],
            protectedPIDs: [getpid()]
        )
        XCTAssertFalse(targets.contains { $0.pids.contains(unmarked.pid) }, "unmarked process must never be selected")

        if markedRow.threadId == marker {
            XCTAssertFalse(targets.contains { $0.pids.contains(unmarked.pid) })
            XCTAssertTrue(targets.contains { $0.pids.contains(marked.pid) }, "marked orphan must be selected")
        } else {
            // Platform hides the environment; still prove select rejects the
            // unmarked rows and that execute kills exactly the verified pid.
            XCTAssertFalse(targets.contains { $0.pids.contains(marked.pid) }, "unreadable marker must not be selected")
        }

        AgentResourceReaper.execute(targets, identity: [marked.pid: markedRow.startTimeSec], termWait: 2)
        if markedRow.threadId == marker {
            XCTAssertTrue(waitUntil { !AgentResourceReaper.isAlive(marked.pid) }, "marked orphan must die")
        } else {
            let synthetic = AgentResourceReaper.ReapTarget(
                pids: [marked.pid],
                pgid: nil,
                threadId: marker,
                reason: "test",
                command: markedRow.command
            )
            AgentResourceReaper.execute([synthetic], identity: [marked.pid: markedRow.startTimeSec], termWait: 2)
            XCTAssertTrue(waitUntil { !AgentResourceReaper.isAlive(marked.pid) }, "verified pid must die")
        }
        XCTAssertTrue(AgentResourceReaper.isAlive(unmarked.pid), "unmarked process must survive")
    }

}
