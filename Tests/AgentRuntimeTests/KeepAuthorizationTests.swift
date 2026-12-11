import XCTest
@testable import AgentRuntime

/// Keep admission is the boundary that stops an agent from shielding a process
/// it does not own, or from keeping one when the user never asked. WHY: a false
/// allow keeps a stray dev server forever; a false allow across runs crosses
/// thread ownership.
final class KeepAuthorizationTests: XCTestCase {
    private let threadA = "11111111-1111-1111-1111-111111111111"
    private let threadB = "22222222-2222-2222-2222-222222222222"
    private let scope = "/tmp/keep-test-app-support"

    private func row(
        _ pid: Int32,
        ppid: Int32 = 1,
        pgid: Int32? = nil,
        thread: String? = nil,
        scope: String? = "/tmp/keep-test-app-support"
    ) -> AgentResourceReaper.AgentProcessRow {
        var env: [String: String] = [:]
        if let thread { env[AgentResourceReaper.threadMarkerKey] = thread }
        if let scope { env[AgentResourceReaper.ownerScopeKey] = scope }
        return .init(
            pid: pid,
            ppid: ppid,
            pgid: pgid ?? pid,
            startTimeSec: 100,
            command: "bun run dev",
            env: env
        )
    }

    private func check(
        rows: [AgentResourceReaper.AgentProcessRow],
        pid: Int32,
        thread: String? = nil,
        scope: String? = nil,
        scheduled: Bool = false,
        delegated: Bool = false,
        reason: String = "user asked to keep the dev server"
    ) -> Result<Void, AgentResourceReaper.KeepAuthorization.Rejection> {
        AgentResourceReaper.KeepAuthorization.check(
            rows: rows,
            pid: pid,
            callerThread: thread ?? threadA,
            appScope: scope ?? self.scope,
            isScheduled: scheduled,
            isDelegated: delegated,
            reason: reason
        )
    }

    private func assertSame(
        _ result: Result<Void, AgentResourceReaper.KeepAuthorization.Rejection>,
        _ expected: Result<Void, AgentResourceReaper.KeepAuthorization.Rejection>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch (result, expected) {
        case (.success, .success):
            return
        case (.failure(let actual), .failure(let wanted)) where actual == wanted:
            return
        default:
            XCTFail("expected \(expected), got \(result)", file: file, line: line)
        }
    }

    func test_acceptsOwnThreadProcess() {
        assertSame(check(rows: [row(42, thread: threadA)], pid: 42), .success(()))
    }

    func test_acceptsProcessInheritingFromMarkedAncestor() {
        let rows = [
            row(10, thread: threadA),          // shell with the marker
            row(11, ppid: 10, thread: nil),    // platform binary child, no env
        ]
        assertSame(check(rows: rows, pid: 11), .success(()))
    }

    func test_acceptsProcessInheritingFromSingleMarkedGroup() {
        let rows = [
            row(10, pgid: 10, thread: threadA),
            row(11, pgid: 10, thread: nil),
        ]
        assertSame(check(rows: rows, pid: 11), .success(()))
    }

    func test_refusesEmptyReason() {
        assertSame(
            check(rows: [row(42, thread: threadA)], pid: 42, reason: "   "),
            .failure(.emptyReason)
        )
    }

    func test_refusesForeignThreadProcess() {
        assertSame(
            check(rows: [row(42, thread: threadB)], pid: 42),
            .failure(.notOwnedByCaller)
        )
    }

    func test_refusesOtherScopeProcess() {
        assertSame(
            check(rows: [row(42, thread: threadA, scope: "/tmp/user-stable-maccode")], pid: 42),
            .failure(.foreignScope)
        )
    }

    func test_refusesUnmarkedProcess() {
        assertSame(
            check(rows: [row(42, thread: nil, scope: nil)], pid: 42),
            .failure(.notOwnedByCaller)
        )
    }

    func test_refusesMissingProcess() {
        assertSame(check(rows: [], pid: 42), .failure(.notOwnedByCaller))
    }

    func test_refusesScheduledTaskRun() {
        assertSame(
            check(rows: [row(42, thread: threadA)], pid: 42, scheduled: true),
            .failure(.scheduledRun)
        )
    }

    func test_refusesDelegatedRun() {
        assertSame(
            check(rows: [row(42, thread: threadA)], pid: 42, delegated: true),
            .failure(.delegatedRun)
        )
    }
}
