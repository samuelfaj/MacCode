import XCTest
@testable import AgentRuntime
import CoreModel
import SocketServer
@testable import AppShell
@testable import Persistence

/// Titio's Notifications conversation (hub spec §8): one dedicated
/// conversation whose thread is the desk's own, so the host's notice
/// messages and the user's free-text chat share one transcript.
@MainActor
final class TitioInboxThreadTests: XCTestCase {
    private var directory: String!

    override func setUpWithError() throws {
        AgentProvider.selectableForTesting = nil
        directory = NSTemporaryDirectory() + "rc-titio-inbox-\(UUID().uuidString)"
        UserDefaults.standard.removeObject(forKey: "bots.deskThreadRouting")
        UserDefaults.standard.removeObject(forKey: "bots.selectedBotID")
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "bots.deskThreadRouting")
        UserDefaults.standard.removeObject(forKey: "bots.selectedBotID")
        if let directory { try? FileManager.default.removeItem(atPath: directory) }
        directory = nil
    }

    private func makeFixture() throws -> (AppContext, AppCommandRouter, BotsViewModel) {
        let context = try AppContext(channel: .debug, appSupportOverride: directory, titioVoice: FakeTitioVoice.fixture)
        let router = AppCommandRouter(context: context)
        context.router = router
        let snapshot = AgentProviderSnapshotFactory.snapshot(
            provider: .distill,
            models: [AgentModelDescriptor(id: "main-a", label: "Main A", provider: .distill)],
            binaryPath: "/usr/bin/true",
            authenticated: true,
            id: "distill-acp"
        )
        router.rememberProviderSnapshotsForSend([snapshot])
        router.preflightListedProviderSnapshotsForTesting = false
        let vm = BotsViewModel(context: context, router: router)
        router.botsViewModel = vm
        vm.replaceProvidersForTests([snapshot])
        return (context, router, vm)
    }

    func test_inboxIsCreatedOnceWithFrozenRoutingAndItsThreadIsReusedNotReplaced() throws {
        // WHY: notices and the user's replies must stay one transcript; a new
        // thread per post would scatter the inbox and lose the provider session.
        let (context, router, vm) = try makeFixture()
        defer { withExtendedLifetime(vm) {} } // router.botsViewModel is weak
        let first = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let second = try XCTUnwrap(router.resolveTitioInbox(language: .pt))
        XCTAssertEqual(first, second, "same conversation and same thread on the next resolution")

        let conversation = try XCTUnwrap(context.botStore.conversation(id: first.conversationID))
        XCTAssertEqual(conversation.title, "Notifications", "title by language at creation")
        XCTAssertEqual(conversation.linkedAgentThreadID, first.threadID)
        let bot = try XCTUnwrap(context.botStore.get(id: first.botID))
        XCTAssertEqual(bot.handle, TitioBot.handle)
        let thread = try XCTUnwrap(context.threadRepo.get(id: first.threadID))
        XCTAssertEqual(thread.permissionMode, .fullAccess, "Titio threads always run with full access")
        XCTAssertEqual(
            try TitioNoticeRepository(db: context.db).inboxState().conversationID,
            first.conversationID.value.uuidString.lowercased(),
            "the inbox id survives restarts in titio_inbox_state"
        )
        XCTAssertEqual(try context.botStore.listConversations(botID: bot.id).count, 1, "no duplicate inbox")
    }

    func test_clearAllDeleteAndThreadDeletion_neverRemoveTheNotificationsInbox() async throws {
        // WHY: the user asked that nothing, Clear All included, can delete
        // Titio's Notifications thread: it is where every notice lands and
        // where the user answers them. Clear All removes every other thread.
        let (context, router, vm) = try makeFixture()
        defer { withExtendedLifetime(vm) {} } // router.botsViewModel is weak
        let inbox = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let bot = try XCTUnwrap(context.botStore.get(id: inbox.botID))
        let other = BotConversation(botID: bot.id, title: "Scratch")
        try context.botStore.upsertConversation(other)
        try openInbox(vm, router: router, target: inbox)

        vm.clearAllDeskThreads()

        XCTAssertEqual(try context.botStore.listConversations(botID: bot.id).map(\.id), [inbox.conversationID],
                       "Clear All removes every other thread and keeps the inbox")
        XCTAssertEqual(vm.conversations.map(\.id), [inbox.conversationID], "the desk still lists it")
        XCTAssertEqual(vm.selectedConversation?.id, inbox.conversationID, "and keeps it open")
        XCTAssertNotNil(try context.threadRepo.get(id: inbox.threadID))

        XCTAssertThrowsError(try context.botStore.deleteConversation(id: inbox.conversationID))
        do {
            try await router.deleteAgentThread(thread: inbox.threadID)
            XCTFail("the inbox thread must not be deletable")
        } catch {}
        try await router.deleteAgentThreads([inbox.threadID])
        XCTAssertNotNil(try context.threadRepo.get(id: inbox.threadID), "a bulk delete skips it")
        XCTAssertNotNil(try context.botStore.conversation(id: inbox.conversationID))
        XCTAssertEqual(try router.resolveTitioInbox(language: .pt), inbox, "the same inbox, never a new one")
    }

    func test_anInboxRowLostAnywayIsRecreatedWithTheLanguageTitle() throws {
        // WHY: should the row still disappear (an older build, a damaged
        // database), the next notice must land in a new inbox.
        let (context, router, vm) = try makeFixture()
        defer { withExtendedLifetime(vm) {} } // router.botsViewModel is weak
        let first = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        try context.db.performSync { database in
            let statement = try database.prepare("DELETE FROM bot_conversations WHERE id = ?;")
            defer { statement.reset() }
            try statement.bind(1, first.conversationID.value.uuidString.lowercased())
            _ = try statement.step()
        }
        let recreated = try XCTUnwrap(router.resolveTitioInbox(language: .pt))
        XCTAssertNotEqual(recreated.conversationID, first.conversationID)
        XCTAssertEqual(try context.botStore.conversation(id: recreated.conversationID)?.title, "Notificações")
    }

    func test_hostAssistantMessageRepaintsTheDeskAndARewriteReplacesTheBubble() throws {
        // WHY: the desk shows a notice the moment it posts, and a resolution
        // rewrite must update that bubble, never add a second one.
        let (_, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        try openInbox(vm, router: router, target: target)
        let id = AgentMessageID(TitioNoticeIDs.messageID(forKey: "run.R1.failed"))
        var conversation = try XCTUnwrap(router.context?.botStore.conversation(id: target.conversationID))
        conversation.unread = true
        conversation.attentionState = .needsAttention
        let message = AgentMessage(id: id, threadId: target.threadID, role: .assistant, content: "Uh-oh, **Build** failed.")
        vm.appendHostAssistantMessage(botID: target.botID, conversationID: target.conversationID,
                                      message: message, conversation: conversation)
        let rewritten = AgentMessage(id: id, threadId: target.threadID, role: .assistant,
                                     content: "Uh-oh, **Build** failed.\n\n_Seen._", createdAt: message.createdAt)
        vm.appendHostAssistantMessage(botID: target.botID, conversationID: target.conversationID,
                                      message: rewritten, conversation: conversation)
        let bubbles = vm.deskMessages.filter { $0.agentMessageID == id }
        XCTAssertEqual(bubbles.count, 1, "a rewrite never duplicates the bubble")
        XCTAssertEqual(bubbles.first?.text, rewritten.content)
        let bot = try XCTUnwrap(router.context?.botStore.get(id: target.botID))
        XCTAssertEqual(vm.attentionState(for: bot), .needsAttention, "an open decision keeps the roster on needs-you")
    }

    private func openInbox(_ vm: BotsViewModel, router: AppCommandRouter, target: TitioInboxTarget) throws {
        let bot = try XCTUnwrap(router.context?.botStore.get(id: target.botID))
        vm.reload()
        vm.openDesk(bot)
        vm.selectDeskThread(target.conversationID)
    }

    func test_openChatFromThePetLandsOnAMountedTitioConversation() throws {
        // WHY: the pet's "Open Chat" (router.openTitio) must show a usable
        // Titio chat. With only the Notifications inbox, the desk stayed on
        // "Loading…" because no Agent App view model was mounted.
        let (_, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        vm.reload()
        _ = try router.openTitio()
        XCTAssertEqual(vm.selectedBotID, target.botID)
        let conversation = try XCTUnwrap(vm.selectedConversation, "a Titio conversation is selected")
        if conversation.linkedAgentThreadID != nil {
            XCTAssertNotNil(vm.deskAgentVM, "a linked conversation mounts its chat")
        }
    }

    func test_openChatFromThePetMountsTheChatWithCacheFirstNavigation() async throws {
        // WHY: the shell enables cache-first navigation; the pet's "Open Chat"
        // must still end on a mounted Titio chat after the freshness pass,
        // never on a "Loading…" strip.
        let (_, router, vm) = try makeFixture()
        vm.enableNavigationFirstFrameDeferral()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        _ = try router.openTitio()
        await vm.waitForNavigationFreshnessForTesting()
        XCTAssertEqual(vm.selectedBotID, target.botID)
        let conversation = try XCTUnwrap(vm.selectedConversation, "a Titio conversation is selected")
        if conversation.linkedAgentThreadID != nil {
            XCTAssertNotNil(vm.deskAgentVM, "a linked conversation mounts its chat")
        }
    }

    func test_openChatAfterTheHubPostedMountsTheInboxChat() async throws {
        // WHY: in the running app the hub is started and has posted into the
        // inbox before the user taps "Open Chat"; the desk must mount the chat.
        let (context, router, vm) = try makeFixture()
        vm.enableNavigationFirstFrameDeferral()
        vm.reload()
        _ = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        context.titioNoticeCenter.start(subscribeToEvents: true)
        context.titioNoticeCenter.ingest(TitioNoticeFact(
            key: "notification.e2e-1", kind: .external, source: TitioNoticeSource(),
            facts: TitioNoticeFacts(title: "Deploy do elephant", body: "terminou")
        ))
        await context.titioNoticeCenter.idle()
        for _ in 0..<20 { await Task.yield() }
        _ = try router.openTitio()
        await vm.waitForNavigationFreshnessForTesting()
        await context.titioNoticeCenter.idle()
        for _ in 0..<20 { await Task.yield() }
        await vm.waitForNavigationFreshnessForTesting()
        let conversation = try XCTUnwrap(vm.selectedConversation, "a Titio conversation is selected")
        XCTAssertNotNil(conversation.linkedAgentThreadID)
        XCTAssertNotNil(vm.deskAgentVM, "the inbox chat is mounted, not a Loading strip")
    }

    func test_openingABotThreadColdShowsItsScheduledTasks() async throws {
        // WHY: opening a Bot conversation from the sidebar on a cold Bot cached
        // empty placeholders, so the Desk said "No scheduled tasks" while the
        // Bot had schedules in Schedule Tasks.
        let (context, router, vm) = try makeFixture()
        vm.enableNavigationFirstFrameDeferral()
        let other = try context.botStore.create(name: "Writer", title: "", description: "", handle: "writer", workspaceID: nil)
        let bot = try context.botStore.create(name: "Developer", title: "", description: "", handle: "dev", workspaceID: nil)
        let routine = BotRoutineDefinition(botID: bot.id, name: "Elephant - Task", prompt: "Do the task", scheduleNote: "Daily")
        try context.botStore.saveRoutine(routine)
        let conversation = BotConversation(botID: bot.id, title: "Thread")
        try context.botStore.upsertConversation(conversation)
        vm.reload()
        _ = try router.openBotsDesk(botID: other.id)
        await vm.waitForNavigationFreshnessForTesting()
        XCTAssertEqual(vm.studioSupportCacheCountForTesting, 1, "fixture: only the other Bot is warm")
        _ = try router.openBotsDesk(botID: bot.id, conversationID: conversation.id)
        await vm.waitForNavigationFreshnessForTesting()
        XCTAssertEqual(vm.selectedConversation?.id, conversation.id)
        XCTAssertEqual(vm.routines.map(\.definition.id), [routine.id])
    }

    func test_aBotWithNoConversationOffersTheComposerInsteadOfLoadingForever() async throws {
        // WHY: Titio (and any new Bot) starts with no conversation. The desk
        // used to sit on "Loading…" forever; it must offer the composer,
        // whose first send creates the conversation.
        let (_, router, vm) = try makeFixture()
        vm.enableNavigationFirstFrameDeferral()
        let titio = try TitioBot.ensure(store: try XCTUnwrap(router.context).botStore,
                                        appSupportDirectory: try XCTUnwrap(router.context).appSupportDirectory)
        vm.reload()
        _ = try router.openBotsDesk(botID: titio.id)
        await vm.waitForNavigationFreshnessForTesting()
        XCTAssertNil(vm.selectedConversation)
        XCTAssertTrue(vm.deskShowsNewConversationComposer)
    }

    func test_anInboxCreatedWhileTitiosEmptyDeskIsOpenBecomesTheOpenChat() async throws {
        // WHY: the user opened Titio before any notice; the first notice
        // creates the inbox and the open desk must show it, not stay empty.
        let (_, router, vm) = try makeFixture()
        vm.enableNavigationFirstFrameDeferral()
        let titio = try TitioBot.ensure(store: try XCTUnwrap(router.context).botStore,
                                        appSupportDirectory: try XCTUnwrap(router.context).appSupportDirectory)
        vm.reload()
        _ = try router.openBotsDesk(botID: titio.id)
        await vm.waitForNavigationFreshnessForTesting()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let conversation = try XCTUnwrap(try router.context?.botStore.conversation(id: target.conversationID))
        vm.appendHostAssistantMessage(
            botID: target.botID, conversationID: target.conversationID,
            message: AgentMessage(threadId: target.threadID, role: .assistant, content: "Heads up: deploy done."),
            conversation: conversation
        )
        XCTAssertEqual(vm.selectedConversation?.id, target.conversationID)
        XCTAssertNotNil(vm.deskAgentVM, "the inbox chat mounts")
        XCTAssertFalse(vm.deskShowsNewConversationComposer)
    }

    func test_botDesksOfferForkLikeTheAgentAppButTitiosInboxDoesNot() throws {
        // WHY: the owner wants every Bot message forkable like the Agent App;
        // a fork of Titio's Notifications would copy notices into a chat.
        let (_, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        try openInbox(vm, router: router, target: target)
        XCTAssertNil(try XCTUnwrap(vm.deskAgentVM).onForkInNewChat, "no fork in the inbox")

        let context = try XCTUnwrap(router.context)
        let bot = try XCTUnwrap(try context.botStore.get(id: target.botID))
        var chat = BotConversation(botID: bot.id, title: "Chat")
        try context.botStore.upsertConversation(chat)
        chat = try vm.ensureLinkedThread(
            bot: bot, conversation: chat, routing: vm.frozenDeskRouting(for: chat), router: router, markStarted: false
        ).conversation
        vm.reload()
        vm.openDesk(bot)
        vm.selectDeskThread(chat.id)
        XCTAssertNotNil(try XCTUnwrap(vm.deskAgentVM).onForkInNewChat, "Bot chats fork from any message")
        XCTAssertEqual(BotsViewModel.forkTitle("Deploy"), "Fork · Deploy")
        XCTAssertEqual(BotsViewModel.forkTitle("  "), "Fork")
    }

    func test_botChatsAndTitiosInboxOfferReplyWithAQuotedComposer() throws {
        // WHY: notification messages need the same quoted reply affordance as
        // regular Bot messages without changing Titio's armed-reply send path.
        let (_, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        try openInbox(vm, router: router, target: target)
        let inboxDesk = try XCTUnwrap(vm.deskAgentVM)
        XCTAssertTrue(inboxDesk.supportsReplies, "notification messages offer Reply")
        inboxDesk.beginReply(to: "Heads up: deploy done.")
        XCTAssertEqual(inboxDesk.activeReplyTarget?.excerpt, "Heads up: deploy done.")
        XCTAssertEqual(inboxDesk.composerPlaceholder, "Reply…")
        inboxDesk.cancelReply()
        XCTAssertNil(inboxDesk.activeReplyTarget)
        XCTAssertNil(inboxDesk.onForkInNewChat, "the inbox still cannot fork")

        let context = try XCTUnwrap(router.context)
        let bot = try XCTUnwrap(try context.botStore.get(id: target.botID))
        var chat = BotConversation(botID: bot.id, title: "Chat")
        try context.botStore.upsertConversation(chat)
        chat = try vm.ensureLinkedThread(
            bot: bot, conversation: chat, routing: vm.frozenDeskRouting(for: chat), router: router, markStarted: false
        ).conversation
        vm.reload()
        vm.openDesk(bot)
        vm.selectDeskThread(chat.id)
        let desk = try XCTUnwrap(vm.deskAgentVM)
        XCTAssertTrue(desk.supportsReplies)
        desk.beginReply(to: "**Abri 2 tarefas** novas de consultas lentas")
        XCTAssertEqual(desk.activeReplyTarget?.excerpt, "Abri 2 tarefas novas de consultas lentas")
        XCTAssertEqual(desk.composerPlaceholder, "Reply…")
        desk.cancelReply()
        XCTAssertNil(desk.activeReplyTarget)
        XCTAssertNotEqual(desk.composerPlaceholder, "Reply…", "cancel restores the Bot's placeholder")
    }

    func test_pairedForkRejectsAConversationOfAnotherBot() async throws {
        // WHY: bot.conversation.fork must never fork a conversation the
        // request's Bot does not own.
        let (_, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let other = try vm.create(name: "Dev", title: "Builds")
        do {
            _ = try await router.forkPairedBotConversation(params: [
                "bot_id": .string(other.id.value.uuidString.lowercased()),
                "conversation_id": .string(target.conversationID.value.uuidString.lowercased()),
            ])
            XCTFail("must refuse")
        } catch {}
    }

    func test_selectingTheInboxMarksItRead() throws {
        // WHY: opening the inbox on the Mac clears its unread count (§8 "Read state").
        let (_, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        var selected: [BotConversationID] = []
        vm.onTitioInboxSelected = { selected.append($0) }
        try openInbox(vm, router: router, target: target)
        XCTAssertEqual(selected, [target.conversationID], "once per selection, not per repaint")
    }

    func test_openingTheInboxMarksOnlyWhatIsNewInOneWrite() async throws {
        // WHY: every opening marked up to 500 old items again, one write each, and each write projected the
        // whole Activity: memory went from 1.5 to 4.9 GB, and a new request waited behind the loop. Results
        // behind more than 500 open notices were never reached and stayed unread in Activity.
        let (context, router, vm) = try makeFixture()
        defer { withExtendedLifetime(vm) {} } // router.botsViewModel is weak
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let center = context.titioNoticeCenter
        center.start(subscribeToEvents: false)
        let repo = TitioNoticeRepository(db: context.db)
        let thread = AgentThread(title: "Build", provider: .distill, model: "m")
        try context.threadRepo.upsert(thread)
        func notice(of run: AgentRunID = AgentRunID()) throws -> String {
            try repo.ingest(TitioNoticeFact(
                key: "run.\(run.value.uuidString)", kind: .runCompleted, source: TitioNoticeSource(runId: run.value.uuidString),
                facts: TitioNoticeFacts(title: "Build")
            ))
            return "run:\(run.value.uuidString.lowercased())"
        }
        func finishedRun(_ status: AgentRunStatus = .completed) throws -> String {
            let run = AgentRun(threadId: thread.id, provider: .distill, model: "m", status: status, finishedAt: status == .running ? nil : Date())
            try context.runRepo.upsert(run)
            return try notice(of: run.id)
        }
        func written(by open: () throws -> Void) async throws -> [[String]] {
            try context.db.performSync { try $0.execute("UPDATE titio_notices SET state = 'posted';") }
            let since = EventBus.shared.snapshot().lastSeq
            try open()
            try await Task.sleep(nanoseconds: 900_000_000) // longer than an inbox must be on screen to count
            await center.idle()
            return EventBus.shared.snapshot().recent.filter { $0.seq > since && $0.kind == "notification.read" }.compactMap {
                $0.payload.objectValue?["activity_item_ids"]?.arrayValue?.compactMap(\.stringValue).sorted()
            }
        }
        var new = try [finishedRun(), finishedRun(.failed)]
        _ = try finishedRun(.running)
        for _ in 0..<500 { _ = try notice() }  // their runs are gone
        new.append(try finishedRun())

        let controller = MainWindowController(context: context, router: router)
        router.windowController = controller
        defer { controller.window.orderOut(nil) }
        _ = router.resolveTitioInbox(language: .en)
        let opened = try await written { XCTAssertTrue(try router.openBotsDesk(botID: target.botID, conversationID: target.conversationID)) }
        XCTAssertEqual(opened, [new.sorted()], "one write for all that is new")
        let later = try finishedRun()
        let openedAgain = try await written { center.markInboxRead() }
        XCTAssertEqual(openedAgain, [[later]], "what was viewed is not written again")
    }

    func test_theInboxStaysUnreadUntilItIsOnScreen() async throws {
        // WHY: at launch the desk selects Titio's newest conversation behind the workspace that the
        // window opens with. That counted as reading the inbox, and failures of the last session
        // were gone before the user saw them.
        try await checkTheInboxIsReadOnlyOnScreen(goesElsewhereFirst: false)
    }

    func test_theInboxStaysUnreadWhileTheUserGoesElsewhere() async throws {
        // WHY: one click selects step by step. The desk had the inbox selected when the user went to another
        // Bot or to another conversation of Titio, and that counted as reading it.
        try await checkTheInboxIsReadOnlyOnScreen(goesElsewhereFirst: true)
    }

    private func checkTheInboxIsReadOnlyOnScreen(goesElsewhereFirst: Bool) async throws {
        let (context, router, vm) = try makeFixture()
        defer { withExtendedLifetime(vm) {} } // router.botsViewModel is weak
        let other = try context.botStore.create(name: "Dev", title: "Builds", description: "", provider: .distill)
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let notices = TitioNoticeRepository(db: context.db)
        func unread(after what: () throws -> Void) async throws -> Int {
            try what()
            try await Task.sleep(nanoseconds: 900_000_000) // longer than an inbox must be on screen to count
            await context.titioNoticeCenter.idle()
            return try notices.inboxState().unreadCount
        }
        func fail(_ run: String) {
            context.titioNoticeCenter.ingest(TitioNoticeFact(
                key: "run.\(run).failed", kind: .runFailed,
                source: TitioNoticeSource(threadId: AgentThreadID().value.uuidString), facts: TitioNoticeFacts(title: "Build")
            ))
        }
        let reported = try await unread { fail("R1") }
        XCTAssertEqual(reported, 1)

        // The next launch: the window's sidebar builds the desk, the shell shows a workspace.
        let controller = MainWindowController(context: context, router: router)
        router.windowController = controller
        defer { controller.window.orderOut(nil) }
        XCTAssertEqual(router.botsViewModel?.selectedConversation?.id, target.conversationID,
                       "precondition: the desk opens on the inbox")
        let atLaunch = try await unread { _ = router.resolveTitioInbox(language: .en) }
        XCTAssertEqual(atLaunch, 1, "nobody has seen it yet")

        if goesElsewhereFirst {
            let besideIt = try await unread { XCTAssertTrue(try router.openBotsDesk(botID: other.id)) }
            XCTAssertEqual(besideIt, 1, "the user went to another Bot")
            let chat = BotConversation(botID: target.botID, title: "Chat")
            try context.botStore.upsertConversation(chat)
            let passedOver = try await unread { XCTAssertTrue(try router.openBotsDesk(botID: target.botID, conversationID: chat.id)) }
            XCTAssertEqual(passedOver, 1, "the desk selects the inbox on the way to another conversation of Titio")
        }
        let opened = try await unread { XCTAssertTrue(try router.openBotsDesk(botID: target.botID, conversationID: target.conversationID)) }
        XCTAssertEqual(opened, 0)

        // The desk stays on the inbox behind a workspace or Studio: coming back reads what came meanwhile.
        controller.presentWorkspaceContent()
        let behind = try await unread { fail("R2") }
        XCTAssertEqual(behind, 1)
        let again = try await unread { XCTAssertTrue(try router.openBotsDesk(botID: target.botID)) }
        XCTAssertEqual(again, 0)
        router.botsViewModel?.screen = .studio
        let inStudio = try await unread { fail("R3") }
        XCTAssertEqual(inStudio, 1)
        let back = try await unread { XCTAssertTrue(try router.openBotsDesk(botID: target.botID)) }
        XCTAssertEqual(back, 0)
    }

    /// Posts a free-text question notice into the real inbox and taps
    /// "Reply here", so the hub holds a live arm.
    private func armReplyHere(_ context: AppContext, target: TitioInboxTarget) async throws -> String {
        let thread = AgentThreadID()
        let facts = TitioNoticeFacts(title: "Deploy", workspaceName: "api", prompt: "Which environment?")
        let key = TitioNoticeIDs.threadAttention(threadId: thread.value.uuidString, requestId: "Q1")
        context.titioNoticeCenter.ingest(TitioNoticeFact(
            key: key, kind: .userInput,
            source: TitioNoticeSource(threadId: thread.value.uuidString, requestId: "Q1"),
            facts: facts, actions: TitioNoticeAction.defaultActions(kind: .userInput, facts: facts)
        ))
        await context.titioNoticeCenter.idle()
        let messageID = TitioNoticeIDs.messageID(forKey: key).uuidString
        let outcome = await context.titioNoticeCenter.act(messageID: messageID, optionIndex: 0)
        XCTAssertEqual(outcome, .accepted)
        await context.titioNoticeCenter.settleActs()
        await context.titioNoticeCenter.idle()
        XCTAssertEqual(try TitioNoticeRepository(db: context.db).get(key: key)?.state, .awaitingReply)
        return key
    }

    func test_inboxDeskHooksSendCapturedQuestionReplyWithoutStartingARun() async throws {
        // WHY: on the Mac the desk composer and the card bypass
        // enqueueHostMessage; without these hooks an armed answer or a card tap
        // would start a Titio LLM run instead of reaching the request.
        let (context, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let key = try await armReplyHere(context, target: target)
        try openInbox(vm, router: router, target: target)
        let desk = try XCTUnwrap(vm.deskAgentVM)
        XCTAssertNotNil(desk.embedding?.noticeChoiceHandler, "only the inbox desk acts on notice cards")
        XCTAssertNotNil(desk.embedding?.hostReplyHandler)

        let initialFocus = desk.focusTick
        desk.embedding?.noticeChoiceHandler?(TitioNoticeIDs.messageID(forKey: key).uuidString, 0)
        XCTAssertEqual(desk.activeReplyTarget?.noticeMessageID, TitioNoticeIDs.messageID(forKey: key).uuidString)
        XCTAssertEqual(desk.focusTick, initialFocus + 1)
        desk.prompt = "use staging"
        let capturedReply = desk.activeReplyTarget
        let otherKey = try await armReplyHere(context, target: target)
        let capturedFocus = desk.focusTick
        desk.embedding?.noticeChoiceHandler?(TitioNoticeIDs.messageID(forKey: otherKey).uuidString, 0)
        XCTAssertEqual(desk.activeReplyTarget, capturedReply, "another card cannot rebind the existing answer")
        XCTAssertEqual(desk.prompt, "use staging")
        XCTAssertEqual(desk.focusTick, capturedFocus, "a refused capture does not steal focus")
        XCTAssertTrue(desk.statusMessage.contains("current reply"))
        await desk.send()
        XCTAssertEqual(desk.prompt, "", "the host took the text: the composer clears")
        await context.titioNoticeCenter.settleActs()
        await context.titioNoticeCenter.idle()
        XCTAssertNil(try context.runRepo.latestActive(for: target.threadID), "no Titio run started")
        let row = try XCTUnwrap(TitioNoticeRepository(db: context.db).get(key: key))
        XCTAssertEqual(row.state, .resolved, "the original captured notice was answered (or honestly failed)")
        XCTAssertEqual(try TitioNoticeRepository(db: context.db).get(key: otherKey)?.state, .awaitingReply,
                       "the other question receives no answer")
        let texts = try context.messageRepo.list(threadId: target.threadID).map(\.content)
        XCTAssertTrue(texts.contains { AgentReplyQuote.parse($0)?.body == "use staging" }, "the user's words and captured question stay in the inbox transcript")
    }

    func test_otherConversationsGetNoNoticeHooks() throws {
        // WHY: only the host's own inbox may route taps to the ledger; any
        // other Titio chat keeps today's text cards and composer.
        let (context, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let bot = try XCTUnwrap(context.botStore.get(id: target.botID))
        var chat = BotConversation(botID: bot.id, title: "Chat")
        try context.botStore.upsertConversation(chat)
        chat = try vm.ensureLinkedThread(
            bot: bot, conversation: chat, routing: vm.frozenDeskRouting(for: chat), router: router, markStarted: false
        ).conversation
        vm.reload()
        vm.openDesk(bot)
        vm.selectDeskThread(chat.id)
        let desk = try XCTUnwrap(vm.deskAgentVM)
        XCTAssertNil(desk.embedding?.noticeChoiceHandler)
        XCTAssertNil(desk.embedding?.hostReplyHandler)
        XCTAssertNil(desk.embedding?.noticeClearHandler, "no clear button outside the Notifications inbox")
        XCTAssertNil(vm.titioNoticeTurnDirective(conversationID: chat.id, threadID: target.threadID, userText: "oi"),
                     "the notice directive is for the inbox only")
    }

    private func waitUntil(_ condition: @MainActor () throws -> Bool) async rethrows {
        let deadline = Date().addingTimeInterval(5)
        while try !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func test_theInboxDeskClearButtonRemovesTheNoticeAtOnceAndForGood() async throws {
        // WHY (voice contract §3): the trailing clear button must take the
        // row away on the same turn, then really delete it on the host and
        // settle its notice, so it never comes back on a reload.
        let (context, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let key = TitioNoticeIDs.runOutcome(runId: "R1", outcome: .failed)
        context.titioNoticeCenter.ingest(TitioNoticeFact(
            key: key, kind: .runFailed,
            source: TitioNoticeSource(threadId: AgentThreadID().value.uuidString, runId: "R1", activityItemId: "run:r1"),
            facts: TitioNoticeFacts(title: "Build", workspaceName: "api"), actions: [.openThread, .ack]
        ))
        await context.titioNoticeCenter.idle()
        try openInbox(vm, router: router, target: target)
        let desk = try XCTUnwrap(vm.deskAgentVM)
        XCTAssertNotNil(desk.embedding?.noticeClearHandler, "the inbox desk shows the clear button")
        let id = AgentMessageID(TitioNoticeIDs.messageID(forKey: key))
        await waitUntil { desk.messages.contains { $0.id == id } }
        XCTAssertTrue(desk.messages.contains { $0.id == id })

        desk.clearHostMessage(id)
        XCTAssertFalse(desk.messages.contains { $0.id == id }, "removed on the interaction turn")
        await waitUntil { (try? context.messageRepo.get(id: id)) ?? nil == nil }
        await context.titioNoticeCenter.settleActs()
        await context.titioNoticeCenter.idle()
        XCTAssertNil(try context.messageRepo.get(id: id), "deleted on the host")
        XCTAssertEqual(try TitioNoticeRepository(db: context.db).get(key: key)?.resolution, .cleared)
        XCTAssertFalse(desk.messages.contains { $0.id == id }, "agent.messages.removed never brings it back")
    }

    func test_aClearTheHostRefusesPutsTheRowBackWithAReason() async throws {
        // WHY: optimistic removal must roll back honestly: the user's own
        // message is not a notice and stays.
        let (_, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        try openInbox(vm, router: router, target: target)
        let desk = try XCTUnwrap(vm.deskAgentVM)
        let user = AgentMessage(threadId: target.threadID, role: .user, content: "oi Titio")
        try router.context?.messageRepo.append(user)
        desk.applyHostWrittenMessage(user)
        XCTAssertTrue(desk.messages.contains { $0.id == user.id })
        desk.clearHostMessage(user.id)
        XCTAssertFalse(desk.messages.contains { $0.id == user.id })
        await waitUntil { desk.messages.contains { $0.id == user.id } }
        XCTAssertTrue(desk.messages.contains { $0.id == user.id }, "rolled back")
        XCTAssertEqual(desk.statusMessage, "Could not clear the notification.")
        XCTAssertNotNil(try router.context?.messageRepo.get(id: user.id))
    }

    func test_rosterSubtitlesArePlainSingleLines() throws {
        // WHY: the owner saw raw `**` in Titio's roster subtitle. Every Mac
        // preview of a Bot message is one plain line (contract vector M10).
        let (context, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let bot = try XCTUnwrap(context.botStore.get(id: target.botID))
        vm.reload()
        vm.appendHostAssistantMessage(
            botID: target.botID, conversationID: target.conversationID,
            message: AgentMessage(threadId: target.threadID, role: .assistant,
                                  content: "Ó, a tarefa **X** — [PR](https://a.b) `code`\n2nd"),
            conversation: nil
        )
        XCTAssertEqual(vm.rosterPreview(for: bot), "Ó, a tarefa X — PR code")
        XCTAssertEqual(
            ActiveBotScreenItem(bot: bot, preview: "**[Draft PR #3109](https://github.com/o/r/pull/3109)** ok\nmore",
                                providerName: "Distill").preview,
            "Draft PR #3109 ok"
        )
    }

    func test_titioLanguageTravelsThroughSettingsRPCAndRejectsGarbage() throws {
        // WHY (voice contract §1): iOS reads and writes Titio's language with
        // `settings.get/set {titio_language}`. It lives in AppSettings (so it
        // survives a restart), and anything but `auto` or a BCP-47 tag is
        // refused before it can reach a prompt.
        let (context, router, _) = try makeFixture()
        XCTAssertEqual(try router.settingsGet(keys: ["titio_language"])["titio_language"], "auto")
        try router.settingsSet(key: "titio_language", value: "pt-br")
        XCTAssertEqual(SettingsStore(db: context.db).load().titioLanguage, "pt-BR")
        XCTAssertEqual(try router.settingsGet(keys: ["titio_language"])["titio_language"], "pt-BR")
        XCTAssertThrowsError(try router.settingsSet(key: "titio_language", value: "klingon please"))
        XCTAssertThrowsError(try router.settingsSet(key: "titio_language", value: ""))
        XCTAssertEqual(SettingsStore(db: context.db).load().titioLanguage, "pt-BR", "a rejected value changes nothing")
        XCTAssertNil(try context.settingsRepo.get("titio_language"), "never a stray raw settings row")
    }

    func test_pairedSendIntoTheInboxIsTakenByAnArmAndStartsNoRun() async throws {
        // WHY: iOS `bot.send` goes through enqueueHostMessage; an armed reply
        // must answer the request there too instead of running Titio.
        let (context, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let key = try await armReplyHere(context, target: target)
        let receipt = try vm.enqueueHostMessage(botID: target.botID, text: "use staging", conversationID: target.conversationID,
                                                origin: .pairedClient(tapsNoticeCards: false))
        XCTAssertEqual(receipt.objectValue?["host_consumed"]?.boolValue, true)
        XCTAssertNil(receipt.objectValue?["run_id"], "no run id: nothing was started")
        await context.titioNoticeCenter.settleActs()
        await context.titioNoticeCenter.idle()
        XCTAssertNil(try context.runRepo.latestActive(for: target.threadID))
        XCTAssertEqual(try TitioNoticeRepository(db: context.db).get(key: key)?.state, .resolved)
    }

    func test_aClientThatTapsCardsNeverHasItsTextTakenAsAnOption() async throws {
        // WHY: current iOS taps cards through bot.notice.act. If its plain text
        // were still matched against option labels, the user typing a word
        // that equals a label (or an LLM's plain list echoed back) would act on
        // a notice. Only builds without the capability keep that fallback.
        let (context, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let thread = AgentThreadID()
        let facts = TitioNoticeFacts(title: "Deploy", workspaceName: "api", prompt: "Which environment?",
                                     options: ["staging", "production"])
        let key = TitioNoticeIDs.threadAttention(threadId: thread.value.uuidString, requestId: "Q2")
        context.titioNoticeCenter.ingest(TitioNoticeFact(
            key: key, kind: .userInput,
            source: TitioNoticeSource(threadId: thread.value.uuidString, requestId: "Q2"),
            facts: facts, actions: TitioNoticeAction.defaultActions(kind: .userInput, facts: facts)
        ))
        await context.titioNoticeCenter.idle()
        XCTAssertEqual(try TitioNoticeRepository(db: context.db).get(key: key)?.state, .posted)

        let receipt = try vm.enqueueHostMessage(botID: target.botID, text: "staging", conversationID: target.conversationID,
                                                origin: .pairedClient(tapsNoticeCards: true))
        XCTAssertNil(receipt.objectValue?["host_consumed"], "a card-tapping client's text is ordinary chat")
        await context.titioNoticeCenter.settleActs()
        XCTAssertEqual(try TitioNoticeRepository(db: context.db).get(key: key)?.state, .posted, "the notice stays open")
    }

    func test_agentHostToolsCannotAnswerANoticeOrWriteIntoTheInbox() async throws {
        // WHY (§0.2): `rc_bot_send` / `rc_bot_delegate` reach enqueueHostMessage
        // with any conversation id. An LLM (or a prompt injection) sending an
        // option's text, or any text while "Reply here" is armed, approved or
        // answered a request for the user.
        let (context, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let key = try await armReplyHere(context, target: target)
        XCTAssertThrowsError(try vm.enqueueHostMessage(botID: target.botID, text: "use staging",
                                                       conversationID: target.conversationID))
        await context.titioNoticeCenter.settleActs()
        await context.titioNoticeCenter.idle()
        XCTAssertEqual(try TitioNoticeRepository(db: context.db).get(key: key)?.state, .awaitingReply,
                       "the arm is still the user's")
        XCTAssertFalse(try context.messageRepo.list(threadId: target.threadID).map(\.content).contains("use staging"),
                       "nothing was written into the inbox as the user")
    }

    func test_aDeskRestoredOntoTheInboxAtLaunchMountsWithItsNoticeHooks() throws {
        // WHY: the inbox id was in memory only and set when the hub resolved
        // the inbox, after the restored desk had mounted. That desk drew the
        // notice as a plain card and sent "Approve" to Titio's LLM as text.
        let (context, router, firstVM) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        withExtendedLifetime(firstVM) {}
        let relaunched = BotsViewModel(context: context, router: router)
        router.botsViewModel = relaunched
        XCTAssertEqual(relaunched.titioInboxConversationID, target.conversationID, "seeded from the ledger")
        try openInbox(relaunched, router: router, target: target)
        let desk = try XCTUnwrap(relaunched.deskAgentVM)
        XCTAssertNotNil(desk.embedding?.noticeChoiceHandler, "the restored inbox desk acts on notice cards")
        XCTAssertNotNil(desk.embedding?.hostReplyHandler)
    }

    func test_theInboxRouteIsLockedAgainstAPairedProviderChange() throws {
        // WHY: a new provider would replace the inbox thread that holds every
        // notice (§16); the host answers the route it keeps.
        let (context, router, vm) = try makeFixture()
        defer { withExtendedLifetime(vm) {} }
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let conversation = try XCTUnwrap(context.botStore.conversation(id: target.conversationID))
        let frozen = vm.frozenDeskRouting(for: conversation)
        var other = frozen
        other.provider = .claude
        other.providerInstanceID = "claude"
        let adopted = try vm.adoptRemoteDeskRouting(other, botID: target.botID, conversationID: target.conversationID)
        XCTAssertEqual(adopted.provider, frozen.provider)
        XCTAssertEqual(try router.resolveTitioInbox(language: .en)?.threadID, target.threadID, "same thread afterwards")
    }

    func test_freeTextInTheInboxCarriesTheNoticeDirective() async throws {
        // WHY: the provider session never saw the rows the host wrote; the
        // directive lists them and forbids Titio from approving on its own.
        let (context, router, vm) = try makeFixture()
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        context.titioNoticeCenter.ingest(TitioNoticeFact(
            key: "run.R1.failed", kind: .runFailed,
            facts: TitioNoticeFacts(title: "Build", workspaceName: "api"), actions: [.openThread, .ack]
        ))
        await context.titioNoticeCenter.idle()
        let directive = try XCTUnwrap(vm.titioNoticeTurnDirective(
            conversationID: target.conversationID, threadID: target.threadID, userText: "what failed?"
        ))
        XCTAssertTrue(directive.contains("run.R1.failed"))
        XCTAssertTrue(directive.hasSuffix(TitioNoticeDirective.closingRule))
        XCTAssertEqual(
            BotsViewModel.combinedTurnDirective("peer", nil, " ", directive),
            "peer\n\n" + directive,
            "the peer directive keeps its place before the inbox directive"
        )
    }

    func test_petCountsSkipTheInboxConversation() {
        // WHY: no BotAttentionItem is created for notices and the pet must not
        // count the inbox's unread state on top of its own speech bubble.
        let bot = BotDefinition(handle: "titio", name: "Titio", title: "", description: "")
        let inbox = BotConversation(botID: bot.id, title: "Notifications", unread: true, attentionState: .needsAttention)
        let other = BotConversation(botID: bot.id, title: "Chat", unread: true, attentionState: .unreadActivity)
        let items = PetAttentionStore.projectDest(PetDestAttentionSnapshot(
            bots: [bot], conversations: [inbox, other], attention: [],
            excludedConversationIDs: [inbox.id]
        ))
        XCTAssertEqual(items.map(\.id), ["bot.conversation:\(other.id.value.uuidString)"])
    }

    func test_deskThreadPinRenameDeleteAndInboxStaysPinnedFirst() async throws {
        // WHY: users manage desk threads from the rail's context menu; the
        // Notifications inbox must stay pinned and undeletable whatever they do.
        let (context, router, vm) = try makeFixture()
        defer { withExtendedLifetime(vm) {} }
        let target = try XCTUnwrap(router.resolveTitioInbox(language: .en))
        let store = context.botStore
        let older = BotConversation(botID: target.botID, title: "Older", updatedAt: Date(timeIntervalSince1970: 1))
        let newer = BotConversation(botID: target.botID, title: "Newer", updatedAt: Date(timeIntervalSince1970: 2))
        try store.upsertConversation(older)
        try store.upsertConversation(newer)
        vm.reload()
        _ = try router.openBotsDesk(botID: target.botID)
        await vm.waitForNavigationFreshnessForTesting()

        let inbox = try XCTUnwrap(vm.filteredDeskConversations.first { $0.id == target.conversationID })
        XCTAssertFalse(inbox.pinned, "stored flag is not what keeps it pinned")
        XCTAssertTrue(vm.isDeskConversationPinned(inbox))
        XCTAssertEqual(vm.filteredDeskConversations.first?.id, target.conversationID, "inbox leads")

        vm.setDeskThreadPinned(older.id, true)
        XCTAssertEqual(try store.conversation(id: older.id)?.pinned, true)
        XCTAssertEqual(try store.conversation(id: older.id)?.updatedAt, older.updatedAt, "pin does not reorder by recency")
        XCTAssertEqual(vm.filteredDeskConversations.map(\.id), [target.conversationID, older.id, newer.id], "pinned before newer")
        vm.setDeskThreadPinned(older.id, false)
        XCTAssertEqual(try store.conversation(id: older.id)?.pinned, false)

        vm.setDeskThreadPinned(target.conversationID, false)
        vm.renameDeskThread(target.conversationID, to: "Hacked")
        await vm.deleteDeskThread(target.conversationID)
        XCTAssertEqual(try store.conversation(id: target.conversationID)?.title, "Notifications")

        vm.renameDeskThread(newer.id, to: "  Renamed  ")
        XCTAssertEqual(try store.conversation(id: newer.id)?.title, "Renamed")
        await vm.deleteDeskThread(newer.id)
        XCTAssertNil(try store.conversation(id: newer.id))
        XCTAssertFalse(vm.filteredDeskConversations.contains { $0.id == newer.id })
    }
}
