import CoreModel
import XCTest
@testable import AgentRuntime

/// The reaper's whole safety story is the pure selection: it must never stop a
/// process that is not provably an abandoned agent child. WHY: a false positive
/// kills a user shell or a live run; these tests pin every exclusion.
final class AgentResourceReaperTests: XCTestCase {
    private let threadA = "11111111-1111-1111-1111-111111111111"
    private let threadB = "22222222-2222-2222-2222-222222222222"
    private let threadC = "abcdef00-1111-2222-3333-444455556666"
    private let scope = "/tmp/reaper-test-app-support"

    private func row(
        _ pid: Int32,
        ppid: Int32 = 1,
        pgid: Int32? = nil,
        start: Int64 = 100,
        thread: String? = nil,
        userTerminal: Bool = false,
        command: String = "sleep 600",
        scope: String? = "/tmp/reaper-test-app-support"
    ) -> AgentResourceReaper.AgentProcessRow {
        var env: [String: String] = [:]
        if let thread { env[AgentResourceReaper.threadMarkerKey] = thread }
        if let scope { env[AgentResourceReaper.ownerScopeKey] = scope }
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
        known: Set<String> = [],
        kept: [(pid: Int32, start: Int64)] = [],
        protected: Set<Int32> = [],
        ownerScope: String = "/tmp/reaper-test-app-support"
    ) -> [AgentResourceReaper.ReapTarget] {
        AgentResourceReaper.select(
            rows: rows,
            ownerScope: ownerScope,
            threadsInUse: inUse,
            endedThreads: ended,
            isKnownThread: { known.contains($0) },
            now: now,
            graceFor: { _ in grace },
            kept: kept,
            protectedPIDs: protected
        )
    }

    // MARK: - Thread state

    func test_threadInUseIsNeverReaped() {
        let targets = select([row(501, thread: threadA)], inUse: [threadA], ended: [threadA: .distantPast])
        // Real markers are `UUID.uuidString` (uppercase); sweep sets are lowercased.
        XCTAssertTrue(select([row(511, thread: threadC.uppercased())], inUse: [threadC], ended: [threadC: .distantPast]).isEmpty)
        XCTAssertEqual(select([row(512, thread: threadC.uppercased())], ended: [threadC: .distantPast]).flatMap(\.pids), [512])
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

    func test_unknownThreadIsNeverReapedAndKnownIdleThreadIs() {
        XCTAssertTrue(select([row(504, thread: threadB)]).isEmpty)
        let targets = select([row(504, thread: threadB)], known: [threadB])
        XCTAssertEqual(targets.first?.threadId, threadB)
        XCTAssertEqual(targets.first?.reason, AgentResourceReaper.Reason.knownIdle)
    }

    func test_otherAppScopeIsNeverReaped() {
        XCTAssertTrue(select([row(507, thread: threadA, scope: "/tmp/other-app")], known: [threadA]).isEmpty)
    }

    func test_missingScopeIsNeverReaped() {
        XCTAssertTrue(select([row(508, thread: threadA, scope: nil)], known: [threadA]).isEmpty)
        XCTAssertTrue(select([row(509, thread: threadA, scope: "")], known: [threadA]).isEmpty)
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
        let targets = select([keptRow, sameGroup, descendant, unrelated], known: [threadA], kept: [(600, 7)])
        XCTAssertEqual(targets.flatMap(\.pids), [603])
    }

    func test_protectedPIDAndDescendantsAreUntouched() {
        let app = row(700, ppid: 1, pgid: 700, start: 9)
        let sidecar = row(701, ppid: 700, pgid: 701, thread: threadA)
        let other = row(702, ppid: 1, pgid: 702, thread: threadA)
        let targets = select([app, sidecar, other], known: [threadA], protected: [700])
        XCTAssertEqual(targets.flatMap(\.pids), [702])
    }

    // MARK: - Grouping

    func test_fullyOwnedProcessGroupBecomesOneGroupTarget() {
        let leader = row(800, pgid: 800, thread: threadA)
        let child = row(801, ppid: 800, pgid: 800, thread: threadA)
        let targets = select([leader, child], known: [threadA])
        XCTAssertEqual(targets.count, 1)
        XCTAssertEqual(targets.first?.pgid, 800)
        XCTAssertEqual(targets.first?.pids, [800, 801])
    }

    func testMixedGroupFallsBackToPerPIDTargets() {
        let candidate = row(900, pgid: 900, thread: threadA)
        let protectedMember = row(901, pgid: 900, thread: threadB)
        let targets = select([candidate, protectedMember], inUse: [threadB], known: [threadA])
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

    /// Apple platform binaries hide their environment; an ad-hoc re-signed
    /// copy behaves like any non-platform binary and exposes its markers.
    private func signedSleepCopy() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("resource-reaper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let copy = dir.appendingPathComponent("sleep")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: copy)
        for arguments in [["--remove-signature", copy.path], ["-s", "-", copy.path]] {
            let codesign = Process()
            codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            codesign.arguments = arguments
            codesign.standardOutput = FileHandle.nullDevice
            codesign.standardError = FileHandle.nullDevice
            try codesign.run()
            codesign.waitUntilExit()
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return copy
    }

    private func launchSleep(_ executable: URL, marker: String?, scope: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "nohup '\(executable.path)' 600 >/dev/null 2>&1 & echo $!"]
        var environment = ProcessInfo.processInfo.environment
        environment[AgentResourceReaper.ownerScopeKey] = scope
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
        return pid
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return condition()
    }

    func test_orphanedMarkedProcessIsReapedAndUnmarkedSurvives() throws {
        let sleepCopy = try signedSleepCopy()
        let marker = UUID().uuidString // uppercase, like the real env marker
        let scope = "/tmp/reaper-test-\(UUID().uuidString)"
        let markedPID = try launchSleep(sleepCopy, marker: marker, scope: scope)
        let unmarkedPID = try launchSleep(sleepCopy, marker: nil, scope: scope)
        addTeardownBlock {
            _ = kill(markedPID, SIGKILL)
            _ = kill(unmarkedPID, SIGKILL)
        }

        XCTAssertTrue(waitUntil {
            AgentResourceReaper.snapshot().first { $0.pid == markedPID }?.threadId == marker.lowercased()
        }, "snapshot must read the marker from a non-platform binary")

        let rows = AgentResourceReaper.snapshot()
        guard rows.contains(where: { $0.pid == unmarkedPID }) else {
            return XCTFail("unmarked process missing from snapshot")
        }
        let targets = AgentResourceReaper.select(
            rows: rows,
            ownerScope: scope,
            threadsInUse: [],
            endedThreads: [:],
            isKnownThread: { _ in true },
            now: Date(),
            graceFor: { _ in 0 },
            kept: [],
            protectedPIDs: []
        )
        XCTAssertTrue(targets.contains { $0.pids.contains(markedPID) }, "marked orphan must be selected")
        XCTAssertFalse(targets.contains { $0.pids.contains(unmarkedPID) }, "unmarked process must never be selected")

        // Never signal anything the test did not spawn, even if select is wrong.
        let spawned: Set<Int32> = [markedPID, unmarkedPID]
        let safeTargets = targets.filter { $0.pids.allSatisfy(spawned.contains) }
        XCTAssertEqual(safeTargets.count, targets.count, "select returned a pid this test did not spawn")
        guard safeTargets.count == targets.count else { return }

        AgentResourceReaper.execute(safeTargets, identity: AgentResourceReaper.identityMap(rows), termWait: 2)
        XCTAssertTrue(waitUntil { !AgentResourceReaper.isAlive(markedPID) }, "marked orphan must die")
        XCTAssertTrue(AgentResourceReaper.isAlive(unmarkedPID), "unmarked process must survive")
    }

    func test_hiddenEnvironmentInheritsThreadFromMarkedAncestorAndGroup() {
        let thread = UUID().uuidString.lowercased()
        let rows = [
            row(700, ppid: 1, pgid: 700, thread: thread),
            row(701, ppid: 700, pgid: 700, scope: nil),
            row(702, ppid: 1, pgid: 700, scope: nil),
            row(703, ppid: 1, pgid: 800),
            row(704, ppid: 1, pgid: 704, thread: UUID().uuidString)
        ]
        let targets = AgentResourceReaper.select(
            rows: rows,
            ownerScope: scope,
            threadsInUse: [rows[4].threadId!],
            endedThreads: [:],
            isKnownThread: { $0 == thread },
            now: Date(),
            graceFor: { _ in 0 },
            kept: [],
            protectedPIDs: []
        )
        let reaped = Set(targets.flatMap(\.pids))
        XCTAssertEqual(reaped, [700, 701, 702])
        XCTAssertFalse(targets.contains { $0.pids.contains(703) }, "unmarked tree without a marked relative stays")
        XCTAssertFalse(targets.contains { $0.pids.contains(704) }, "in-use thread stays")
        XCTAssertTrue(targets.allSatisfy { $0.threadId == thread })
    }

    // MARK: - Deadlines

    func test_awaitingOnlyWhenFinalMessageStartsWithTheMarker() {
        XCTAssertTrue(AgentResourceThreadEnd.isAwaiting(finalMessage: "[[RC_AWAITING]]\nwaiting on CI"))
        XCTAssertTrue(AgentResourceThreadEnd.isAwaiting(finalMessage: "  \n[[RC_AWAITING]] done later"))
        XCTAssertFalse(AgentResourceThreadEnd.isAwaiting(finalMessage: "prefix [[RC_AWAITING]]"))
        XCTAssertFalse(AgentResourceThreadEnd.isAwaiting(finalMessage: nil))
        XCTAssertFalse(AgentResourceThreadEnd.isAwaiting(finalMessage: ""))
    }

    func test_deadlineHonorsImmediateAwaitingAndPowerSource() {
        let now = Date()
        let ended = now.addingTimeInterval(-130)
        XCTAssertTrue(AgentResourceDeadline.isDue(.init(endedAt: ended, awaiting: false, immediate: true), now: now, onBattery: false))
        XCTAssertTrue(AgentResourceDeadline.isDue(.init(endedAt: ended, awaiting: false, immediate: false), now: now, onBattery: true))
        XCTAssertFalse(AgentResourceDeadline.isDue(.init(endedAt: now, awaiting: true, immediate: false), now: now, onBattery: false))
        XCTAssertEqual(AgentResourceDeadline.grace(.init(endedAt: now, awaiting: true, immediate: false), onBattery: true), 7200)
        XCTAssertEqual(AgentResourceDeadline.grace(.init(endedAt: now, awaiting: false, immediate: false), onBattery: false), 300)
    }

    @MainActor
    func test_stateClearsOnNewRunAndConsumesReapedThreads() {
        let state = AgentResourceReaperState()
        let thread = AgentThreadID(UUID())
        state.noteRunStarted(threadId: thread)
        XCTAssertEqual(state.dueThreadIDs(now: Date(), onBattery: false).count, 0)

        state.noteRunEnded(threadId: thread, finalMessage: "done", immediate: true)
        XCTAssertEqual(state.dueThreadIDs(now: Date(), onBattery: false), [thread])
        XCTAssertEqual(state.endedAtByThread().count, 1)

        state.noteRunStarted(threadId: thread)
        XCTAssertEqual(state.dueThreadIDs(now: Date(), onBattery: false).count, 0)
        XCTAssertEqual(state.endedAtByThread().count, 0)
    }

    @MainActor
    func test_stateKeepsAwaitingThreadUntilTheTwoHourCap() {
        let state = AgentResourceReaperState()
        let thread = AgentThreadID(UUID())
        state.noteRunEnded(threadId: thread, finalMessage: "[[RC_AWAITING]]\nwaiting", immediate: false)
        XCTAssertEqual(state.dueThreadIDs(now: Date(), onBattery: true).count, 0)
        XCTAssertEqual(state.graceByThread(onBattery: true).values.first, 7200)
    }

    @MainActor
    func test_consumeReapedDropsOnlyMatchingThreads() {
        let state = AgentResourceReaperState()
        let a = AgentThreadID(UUID())
        let b = AgentThreadID(UUID())
        state.noteRunEnded(threadId: a, finalMessage: nil, immediate: true)
        state.noteRunEnded(threadId: b, finalMessage: nil, immediate: true)
        state.consumeReaped([a.value.uuidString.lowercased()])
        XCTAssertEqual(state.endedAtByThread().keys.sorted(), [b.value.uuidString.lowercased()])
    }

}
