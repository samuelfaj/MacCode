import XCTest
import CoreModel
@testable import Surfaces
@testable import Persistence
@testable import AgentRuntime

/// WHY: a side chat opens on an ephemeral thread with its parent's manual Claude
/// routing. Applying new-thread rail/defaults while a thread is selected used to
/// overwrite the composer with "Main Auto", so sends used the wrong provider/model.
@MainActor
final class SideChatRoutingTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AgentProvider.selectableForTesting = AgentProvider.allCases
    }

    override class func tearDown() {
        AgentProvider.selectableForTesting = nil
        super.tearDown()
    }

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "agent.lastModel.byProvider.v1")
    }

    private func makeVM(
        defaultsStore: AgentNewThreadDefaultsStore
    ) throws -> (AgentAppViewModel, AgentThreadRepository, WorkspaceID, String) {
        let tmp = NSTemporaryDirectory() + "rc2-sidechat-routing-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let coordinator = AgentRunCoordinator(
            runRepo: runRepo,
            messageRepo: messageRepo,
            threadRepo: threadRepo,
            providers: [:]
        )
        let workspaceID = WorkspaceID()
        let vm = AgentAppViewModel(
            workspaceID: workspaceID,
            cwd: tmp,
            coordinator: coordinator,
            threadRepo: threadRepo,
            messageRepo: messageRepo,
            newThreadDefaultsStore: defaultsStore
        )
        return (vm, threadRepo, workspaceID, tmp)
    }

    /// WHY: /side forks the parent's manual routing into an ephemeral thread; the
    /// rail snapshot/defaults pass must not reset it to the saved Auto defaults.
    func test_ephemeralThreadKeepsManualRoutingAfterDefaultsPass() throws {
        let defaults = UserDefaults(suiteName: "sidechat-routing-\(UUID().uuidString)")!
        let store = AgentNewThreadDefaultsStore(defaults: defaults)
        store.save(AgentNewThreadDefaults(
            routingMode: .auto,
            runAsUser: nil,
            provider: .claude,
            providerInstanceId: "claude",
            model: "auto-selected-model",
            reasoningEffort: .medium
        ))
        let (vm, threadRepo, workspaceID, _) = try makeVM(defaultsStore: store)

        let side = AgentThread(
            workspaceId: workspaceID,
            title: "Side · parent",
            provider: .claude,
            providerInstanceId: "claude",
            model: "claude-opus-4-6",
            permissionMode: .supervised,
            reasoningEffort: .high,
            parentThreadId: AgentThreadID(),
            isEphemeral: true
        )
        try threadRepo.upsert(side)
        vm.selectThread(side.id)
        XCTAssertTrue(vm.selectedThreadIsEphemeral, "precondition: the selected thread is the side chat")
        XCTAssertEqual(vm.routingMode, .manual, "precondition: the thread carries manual routing")

        vm.applyNewThreadDefaultsFromRailIfNeeded()

        XCTAssertEqual(vm.provider, .claude)
        XCTAssertEqual(vm.model, "claude-opus-4-6", "saved Auto defaults must not overwrite the selected side thread's model")
        XCTAssertEqual(vm.routingMode, .manual, "saved Auto defaults must not overwrite the selected side thread's routing mode")
        XCTAssertEqual(vm.reasoningEffort, .high, "saved defaults must not overwrite the selected side thread's effort")
    }

    /// WHY: context occupancy can exceed the window; the status must show the real
    /// overshoot (133%) instead of a misleading clamped 100%.
    func test_contextStatusShowsOvershootPercent() {
        let usage = AssistantTokenUsage(
            inputTokens: 0,
            outputTokens: 0,
            totalTokens: 0,
            contextWindow: 1_000_000,
            contextTokens: 1_333_006
        )
        let message = AgentContextStatusPresentation.message(usage: usage, compactionSummary: nil) ?? ""
        XCTAssertTrue(message.contains("133%"), "expected 133% in \"\(message)\"")
    }
}

/// WHY: a side chat is an ephemeral fork. `/fork` and goal/loop commands must
/// be refused inside it so they cannot duplicate the parent or leave
/// automation attached to the side conversation.
@MainActor
final class SideChatCommandGatingTests: XCTestCase {
    private func makeVM() throws -> (AgentAppViewModel, AgentThreadRepository) {
        let tmp = NSTemporaryDirectory() + "rc2-side-gating-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let workspaceID = WorkspaceID()
        let coord = AgentRunCoordinator(
            runRepo: AgentRunRepository(db: db),
            messageRepo: messageRepo,
            threadRepo: threadRepo,
            providers: [.codex: FakeProviderRunner(provider: .codex)]
        )
        let vm = AgentAppViewModel(
            workspaceID: workspaceID, cwd: tmp,
            coordinator: coord, threadRepo: threadRepo, messageRepo: messageRepo,
            promptHistoryStore: PromptHistoryStore(db: db)
        )
        return (vm, threadRepo)
    }

    private func selectEphemeral(_ vm: AgentAppViewModel, _ repo: AgentThreadRepository) throws -> AgentThread {
        let parent = AgentThread(workspaceId: vm.workspaceID, title: "parent", provider: .codex, model: "model")
        let side = AgentThread(
            workspaceId: vm.workspaceID, title: "side", provider: .codex, model: "model",
            parentThreadId: parent.id, isEphemeral: true
        )
        try repo.upsert(parent)
        try repo.upsert(side)
        vm.selectThread(side.id)
        XCTAssertTrue(vm.selectedThreadIsEphemeral)
        return side
    }

    /// WHY: a side chat is an ephemeral fork; branching from it would duplicate
    /// the parent. `/fork` must not reach the branch callback and must explain
    /// the refusal.
    func test_forkSlashCommand_onEphemeralSideChat_doesNotFork() throws {
        let (vm, repo) = try makeVM()
        _ = try selectEphemeral(vm, repo)
        var forkCalls = 0
        vm.onForkInNewChat = { _ in forkCalls += 1 }

        XCTAssertTrue(vm.handleSlashCommand("/fork"))
        XCTAssertEqual(forkCalls, 0, "a side chat must never trigger a branch")
        XCTAssertTrue(vm.messages.contains { $0.role == .system && $0.content.contains("/fork is not available") },
                      "the refused command must post the existing not-available system note")
        XCTAssertFalse(vm.messages.contains { $0.role == .user },
                       "/fork must be consumed locally, never sent as a prompt")
    }

    /// WHY: goal and loop commands would attach automation to the parent via
    /// the side chat's provider session; they must be refused locally.
    func test_goalAndLoopSlashCommands_onEphemeralSideChat_areRefused() throws {
        let (vm, repo) = try makeVM()
        _ = try selectEphemeral(vm, repo)

        XCTAssertTrue(vm.handleSlashCommand("/goal"))
        XCTAssertTrue(vm.handleSlashCommand("/loop 5m check"))
        XCTAssertTrue(vm.messages.contains { $0.role == .system && $0.content.contains("/goal is not available") })
        XCTAssertTrue(vm.messages.contains { $0.role == .system && $0.content.contains("/loop is not available") })
    }
}
