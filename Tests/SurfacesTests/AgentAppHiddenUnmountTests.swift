import AppKit
import Combine
import AgentRuntime
import CoreModel
import Persistence
import SwiftUI
import XCTest
@testable import Surfaces

/// A chat behind another tab gives up its views after five minutes. Back in front it must look the way it was left.
@MainActor
final class AgentAppHiddenUnmountTests: XCTestCase {
    private var directory: URL!
    private var surface: AgentAppSurface!
    private var window: NSWindow!
    private var threads: AgentThreadRepository!
    private var messages: AgentMessageRepository!
    private var coordinator: AgentRunCoordinator!
    private var thread: AgentThread!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("rc2-unmount-\(UUID().uuidString)")
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: directory.path).run()
        threads = AgentThreadRepository(db: db)
        let runs = AgentRunRepository(db: db), messages = AgentMessageRepository(db: db)
        let workspace = WorkspaceID()
        thread = AgentThread(workspaceId: workspace, title: "t", provider: .codex, model: "gpt-5.5", status: .completed)
        try threads.upsert(thread)
        for index in 0..<20 {
            try messages.append(AgentMessage(
                threadId: thread.id, role: index.isMultiple(of: 2) ? .user : .assistant,
                content: (1...12).map { "Message \(index), line \($0)." }.joined(separator: "\n\n"),
                createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            ))
        }
        self.messages = messages
        coordinator = AgentRunCoordinator(
            runRepo: runs, messageRepo: messages, threadRepo: threads,
            providers: [.codex: FakeProviderRunner(provider: .codex)]
        )
        surface = AgentAppSurface(
            workspaceID: workspace, cwd: directory.path, coordinator: coordinator,
            threadRepo: threads, messageRepo: messages, initialThreadId: thread.id
        )
        surface.hiddenUnmountDelayForTesting = .milliseconds(50)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 800), styleMask: [.borderless],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = try XCTUnwrap(window.contentView)
        content.addSubview(surface.view)
        NSLayoutConstraint.activate([
            surface.view.topAnchor.constraint(equalTo: content.topAnchor),
            surface.view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            surface.view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            surface.view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
        surface.didBecomeVisible()
        try await waitUntil("the rows are laid out") { (self.rowsHeight ?? 0) > 3_000 && self.showsNewest }
    }

    override func tearDown() async throws {
        surface.close()
        window.close()
        surface = nil
        window = nil
        threads = nil
        messages = nil
        coordinator = nil
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - What the screen shows

    private func views(in view: NSView? = nil) -> [NSView] {
        guard let view = view ?? surface.view as NSView? else { return [] }
        return [view] + view.subviews.flatMap { views(in: $0) }
    }

    private var timeline: NSScrollView? {
        views().first { $0 is AgentChatTimelineScrollFollower.FollowerView }?.enclosingScrollView
    }

    private var rowsHeight: CGFloat? { timeline?.documentView?.frame.height }

    private var showsNewest: Bool {
        guard let timeline, let rows = timeline.documentView else { return false }
        return rows.frame.height - timeline.contentView.bounds.maxY <= AgentChatTimelineScrollChrome.bottomRevealSlack
    }

    private var composer: String? { views().compactMap { $0 as? PromptComposerTextView }.first?.string }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)") }
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// As the user does it with the scroll bar.
    private func read(at offset: CGFloat) async throws {
        let timeline = try XCTUnwrap(timeline)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: timeline)
        timeline.contentView.scroll(to: NSPoint(x: 0, y: offset))
        timeline.reflectScrolledClipView(timeline.contentView)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: timeline)
        try await waitUntil("the chat knows that the user reads history") { self.surface.viewModel.transcriptReadingStartID != nil }
    }

    /// Behind another tab for longer than the limit.
    private func hide() async throws {
        weak var chat = surface.view.subviews.first
        XCTAssertNotNil(chat)
        surface.didBecomeHidden()
        try await waitUntil("the hidden chat is unmounted") { self.surface.view.subviews.isEmpty }
        try await waitUntil("its views are freed") { chat == nil }
    }

    /// As a click on the tab does (`AppCommandRouter.focusSurface`).
    private func show() {
        surface.didBecomeVisible()
        surface.focus()
    }

    // MARK: - Tests

    func test_aHiddenChatIsUnmounted_andComesBackAsItWasLeft() async throws {
        surface.viewModel.prompt = "not sent yet"
        try await read(at: 700)
        let height = try XCTUnwrap(rowsHeight)
        for _ in 1...2 {
            try await hide()
            show()
            try await waitUntil("the place where the user read") { self.timeline?.contentView.bounds.origin.y == 700 }
            XCTAssertEqual(composer, "not sent yet")
            XCTAssertEqual(try XCTUnwrap(rowsHeight), height, accuracy: 1)
            XCTAssertNotNil(surface.viewModel.transcriptReadingStartID)
        }
        // It stays there, also when the rows settle.
        try await Task.sleep(for: .milliseconds(1_200))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(timeline?.contentView.bounds.origin.y, 700)
    }

    func test_aChatHiddenForAMomentKeepsItsViewsAndItsPlace() async throws {
        surface.hiddenUnmountDelayForTesting = .seconds(60)
        try await read(at: 700)
        let chat = surface.view.subviews.first
        surface.didBecomeHidden()
        try await waitUntil("the chat lets go of its rows") { self.surface.viewModel.isHiddenFromSurface }
        window.contentView?.layoutSubtreeIfNeeded()
        show()
        try await waitUntil("the place where the user read") { self.timeline?.contentView.bounds.origin.y == 700 }
        XCTAssertTrue(surface.view.subviews.first === chat)
    }

    func test_aChatThatWentOnMeanwhileShowsItsNewestMessage() async throws {
        // WHY: a click on "agent finished" opens the tab to show the answer, not where the user once read.
        try await read(at: 700)
        try await hide()
        surface.viewModel.messages.append(AgentMessage(
            threadId: thread.id, role: .assistant, content: "The answer.", createdAt: Date(timeIntervalSince1970: 1_700_001_000)))
        show()
        try await waitUntil("the newest message") { (self.rowsHeight ?? 0) > 3_000 && self.showsNewest }
    }

    func test_sendingFromAChatThatCameBackShowsTheSentMessage() async throws {
        try await read(at: 700)
        try await hide()
        show()
        try await waitUntil("the place where the user read") { self.timeline?.contentView.bounds.origin.y == 700 }
        surface.viewModel.focusTick &+= 1 // every sent message does this
        surface.viewModel.objectWillChange.send()
        try await waitUntil("the newest message") { (self.rowsHeight ?? 0) > 3_000 && self.showsNewest }
    }

    /// WHY: the header, the composer and the banner under the chat ask on every redraw if the last answer only waits for
    /// something, and each time its whole text was searched.
    func test_theLastAnswerIsReadOnce_howeverOftenTheChatIsDrawn() async throws {
        let vm = surface.viewModel
        let reads = vm.answerReadCountForTesting
        XCTAssertGreaterThan(reads, 0)
        for _ in 1...5 {
            vm.objectWillChange.send()
            try await Task.sleep(for: .milliseconds(20))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        XCTAssertNil(vm.incompleteTurnReason)
        XCTAssertEqual(vm.answerReadCountForTesting, reads)

        var timeline = AssistantTimelineState()
        timeline.apply(.turnStarted(turnId: "waits"))
        timeline.apply(.turnCompleted(turnId: "waits", finalMessage: "[[RC_AWAITING]]\nThe build runs (task 1)."))
        vm.timeline = timeline
        XCTAssertEqual(vm.incompleteTurnReason, .backgroundAwait)
        XCTAssertTrue(vm.isAwaitingBackgroundWork)
        XCTAssertEqual(vm.answerReadCountForTesting, reads + 1)
    }

    func test_openedRowsStayOpen() async throws {
        var opened = AgentAppView.Disclosures()
        opened.expandedTools = ["tool"]
        opened.declineReasonDrafts = ["request": "too risky"]
        surface.viewModel.disclosures = opened
        try await hide()
        show()
        try await waitUntil("the chat is back") { self.timeline != nil }
        XCTAssertEqual(surface.viewModel.disclosures.expandedTools, ["tool"])
        XCTAssertEqual(surface.viewModel.disclosures.declineReasonDrafts, ["request": "too risky"])
    }

    /// WHY: the app restores every tab of every workspace, also the ones that are never shown. Each one that mounted
    /// its chat at creation held its views and laid out text for five minutes after a restart.
    func test_aRestoredTabThatWasNeverShownHasNoView() async throws {
        let restored = AgentAppSurface(
            workspaceID: thread.workspaceId ?? WorkspaceID(), cwd: directory.path, coordinator: coordinator,
            threadRepo: threads, messageRepo: messages, initialThreadId: thread.id
        )
        XCTAssertTrue(restored.view.subviews.isEmpty)
        restored.didBecomeVisible()
        XCTAssertEqual(restored.view.subviews.count, 1)
        restored.close()
    }

    /// WHY: the user waits for the chat in front. What the chat behind it has to do took a fifth of that time.
    func test_aHiddenChatLeavesTheMomentToTheOneInFront() async throws {
        XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(views().first { $0 is PromptComposerTextView })))
        try await read(at: 700)
        surface.didBecomeHidden()
        XCTAssertTrue(window.firstResponder === window)
        XCTAssertFalse(surface.viewModel.isHiddenFromSurface)
        show() // back at once: it had nothing to do
        try await Task.sleep(for: .milliseconds(500))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(surface.viewModel.isHiddenFromSurface)
        XCTAssertEqual(timeline?.contentView.bounds.origin.y, 700)
    }

    /// WHY: a split view hosts each pane in a view of its own. That took a third of the time until a chat was back.
    func test_theListKeepsItsWidth_withoutASplitView() async throws {
        let composerX = { self.views().first { $0 is PromptComposerTextView }.map { $0.convert(NSPoint.zero, to: nil).x } }
        let before = try XCTUnwrap(composerX())
        surface.viewModel.disclosures.threadRailWidth += 30 // as its divider does
        try await hide()
        show()
        try await waitUntil("the chat is back") { composerX() == before + 30 }
        XCTAssertFalse(views().contains { $0 is NSSplitView })
    }

    /// WHY: a chat that is mounted again asks for all of this. Each value that was published again, although it was the
    /// same, drew the whole chat once more before the user saw it.
    func test_whatAMountedChatAsksForDoesNotDrawItAgain() {
        let vm = surface.viewModel
        vm.refreshAvailableRunAsUsers()
        var published = 0
        let changes = vm.objectWillChange.sink { published += 1 }
        vm.refreshAvailableRunAsUsers()
        vm.restoreParallelTask()
        vm.setTranscriptReadingHistory(false)
        XCTAssertEqual(published, 0)

        vm.setTranscriptReadingHistory(true)
        XCTAssertNotNil(vm.transcriptReadingStartID)
        vm.setTranscriptReadingHistory(false)
        XCTAssertNil(vm.transcriptReadingStartID)
        XCTAssertEqual(published, 2)
        changes.cancel()
    }
}
