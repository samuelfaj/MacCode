import XCTest
import AppKit
import Combine
import SwiftUI
import CoreModel
import AgentRuntime
@testable import Persistence
@testable import Surfaces

/// AA-13 / CH-11: composer keystroke publishes and suggestion-body allocations.
///
/// WHY: the native editor reports the caret from both `textDidChange` and
/// `textViewDidChangeSelection`. `@Published` assignment always fires
/// `objectWillChange`, so an unchanged UTF-16 offset still invalidated the
/// composer subtree. Suggestion chrome then allocated `map(\.id)` plus
/// `Array(enumerated())` on every body even when the rows were identical.
@MainActor
final class AgentComposerTypingHotspotTests: XCTestCase {

    func test_identicalCursorOffsetAssignment_doesNotPublish() {
        // WHY: a keystroke reports the same caret twice. Republishing the
        // composer object for an unchanged offset is a wasted SwiftUI body.
        let state = AgentComposerState()
        var publishes = 0
        let sub = state.objectWillChange.sink { publishes += 1 }

        state.cursorOffset = 4
        XCTAssertEqual(publishes, 1, "the first caret assignment must publish")

        for _ in 0..<64 {
            state.cursorOffset = 4
        }

        XCTAssertEqual(
            publishes,
            1,
            "identical cursorOffset assignment must not publish objectWillChange"
        )
        XCTAssertEqual(state.cursorOffset, 4)
        withExtendedLifetime(sub) {}
    }

    func test_changedCursorOffset_publishesOncePerMove() {
        let state = AgentComposerState()
        var publishes = 0
        let sub = state.objectWillChange.sink { publishes += 1 }

        state.cursorOffset = 0
        state.cursorOffset = 1
        state.cursorOffset = 1
        state.cursorOffset = 2

        XCTAssertEqual(publishes, 3, "only actual caret moves may publish")
        XCTAssertEqual(state.cursorOffset, 2)
        withExtendedLifetime(sub) {}
    }

    func test_composerCursorOffsetProxy_skipsIdenticalAssignment() throws {
        // WHY: Agent App wires onCursorMoved through vm.composerCursorOffset.
        // The proxy must inherit the equality guard so call-site assignment
        // of an unchanged offset is a no-op publish.
        let (vm, rootURL) = try makeVM()
        defer {
            vm.dispose()
            try? FileManager.default.removeItem(at: rootURL)
        }

        var composerPublishes = 0
        var transcriptPublishes = 0
        let composerSub = vm.composerState.objectWillChange.sink { composerPublishes += 1 }
        let vmSub = vm.objectWillChange.sink { transcriptPublishes += 1 }

        vm.composerCursorOffset = 12
        for _ in 0..<32 {
            vm.composerCursorOffset = 12
        }

        XCTAssertEqual(composerPublishes, 1)
        XCTAssertEqual(transcriptPublishes, 0, "caret must stay off the transcript VM")
        XCTAssertEqual(vm.composerCursorOffset, 12)
        withExtendedLifetime((composerSub, vmSub)) {}
    }

    func test_keystrokeDuplicateCursorCallbacks_publishOnce() {
        // WHY: Coordinator.reportCursor is invoked from textDidChange and
        // textViewDidChangeSelection with the same new offset. Before the
        // equality guard that was 2 composer publishes per key for caret
        // alone; after, the second callback is free.
        let state = AgentComposerState()
        var publishes = 0
        let sub = state.objectWillChange.sink { publishes += 1 }

        simulateKeystrokeCursorCallbacks(on: state, offset: 7)
        simulateKeystrokeCursorCallbacks(on: state, offset: 7)
        simulateKeystrokeCursorCallbacks(on: state, offset: 8)

        XCTAssertEqual(
            publishes,
            2,
            "two keystrokes that move 7 then 8 must publish twice, not four times"
        )
        withExtendedLifetime(sub) {}
    }

    func test_suggestionOnChange_observesEquatableArrayNotMappedIds() throws {
        // WHY: `onChange(of: suggestions.map(\.id))` allocates a new [String]
        // on every composer body, even when the rows are unchanged.
        let chrome = try source("Sources/Surfaces/AgentChatTranscriptChrome.swift")
        XCTAssertFalse(
            chrome.contains("suggestions.map(\\.id)"),
            "composer onChange must not allocate map(\\ .id) per body"
        )
        XCTAssertTrue(
            chrome.contains("onChange(of: suggestions)"),
            "observe the Equatable suggestions array directly"
        )
    }

    func test_suggestionPanel_iteratesIdentifiableRowsNotEnumeratedArray() throws {
        // WHY: `ForEach(Array(suggestions.enumerated()), id: \\.element.id)`
        // allocates a tuple array on every panel body. Identifiable rows
        // (or indices) keep identity without that extra Array.
        let chrome = try source("Sources/Surfaces/AgentComposerChrome.swift")
        XCTAssertFalse(
            chrome.contains("Array(suggestions.enumerated())"),
            "suggestion panel must not allocate enumerated identity per body"
        )
        XCTAssertTrue(
            chrome.contains("ForEach(suggestions)"),
            "ForEach the Identifiable suggestion rows"
        )
    }

    func test_unchangedSuggestionsAreEqual_soOnChangeIsANoOp() {
        // WHY: Equatable array comparison is the cheap onChange signal.
        // Identical rows must compare equal without mapping ids.
        let row = AgentComposerSuggestion(
            title: "/goal",
            subtitle: "Pass through",
            insertText: "/goal ",
            kind: .slashCommand
        )
        let previous = [row, row]
        let current = [row, row]
        XCTAssertEqual(previous, current)
        XCTAssertFalse(
            ComposerSuggestionObservation.shouldResetHighlight(from: previous, to: current)
        )

        let next = [
            AgentComposerSuggestion(
                title: "/clear",
                subtitle: "Clear",
                insertText: "/clear ",
                kind: .slashCommand
            )
        ]
        XCTAssertTrue(
            ComposerSuggestionObservation.shouldResetHighlight(from: previous, to: next)
        )
        XCTAssertEqual(
            ComposerSuggestionObservation.extraArrayAllocationsPerBody,
            0,
            "identity + ForEach must not allocate map/enumerated arrays per body"
        )
    }

    func test_highlightedSuggestionUsesIndexWithoutEnumeratedCopy() {
        let rows = [
            AgentComposerSuggestion(
                title: "/goal",
                subtitle: "Pass through",
                insertText: "/goal ",
                kind: .slashCommand
            ),
            AgentComposerSuggestion(
                title: "/clear",
                subtitle: "Clear",
                insertText: "/clear ",
                kind: .slashCommand
            )
        ]
        XCTAssertEqual(
            AgentComposerSuggestionPanel.highlightedSuggestionID(in: rows, index: 1),
            rows[1].id
        )
        XCTAssertNil(AgentComposerSuggestionPanel.highlightedSuggestionID(in: rows, index: nil))
        XCTAssertNil(AgentComposerSuggestionPanel.highlightedSuggestionID(in: rows, index: 9))
    }

    func test_plainTyping_skipsMentionableBotsProvider() throws {
        // WHY (F1): composerSuggestions used to call mentionableBotsProvider on
        // every body before suggestions() could short-circuit. Plain typing
        // must not touch the bots catalog.
        let (vm, rootURL) = try makeVM()
        defer {
            vm.dispose()
            try? FileManager.default.removeItem(at: rootURL)
        }
        var providerCalls = 0
        vm.mentionableBotsProvider = {
            providerCalls += 1
            return []
        }
        #if DEBUG
        let before = AgentAppViewModel.composerMentionableBotsProviderCallCountForTesting
        #endif
        vm.prompt = "hello world without mentions"
        vm.composerCursorOffset = vm.prompt.utf16.count
        for _ in 0..<50 {
            _ = vm.composerSuggestions
        }
        XCTAssertEqual(providerCalls, 0, "plain typing must not call mentionableBotsProvider")
        #if DEBUG
        XCTAssertEqual(
            AgentAppViewModel.composerMentionableBotsProviderCallCountForTesting,
            before,
            "DEBUG counter must stay flat for non-trigger tokens"
        )
        #endif
        XCTAssertTrue(vm.composerSuggestions.isEmpty)
    }

    func test_atToken_invokesMentionableBotsProviderOncePerRead() throws {
        // WHY (F1): @ mentions still need the bots catalog; the gate must not
        // drop that path.
        let (vm, rootURL) = try makeVM()
        defer {
            vm.dispose()
            try? FileManager.default.removeItem(at: rootURL)
        }
        var providerCalls = 0
        vm.mentionableBotsProvider = {
            providerCalls += 1
            return []
        }
        vm.prompt = "ask @ceo"
        vm.composerCursorOffset = vm.prompt.utf16.count
        _ = vm.composerSuggestions
        _ = vm.composerSuggestions
        XCTAssertEqual(providerCalls, 2, "@ token must still load mentionable bots")
    }

    func test_changedFilesStripReadsConcurrentWorkOncePerComposerEvaluation() throws {
        // WHY: the changed-files strip counted "in use by another run" per changed
        // file, and every `vm.concurrentWork` read copies and filters the whole
        // snapshot. A 1,500-file checkout did ~1,500 of those reads per composer
        // body, which runs on every keystroke, and stalled the main thread.
        let (vm, rootURL) = try makeVM()
        let previousProvider = ConcurrentWorkFeed.shared.provider
        defer {
            ConcurrentWorkFeed.shared.provider = previousProvider
            vm.dispose()
            try? FileManager.default.removeItem(at: rootURL)
        }
        let selected = AgentThreadID()
        let snapshot = ConcurrentWorkSnapshot(runs: concurrentRuns(selected: selected), cwdPrefix: "")
        ConcurrentWorkFeed.shared.provider = { _, _ in snapshot }
        vm.selectedThreadId = selected
        vm.refreshConcurrentWork()
        spinRunLoop(until: { vm.concurrentWorkAll == snapshot })
        XCTAssertEqual(vm.concurrentWorkAll, snapshot, "the feed must publish the concurrent runs before the strip renders")

        vm.gitSummary = changedSummary(additions: 1)
        let size = NSSize(width: 1_000, height: 800)
        let hosting = NSHostingView(rootView: AgentAppView(vm: vm).frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }
        window.layoutIfNeeded()
        spinRunLoop(0.3)

        let before = AgentAppViewModel.concurrentWorkReadCountForTesting
        vm.gitSummary = changedSummary(additions: 2)
        spinRunLoop(0.3)
        let reads = AgentAppViewModel.concurrentWorkReadCountForTesting - before

        XCTAssertGreaterThan(reads, 0, "the composer header must re-evaluate, or the bound below proves nothing")
        XCTAssertLessThanOrEqual(
            reads,
            8,
            "the in-use count must read the concurrent-work snapshot once per evaluation, not once per changed file"
        )

        // WHY: the count must match what a user sees: a file is "in use" when another run holds it under either
        // spelling (checkout-relative, or surface-relative via cwdPrefix), and the selected thread's own lease never counts.
        let since = Date(timeIntervalSince1970: 1)
        func run(_ thread: AgentThreadID, _ paths: [String]) -> ConcurrentRunSummary {
            ConcurrentRunSummary(
                runID: AgentRunID(), threadID: thread, threadTitle: "run", botID: nil, botName: nil,
                objective: "edit", branch: "main", worktreePath: "/tmp/checkout",
                editingFiles: paths.map { ConcurrentRunFile(path: $0, since: since) }, startedAt: since
            )
        }
        let spelled = ConcurrentWorkSnapshot(
            runs: [
                run(AgentThreadID(), ["src/rootRelative.swift"]),
                run(AgentThreadID(), ["app/src/cwdRelative.swift"]),
                run(selected, ["src/ownRun.swift"])
            ],
            cwdPrefix: "app/"
        )
        ConcurrentWorkFeed.shared.provider = { _, _ in spelled }
        vm.refreshConcurrentWork()
        spinRunLoop(until: { vm.concurrentWorkAll == spelled })
        let summary = GitSummary(
            isGitRepo: true, branch: "main", dirty: true,
            files: ["src/rootRelative.swift", "src/cwdRelative.swift", "src/ownRun.swift", "src/free.swift"].map {
                GitFileEntry(path: $0, oldPath: nil, status: .modified, additions: 1, deletions: 0, binary: false)
            },
            totalAdditions: 4, totalDeletions: 0
        )
        let inUse = vm.concurrentWork.heldCount(among: summary.files.map(\.path))
        XCTAssertEqual(inUse, 2, "root-relative and cwd-relative holds count; the own run and the free file do not")
    }

    // MARK: - Helpers

    private func spinRunLoop(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func spinRunLoop(until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { spinRunLoop(0.02) }
    }

    /// 1,500 changed files, as a large checkout reports them.
    private func changedSummary(additions: Int) -> GitSummary {
        let files = (0..<1_500).map {
            GitFileEntry(path: "src/file\($0).swift", oldPath: nil, status: .modified, additions: 1, deletions: 0, binary: false)
        }
        return GitSummary(isGitRepo: true, branch: "main", dirty: true, files: files, totalAdditions: additions, totalDeletions: 0)
    }

    /// Four other runs, each editing 20 of the changed files, plus the selected thread's own run.
    private func concurrentRuns(selected: AgentThreadID) -> [ConcurrentRunSummary] {
        let since = Date(timeIntervalSince1970: 1)
        return (0..<5).map { run in
            let files = (0..<20).map { ConcurrentRunFile(path: "src/file\(run * 100 + $0).swift", since: since) }
            return ConcurrentRunSummary(
                runID: AgentRunID(), threadID: run == 0 ? selected : AgentThreadID(), threadTitle: "run \(run)",
                botID: nil, botName: nil, objective: "edit", branch: "main", worktreePath: "/tmp/checkout",
                editingFiles: files, startedAt: since
            )
        }
    }

    private func simulateKeystrokeCursorCallbacks(on state: AgentComposerState, offset: Int) {
        state.cursorOffset = offset
        state.cursorOffset = offset
    }

    private func source(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    private func makeVM() throws -> (AgentAppViewModel, URL) {
        let rootURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("rc2-composer-hotspot-" + UUID().uuidString)
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: rootURL.path).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let coordinator = AgentRunCoordinator(
            runRepo: runRepo,
            messageRepo: messageRepo,
            threadRepo: threadRepo,
            providers: [:]
        )
        let vm = AgentAppViewModel(
            workspaceID: WorkspaceID(),
            cwd: rootURL.path,
            coordinator: coordinator,
            threadRepo: threadRepo,
            messageRepo: messageRepo,
            draftRepo: AgentThreadDraftRepository(db: db)
        )
        return (vm, rootURL)
    }
}
