import XCTest
@testable import Surfaces
import CoreModel
@testable import Persistence
@testable import AgentRuntime

/// The `/goal` strip above the composer belongs to the open thread. When that thread
/// is deleted and nothing else is selected, the fresh composer must not keep showing
/// its goal (or a Resume that does nothing).
///
/// WHY: AGENTS.md forbids showing one thread's data on another surface state. Selecting
/// another thread already clears the strip; the two paths that drop the selection to
/// the fresh composer (deleting the open thread when it was the last one, and the row
/// disappearing underneath, e.g. deleted from another window) kept it.
@MainActor
final class DistillGoalStripSelectionTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AgentProvider.selectableForTesting = AgentProvider.allCases
    }

    override class func tearDown() {
        AgentProvider.selectableForTesting = nil
        super.tearDown()
    }

    private func makeVM() throws -> AgentAppViewModel {
        let tmp = NSTemporaryDirectory() + "rc2-goal-strip-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let coord = AgentRunCoordinator(runRepo: AgentRunRepository(db: db), messageRepo: messageRepo,
                                        threadRepo: threadRepo,
                                        providers: [.codex: FakeProviderRunner(provider: .codex)])
        return AgentAppViewModel(workspaceID: WorkspaceID(), cwd: tmp, coordinator: coord,
                                 threadRepo: threadRepo, messageRepo: messageRepo,
                                 promptHistoryStore: PromptHistoryStore(db: db))
    }

    /// Distill reports a paused goal for the open thread, as a real `goal_updated` does.
    private func showGoal(in vm: AgentAppViewModel, thread: AgentThreadID) async throws {
        let update: [String: Any] = ["sessionUpdate": "goal_updated", "goal_id": "g1", "objective": "ship it",
                                     "status": "user_paused", "phase": "idle", "elapsed_ms": 60_000]
        let payload = try JSONSerialization.data(withJSONObject: ["sessionId": "main", "update": update])
        let event = ProviderRuntimeEvent(provider: .distill, source: "grok.acp", method: "_x.ai/session_notification",
                                         payloadJSON: String(decoding: payload, as: UTF8.self), receivedAtMs: 1_000)
        vm.runCoordinator(vm.coordinator, didReceiveOutOfTurn: event, threadId: thread)
        let deadline = Date().addingTimeInterval(2)
        while vm.distillLive?.goal == nil, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(vm.distillLive?.goal?.objective, "ship it", "precondition: the open thread shows its goal")
    }

    func test_deletingTheOnlyOpenThreadLeavesNoGoalOnTheFreshComposer() async throws {
        let vm = try makeVM()
        vm.createThread(title: "goal thread")
        let id = try XCTUnwrap(vm.selectedThreadId)
        try await showGoal(in: vm, thread: id)

        await vm.deleteThread(id)

        XCTAssertNil(vm.selectedThreadId, "no other thread to fall back to: the fresh composer opens")
        XCTAssertNil(vm.distillLive?.goal, "the deleted thread's goal must not stay above the fresh composer")
    }

    func test_openThreadRemovedElsewhereLeavesNoGoalOnTheFreshComposer() async throws {
        let vm = try makeVM()
        vm.createThread(title: "goal thread")
        let id = try XCTUnwrap(vm.selectedThreadId)
        try await showGoal(in: vm, thread: id)

        try vm.threadRepo.delete(id: id)
        vm.reloadThreads()

        XCTAssertNil(vm.selectedThreadId, "the rail no longer has the thread: the fresh composer opens")
        XCTAssertNil(vm.distillLive?.goal, "the vanished thread's goal must not stay above the fresh composer")
    }
}
