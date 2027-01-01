import AppKit
import Combine
import XCTest
import AgentRuntime
import CoreModel
import Persistence
@testable import Surfaces

/// WHY: a streamed answer redrew the whole chat up to thirty times a second, a third of a core, also while the user saves
/// battery and while another window covers the chat. Drawing less often must not lose, reorder or keep back anything.
@MainActor
final class StreamDrawPaceTests: XCTestCase {
    private let state = AgentTranscriptState()
    private var draws = 0
    private var sink: AnyCancellable?

    override func setUp() async throws {
        sink = state.objectWillChange.sink { [unowned self] in draws += 1 }
    }

    private func answer(_ text: String) -> AssistantTimelineState {
        var timeline = AssistantTimelineState()
        timeline.apply(.turnStarted(turnId: "t"))
        timeline.apply(.itemStarted(item: AssistantItem(id: "a", turnId: "t", type: .assistantMessage, startedAtMs: 1)))
        timeline.apply(.itemDelta(itemId: "a", bodyAppend: text, outputAppend: nil, summary: nil))
        return timeline
    }
    private var text: String? { state.timeline.turns.first?.items.first?.body }

    func test_whatArrivesInBetweenIsDrawnTogetherAndIsThereAtOnceForWhoeverReadsIt() async throws {
        var ticks = 0
        state.stream(answer("0"), pace: .milliseconds(300)) { ticks += 1 }
        XCTAssertEqual(draws, 1, "the first words show at once")
        for i in 1...20 {
            state.stream(answer("\(i)"), pace: .milliseconds(300)) { ticks += 1 }
            XCTAssertEqual(text, "\(i)", "a run that ends now must store what came last")
        }
        XCTAssertEqual(draws, 1)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(draws, 2, "the last words are drawn although nothing follows them")
        XCTAssertEqual(ticks, 2, "the chat scrolls along with each draw")
    }

    func test_anyOtherWriteDrawsAtOnceAndTakesTheHeldOneAlong() async throws {
        var ticks = 0
        state.stream(answer("0"), pace: .milliseconds(200)) { ticks += 1 }
        state.stream(answer("1"), pace: .milliseconds(200)) { ticks += 1 }
        state.timeline = answer("the user stopped the run")
        XCTAssertEqual(draws, 2)
        XCTAssertEqual(ticks, 2, "the held words are on screen now, so the chat must scroll to them")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(draws, 2, "nothing is left to draw")
        XCTAssertEqual(text, "the user stopped the run")

        state.stream(answer("2"), pace: .milliseconds(200)) { ticks += 1 }
        state.stream(answer("3"), pace: .milliseconds(200)) { ticks += 1 }
        state.messages = []
        XCTAssertEqual([draws, ticks], [4, 4], "a new message shows the held words too")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual([draws, ticks], [4, 4])
    }

    func test_aChatThatCanBeSeenAgainShowsWhatWasHeldBack() {
        state.drawHeldStream()
        XCTAssertEqual(draws, 0, "nothing was held")
        state.stream(answer("0"), pace: .seconds(60)) {}
        state.stream(answer("1"), pace: .seconds(60)) {}
        XCTAssertEqual(draws, 1)
        state.drawHeldStream()
        XCTAssertEqual(draws, 2)
        state.drawHeldStream()
        XCTAssertEqual(draws, 2)
    }

    func test_lowPowerAndACoveredWindowDrawLessOften() throws {
        let directory = NSTemporaryDirectory() + "stream-draw-pace-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: directory).run()
        let threads = AgentThreadRepository(db: db), messages = AgentMessageRepository(db: db)
        let coordinator = AgentRunCoordinator(
            runRepo: AgentRunRepository(db: db), messageRepo: messages, threadRepo: threads, providers: [:]
        )
        let chat = AgentAppViewModel(
            workspaceID: WorkspaceID(), cwd: directory, coordinator: coordinator, threadRepo: threads, messageRepo: messages
        )
        XCTAssertEqual(chat.streamDrawPace, AgentAppViewModel.streamPaintCoalesceInterval)
        AnimationRest.shared.isResting = true
        defer { AnimationRest.shared.isResting = false }
        XCTAssertEqual(chat.streamDrawPace, .milliseconds(250))

        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 50, height: 50), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let probe = NSView()
        window.contentView?.addSubview(probe)
        chat.screenProbe = probe
        XCTAssertEqual(chat.streamDrawPace, .seconds(1), "the window was never shown")
    }
}
