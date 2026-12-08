import XCTest
@testable import AppShell
import CoreModel
import Persistence
@testable import SocketServer

/// WHY: Auto toggle / iOS routing RPC compiled the 26-column row plus routing
/// JSON twice per call.
@MainActor
final class ConfigureAgentThreadRoutingSkipGetTests: XCTestCase {
    func test_configureRouting_doesNotDurableGetAndPreservesChrome() async throws {
        let (ctx, router) = try makeRouter()
        var thread = AgentThread(
            title: "keep-title",
            provider: .codex,
            model: "fake-model",
            permissionMode: .supervised
        )
        thread.color = "purple"
        thread.pinned = true
        thread.hasUnread = true
        thread.status = .running
        let stamped = Date(timeIntervalSince1970: 1_700_000_000)
        thread.updatedAt = stamped
        let selection = AgentModelSelection(provider: .codex, modelId: "fake-model")
        let digest = String(repeating: "r", count: 32 * 1024)
        thread.routingConfiguration = AgentRoutingConfiguration(
            mode: .manual,
            manualSelection: selection,
            policyDigest: digest,
            revision: 1,
            updatedAt: stamped
        )
        try ctx.threadRepo.upsert(thread)
        let getsBefore = ctx.threadRepo.durableGetCountForTesting
        let routingProbesBefore = ctx.threadRepo.routingConfigurationProbeCountForTesting

        let updated = try await router.configureAgentThreadRouting(
            thread: thread.id,
            provider: .codex,
            model: "fake-model",
            permissionMode: .supervised,
            reasoningEffort: nil,
            serviceTier: nil,
            modelSelection: selection,
            providerInstanceId: nil,
            runAsUser: nil,
            routing: AgentRoutingRequest(
                mode: .manual,
                expectedRevision: 1,
                manualSelection: selection
            )
        )

        XCTAssertEqual(ctx.threadRepo.durableGetCountForTesting, getsBefore)
        XCTAssertEqual(ctx.threadRepo.routingConfigurationProbeCountForTesting, routingProbesBefore + 1)
        XCTAssertEqual(updated.routingConfiguration?.mode, .manual)
        XCTAssertEqual(updated.routingConfiguration?.policyDigest, digest)
        XCTAssertEqual(updated.title, "keep-title")
        let stored = try XCTUnwrap(try ctx.threadRepo.get(id: thread.id))
        XCTAssertEqual(stored.title, "keep-title")
        XCTAssertEqual(stored.color, "purple")
        XCTAssertTrue(stored.pinned)
        XCTAssertTrue(stored.hasUnread)
        XCTAssertEqual(stored.status, .running)
        XCTAssertEqual(stored.routingConfiguration?.policyDigest, digest)
    }

    /// WHY: a phone that picks a model with a stale routing revision was told
    /// only "outcome unknown": the Mac recorded the refusal as an unknown
    /// command, so the phone could not say why the model never changed and fenced
    /// the same retry. A refusal before any write must reach the client as the
    /// real error, marked definite so the request id is freed, with the thread
    /// left exactly as it was.
    func test_staleRoutingRevisionIsADefiniteRejectionAndChangesNothing() async throws {
        let (ctx, router) = try makeRouter()
        let stamped = Date(timeIntervalSince1970: 1_700_000_000)
        var thread = AgentThread(title: "t", provider: .codex, model: "fake-model", permissionMode: .supervised)
        let current = AgentModelSelection(provider: .codex, modelId: "fake-model")
        thread.routingConfiguration = AgentRoutingConfiguration(
            mode: .manual, manualSelection: current, policyDigest: "", revision: 2, updatedAt: stamped
        )
        try ctx.threadRepo.upsert(thread)
        let requested = AgentModelSelection(provider: .codex, modelId: "other-model")

        do {
            _ = try await router.configureAgentThreadRouting(
                thread: thread.id, provider: .codex, model: "other-model", permissionMode: nil,
                reasoningEffort: nil, serviceTier: nil, modelSelection: requested,
                providerInstanceId: nil, runAsUser: nil,
                routing: AgentRoutingRequest(mode: .manual, expectedRevision: 1, manualSelection: requested)
            )
            XCTFail("a stale revision must be refused")
        } catch let rejection as DefiniteMutationRejection {
            guard case AgentRoutingRevisionError.conflict(let expected, let actual)? =
                    rejection.underlying as? AgentRoutingRevisionError else {
                return XCTFail("the client must get the revision conflict, got \(rejection.underlying)")
            }
            XCTAssertEqual(expected, 1)
            XCTAssertEqual(actual, 2)
        }

        let stored = try XCTUnwrap(try ctx.threadRepo.get(id: thread.id))
        XCTAssertEqual(stored.model, "fake-model", "a refused change must not move the model")
        XCTAssertEqual(stored.routingConfiguration?.revision, 2)
    }

    /// WHY: asking a started thread for another provider is refused by the
    /// provider lock before anything is written. That refusal must reach the
    /// phone as the lock message, not as an unknown outcome.
    func test_providerLockRefusalIsADefiniteRejection() async throws {
        let (ctx, router) = try makeRouter()
        let stamped = Date(timeIntervalSince1970: 1_700_000_000)
        var thread = AgentThread(title: "t", provider: .codex, model: "fake-model", permissionMode: .supervised)
        let current = AgentModelSelection(provider: .codex, modelId: "fake-model")
        thread.routingConfiguration = AgentRoutingConfiguration(
            mode: .manual, manualSelection: current, policyDigest: "", revision: 1, updatedAt: stamped
        )
        try ctx.threadRepo.upsert(thread)
        try ctx.messageRepo.append(AgentMessage(threadId: thread.id, role: .user, content: "started"))
        let other = AgentModelSelection(provider: .claude, modelId: "claude-model")

        do {
            _ = try await router.configureAgentThreadRouting(
                thread: thread.id, provider: .claude, model: "claude-model", permissionMode: nil,
                reasoningEffort: nil, serviceTier: nil, modelSelection: other,
                providerInstanceId: nil, runAsUser: nil,
                routing: AgentRoutingRequest(mode: .manual, expectedRevision: 1, manualSelection: other)
            )
            XCTFail("a started thread must refuse another provider")
        } catch let rejection as DefiniteMutationRejection {
            XCTAssertEqual((rejection.underlying as? JSONRPCError)?.code, -32010)
        }
        XCTAssertEqual(try XCTUnwrap(try ctx.threadRepo.get(id: thread.id)).provider, .codex)
    }

    /// WHY: a side chat has no copied transcript; its only context is the
    /// provider cursor forked from the parent. Switching provider there drops
    /// that cursor and the side chat silently loses its context, so it must be
    /// refused like any started thread.
    func test_sideChatWithForkedProviderSessionIsProviderLocked() async throws {
        let (ctx, router) = try makeRouter()
        let stamped = Date(timeIntervalSince1970: 1_700_000_000)
        let parent = AgentThread(title: "parent", provider: .codex, model: "fake-model", permissionMode: .supervised)
        try ctx.threadRepo.upsert(parent)
        var side = AgentThread(title: "Side", provider: .codex, model: "fake-model", permissionMode: .supervised, parentThreadId: parent.id, isEphemeral: true)
        side.providerThreadId = "provider-side"
        side.routingConfiguration = AgentRoutingConfiguration(
            mode: .manual, manualSelection: AgentModelSelection(provider: .codex, modelId: "fake-model"),
            policyDigest: "", revision: 1, updatedAt: stamped
        )
        try ctx.threadRepo.upsert(side)
        let other = AgentModelSelection(provider: .claude, modelId: "claude-model")

        do {
            _ = try await router.configureAgentThreadRouting(
                thread: side.id, provider: .claude, model: "claude-model", permissionMode: nil,
                reasoningEffort: nil, serviceTier: nil, modelSelection: other,
                providerInstanceId: nil, runAsUser: nil,
                routing: AgentRoutingRequest(mode: .manual, expectedRevision: 1, manualSelection: other)
            )
            XCTFail("a side chat holding a forked provider session must refuse another provider")
        } catch let rejection as DefiniteMutationRejection {
            XCTAssertEqual((rejection.underlying as? JSONRPCError)?.code, -32010)
        }
        let stored = try XCTUnwrap(try ctx.threadRepo.get(id: side.id))
        XCTAssertEqual(stored.provider, .codex)
        XCTAssertEqual(stored.providerThreadId, "provider-side")
    }

    /// WHY: the phone's thread list shows the provider as locked from this
    /// batch read. A forked side chat must read as locked like before 2563b7181
    /// (when it held the copied transcript), and a side chat without a cursor,
    /// or with an empty one, must not.
    func test_threadListMetadata_locksForkedSideChatOnly() async throws {
        let (ctx, router) = try makeRouter()
        let parent = AgentThread(title: "parent", provider: .codex, model: "fake-model", permissionMode: .supervised)
        try ctx.threadRepo.upsert(parent)
        var forked = AgentThread(title: "Side", provider: .codex, model: "fake-model", permissionMode: .supervised, parentThreadId: parent.id, isEphemeral: true)
        forked.providerThreadId = "provider-side"
        try ctx.threadRepo.upsert(forked)
        let bare = AgentThread(title: "Side", provider: .codex, model: "fake-model", permissionMode: .supervised, parentThreadId: parent.id, isEphemeral: true)
        try ctx.threadRepo.upsert(bare)
        var empty = AgentThread(title: "Side", provider: .codex, model: "fake-model", permissionMode: .supervised, parentThreadId: parent.id, isEphemeral: true)
        empty.providerThreadId = ""
        try ctx.threadRepo.upsert(empty)

        let (locked, _) = try await router.threadListMetadata(ids: [forked.id, bare.id, empty.id])
        XCTAssertEqual(locked, [forked.id])
    }

    /// WHY: a side chat whose parent had no provider session has no cursor to
    /// lose; it must stay switchable, otherwise the lock would block providers
    /// that were never started.
    func test_sideChatWithoutForkedProviderSessionStaysProviderUnlocked() async throws {
        let (ctx, router) = try makeRouter()
        let stamped = Date(timeIntervalSince1970: 1_700_000_000)
        let parent = AgentThread(title: "parent", provider: .codex, model: "fake-model", permissionMode: .supervised)
        try ctx.threadRepo.upsert(parent)
        var side = AgentThread(title: "Side", provider: .codex, model: "fake-model", permissionMode: .supervised, parentThreadId: parent.id, isEphemeral: true)
        side.routingConfiguration = AgentRoutingConfiguration(
            mode: .manual, manualSelection: AgentModelSelection(provider: .codex, modelId: "fake-model"),
            policyDigest: "", revision: 1, updatedAt: stamped
        )
        try ctx.threadRepo.upsert(side)
        let other = AgentModelSelection(provider: .claude, modelId: "claude-model")

        _ = try await router.configureAgentThreadRouting(
            thread: side.id, provider: .claude, model: "claude-model", permissionMode: nil,
            reasoningEffort: nil, serviceTier: nil, modelSelection: other,
            providerInstanceId: nil, runAsUser: nil,
            routing: AgentRoutingRequest(mode: .manual, expectedRevision: 1, manualSelection: other)
        )
        XCTAssertEqual(try XCTUnwrap(try ctx.threadRepo.get(id: side.id)).provider, .claude)
    }

    /// WHY: an empty provider cursor is no session. Counting it as one would lock
    /// a side chat that never ran on any provider, so its provider must stay switchable.
    func test_sideChatWithEmptyProviderSessionStaysProviderUnlocked() async throws {
        let (ctx, router) = try makeRouter()
        let stamped = Date(timeIntervalSince1970: 1_700_000_000)
        let parent = AgentThread(title: "parent", provider: .codex, model: "fake-model", permissionMode: .supervised)
        try ctx.threadRepo.upsert(parent)
        var side = AgentThread(title: "Side", provider: .codex, model: "fake-model", permissionMode: .supervised, parentThreadId: parent.id, isEphemeral: true)
        side.providerThreadId = ""
        side.routingConfiguration = AgentRoutingConfiguration(
            mode: .manual, manualSelection: AgentModelSelection(provider: .codex, modelId: "fake-model"),
            policyDigest: "", revision: 1, updatedAt: stamped
        )
        try ctx.threadRepo.upsert(side)
        let other = AgentModelSelection(provider: .claude, modelId: "claude-model")

        _ = try await router.configureAgentThreadRouting(
            thread: side.id, provider: .claude, model: "claude-model", permissionMode: nil,
            reasoningEffort: nil, serviceTier: nil, modelSelection: other,
            providerInstanceId: nil, runAsUser: nil,
            routing: AgentRoutingRequest(mode: .manual, expectedRevision: 1, manualSelection: other)
        )
        XCTAssertEqual(try XCTUnwrap(try ctx.threadRepo.get(id: side.id)).provider, .claude)
    }

    /// WHY: execution mode (Local/Worktree and base branch) locks once a thread
    /// has started. A side chat with a forked provider cursor has no transcript
    /// but is started; accepting a mode change would move its worktree and base
    /// branch under the parent context it depends on.
    func test_executionConfigOnForkedSideChatIsRefusedAndChangesNothing() throws {
        let (ctx, router) = try makeRouter()
        let parent = AgentThread(title: "parent", provider: .codex, model: "fake-model", permissionMode: .supervised)
        try ctx.threadRepo.upsert(parent)
        var side = AgentThread(title: "Side", provider: .codex, model: "fake-model", permissionMode: .supervised, parentThreadId: parent.id, isEphemeral: true)
        side.providerThreadId = "provider-side"
        try ctx.threadRepo.upsert(side)

        XCTAssertThrowsError(try router.configureAgentThreadExecution(thread: side.id, executionMode: .worktree, baseBranch: "main")) { error in
            XCTAssertEqual((error as? JSONRPCError)?.code, -32011)
        }
        let stored = try XCTUnwrap(try ctx.threadRepo.get(id: side.id))
        XCTAssertEqual(stored.executionMode, .local)
        XCTAssertNil(stored.baseBranch)
    }

    func test_startedDistillThreadCanSwitchMainUsingRevisionFromWorkerEdit() async throws {
        let (ctx, router) = try makeRouter()
        let opus = "anthropic/claude-opus-5-5"
        let sol = "chatgpt/gpt-6.2-sol"
        var thread = AgentThread(title: "Existing conversation", provider: .distill, model: opus)
        thread.routingConfiguration = AgentRoutingConfiguration(
            mode: .manual, manualSelection: AgentModelSelection(provider: .distill, modelId: opus),
            policyDigest: "", revision: 1, updatedAt: Date()
        )
        try ctx.threadRepo.upsert(thread)
        try ctx.messageRepo.append(AgentMessage(threadId: thread.id, role: .user, content: "Keep this history"))
        let dispatcher = JSONRPCDispatcher(router: router)

        func configure(model: String, revision: JSONValue) async -> JSONRPCResponse {
            let selection: JSONValue = .object(["provider": .string("distill"), "model_id": .string(model)])
            return await dispatcher.dispatch(JSONRPCRequest(jsonrpc: "2.0", id: .number(1), method: "agent.thread.configure", params: [
                "thread_id": .string(thread.id.value.uuidString), "model_selection": selection,
                "routing_mode": .string("manual"), "routing_revision": revision,
                "manual_selection": selection, "worker_model": .string(opus),
            ]))
        }

        // iOS sends Worker with Main. The prior response supplies the revision for the next edit.
        let workerEdit = await configure(model: opus, revision: .number(1))
        XCTAssertNil(workerEdit.error)
        let revision = try XCTUnwrap(workerEdit.result?.objectValue?["routing_revision"])
        XCTAssertEqual(revision, .number(2))
        let modelEdit = await configure(model: sol, revision: revision)
        XCTAssertNil(modelEdit.error)
        XCTAssertEqual(modelEdit.result?.objectValue?["routing_revision"], .number(3))
        XCTAssertEqual(modelEdit.result?.objectValue?["model"], .string(sol))
        let stored = try XCTUnwrap(try ctx.threadRepo.get(id: thread.id))
        XCTAssertEqual(stored.model, sol)
        XCTAssertEqual(stored.reasoningModel, opus)
        XCTAssertTrue(try ctx.messageRepo.hasAny(threadId: thread.id))
    }

    /// WHY: the phone could not change model mid-conversation. The stored
    /// instance id is the mac snapshot id "distill-acp", which is not in the
    /// configured instance list, so it normalized to "distill" and looked like
    /// another instance; the started lock then refused a pure model/effort edit.
    func test_startedThreadWithSnapshotInstanceIdCanChangeModelAndEffort() async throws {
        let (ctx, router) = try makeRouter()
        let opus = "anthropic/claude-opus-5-5"
        let sol = "chatgpt/gpt-6.2-sol"
        var thread = AgentThread(title: "Existing conversation", provider: .distill, model: opus)
        thread.providerInstanceId = "distill-acp"
        thread.routingConfiguration = AgentRoutingConfiguration(
            mode: .manual, manualSelection: AgentModelSelection(provider: .distill, modelId: opus),
            manualProviderInstanceId: "distill-acp", policyDigest: "", revision: 1, updatedAt: Date()
        )
        try ctx.threadRepo.upsert(thread)
        try ctx.messageRepo.append(AgentMessage(threadId: thread.id, role: .user, content: "Keep this history"))
        let dispatcher = JSONRPCDispatcher(router: router)

        let selection: JSONValue = .object([
            "provider": .string("distill"),
            "model_id": .string(sol),
            "reasoning_effort": .string("high"),
        ])
        let response = await dispatcher.dispatch(JSONRPCRequest(jsonrpc: "2.0", id: .number(1), method: "agent.thread.configure", params: [
            "thread_id": .string(thread.id.value.uuidString),
            "model_selection": selection,
            "routing_mode": .string("manual"),
            "routing_revision": .number(1),
            "manual_selection": selection,
        ]))

        XCTAssertNil(response.error, "a model/effort change must not hit the instance lock")
        XCTAssertEqual(response.result?.objectValue?["model"], .string(sol))
        XCTAssertEqual(response.result?.objectValue?["routing_revision"], .number(2))
        let stored = try XCTUnwrap(try ctx.threadRepo.get(id: thread.id))
        XCTAssertEqual(stored.model, sol)
        XCTAssertEqual(stored.reasoningEffort, .high)
        XCTAssertEqual(stored.providerInstanceId, "distill-acp", "the stored snapshot id must stay as it was")
    }

    /// WHY: only the comparison became canonical. A started thread moved to a
    /// second configured instance must still be refused, or its session would
    /// silently hop to another login/home.
    func test_startedThreadStillRefusesMoveBetweenConfiguredInstances() async throws {
        let (ctx, router) = try makeRouter()
        try ctx.settingsRepo.set("agent.provider.instances", """
        [
          {"id":"codex-a","provider":"codex","displayName":"Codex A","enabled":true},
          {"id":"codex-b","provider":"codex","displayName":"Codex B","enabled":true}
        ]
        """)
        var thread = AgentThread(title: "t", provider: .codex, model: "fake-model", permissionMode: .supervised)
        thread.providerInstanceId = "codex-a"
        thread.routingConfiguration = AgentRoutingConfiguration(
            mode: .manual, manualSelection: AgentModelSelection(provider: .codex, modelId: "fake-model"),
            manualProviderInstanceId: "codex-a", policyDigest: "", revision: 1, updatedAt: Date()
        )
        try ctx.threadRepo.upsert(thread)
        try ctx.messageRepo.append(AgentMessage(threadId: thread.id, role: .user, content: "started"))
        let selection = AgentModelSelection(provider: .codex, modelId: "fake-model")

        do {
            _ = try await router.configureAgentThreadRouting(
                thread: thread.id, provider: .codex, model: "fake-model", permissionMode: nil,
                reasoningEffort: nil, serviceTier: nil, modelSelection: selection,
                providerInstanceId: "codex-b", runAsUser: nil,
                routing: AgentRoutingRequest(mode: .manual, expectedRevision: 1, manualSelection: selection)
            )
            XCTFail("a started thread must not move to another configured instance")
        } catch let rejection as DefiniteMutationRejection {
            XCTAssertEqual((rejection.underlying as? JSONRPCError)?.code, -32013)
        }
        XCTAssertEqual(try XCTUnwrap(try ctx.threadRepo.get(id: thread.id)).providerInstanceId, "codex-a")
    }

    private func makeRouter() throws -> (AppContext, AppCommandRouter) {
        let tmp = NSTemporaryDirectory() + "rc2-cfg-routing-" + UUID().uuidString
        let ctx = try AppContext(channel: .debug, appSupportOverride: tmp)
        let router = AppCommandRouter(context: ctx)
        ctx.router = router
        return (ctx, router)
    }
}
