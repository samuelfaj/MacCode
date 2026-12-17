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
