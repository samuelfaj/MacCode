import XCTest
@testable import AppShell
@testable import CoreModel
@testable import Persistence

/// WHY: one serial lane served every paired-device Agent App read. A 256 KiB
/// body-budget page therefore delayed approval prompts, queued-prompt polls and
/// the thread list for every phone. Independent read families must not queue
/// behind each other, and each lane needs its own WAL reader to do that.
@MainActor
final class AgentAppReadGatewayLaneTests: XCTestCase {
    private func makeContext() throws -> AppContext {
        let dir = NSTemporaryDirectory() + "RC2AppReadLane-" + UUID().uuidString
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return try AppContext(channel: .debug, appSupportOverride: dir)
    }

    func test_slowMessagePageDoesNotDelayThreadListOrApprovals() async throws {
        let context = try makeContext()
        let thread = AgentThread(title: "lane", provider: .codex, model: "m")
        try context.threadRepo.upsert(thread)
        try context.messageRepo.append(AgentMessage(
            threadId: thread.id,
            role: .user,
            content: "hello"
        ))
        let gateway = AgentAppReadGateway(db: context.db, readDB: context.readDB)

        AgentAppReadGateway.resetExecutionProbesForTesting()
        defer { AgentAppReadGateway.resetExecutionProbesForTesting() }

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        AgentAppReadGateway.readWillRunForTesting = {
            AgentAppReadGateway.readWillRunForTesting = nil
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
        }

        let slowPage = Task {
            try await gateway.listMessagesWithinBodyBudget(
                threadId: thread.id,
                limit: 100,
                before: nil,
                after: nil,
                budget: 256 * 1024,
                contentLimit: 8 * 1024
            )
        }
        await Task.detached { entered.wait() }.value

        let threadsDone = DispatchSemaphore(value: 0)
        let fastReads = Task {
            _ = try await gateway.listThreads(workspaceId: nil)
            _ = try await gateway.listPendingCallbacks(threadId: thread.id)
            threadsDone.signal()
        }
        let timedOut = await Task.detached { () -> Bool in
            threadsDone.wait(timeout: .now() + 2) == .timedOut
        }.value

        release.signal()
        _ = try? await slowPage.value
        _ = try? await fastReads.value

        XCTAssertFalse(timedOut,
                       "thread list and approvals must not wait behind a slow message page")
    }
}
