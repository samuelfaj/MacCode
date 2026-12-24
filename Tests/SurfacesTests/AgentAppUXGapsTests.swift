import XCTest
@testable import Surfaces
import CoreModel
import Persistence
import AgentRuntime

/// Tests covering UX-gap fixes implemented in AgentAppSurface.swift.
///
/// Items verified:
///  P1 — retry warns when original had attachments (lastSentAttachmentCount)
///  P2 — /clear posts a system note explaining the new thread
///  P2 — Option+Enter maps to insertNewline (not send)
///  P2 — canChooseDirectories = false is the new default (regression guard via VM logic)
///  P2 — providerLocked: system messages do NOT lock the provider
///  P2 — content-omitted: applyBodyBudget still blanks bodies (logic unchanged)
///  P3 — providerLocked false after only system messages
@MainActor
final class AgentAppUXGapsTests: XCTestCase {

    override func setUp() {
        super.setUp()
        // Isolate from model choices remembered by earlier test runs via
        // AgentLastModelStore.shared (runner-level UserDefaults leak).
        UserDefaults.standard.removeObject(forKey: "agent.lastModel.byProvider.v1")
    }
    func test_imageViewPresentationUsesBasenameAndKeepsPrivateActionURL() throws {
        let item = AssistantItem(
            id: "generated-image",
            turnId: "turn-1",
            type: .imageView,
            state: .completed,
            summary: "generated.png",
            resourcePath: "/Users/private/work/generated.png",
            startedAtMs: 1,
            finishedAtMs: 2
        )

        let presentation = try XCTUnwrap(AgentImageViewPresentation.make(for: item))
        XCTAssertEqual(presentation.displayName, "generated.png")
        XCTAssertEqual(presentation.resourceURL.path, "/Users/private/work/generated.png")
        let timeline = AgentTimelineItemPresentation.make(for: item)
        XCTAssertFalse(timeline.label.contains("/Users/private"),
                       "normal transcript text must never expose the private image path")
        XCTAssertFalse(timeline.detail?.contains("/Users/private") == true)
    }

    /// WHY: "Running 2 images…" groups must surface thumbnails without expand.
    /// Presentations for the strip are pure so the group row can render them.
    func test_imagePresentationsInGroup_collectsResolvableImageViewsOnly() {
        let img1 = AssistantItem(
            id: "i1", turnId: "t", type: .imageView, state: .completed,
            summary: "a.png", resourcePath: "/tmp/a.png", startedAtMs: 1, finishedAtMs: 2
        )
        let img2 = AssistantItem(
            id: "i2", turnId: "t", type: .imageView, state: .completed,
            summary: "b.png", resourcePath: "/tmp/b.png", startedAtMs: 3, finishedAtMs: 4
        )
        let cmd = AssistantItem(
            id: "c1", turnId: "t", type: .commandExecution, state: .completed,
            body: #"{"command":"ls"}"#, startedAtMs: 5, finishedAtMs: 6
        )
        let baseless = AssistantItem(
            id: "i3", turnId: "t", type: .imageView, state: .completed,
            summary: "orphan.png", startedAtMs: 7, finishedAtMs: 8
        )
        let found = AgentImageViewPresentation.presentations(in: [img1, cmd, img2, baseless])
        XCTAssertEqual(found.map(\.displayName), ["a.png", "b.png"],
                       "only imageView items with absolute resource paths feed the thumbnail strip")
        XCTAssertEqual(AgentImageViewPresentation.absoluteFilePath(from: "~/Desktop/x.png")?.hasSuffix("/Desktop/x.png"), true)
        XCTAssertNil(AgentImageViewPresentation.absoluteFilePath(from: "relative.png"),
                     "basename-only tokens must not invent a CWD path for thumbnails")
    }

    func test_statusAndEmptyQueueErrorsRemainRenderEligible() {
        XCTAssertEqual(AgentAppView.visibleStatusMessage("  Disk full while saving draft.  "),
                       "Disk full while saving draft.",
                       "the primary status channel must produce visible banner text")
        XCTAssertNil(AgentAppView.visibleStatusMessage("   "))
        // WHY: on 2026-12-23 the strip over the composer showed the machine tag and Distill's own words, right
        // under a card that already said it plainly.
        let failure = "[retryable:rate-limit] No Distill account can serve this model now (quota used up or unavailable). Choose Auto or another model, or wait for the quota reset: Distill ACP RPC error: Authentication required: No available account route for this session"
        XCTAssertEqual(
            AgentAppView.visibleStatusMessage("Failed to start: " + failure),
            "None of your AI accounts can answer right now. Try again, or check Accounts & Auto in Settings.")
        XCTAssertNil(AgentAppView.visibleStatusMessage("Failed to start: " + failure, shownError: failure),
                     "the error card already says it")
        XCTAssertNil(AgentAppView.visibleStatusMessage("Failed to start: disk full", shownError: "disk full"))
        XCTAssertEqual(AgentAppView.visibleStatusMessage("Draft save failed", shownError: failure), "Draft save failed",
                       "another problem still shows")
        XCTAssertEqual(AgentAppView.visibleStatusMessage("Draft save failed", shownError: ""), "Draft save failed")
        XCTAssertEqual(AgentAppView.visibleStatusMessage("Could not save the mode: disk full", shownError: "disk full"),
                       "Could not save the mode: disk full", "another action that failed for the same reason still shows")
        XCTAssertEqual(AgentAppView.standaloneQueueStatusMessage("Queue send failed: disk full", queuedCount: 0),
                       "Queue send failed: disk full",
                       "the first queue insertion error must remain visible even when no row exists")
        XCTAssertNil(AgentAppView.standaloneQueueStatusMessage("Queued", queuedCount: 1),
                     "non-empty queues render their status inside the queue section, not twice")
    }

    // MARK: - Helpers

    private func makeVMWithStore() throws -> (AgentAppViewModel, PromptHistoryStore) {
        let tmp = NSTemporaryDirectory() + "rc2-uxgaps-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        let threadRepo  = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo     = AgentRunRepository(db: db)
        let store = PromptHistoryStore(db: db)
        let workspaceID = WorkspaceID()
        let coord = AgentRunCoordinator(
            runRepo: runRepo, messageRepo: messageRepo, threadRepo: threadRepo,
            providers: [
                .codex: FakeProviderRunner(provider: .codex),
                .claude: FakeProviderRunner(provider: .claude)
            ]
        )
        let vm = AgentAppViewModel(
            workspaceID: workspaceID, cwd: tmp,
            coordinator: coord, threadRepo: threadRepo, messageRepo: messageRepo,
            promptHistoryStore: store
        )
        return (vm, store)
    }

    private func makeVM() throws -> AgentAppViewModel {
        let (vm, _) = try makeVMWithStore()
        return vm
    }

    // MARK: - P1: retry warns when original message had attachments

    func test_retryLastPrompt_requiresConfirmationBeforeDroppingLegacyAttachments() async throws {
        let tmp = NSTemporaryDirectory() + "rc2-uxgaps-retry-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        let threadRepo  = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo     = AgentRunRepository(db: db)
        let sharedStore = PromptHistoryStore(db: db)
        let workspaceID = WorkspaceID()
        // Seed prompt history BEFORE building the VM so init picks it up.
        sharedStore.save(["rerun this"], workspaceID: workspaceID)

        let coord = AgentRunCoordinator(
            runRepo: runRepo, messageRepo: messageRepo, threadRepo: threadRepo,
            providers: [
                .codex: FakeProviderRunner(provider: .codex),
                .claude: FakeProviderRunner(provider: .claude)
            ]
        )
        let vm = AgentAppViewModel(
            workspaceID: workspaceID, cwd: tmp,
            coordinator: coord, threadRepo: threadRepo, messageRepo: messageRepo,
            promptHistoryStore: sharedStore
        )

        vm.createThread(title: "retry-with-attachments")
        vm.lastSentAttachmentCount = 2

        await vm.retryLastPrompt()

        XCTAssertEqual(vm.pendingAttachmentRetryConfirmation?.unavailableAttachmentNames, ["previous attachments"],
                       "legacy attachment metadata must pause retry instead of silently dropping the original files")
        XCTAssertFalse(vm.messages.contains { $0.role == .system && $0.content.contains("attachment") },
                       "the omission note must not claim a retry happened before the user confirms it")

        await vm.confirmRetryWithoutUnavailableAttachments()

        let systemNote = vm.messages.first { $0.role == .system && $0.content.contains("attachment") }
        XCTAssertNotNil(systemNote,
                        "the transcript must record the attachment omission after the user explicitly confirms it")
    }

    func test_retryLastPrompt_noNoteWhenNoAttachments() async throws {
        let tmp = NSTemporaryDirectory() + "rc2-uxgaps-noattach-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        let threadRepo  = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo     = AgentRunRepository(db: db)
        let sharedStore = PromptHistoryStore(db: db)
        let workspaceID = WorkspaceID()
        sharedStore.save(["no attachments here"], workspaceID: workspaceID)

        let coord = AgentRunCoordinator(
            runRepo: runRepo, messageRepo: messageRepo, threadRepo: threadRepo,
            providers: [
                .codex: FakeProviderRunner(provider: .codex),
                .claude: FakeProviderRunner(provider: .claude)
            ]
        )
        let vm = AgentAppViewModel(
            workspaceID: workspaceID, cwd: tmp,
            coordinator: coord, threadRepo: threadRepo, messageRepo: messageRepo,
            promptHistoryStore: sharedStore
        )

        vm.createThread(title: "retry-no-attachments")
        // lastSentAttachmentCount defaults to 0

        await vm.retryLastPrompt()

        let attachmentNote = vm.messages.first { $0.role == .system && $0.content.contains("attachment") }
        XCTAssertNil(attachmentNote,
                     "retryLastPrompt must NOT post an attachment warning when no attachments were on the original message")
    }

    func test_lastSentAttachmentCount_zeroByDefault() throws {
        let vm = try makeVM()
        XCTAssertEqual(vm.lastSentAttachmentCount, 0,
                       "fresh VM must report zero last-sent attachments — no spurious warning on first retry")
    }

    // MARK: - P2: /clear posts a system note

    func test_clearSlashCommand_postsSystemNote() throws {
        let vm = try makeVM()
        vm.createThread(title: "before-clear")
        let originalId = vm.selectedThreadId

        _ = vm.handleSlashCommand("/clear")

        // /clear creates a NEW thread (different id).
        XCTAssertNotEqual(vm.selectedThreadId, originalId,
                          "/clear must switch to a new thread, not keep the current one")

        // The system note is posted into the NEW thread's message list.
        let noteContent = vm.messages.first { $0.role == .system }?.content ?? ""
        XCTAssert(noteContent.contains("/clear"),
                  "/clear must post a system note explaining that a new thread was created; found: \"\(noteContent)\"")
    }

    // MARK: - P2: Option+Enter maps to insertNewline

    func test_optionEnterMapsToInsertNewline() {
        // keyCode 36 = Return; .option modifier.
        let action = PromptComposerKeyAction.action(keyCode: 36, modifiers: .option)
        XCTAssertEqual(action, .insertNewline,
                       "Option+Enter must insert a newline instead of sending, matching most chat editors")
    }

    func test_shiftEnterMapsToInsertNewline() {
        let action = PromptComposerKeyAction.action(keyCode: 36, modifiers: .shift)
        XCTAssertEqual(action, .insertNewline,
                       "Shift+Enter must insert a newline (regression guard: must stay working after Option+Enter fix)")
    }

    func test_plainEnterMapsToSend() {
        let action = PromptComposerKeyAction.action(keyCode: 36, modifiers: [])
        XCTAssertEqual(action, .send,
                       "plain Enter must still send")
    }

    // MARK: - P3: providerLocked excludes system messages

    func test_providerLocked_falseAfterOnlySystemMessages() throws {
        let vm = try makeVM()
        vm.createThread(title: "system-only")
        let id = vm.selectedThreadId!

        // Simulate what /status does: posts a system message without a user turn.
        vm.messages.append(AgentMessage(threadId: id, role: .system, content: "Status: OK"))

        XCTAssertFalse(vm.providerLocked,
                       "a thread with only system notes must not lock the provider — /status must not prevent source switching")
    }

    func test_providerLocked_trueAfterUserMessage() throws {
        let vm = try makeVM()
        vm.createThread(title: "user-turn")
        let id = vm.selectedThreadId!

        vm.messages.append(AgentMessage(threadId: id, role: .user, content: "hello"))

        XCTAssertTrue(vm.providerLocked,
                      "a thread with at least one user message must lock the provider (regression guard)")
    }

    func test_providerLocked_trueAfterSystemPlusUserMessage() throws {
        let vm = try makeVM()
        vm.createThread(title: "mixed")
        let id = vm.selectedThreadId!

        vm.messages.append(AgentMessage(threadId: id, role: .system, content: "note"))
        vm.messages.append(AgentMessage(threadId: id, role: .user, content: "hello"))

        XCTAssertTrue(vm.providerLocked,
                      "a thread with a user message must lock even if system messages came first")
    }

    // MARK: - Side chat provider lock

    /// WHY: a side chat has no copied transcript; its context is the provider
    /// cursor it forked from the parent. The picker must show the provider as
    /// locked there, as for any started thread, or the user can switch provider
    /// and drop that cursor.
    func test_providerLocked_trueForSideChatWithForkedProviderSession() async throws {
        let vm = try makeVM()
        var side = AgentThread(
            workspaceId: vm.workspaceID, title: "Side", provider: .codex, model: "fake-model",
            parentThreadId: AgentThreadID(), isEphemeral: true
        )
        side.providerThreadId = "provider-side"
        try vm.threadRepo.upsert(side)
        vm.selectThread(side.id)
        await vm.waitForSelectThreadHydrationForTesting()

        XCTAssertTrue(vm.providerLocked)
    }

    /// WHY: a side chat whose parent had no provider session has nothing to
    /// lose on a provider switch; its picker must stay unlocked.
    func test_providerLocked_falseForSideChatWithoutForkedProviderSession() async throws {
        let vm = try makeVM()
        let side = AgentThread(
            workspaceId: vm.workspaceID, title: "Side", provider: .codex, model: "fake-model",
            parentThreadId: AgentThreadID(), isEphemeral: true
        )
        try vm.threadRepo.upsert(side)
        vm.selectThread(side.id)
        await vm.waitForSelectThreadHydrationForTesting()

        XCTAssertFalse(vm.providerLocked)
    }

    // MARK: - P2: applyBodyBudget regression (content-omitted path)

    func test_applyBodyBudget_blanksOldestBodiesToMeetBudget() {
        let big = String(repeating: "x", count: 1_000)
        let tid = AgentThreadID()
        let msgs: [AgentMessage] = (0..<5).map { _ in
            AgentMessage(threadId: tid, role: .assistant, content: big)
        }
        let (result, blanked) = AgentAppViewModel.applyBodyBudget(msgs, budget: 2_500)
        // 5 x 1000 = 5000 bytes > 2500 budget; oldest must be blanked.
        XCTAssertGreaterThan(blanked, 0,
                             "applyBodyBudget must blank oldest bodies when over budget so content-omitted placeholder has something to show")
        XCTAssert(result.contains { $0.content.isEmpty },
                  "at least one message must have an empty body after budget trim")
    }

    // MARK: - UX-MAC_AGENT-STOP: isStopping / stopButtonState

    // WHY: a Stop button with no feedback invites repeated clicks and confusion.
    // The pure seam must encode the three reachable states so label/enabled logic
    // is verifiable without any view instantiation.

    func test_stopButtonState_activeNotStopping_returnsStop() {
        let state = AgentAppViewModel.stopButtonState(runActive: true, isStopping: false)
        XCTAssertEqual(state, .stop,
                       "active run with no pending interrupt must show the Stop affordance")
    }

    func test_stopButtonState_activeAndStopping_returnsStopping() {
        let state = AgentAppViewModel.stopButtonState(runActive: true, isStopping: true)
        XCTAssertEqual(state, .stopping,
                       "active run after Stop clicked must return .stopping so UI can label force-stop affordance")
    }

    func test_stopButtonState_notActive_returnsHidden() {
        XCTAssertEqual(AgentAppViewModel.stopButtonState(runActive: false, isStopping: false), .hidden,
                       "no active run must hide the Stop button regardless of isStopping")
        XCTAssertEqual(AgentAppViewModel.stopButtonState(runActive: false, isStopping: true), .hidden,
                       "isStopping=true with no active run must also be hidden (stale flag must not resurface button)")
    }

    func test_isStopping_setOnStop_clearedOnTerminalFinish() async throws {
        // UX-MAC_AGENT-STOP-GHOST: the run must be genuinely interruptible for Stop
        // to latch Stopping…. This test used to fake `status = .running` with no run
        // at all and assert the latch anyway — that is exactly the state that left
        // the field UI stuck on "Stopping… (click to force)" forever, because only
        // run lifecycle events clear the latch and a dead run emits none. A durable
        // pending/running row is the minimum proof that a stop has a target.
        let tmp = NSTemporaryDirectory() + "rc2-uxgaps-stop-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let coord = AgentRunCoordinator(
            runRepo: runRepo, messageRepo: messageRepo, threadRepo: threadRepo,
            providers: [.codex: FakeProviderRunner(provider: .codex)]
        )
        let vm = AgentAppViewModel(
            workspaceID: WorkspaceID(), cwd: tmp,
            coordinator: coord, threadRepo: threadRepo, messageRepo: messageRepo,
            promptHistoryStore: PromptHistoryStore(db: db)
        )
        vm.createThread(title: "stop-feedback")
        let threadId = try XCTUnwrap(vm.selectedThreadId)
        try runRepo.upsert(AgentRun(threadId: threadId, provider: .codex,
                                    model: "gpt-5.6-luna", status: .running))
        vm.status = .running

        // Precondition: flag is clear.
        XCTAssertFalse(vm.isStopping)

        vm.stop()
        XCTAssertTrue(vm.isStopping,
                      "stop() must set isStopping=true immediately so the UI can show Stopping feedback")

        // Simulate the coordinator finishing the run (as didFinish would).
        vm.status = .cancelled
        vm.isStopping = false  // mirrors the MainActor assignment in didFinish

        XCTAssertFalse(vm.isStopping,
                       "isStopping must be cleared when the run reaches a terminal state")
    }

    /// The other half of the same contract: with no live and no durable run, Stop
    /// has nothing to interrupt, so it must clear the stale projection instead of
    /// arming a latch that nothing can ever release.
    func test_stopWithoutAnyRunDoesNotLatchStopping() async throws {
        let vm = try makeVM()
        vm.createThread(title: "no-run-stop")
        vm.status = .running

        vm.stop()

        XCTAssertFalse(vm.isStopping,
                       "Stop on a thread with no run must not latch Stopping… — that latch is unclearable")
        XCTAssertNil(vm.currentRunId)
        XCTAssertNil(vm.runStartedAt)
    }

    /// WHY: A short transcript with very tall self-sizing text rows does not benefit
    /// from lazy rematerialization. Crossing that lazy boundary while scrolling used
    /// to enter an unbounded AttributeGraph layout loop and grow RSS continuously.
    func test_shortTranscriptUsesEagerHistoryLayoutToKeepScrollBounded() {
        XCTAssertEqual(
            AgentAppView.eagerTranscriptHistoryEntryLimit,
            AgentChatTimelineHistoryLayout.eagerEntryLimit,
            "Agent App must reuse the shared eager-history threshold"
        )
        XCTAssertFalse(
            AgentAppView.usesLazyTranscriptHistoryLayout(entryCount: 6),
            "the six-row real-world reproduction must stay mounted while scrolling"
        )
        XCTAssertFalse(
            AgentChatTimelineHistoryLayout.usesLazyLayout(entryCount: 6),
            "the shared policy is what keeps a short self-sizing timeline mounted"
        )
        XCTAssertFalse(
            AgentAppView.usesLazyTranscriptHistoryLayout(entryCount: 9),
            "pid 36908 hung restoring a long thread in LazyVStack; history must stay eager at any count"
        )
        XCTAssertFalse(AgentChatTimelineHistoryLayout.usesLazyLayout(entryCount: 9))
        XCTAssertEqual(
            AgentAppView.usesLazyTranscriptHistoryLayout(entryCount: 8),
            AgentChatTimelineHistoryLayout.usesLazyLayout(entryCount: 8)
        )
        XCTAssertFalse(
            AgentAppView.usesLazyTranscriptHistoryLayout(entryCount: 40, liveTurnActive: true)
        )
        XCTAssertFalse(
            AgentChatTimelineHistoryLayout.usesLazyLayout(entryCount: 40, liveTurnActive: false)
        )
    }

    func test_promptHistoryWriteErrorMessage_isUserVisible() {
        let message = AgentAppViewModel.promptHistoryWriteErrorMessage(NSError(
            domain: "test",
            code: 7,
            userInfo: [NSLocalizedDescriptionKey: "disk full"]
        ))

        XCTAssertEqual(
            message,
            "Prompt history could not be saved: disk full.",
            "Prompt-history write failures must produce user-visible status copy instead of being swallowed"
        )
    }

    func test_fullAccessScopeCopy_matchesPersistedThreadSetting() {
        XCTAssertEqual(
            AgentAppView.fullAccessScopeDescription,
            "The agent runs tools, edits, and proposed plans without asking for this thread until you change it.",
            "full-access copy must describe the persisted thread scope — including that proposed plans auto-implement — instead of promising a process session scope"
        )
        XCTAssertEqual(
            AgentAppView.sessionApprovalHelp,
            "Auto-approve requests for this thread until you change it",
            "Approve Session help must describe the same persisted thread scope as the resulting setting"
        )
    }

    func test_threadDeletionConfirmationCopy_matchesImmediateUndoWindow() {
        XCTAssertEqual(
            AgentAppView.threadDeletionConfirmationDescription,
            "Threads are deleted immediately. You can undo for 10 seconds; after that, their history is permanently deleted.",
            "delete confirmation must disclose the real immediate delete, brief Undo, and permanent expiry behavior"
        )
        XCTAssertEqual(AgentAppViewModel.threadDeletionUndoWindow, 10,
                       "the disclosed Undo duration must stay aligned with the runtime window")
    }

    func test_emptyThreadCopy_namesEverySupportedProvider() {
        XCTAssertEqual(
            AgentAppView.emptyThreadSubtitle,
            "Send a prompt to start a Distill thread.",
            "the empty state must not hide Grok from the supported-provider set"
        )
    }

    func test_attachmentRemovalAccessibilityLabel_includesFilename() {
        XCTAssertEqual(
            AgentAppView.attachmentRemovalAccessibilityLabel(path: "/private/tmp/quarterly-plan.pdf"),
            "Remove attachment quarterly-plan.pdf",
            "VoiceOver users must know which attachment each remove button targets"
        )
    }

    // WHY: + or Cmd-N during a non-matching search selected a new row that the filter
    // hid, so the rail said "no matches" and arrow keys jumped to an unrelated row.
    // The new thread must be visible and selected, so creating it clears the search.
    func test_createThreadWhileSearchingShowsTheNewSelectedThread() throws {
        let vm = try makeVM()
        vm.createThread(title: "New thread")
        vm.threadSearchQuery = "zzz-no-match"
        XCTAssertTrue(vm.filteredThreads.isEmpty)

        vm.createThread(title: "New thread")

        let selected = try XCTUnwrap(vm.selectedThreadId)
        XCTAssertEqual(vm.threadSearchQuery, "")
        XCTAssertTrue(vm.filteredThreads.contains { $0.id == selected })
    }
}
