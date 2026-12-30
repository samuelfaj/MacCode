import XCTest
import AgentRuntime
import CoreModel
import SocketServer
@testable import AppShell
@testable import Persistence

/// P1: paired `bot.send` runs exactly the route the Mac desk shows for that
/// conversation, Worker included, and that route is persisted per
/// conversation in the DB.
@MainActor
final class BotDeskRoutingParityTests: XCTestCase {
    private var directory: String!

    override func setUpWithError() throws {
        AgentProvider.selectableForTesting = nil
        directory = NSTemporaryDirectory() + "rc-bot-desk-routing-\(UUID().uuidString)"
        UserDefaults.standard.removeObject(forKey: "bots.deskThreadRouting")
        UserDefaults.standard.removeObject(forKey: "bots.selectedBotID")
        // A view model reads the shared last-used model before a test injects its own store.
        UserDefaults.standard.removeObject(forKey: "agent.lastModel.byProvider.v1")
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

    private func makeFixture(lastUsed: String? = nil) throws -> Fixture {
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
        router.providerSnapshotsOverrideForTesting = [snapshot]
        router.rememberProviderSnapshotsForSend([snapshot])
        router.preflightListedProviderSnapshotsForTesting = false
        let vm = BotsViewModel(context: context, router: router)
        router.botsViewModel = vm
        let suiteName = "rc2-bot-desk-routing-" + UUID().uuidString
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { suite.removePersistentDomain(forName: suiteName) }
        let lastModels = AgentLastModelStore(defaults: suite)
        if let lastUsed { lastModels.remember(model: lastUsed, for: .distill) }
        vm.lastModelStore = lastModels
        vm.replaceProvidersForTests([snapshot])
        return Fixture(context: context, router: router, runner: runner, vm: vm)
    }

    private func waitUntil(timeout: TimeInterval = 5, _ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }

    func test_receiptlessHostSendToANonSelectedConversation_runsThatConversationsRoute() async throws {
        // WHY: an iOS send without a routing receipt used to fall back to a
        // hardcoded grok route; it must run what the Mac desk set for that
        // conversation, even when another conversation is open.
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        f.vm.openDesk(bot)
        XCTAssertTrue(f.vm.createDeskThread())
        let planned = try XCTUnwrap(f.vm.selectedConversation)
        f.vm.setDeskModel("main-b")
        f.vm.setDeskReasoningModel("main-a")
        XCTAssertTrue(f.vm.createDeskThread())
        f.vm.setDeskModel("main-a")
        f.vm.setDeskReasoningModel(nil)
        XCTAssertNotEqual(f.vm.selectedConversation?.id, planned.id)

        let sent = try f.vm.enqueueHostMessage(botID: bot.id, text: "go", conversationID: planned.id)

        let started = await waitUntil { !f.runner.requests.isEmpty }
        XCTAssertTrue(started)
        let request = try XCTUnwrap(f.runner.requests.first)
        XCTAssertEqual(request.provider, .distill)
        XCTAssertEqual(request.model, "main-b", "the planned conversation's Main, not the open one's")
        XCTAssertEqual(request.reasoningModel, "main-a", "its Worker too")
        let effective = try XCTUnwrap(sent.objectValue?["effective_routing"]?.objectValue)
        XCTAssertEqual(effective["model"]?.stringValue, "main-b")
        XCTAssertEqual(effective["worker_model"]?.stringValue, "main-a")
        f.runner.finish(runID: request.runId, status: .completed, reply: "ok")
    }

    /// The second call comes before the first start's task has run: the window a phone hits while the provider starts.
    private func sendTwiceWhileStarting(_ f: Fixture) throws -> (BotDefinition, [String: JSONValue], [String: JSONValue]) {
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        let first = try XCTUnwrap(f.vm.enqueueHostMessage(botID: bot.id, text: "message first", conversationID: nil).objectValue)
        let conversation = try XCTUnwrap(first["conversation_id"]?.stringValue.flatMap(UUID.init))
        let second = try XCTUnwrap(f.vm.enqueueHostMessage(
            botID: bot.id, text: "message second", conversationID: BotConversationID(conversation)).objectValue)
        return (bot, first, second)
    }

    func test_aSecondSendWhileTheFirstStartsWaitsInTheBotsQueueAndThenRuns() async throws {
        // WHY: it went to the thread's queue instead: the Mac composer listed it with the Bot's whole
        // internal prompt as its text and the phone was told that it was running.
        let f = try makeFixture()
        let (bot, first, second) = try sendTwiceWhileStarting(f)

        XCTAssertEqual(second["queued_follow_up"], .bool(true))
        XCTAssertEqual(second["run_id"], first["run_id"], "paired clients need the run that the message waits for")
        XCTAssertEqual(f.vm.queuedFollowUpsForTesting(botID: bot.id).map(\.text), ["message second"])
        let firstStarted = await waitUntil { !f.runner.requests.isEmpty }
        XCTAssertTrue(firstStarted)
        let thread = try XCTUnwrap(first["thread_id"]?.stringValue.flatMap(UUID.init))
        XCTAssertEqual(try f.context.queuedMessageRepo.list(threadId: AgentThreadID(thread)).map(\.text), [])

        f.runner.finish(runID: try XCTUnwrap(f.runner.requests.first).runId, status: .completed, reply: "ok")
        let secondStarted = await waitUntil { f.runner.requests.count == 2 }
        XCTAssertTrue(secondStarted)
        XCTAssertTrue(f.runner.requests.last?.prompt.contains("message second") == true)
        if let request = f.runner.requests.last { f.runner.finish(runID: request.runId, status: .completed, reply: "ok") }
    }

    func test_theMessageQueuedBehindAStartThatFailsIsStillSent() async throws {
        // WHY: a failed start has no terminal run to drain the queue, so the message would wait forever.
        let f = try makeFixture()
        f.runner.startFailure = NSError(domain: "test", code: 1)
        f.runner.onStartFailure = { [runner = f.runner] in runner.startFailure = nil }
        let (bot, _, _) = try sendTwiceWhileStarting(f)

        let started = await waitUntil { !f.runner.requests.isEmpty }
        XCTAssertTrue(started)
        XCTAssertTrue(f.runner.requests.first?.prompt.contains("message second") == true)
        let dequeued = await waitUntil { f.vm.queuedFollowUpsForTesting(botID: bot.id).isEmpty }
        XCTAssertTrue(dequeued)
        if let request = f.runner.requests.first { f.runner.finish(runID: request.runId, status: .completed, reply: "ok") }
    }

    func test_theMessageQueuedBehindAStoppedStartIsStillSent() async throws {
        // WHY: Stop on a running reply sends what is queued next; stopping it while it starts must too.
        let f = try makeFixture()
        let (bot, _, _) = try sendTwiceWhileStarting(f)
        f.vm.stopLiveRuns(for: bot.id, force: false)

        let started = await waitUntil { f.runner.requests.contains { $0.prompt.contains("message second") } }
        XCTAssertTrue(started)
        let dequeued = await waitUntil { f.vm.queuedFollowUpsForTesting(botID: bot.id).isEmpty }
        XCTAssertTrue(dequeued)
        for request in f.runner.requests { f.runner.finish(runID: request.runId, status: .completed, reply: "ok") }
    }

    func test_theMessageQueuedBehindAStartThatThePhoneStopsIsStillSent() async throws {
        // WHY: the phone stops one exact run, on a path of its own.
        let f = try makeFixture()
        let (bot, first, _) = try sendTwiceWhileStarting(f)
        f.vm.stopLiveRun(
            for: bot.id, conversationID: first["conversation_id"]?.stringValue,
            runID: first["run_id"]?.stringValue, runRequestID: nil, force: false)

        let started = await waitUntil { f.runner.requests.contains { $0.prompt.contains("message second") } }
        XCTAssertTrue(started, f.vm.errorMessage ?? "")
        let dequeued = await waitUntil { f.vm.queuedFollowUpsForTesting(botID: bot.id).isEmpty }
        XCTAssertTrue(dequeued)
        for request in f.runner.requests { f.runner.finish(runID: request.runId, status: .completed, reply: "ok") }
    }

    func test_aSecondStopOfTheSameRunKeepsTheQueuedMessageWaiting() async throws {
        // WHY: the first Stop to finish released the queued message while the other still ran and could end it.
        let f = try makeFixture()
        let (bot, first, _) = try sendTwiceWhileStarting(f)
        var stops = 0
        var secondStopReleased = false
        f.vm.holdRunStopForTesting = {
            stops += 1
            if stops == 2 { _ = await self.waitUntil { secondStopReleased } }
        }
        var settled = 0
        for _ in 0..<2 {
            f.vm.stopLiveRun(
                for: bot.id, conversationID: first["conversation_id"]?.stringValue,
                runID: first["run_id"]?.stringValue, runRequestID: nil, force: false) { _ in settled += 1 }
        }
        let oneSettled = await waitUntil { settled == 1 }
        XCTAssertTrue(oneSettled)

        let item = try XCTUnwrap(f.vm.queuedFollowUpsForTesting(botID: bot.id).first)
        let forced = try f.vm.forceQueuedFollowUpFromStore(botID: bot.id, id: item.id.uuidString)
        XCTAssertEqual(forced["force_status"] as? String, "queued")
        XCTAssertEqual(f.vm.queuedFollowUpsForTesting(botID: bot.id).map(\.text), ["message second"])

        secondStopReleased = true
        let started = await waitUntil { f.runner.requests.contains { $0.prompt.contains("message second") } }
        XCTAssertTrue(started, f.vm.errorMessage ?? "")
        for request in f.runner.requests { f.runner.finish(runID: request.runId, status: .completed, reply: "ok") }
    }

    func test_theOpenConversationListsItsWaitingMessageUntilItIsSent() async throws {
        // WHY: a message waiting in the Bot's queue must be visible on the Mac, with only the typed words.
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        XCTAssertTrue(f.vm.createDeskThread())
        let conversation = try XCTUnwrap(f.vm.selectedConversation).id
        for text in ["message first", "message second"] {
            _ = try f.vm.enqueueHostMessage(botID: bot.id, text: text, conversationID: conversation)
        }
        XCTAssertEqual(f.vm.deskQueuedFollowUps.map(\.text), ["message second"])

        XCTAssertTrue(f.vm.createDeskThread())
        XCTAssertTrue(f.vm.deskQueuedFollowUps.isEmpty, "another conversation must not list it")

        let started = await waitUntil { !f.runner.requests.isEmpty }
        XCTAssertTrue(started)
        if let request = f.runner.requests.first { f.runner.finish(runID: request.runId, status: .completed, reply: "ok") }
        let sent = await waitUntil { f.vm.queuedFollowUpsForTesting(botID: bot.id).isEmpty }
        XCTAssertTrue(sent)
        XCTAssertTrue(f.vm.queuedFollowUps.isEmpty)
        for request in f.runner.requests.dropFirst() { f.runner.finish(runID: request.runId, status: .completed, reply: "ok") }
    }

    func test_aBotSendUsesTheRoutersProviderList_becauseTheDesksCopyMissesALaterSignIn() async throws {
        // WHY: the desk reads the list when Bots loads. An account connected later reached the router
        // only, and each Bot send put the desk's old list back in its place: the send was refused as
        // signed out, and so were the next sends of every conversation.
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        try await Task.sleep(nanoseconds: 100_000_000)  // the list that opening Bots reads
        let signedIn = try XCTUnwrap(f.vm.providers.first)
        let signedOut = AgentProviderSnapshotFactory.snapshot(
            provider: .distill, models: signedIn.models, binaryPath: "/usr/bin/true", authenticated: false, id: signedIn.id
        )
        f.vm.replaceProvidersForTests([signedOut])
        f.router.rememberProviderSnapshotsForSend([signedIn])

        _ = try f.vm.enqueueHostMessage(botID: bot.id, text: "go", conversationID: nil)

        let started = await waitUntil { !f.runner.requests.isEmpty }
        XCTAssertTrue(started, "the account is connected")
        XCTAssertEqual(f.router.cachedProviderSnapshotsForSend().first?.authenticated, true)
        if let request = f.runner.requests.first { f.runner.finish(runID: request.runId, status: .completed, reply: "ok") }
    }

    func test_connectingAnAccountReachesTheOpenBotsPane() async throws {
        // WHY: only the router listed again after an account was connected. A new Bot conversation went on
        // refusing an added file as signed out until Bots was opened again.
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        f.vm.openDesk(bot)
        XCTAssertTrue(f.vm.createDeskThread())
        try await Task.sleep(nanoseconds: 100_000_000)  // the list that opening Bots reads
        func list(signedIn: Bool) -> [AgentProviderSnapshot] {
            [AgentProviderSnapshotFactory.snapshot(
                provider: .distill, models: [AgentModelDescriptor(id: "main-c", label: "Main C", provider: .distill)],
                binaryPath: "/usr/bin/true", authenticated: signedIn, id: "distill-acp",
                capabilitiesOverride: AgentProviderCapabilities(
                    supportsAttachments: true, supportedAttachmentKinds: [.file], supportedAttachmentMediaTypes: ["*/*"]
                )
            )]
        }
        f.vm.replaceProvidersForTests(list(signedIn: false))
        let file = directory + "/note.txt"
        try "note".write(toFile: file, atomically: true, encoding: .utf8)
        f.vm.addAttachments([file])
        XCTAssertEqual(f.vm.attachments.count, 0, "precondition: signed out, a file is refused")

        f.router.providerSnapshotsOverrideForTesting = list(signedIn: true)
        await f.router.refreshDistillProviderCatalog()

        f.vm.addAttachments([file])
        XCTAssertEqual(f.vm.attachments.count, 1, f.vm.errorMessage ?? "")

        // A listing that failed knows only the built-in models: the pane keeps its list and the chosen model.
        f.vm.deskRouting.model = "main-c"
        f.router.providerSnapshotsOverrideForTesting = [AgentProviderSnapshotFactory.snapshot(
            provider: .distill, models: [AgentModelDescriptor(id: "built-in", label: "Built-in", provider: .distill)],
            binaryPath: "/usr/bin/true", authenticated: true, id: "distill-acp", modelDiscoverySource: .builtInFallback
        )]
        await f.router.refreshDistillProviderCatalog()
        XCTAssertEqual(f.vm.providers.first?.models.map(\.id), ["main-c"])
        XCTAssertEqual(f.vm.deskRouting.model, "main-c")
    }

    func test_receiptlessHostSendToANewConversation_resolvesTheDistillDefault() async throws {
        // WHY: an unlinked, never-opened conversation has no saved route; the
        // send must resolve like a new Agent App thread (last-used Distill
        // model), never an empty model or a legacy provider.
        let f = try makeFixture(lastUsed: "main-b")
        let bot = try f.vm.create(name: "Piper", title: "Scout")

        let sent = try f.vm.enqueueHostMessage(botID: bot.id, text: "go", conversationID: nil)

        let started = await waitUntil { !f.runner.requests.isEmpty }
        XCTAssertTrue(started)
        let request = try XCTUnwrap(f.runner.requests.first)
        XCTAssertEqual(request.provider, .distill)
        XCTAssertEqual(request.model, "main-b")
        XCTAssertEqual(sent.objectValue?["effective_routing"]?.objectValue?["model"]?.stringValue, "main-b")
        f.runner.finish(runID: request.runId, status: .completed, reply: "ok")
    }

    func test_pairedRoutingSetForAConversation_isWhatTheMacShowsAndWhatTheReceiptSendRuns() async throws {
        // WHY: iOS and the Mac desk kept two route stores; a conversation-scoped
        // bot.routing.set must update the Mac desk route (and tell paired
        // devices), and the receipt-bound send must run its Worker.
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        f.vm.openDesk(bot)
        XCTAssertTrue(f.vm.createDeskThread())
        let conversation = try XCTUnwrap(f.vm.selectedConversation)
        let botID = bot.id.value.uuidString.lowercased()
        let conversationID = conversation.id.value.uuidString.lowercased()
        let before = EventBus.shared.snapshot().lastSeq
        var params: [String: JSONValue] = [
            "client_request_id": .string("route"), "bot_id": .string(botID),
            "host_id": .string("paired-host"), "conversation_id": .string(conversationID),
            "provider": .string("distill"), "provider_instance_id": .string("distill-acp"),
            "model": .string("main-b"), "routing_mode": .string("manual"),
            "permission_mode": .string("supervised"), "reasoning_effort": .string("medium"),
            "service_tier": .string("auto"), "worker_model": .string("main-a"),
            "worker_effort": .string("high"), "distill_main_effort": .string("low"),
        ]
        let routed = try await f.router.dispatchPairedBotRemote(method: "bot.routing.set", params: params)
        let readback = try XCTUnwrap(routed.objectValue?["readback"]?.objectValue)
        let receiptID = try XCTUnwrap(routed.objectValue?["receipt_id"]?.stringValue)

        XCTAssertEqual(f.vm.deskRouting.model, "main-b", "the open Mac desk shows the paired route")
        XCTAssertEqual(f.vm.deskRouting.reasoningModel, "main-a")
        XCTAssertEqual(f.vm.deskRouting.distillReasoningEffortSelection, .fixed(.high))
        XCTAssertEqual(f.vm.deskRouting.distillMainEffortSelection, .fixed(.low))
        let stored = await waitUntil {
            (try? f.context.botStore.deskRoutingJSON(conversationID: conversation.id))??.contains("main-a") == true
        }
        XCTAssertTrue(stored, "the route is persisted per conversation in the DB")
        let events = EventBus.shared.recentEvents(since: before, maxBytes: nil).events
        XCTAssertTrue(events.contains { event in
            event.kind == "bot.conversation.updated"
                && event.payload.objectValue?["method"]?.stringValue == "bot.conversation.desk_routing"
                && event.payload.objectValue?["conversation_id"]?.stringValue == conversationID
                && event.payload.objectValue?["desk_routing"]?.objectValue?["worker_model"]?.stringValue == "main-a"
        }, "paired devices learn the conversation's new route")
        let effective = try XCTUnwrap(readback["effective"]?.objectValue)
        XCTAssertEqual(effective["routing_receipt_id"]?.stringValue, receiptID,
                       "effective keeps the receipt keys iOS reads, with or without conversation_id")
        XCTAssertEqual(effective["host_id"]?.stringValue, "paired-host")
        XCTAssertEqual(effective["bot_id"]?.stringValue, botID)
        XCTAssertEqual(effective["worker_model"]?.stringValue, "main-a")

        let listed = try await f.router.dispatchPairedBotRemote(
            method: "bot.conversation.list", params: ["bot_id": .string(botID)]
        )
        let row = listed.objectValue?["conversations"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(row?["desk_routing"]?.objectValue?["model"]?.stringValue, "main-b")

        params["client_request_id"] = .string("send")
        params["routing_receipt_id"] = .string(receiptID)
        params["text"] = .string("go")
        params["run_as_user"] = readback["run_as_user"]
        let sent = try await f.router.dispatchPairedBotRemote(method: "bot.send", params: params)
        let started = await waitUntil { !f.runner.requests.isEmpty }
        XCTAssertTrue(started)
        let request = try XCTUnwrap(f.runner.requests.first)
        XCTAssertEqual(request.model, "main-b")
        XCTAssertEqual(request.reasoningModel, "main-a", "the paired send runs the Worker it chose")
        XCTAssertEqual(request.distillReasoningEffortSelection, .fixed(.high))
        // The receipt-bound readback is the route that ran, receipt keys kept.
        let sendReadback = try XCTUnwrap(sent.objectValue?["readback"]?.objectValue)
        let ran = try XCTUnwrap(sendReadback["effective_routing"]?.objectValue)
        XCTAssertEqual(ran["model"]?.stringValue, "main-b")
        XCTAssertEqual(ran["worker_model"]?.stringValue, "main-a")
        XCTAssertEqual(ran["routing_receipt_id"]?.stringValue, receiptID)
        XCTAssertEqual(ran["host_id"]?.stringValue, "paired-host")
        let runRouting = try XCTUnwrap(sendReadback["run"]?.objectValue?["routing"]?.objectValue)
        XCTAssertEqual(runRouting["worker_model"]?.stringValue, "main-a")
        XCTAssertEqual(runRouting["routing_receipt_id"]?.stringValue, receiptID)
        f.runner.finish(runID: request.runId, status: .completed, reply: "ok")
    }

    func test_pairedRouteChange_keepsDistillExecutionModeThroughTheReceiptSend() async throws {
        // WHY: the Mac desk mode is the user's pick; a paired route change or a
        // receipt-bound send must run and show that mode, not reset it to Auto.
        // Older peers that omit the key still get the Auto default.
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        f.vm.openDesk(bot)
        XCTAssertTrue(f.vm.createDeskThread())
        let conversation = try XCTUnwrap(f.vm.selectedConversation)
        let botID = bot.id.value.uuidString.lowercased()
        let conversationID = conversation.id.value.uuidString.lowercased()
        var params: [String: JSONValue] = [
            "client_request_id": .string("mode-route"), "bot_id": .string(botID),
            "host_id": .string("paired-host"), "conversation_id": .string(conversationID),
            "provider": .string("distill"), "provider_instance_id": .string("distill-acp"),
            "model": .string("main-b"), "routing_mode": .string("manual"),
            "permission_mode": .string("supervised"), "reasoning_effort": .string("medium"),
            "service_tier": .string("auto"), "distill_execution_mode": .string("100x"),
        ]
        let routed = try await f.router.dispatchPairedBotRemote(method: "bot.routing.set", params: params)
        let readback = try XCTUnwrap(routed.objectValue?["readback"]?.objectValue)
        let receiptID = try XCTUnwrap(routed.objectValue?["receipt_id"]?.stringValue)
        XCTAssertEqual(f.vm.deskRouting.distillExecutionMode, .x100)
        XCTAssertEqual(readback["effective"]?.objectValue?["distill_execution_mode"]?.stringValue, "100x")

        let listed = try await f.router.dispatchPairedBotRemote(
            method: "bot.conversation.list", params: ["bot_id": .string(botID)]
        )
        let row = listed.objectValue?["conversations"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(row?["desk_routing"]?.objectValue?["distill_execution_mode"]?.stringValue, "100x")

        // iOS echoes the receipt keys (Worker keys included) but not the mode;
        // the receipt must still carry 100x.
        params["client_request_id"] = .string("mode-send")
        params["distill_execution_mode"] = nil
        params["routing_receipt_id"] = .string(receiptID)
        params["text"] = .string("go")
        params["run_as_user"] = readback["run_as_user"]
        for key in ["worker_model", "worker_effort", "distill_main_effort"] {
            params[key] = readback[key]
        }
        _ = try await f.router.dispatchPairedBotRemote(method: "bot.send", params: params)
        let started = await waitUntil { !f.runner.requests.isEmpty }
        XCTAssertTrue(started)
        let request = try XCTUnwrap(f.runner.requests.first)
        XCTAssertEqual(request.distillExecutionMode, .x100)
        XCTAssertEqual(f.vm.deskRouting.distillExecutionMode, .x100)
        f.runner.finish(runID: request.runId, status: .completed, reply: "ok")

        params["client_request_id"] = .string("mode-older-peer")
        params["routing_receipt_id"] = nil
        params["text"] = nil
        _ = try await f.router.dispatchPairedBotRemote(method: "bot.routing.set", params: params)
        XCTAssertEqual(f.vm.deskRouting.distillExecutionMode, .auto)
    }

    func test_conversationRoutingSetForAnEmptyMain_issuesTheResolvedRouteAsTheReceipt() async throws {
        // WHY: iOS echoes the receipt route and requires the send readback to
        // equal it; an unlinked conversation's empty Main resolves on the Mac,
        // so the receipt itself must carry the resolved model or an honest
        // readback would never match.
        let f = try makeFixture(lastUsed: "main-b")
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        f.vm.openDesk(bot)
        XCTAssertTrue(f.vm.createDeskThread())
        let conversation = try XCTUnwrap(f.vm.selectedConversation)
        var params: [String: JSONValue] = [
            "client_request_id": .string("route"), "bot_id": .string(bot.id.value.uuidString.lowercased()),
            "host_id": .string("paired-host"),
            "conversation_id": .string(conversation.id.value.uuidString.lowercased()),
            "provider": .string("distill"), "provider_instance_id": .string("distill-acp"),
            "model": .string(""), "routing_mode": .string("manual"),
            "permission_mode": .string("supervised"), "reasoning_effort": .string("medium"),
            "service_tier": .string("auto"),
        ]
        let routed = try await f.router.dispatchPairedBotRemote(method: "bot.routing.set", params: params)
        let readback = try XCTUnwrap(routed.objectValue?["readback"]?.objectValue)
        let receiptID = try XCTUnwrap(routed.objectValue?["receipt_id"]?.stringValue)
        XCTAssertEqual(readback["model"]?.stringValue, "main-b", "the receipt is the resolved route")
        XCTAssertEqual(readback["effective"]?.objectValue?["model"]?.stringValue, "main-b")

        for key in ["model", "worker_model", "worker_effort", "distill_main_effort", "run_as_user"] {
            params[key] = readback[key]
        }
        params["client_request_id"] = .string("send")
        params["routing_receipt_id"] = .string(receiptID)
        params["text"] = .string("go")
        let sent = try await f.router.dispatchPairedBotRemote(method: "bot.send", params: params)
        let started = await waitUntil { !f.runner.requests.isEmpty }
        XCTAssertTrue(started)
        let request = try XCTUnwrap(f.runner.requests.first)
        XCTAssertEqual(request.model, "main-b")
        let ran = sent.objectValue?["readback"]?.objectValue?["effective_routing"]?.objectValue
        XCTAssertEqual(ran?["model"]?.stringValue, readback["model"]?.stringValue,
                       "what ran equals the receipt the device holds")
        f.runner.finish(runID: request.runId, status: .completed, reply: "ok")
    }

    func test_hostCatalogSendToTheOpenConversation_runsTheCallerRouteWithoutTouchingTheDeskRoute() async throws {
        // WHY: an Agent App -> Bot delegation runs the caller's exact frozen
        // provider/model for that one run; it must never rewrite the route
        // the user picked for that conversation on the Mac (pill, DB, event).
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        f.vm.openDesk(bot)
        XCTAssertTrue(f.vm.createDeskThread())
        let conversation = try XCTUnwrap(f.vm.selectedConversation)
        f.vm.setDeskModel("main-a")
        f.vm.setDeskReasoningModel("main-b")
        let saved = f.vm.deskRouting
        let persisted = await waitUntil {
            (try? f.context.botStore.deskRoutingJSON(conversationID: conversation.id))??.contains("main-b") == true
        }
        XCTAssertTrue(persisted)
        let storedBefore = try f.context.botStore.deskRoutingJSON(conversationID: conversation.id)
        let callerThread = AgentThread(
            title: "Caller", provider: .distill, model: "main-b", status: .running, permissionMode: .supervised
        )
        let callerRun = AgentRun(threadId: callerThread.id, provider: .distill, model: "main-b", status: .running)
        try f.context.threadRepo.upsert(callerThread)
        try f.context.runRepo.upsert(callerRun)
        let before = EventBus.shared.snapshot().lastSeq

        _ = try await f.router.sendHostBot(
            botID: bot.id,
            text: "go",
            conversationID: conversation.id,
            callerThread: callerThread.id,
            callerRun: callerRun.id
        )
        let started = await waitUntil { !f.runner.requests.isEmpty }
        XCTAssertTrue(started)
        let request = try XCTUnwrap(f.runner.requests.first)
        XCTAssertEqual(request.model, "main-b", "the caller's model")
        XCTAssertNil(request.reasoningModel, "not the desk's Worker")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(f.vm.deskRouting, saved, "the open desk pill keeps the user's route")
        XCTAssertEqual(try f.context.botStore.deskRoutingJSON(conversationID: conversation.id), storedBefore)
        let routeEvents = EventBus.shared.recentEvents(since: before, maxBytes: nil).events.filter {
            $0.payload.objectValue?["reason"]?.stringValue == "desk_routing"
        }
        XCTAssertTrue(routeEvents.isEmpty, "no route change is announced")
        f.runner.finish(runID: request.runId, status: .completed, reply: "ok")
    }

    func test_legacyProviderReceiptSend_neverOverwritesTheSavedMainAndWorker() async throws {
        // WHY: an older iOS client still sends grok/claude receipts; that
        // route is reset to Distill defaults (no Worker) and must not replace
        // the Main/Worker the user chose on the Mac. The readback reports the
        // Distill route that really ran.
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        f.vm.openDesk(bot)
        XCTAssertTrue(f.vm.createDeskThread())
        let conversation = try XCTUnwrap(f.vm.selectedConversation)
        f.vm.setDeskModel("main-a")
        f.vm.setDeskReasoningModel("main-b")
        let saved = f.vm.deskRouting
        let persisted = await waitUntil {
            (try? f.context.botStore.deskRoutingJSON(conversationID: conversation.id))??.contains("main-b") == true
        }
        XCTAssertTrue(persisted)
        let storedBefore = try f.context.botStore.deskRoutingJSON(conversationID: conversation.id)
        let botID = bot.id.value.uuidString.lowercased()
        var params: [String: JSONValue] = [
            "client_request_id": .string("route"), "bot_id": .string(botID),
            "host_id": .string("paired-host"),
            "provider": .string("grok"), "provider_instance_id": .string("grok"),
            "model": .string("grok-4.6"), "routing_mode": .string("auto"),
            "permission_mode": .string("supervised"), "reasoning_effort": .string("medium"),
            "service_tier": .string("auto"),
        ]
        var scoped = params
        scoped["conversation_id"] = .string(conversation.id.value.uuidString.lowercased())
        scoped["client_request_id"] = .string("route-scoped")
        var scopedRejected = false
        do {
            let scopedResult = try await f.router.dispatchPairedBotRemote(method: "bot.routing.set", params: scoped)
            scopedRejected = scopedResult.objectValue?["status"]?.stringValue == "failed"
        } catch {
            scopedRejected = true
        }
        XCTAssertTrue(scopedRejected, "a legacy provider is never a conversation's desk route")
        XCTAssertEqual(f.vm.deskRouting, saved)

        let routed = try await f.router.dispatchPairedBotRemote(method: "bot.routing.set", params: params)
        let readback = try XCTUnwrap(routed.objectValue?["readback"]?.objectValue)
        let receiptID = try XCTUnwrap(routed.objectValue?["receipt_id"]?.stringValue)
        params["client_request_id"] = .string("send")
        params["routing_receipt_id"] = .string(receiptID)
        params["conversation_id"] = .string(conversation.id.value.uuidString.lowercased())
        params["text"] = .string("go")
        params["run_as_user"] = readback["run_as_user"]
        let before = EventBus.shared.snapshot().lastSeq
        let sent = try await f.router.dispatchPairedBotRemote(method: "bot.send", params: params)
        let started = await waitUntil { !f.runner.requests.isEmpty }
        XCTAssertTrue(started)
        let request = try XCTUnwrap(f.runner.requests.first)
        XCTAssertEqual(request.provider, .distill)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(f.vm.deskRouting, saved, "the Mac keeps its Main and Worker")
        XCTAssertEqual(try f.context.botStore.deskRoutingJSON(conversationID: conversation.id), storedBefore)
        XCTAssertTrue(EventBus.shared.recentEvents(since: before, maxBytes: nil).events.filter {
            $0.payload.objectValue?["reason"]?.stringValue == "desk_routing"
        }.isEmpty)
        let ran = sent.objectValue?["readback"]?.objectValue?["effective_routing"]?.objectValue
        XCTAssertEqual(ran?["provider"]?.stringValue, "distill", "the readback is the route that ran")
        XCTAssertEqual(ran?["routing_receipt_id"]?.stringValue, receiptID)
        f.runner.finish(runID: request.runId, status: .completed, reply: "ok")
    }

    func test_selectDeskThreadWritesTheResolvedRouteAfterTheTurn_latestWins() async throws {
        // WHY: navigation must not wait on SQLite (AGENTS loading rules); the
        // route an unlinked conversation resolves on open is still stored and
        // announced exactly once, and only the latest route is written.
        let f = try makeFixture(lastUsed: "main-b")
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        f.vm.openDesk(bot)
        XCTAssertTrue(f.vm.createDeskThread())
        let target = try XCTUnwrap(f.vm.selectedConversation)
        XCTAssertTrue(f.vm.createDeskThread())
        let other = try XCTUnwrap(f.vm.selectedConversation)
        let empty = BotDeskRouting(provider: .distill, providerInstanceID: "distill-acp", model: "")
        let emptyJSON = try XCTUnwrap(String(data: try JSONEncoder().encode(empty), encoding: .utf8))
        // Both rows exist and the first view model has no write left that
        // could land after the route below is emptied.
        let drained = await waitUntil {
            (try? f.context.botStore.listDeskRoutingJSON().count) == 2 && !f.vm.deskRoutingWritesPendingForTesting
        }
        XCTAssertTrue(drained)
        XCTAssertTrue(try f.context.botStore.setDeskRoutingJSON(emptyJSON, conversationID: target.id))

        let restarted = BotsViewModel(context: f.context, router: f.router)
        restarted.lastModelStore = f.vm.lastModelStore
        restarted.replaceProvidersForTests(f.vm.providers)
        restarted.openDesk(bot)
        restarted.selectDeskThread(other.id)
        let before = EventBus.shared.snapshot().lastSeq

        restarted.selectDeskThread(target.id)

        XCTAssertEqual(restarted.deskRouting.model, "main-b", "the chip resolves on the interaction turn")
        XCTAssertEqual(try f.context.botStore.deskRoutingJSON(conversationID: target.id), emptyJSON,
                       "no synchronous DB write on navigation")
        XCTAssertTrue(EventBus.shared.recentEvents(since: before, maxBytes: nil).events.filter {
            $0.payload.objectValue?["reason"]?.stringValue == "desk_routing"
        }.isEmpty, "no synchronous event on navigation")

        restarted.setDeskModel("main-a")
        restarted.setDeskModel("main-b")
        restarted.setDeskModel("main-a")
        let written = await waitUntil {
            (try? f.context.botStore.deskRoutingJSON(conversationID: target.id))??.contains("main-a") == true
        }
        XCTAssertTrue(written, "the latest route is stored after the turn")
        try? await Task.sleep(nanoseconds: 100_000_000)
        let events = EventBus.shared.recentEvents(since: before, maxBytes: nil).events.filter {
            $0.payload.objectValue?["reason"]?.stringValue == "desk_routing"
                && $0.payload.objectValue?["conversation_id"]?.stringValue == target.id.value.uuidString.lowercased()
        }
        XCTAssertEqual(events.count, 1, "one coalesced event per conversation")
        XCTAssertEqual(
            events.first?.payload.objectValue?["desk_routing"]?.objectValue?["model"]?.stringValue, "main-a",
            "latest wins"
        )
    }

    func test_savingAPickedRouteLeavesTheMainActorFree_latestWins() async throws {
        // WHY: a pick, here or on a paired device, saves the conversation's route. While the database is busy the
        // Mac's windows must go on, and a pick made during the save must be the one that stays.
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        f.vm.openDesk(bot)
        XCTAssertTrue(f.vm.createDeskThread())
        let conversation = try XCTUnwrap(f.vm.selectedConversation)
        let drained = await waitUntil { !f.vm.deskRoutingWritesPendingForTesting }
        XCTAssertTrue(drained)

        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let db = f.context.db
        DispatchQueue.global().async {
            db.performSync { _ in
                held.signal()
                _ = release.wait(timeout: .now() + 4)
            }
        }
        XCTAssertEqual(held.wait(timeout: .now() + 3), .success)
        var longestPause: TimeInterval = 0
        var last = Date()
        f.vm.setDeskModel("main-a")
        for beat in 0..<20 {
            try await Task.sleep(nanoseconds: 20_000_000)
            longestPause = max(longestPause, Date().timeIntervalSince(last))
            last = Date()
            if beat == 10 { f.vm.setDeskModel("main-b") }
        }
        XCTAssertLessThan(longestPause, 1.5, "the MainActor waited for the database")
        XCTAssertTrue(f.vm.deskRoutingWritesPendingForTesting, "the save really was waiting")
        release.signal()
        let saved = await waitUntil { !f.vm.deskRoutingWritesPendingForTesting }
        XCTAssertTrue(saved)
        XCTAssertTrue(try XCTUnwrap(f.context.botStore.deskRoutingJSON(conversationID: conversation.id)).contains("main-b"))
    }

    func test_deskRouteWhoseSaveFailedIsStoredByTheNextPick() async throws {
        // WHY: a model or permission the user picked must not silently revert
        // at the next start because one save failed.
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        f.vm.openDesk(bot)
        XCTAssertTrue(f.vm.createDeskThread())
        let first = try XCTUnwrap(f.vm.selectedConversation)
        XCTAssertTrue(f.vm.createDeskThread())
        let second = try XCTUnwrap(f.vm.selectedConversation)
        f.vm.selectDeskThread(first.id)
        let drained = await waitUntil {
            (try? f.context.botStore.listDeskRoutingJSON().count) == 2 && !f.vm.deskRoutingWritesPendingForTesting
        }
        XCTAssertTrue(drained)
        // RAISE(FAIL) keeps the marker row, so only the first write is rejected.
        try f.context.db.execute("CREATE TABLE rejected_route(x);")
        try f.context.db.execute("""
            CREATE TRIGGER reject_route_once BEFORE INSERT ON bot_conversation_routing
            WHEN NOT EXISTS (SELECT 1 FROM rejected_route)
            BEGIN
                INSERT INTO rejected_route VALUES(1);
                SELECT RAISE(FAIL, 'rejected');
            END;
            """)
        let before = EventBus.shared.snapshot().lastSeq
        func events(_ conversation: BotConversationID) -> [String?] {
            EventBus.shared.recentEvents(since: before, maxBytes: nil).events.compactMap {
                let payload = $0.payload.objectValue
                guard payload?["reason"]?.stringValue == "desk_routing",
                      payload?["conversation_id"]?.stringValue == conversation.value.uuidString.lowercased()
                else { return nil }
                return .some(payload?["desk_routing"]?.objectValue?["model"]?.stringValue)
            }
        }
        func stored(_ conversation: BotConversationID) -> String? {
            (try? f.context.botStore.deskRoutingJSON(conversationID: conversation)) ?? nil
        }

        f.vm.setDeskModel("main-b")
        let rejected = await waitUntil {
            (try? f.context.db.performSync { database in
                let statement = try database.prepare("SELECT 1 FROM rejected_route;")
                defer { statement.reset() }
                return try statement.step()
            }) == true
        }
        XCTAssertTrue(rejected)
        XCTAssertEqual(events(first.id), [], "nothing is announced for a route that was not stored")

        f.vm.selectDeskThread(second.id)
        f.vm.setDeskModel("main-b")
        let written = await waitUntil {
            stored(first.id)?.contains("main-b") == true && stored(second.id)?.contains("main-b") == true
        }
        XCTAssertTrue(written, "the next pass stores the failed pick too")
        XCTAssertEqual(events(first.id), ["main-b"])
        XCTAssertEqual(events(second.id), ["main-b"])
    }

    func test_deskRouteSurvivesRestartFromTheDB_andTheDefaultsStoreMovesOnce() async throws {
        // WHY: user choices must survive closing RemoteCode; the route now
        // lives in the DB and the old UserDefaults map is moved, then dropped.
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        f.vm.openDesk(bot)
        XCTAssertTrue(f.vm.createDeskThread())
        let kept = try XCTUnwrap(f.vm.selectedConversation)
        f.vm.setDeskModel("main-b")
        XCTAssertTrue(f.vm.createDeskThread())
        let legacy = try XCTUnwrap(f.vm.selectedConversation)
        let flushed = await waitUntil {
            (try? f.context.botStore.deskRoutingJSON(conversationID: kept.id))??.contains("main-b") == true
        }
        XCTAssertTrue(flushed)
        let legacyRoute: [String: Any] = [
            "provider": "distill", "providerInstanceID": "distill-acp", "model": "main-a",
            "routingMode": "manual", "permissionMode": "supervised", "reasoningModel": "main-b",
        ]
        UserDefaults.standard.set(
            try JSONSerialization.data(withJSONObject: [
                legacy.id.value.uuidString.lowercased(): legacyRoute,
                UUID().uuidString.lowercased(): legacyRoute,
            ]),
            forKey: "bots.deskThreadRouting"
        )

        let restarted = BotsViewModel(context: f.context, router: f.router)
        restarted.replaceProvidersForTests(f.vm.providers)
        restarted.openDesk(bot)
        restarted.selectDeskThread(kept.id)
        XCTAssertEqual(restarted.deskRouting.model, "main-b")
        restarted.selectDeskThread(legacy.id)
        XCTAssertEqual(restarted.deskRouting.reasoningModel, "main-b", "the old store is migrated")
        XCTAssertNil(UserDefaults.standard.data(forKey: "bots.deskThreadRouting"),
                     "the move happens once")
        XCTAssertEqual(try f.context.botStore.listDeskRoutingJSON().count, 2,
                       "only live conversations get a row")
    }

    func test_sendReusesTheLinkedThreadWhenTheRouteNamesItsDefaultInstanceByTheOtherId() throws {
        // WHY: a send from Activity or a paired device moved the Bot conversation to a
        // brand-new thread, so the chat lost its transcript and Activity listed the
        // conversation twice. A route saved before the first run names the default
        // instance by the raw provider id ("distill"); the Agent App rewrites the thread
        // to the snapshot id ("distill-acp") on its first send. Both are one source.
        let f = try makeFixture()
        let bot = try f.vm.create(name: "Piper", title: "Scout")
        var chat = BotConversation(botID: bot.id, title: "Chat")
        try f.context.botStore.upsertConversation(chat)
        var route = f.vm.frozenDeskRouting(for: chat)
        route.providerInstanceID = AgentProvider.distill.rawValue
        let first = try f.vm.ensureLinkedThread(
            bot: bot, conversation: chat, routing: route, router: f.router, markStarted: false
        )
        chat = first.conversation
        var painted = try XCTUnwrap(try f.context.threadRepo.get(id: first.thread.id))
        painted.providerInstanceId = "distill-acp"
        try f.context.threadRepo.upsert(painted)

        let aliasRoute = try f.vm.ensureLinkedThread(
            bot: bot, conversation: chat, routing: route, router: f.router, markStarted: false
        )
        XCTAssertEqual(aliasRoute.thread.id, first.thread.id, "the raw provider id is the thread's own instance")
        XCTAssertEqual(aliasRoute.conversation.linkedAgentThreadID, first.thread.id)

        painted.providerInstanceId = AgentProvider.distill.rawValue
        try f.context.threadRepo.upsert(painted)
        route.providerInstanceID = "distill-acp"
        let aliasThread = try f.vm.ensureLinkedThread(
            bot: bot, conversation: chat, routing: route, router: f.router, markStarted: false
        )
        XCTAssertEqual(aliasThread.thread.id, first.thread.id, "a thread stored under the raw id is the default instance")

        // A second account is a real switch: it still gets its own thread.
        let work = AgentProviderSnapshotFactory.snapshot(
            provider: .distill,
            models: [AgentModelDescriptor(id: "main-a", label: "Main A", provider: .distill)],
            binaryPath: "/usr/bin/true", authenticated: true, id: "distill-work"
        )
        f.vm.replaceProvidersForTests(f.vm.providers + [work])
        route.providerInstanceID = "distill-work"
        let switched = try f.vm.ensureLinkedThread(
            bot: bot, conversation: chat, routing: route, router: f.router, markStarted: false
        )
        XCTAssertNotEqual(switched.thread.id, first.thread.id, "another instance must not reuse this account's session")
    }
}
