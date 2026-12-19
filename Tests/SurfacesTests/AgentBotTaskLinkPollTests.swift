import XCTest
import CoreModel
@testable import Surfaces

/// WHY: the bot task capsule polls its run row every 2 s while it is on screen.
/// A deleted run row (nil) can never turn into a status, so polling it keeps the DB busy for as long as the transcript stays open.
@MainActor
final class AgentBotTaskLinkPollTests: XCTestCase {

    private func makeTask() -> BotParallelTask {
        BotParallelTask(botID: BotID(), conversationID: BotConversationID(), threadID: AgentThreadID(),
                        runID: AgentRunID(), title: "task")
    }

    /// WHY: the capsule is appended before its run row is written, so a first nil is not proof the run is gone.
    /// A row that already existed and then reads nil was deleted with its task thread; polling it again is wasted DB work.
    func test_rowDeletedAfterBeingSeen_endsPollAfterTheNil() async {
        var reads = 0
        var sleeps = 0
        var updates: [(AgentRunStatus?, Bool)] = []
        let script: [AgentRunStatus?] = [.running, nil]
        // Sleep throws after 5 calls only so a regression fails the assertions instead of hanging.
        await AgentBotTaskLink.pollStatus(task: makeTask(), loadStatus: { _ in
            defer { reads += 1 }
            return script[reads]
        }, sleep: { _ in
            sleeps += 1
            if sleeps > 5 { throw CancellationError() }
        }, update: { updates.append(($0, $1)) })
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(sleeps, 1)
        XCTAssertEqual(updates.map(\.1), [false, true])
    }

    /// WHY: a run whose row is not yet visible on the first read must still show its live status once the row lands.
    /// Ending on the first nil froze such a live run as "Status unavailable" for its whole duration.
    func test_rowNotYetWritten_keepsPollingUntilRowAppears() async {
        var reads = 0
        var sleeps = 0
        var updates: [(AgentRunStatus?, Bool)] = []
        let script: [AgentRunStatus?] = [nil, nil, .running, .completed]
        await AgentBotTaskLink.pollStatus(task: makeTask(), loadStatus: { _ in
            defer { reads += 1 }
            return script[reads]
        }, sleep: { _ in
            sleeps += 1
            if sleeps > 10 { throw CancellationError() }
        }, update: { updates.append(($0, $1)) })
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(sleeps, 3)
        XCTAssertEqual(updates.map(\.0), [nil, nil, .running, .completed])
        XCTAssertEqual(updates.map(\.1), [true, true, false, false])
    }

    /// WHY: reopening a transcript whose task thread was deleted must not poll the DB every 2 s while the transcript stays open.
    /// The run row cascades with its thread, so the first read already proves the task is gone.
    func test_taskThreadDeletedBeforeFirstRead_endsPollAfterOneRead() async {
        var reads = 0
        var sleeps = 0
        var updates: [(AgentRunStatus?, Bool)] = []
        await AgentBotTaskLink.pollStatus(task: makeTask(), loadStatus: { _ in
            reads += 1
            throw BotTaskGoneError()
        }, sleep: { _ in
            sleeps += 1
            if sleeps > 5 { throw CancellationError() }
        }, update: { updates.append(($0, $1)) })
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(sleeps, 0)
        XCTAssertEqual(updates.map(\.0), [nil])
        XCTAssertEqual(updates.map(\.1), [true])
    }

    /// WHY: a transient read error (for example a busy DB) must not leave the capsule stuck on "unavailable"; the next tick recovers.
    func test_thrownLoadError_retriesAndRecovers() async {
        struct TransientError: Error {}
        var reads = 0
        var updates: [(AgentRunStatus?, Bool)] = []
        await AgentBotTaskLink.pollStatus(task: makeTask(), loadStatus: { _ in
            reads += 1
            if reads == 1 { throw TransientError() }
            return .completed
        }, sleep: { _ in }, update: { updates.append(($0, $1)) })
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(updates.map(\.1), [true, false])
        XCTAssertEqual(updates.last?.0, .completed)
    }

    /// WHY: a live running run must keep being polled so the capsule reflects its completion; only cancellation (view gone) stops it.
    func test_runningRun_keepsPollingUntilCancelled() async {
        var reads = 0
        var updates: [(AgentRunStatus?, Bool)] = []
        let poll = Task { @MainActor in
            await AgentBotTaskLink.pollStatus(task: makeTask(), loadStatus: { _ in
                reads += 1
                return .running
            }, sleep: { _ in await Task.yield() }, update: { updates.append(($0, $1)) })
        }
        while reads < 3 { await Task.yield() }
        poll.cancel()
        await poll.value
        let readsAtCancel = reads
        XCTAssertGreaterThanOrEqual(readsAtCancel, 3)
        XCTAssertEqual(updates.last?.0, .running)
        XCTAssertEqual(reads, readsAtCancel)
    }
}
