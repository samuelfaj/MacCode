import XCTest
import AgentRuntime
import CoreModel
import SocketServer
@testable import AppShell
@testable import Persistence

/// Paired-Bot writes arrive in one order on the phone but now run on two
/// executors: the authority's lane and the MainActor. They must keep their
/// arrival order across both.
@MainActor
final class PairedBotMutationOrderingTests: XCTestCase {
    private var directory: String!

    override func setUpWithError() throws {
        AgentProvider.selectableForTesting = nil
        directory = NSTemporaryDirectory() + "rc-bot-mutation-order-\(UUID().uuidString)"
        UserDefaults.standard.removeObject(forKey: "bots.deskThreadRouting")
        UserDefaults.standard.removeObject(forKey: "bots.selectedBotID")
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "bots.deskThreadRouting")
        UserDefaults.standard.removeObject(forKey: "bots.selectedBotID")
        if let directory { try? FileManager.default.removeItem(atPath: directory) }
        directory = nil
    }

    private struct Fixture {
        let context: AppContext
        let router: AppCommandRouter
        let runner: ControlledBotHandoffRunner
        let vm: BotsViewModel
    }

    private func makeFixture() throws -> Fixture {
        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let router = AppCommandRouter(context: context)
        context.router = router
        let runner = ControlledBotHandoffRunner(provider: .distill)
        context.coordinator.replaceProvider(.distill, runner: runner)
        let snapshot = AgentProviderSnapshotFactory.snapshot(
            provider: .distill,
            models: [
                AgentModelDescriptor(id: "main-a", label: "Main A", provider: .distill),
                AgentModelDescriptor(id: "main-b", label: "Main B", provider: .distill),
            ],
            binaryPath: "/usr/bin/true",
            authenticated: true,
            id: "distill-acp",
            capabilitiesOverride: AgentProviderCapabilities(supportsDistillMainEffortAuto: true)
        )
        router.rememberProviderSnapshotsForSend([snapshot])
        router.preflightListedProviderSnapshotsForTesting = false
        let vm = BotsViewModel(context: context, router: router)
        router.botsViewModel = vm
        let suiteName = "rc2-bot-mutation-order-" + UUID().uuidString
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { suite.removePersistentDomain(forName: suiteName) }
        let lastModels = AgentLastModelStore(defaults: suite)
        lastModels.remember(model: "main-b", for: .distill)
        vm.lastModelStore = lastModels
        vm.replaceProvidersForTests([snapshot])
        return Fixture(context: context, router: router, runner: runner, vm: vm)
    }

    /// WHY: `bot.conversation.select` and `bot.save` run off-main while
    /// `bot.send` runs on the MainActor. Before the shared turn, the send took
    /// the authority lock while the write it arrived after was still queued,
    /// so it ran against the old selected conversation.
    func test_sendWaitsForAMutationTurnHeldByAnEarlierWrite() async throws {
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        let botID = bot.id.value.uuidString.lowercased()
        let authority = try XCTUnwrap(f.router.botRoutineAuthority)

        // The turn an earlier off-main write would hold while it is queued.
        XCTAssertNil(authority.claimMutationTurn(), "a free turn is taken synchronously")
        var sendFinished = false
        var sendError: Error?
        let send = Task { @MainActor in
            defer { sendFinished = true }
            do {
                _ = try await f.router.dispatchPairedBotRemote(method: "bot.send", params: [
                    "client_request_id": .string("order-send"),
                    "host_id": .string("paired-host"),
                    "bot_id": .string(botID),
                    "text": .string("go"),
                ])
            } catch {
                sendError = error
            }
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(sendFinished, "bot.send must wait behind the earlier paired mutation")

        authority.endMutationTurn()
        await send.value
        XCTAssertTrue(sendFinished)
        XCTAssertNil(sendError)
    }

    /// WHY: `bot.conversation.rename` and `bot.conversation.delete` run on the
    /// MainActor but must not overtake a `bot.save`/`bot.conversation.select`
    /// that arrived first and is still queued on the off-main lane.
    func test_conversationRenameWaitsForAMutationTurnHeldByAnEarlierWrite() async throws {
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        var conversation = BotConversation(botID: bot.id, title: "Old title")
        try f.context.botStore.upsertConversation(conversation)
        conversation = try XCTUnwrap(try f.context.botStore.conversation(id: conversation.id))
        let authority = try XCTUnwrap(f.router.botRoutineAuthority)

        XCTAssertNil(authority.claimMutationTurn(), "a free turn is taken synchronously")
        var renameFinished = false
        let rename = Task { @MainActor in
            defer { renameFinished = true }
            _ = try await f.router.dispatchPairedBotRemote(method: "bot.conversation.rename", params: [
                "client_request_id": .string("order-rename"),
                "host_id": .string("paired-host"),
                "bot_id": .string(bot.id.value.uuidString.lowercased()),
                "conversation_id": .string(conversation.id.value.uuidString.lowercased()),
                "title": .string("New title"),
            ])
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(renameFinished, "bot.conversation.rename must wait behind the earlier paired mutation")

        authority.endMutationTurn()
        try await rename.value
        XCTAssertTrue(renameFinished)
        XCTAssertEqual(try f.context.botStore.conversation(id: conversation.id)?.title, "New title")
    }
}
