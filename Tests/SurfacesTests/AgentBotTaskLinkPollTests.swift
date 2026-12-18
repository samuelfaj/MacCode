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

    func test_missingRunRow_endsPollAfterOneRead() async {
        var reads = 0
        var sleeps = 0
        var updates: [(AgentRunStatus?, Bool)] = []
        // Sleep throws after 5 calls only so a regression fails the assertions instead of hanging.
        await AgentBotTaskLink.pollStatus(task: makeTask(), loadStatus: { _ in
            reads += 1
            return nil
        }, sleep: { _ in
            sleeps += 1
            if sleeps > 5 { throw CancellationError() }
        }, update: { updates.append(($0, $1)) })
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(sleeps, 0)
        XCTAssertEqual(updates.last?.1, true)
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
