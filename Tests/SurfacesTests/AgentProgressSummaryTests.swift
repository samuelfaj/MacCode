import XCTest
import CoreModel
@testable import Surfaces

/// The automatic summary is deterministic and must never claim work the
/// timeline did not report, nor appear while the agent is still talking.
final class AgentProgressSummaryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func ms(_ secondsAgo: TimeInterval) -> Int64 {
        Int64(now.addingTimeInterval(-secondsAgo).timeIntervalSince1970 * 1_000)
    }

    private func item(
        _ id: String, _ type: AssistantItemType, secondsAgo: TimeInterval,
        body: String = "", summary: String? = nil, state: AssistantItemState = .completed
    ) -> AssistantItem {
        AssistantItem(
            id: id, turnId: "t", type: type, state: state, summary: summary,
            body: body, startedAtMs: ms(secondsAgo), finishedAtMs: ms(secondsAgo)
        )
    }

    func test_inactiveRunHasNoSummary() {
        let items = [
            item("p", .assistantMessage, secondsAgo: 400, body: "Working on it."),
            item("c", .commandExecution, secondsAgo: 300),
        ]
        XCTAssertNil(AgentProgressSummary.make(items: items, now: now, activeSubagents: 0))
    }

    func test_recentProseHasNoSummary() {
        let items = [
            item("p", .assistantMessage, secondsAgo: 30, body: "Working on it."),
            item("c", .commandExecution, secondsAgo: 10, state: .streaming),
        ]
        XCTAssertNil(AgentProgressSummary.make(items: items, now: now, activeSubagents: 0))
    }

    func test_quietRunListsCommandsFilesAndWaitingSubagent() {
        let items = [
            item("p", .assistantMessage, secondsAgo: 300, body: "Starting the e2e."),
            item("c1", .commandExecution, secondsAgo: 250),
            item("c2", .commandExecution, secondsAgo: 240),
            item("f1", .fileChange, secondsAgo: 230),
            item("s", .tool, secondsAgo: 200, body: "{}", summary: "Read file", state: .streaming),
        ]
        XCTAssertEqual(
            AgentProgressSummary.make(items: items, now: now, activeSubagents: 1),
            "Automatic summary: in the last 5 min, ran 2 commands, edited 1 file, read 1 file, is waiting on 1 subagent."
        )
    }

    func test_countsOnlyWorkAfterTheLatestProse() {
        let items = [
            item("old", .commandExecution, secondsAgo: 500),
            item("p", .assistantMessage, secondsAgo: 300, body: "Step done."),
            item("c", .commandExecution, secondsAgo: 290),
            item("f", .fileChange, secondsAgo: 280, state: .streaming),
        ]
        XCTAssertEqual(
            AgentProgressSummary.make(items: items, now: now, activeSubagents: 0),
            "Automatic summary: in the last 5 min, ran 1 command, edited 1 file."
        )
    }

    /// Host summary generated after the latest prose is the freshest signal.
    func test_hostSummaryNewerThanProseWins() {
        let items = [
            item("p", .assistantMessage, secondsAgo: 300, body: "Step done."),
            item("c", .commandExecution, secondsAgo: 250, state: .streaming),
        ]
        let host = DistillLiveStatus.ProgressSummary(
            text: "Host summary.",
            generatedAt: now.addingTimeInterval(-200),
            source: "model"
        )
        let local = AgentProgressSummary.make(items: items, now: now, activeSubagents: 0)
        XCTAssertEqual(
            AgentChatLiveTurnChrome.preferredProgressSummary(host: host, local: local, items: items),
            "Host summary."
        )
    }

    /// A summary written before newer agent prose is stale; the local rule wins.
    func test_hostSummaryOlderThanNewerProseFallsBackToLocal() {
        let items = [
            item("p", .assistantMessage, secondsAgo: 300, body: "Step done."),
            item("c", .commandExecution, secondsAgo: 250, state: .streaming),
        ]
        let local = AgentProgressSummary.make(items: items, now: now, activeSubagents: 0)
        let staleHost = DistillLiveStatus.ProgressSummary(
            text: "Host summary from before the prose.",
            generatedAt: now.addingTimeInterval(-400),
            source: "model"
        )
        XCTAssertEqual(
            AgentChatLiveTurnChrome.preferredProgressSummary(
                host: staleHost,
                local: local,
                items: items
            ),
            local,
            "prose that landed after the host summary must retire it"
        )
        XCTAssertNil(
            AgentChatLiveTurnChrome.preferredProgressSummary(
                host: staleHost,
                local: nil,
                items: [
                    item("p", .assistantMessage, secondsAgo: 30, body: "Just spoke."),
                    item("c", .commandExecution, secondsAgo: 10, state: .streaming),
                ]
            ),
            "a stale host summary must not appear when the local rule is not ready"
        )
    }

    /// A host summary is generated from silence; if the reply is still
    /// streaming (provider stalled mid-sentence), the agent is talking, so the
    /// host text must not sit under the live reply. Same rule as the local one.
    func test_hostSummaryNeverShownUnderStreamingProse() {
        let prose = AssistantItem(
            id: "p", turnId: "t", type: .assistantMessage, state: .streaming,
            body: "Resumed.", startedAtMs: ms(300)
        )
        let host = DistillLiveStatus.ProgressSummary(
            text: "Host summary.",
            generatedAt: now.addingTimeInterval(-200),
            source: "model"
        )
        XCTAssertNil(
            AgentChatLiveTurnChrome.preferredProgressSummary(host: host, local: nil, items: [prose]),
            "a stalled streaming reply is not quiet; the host summary must stay hidden"
        )
    }

    /// Positive control: once the reply finished, a host summary generated after
    /// it is still the freshest signal and must show.
    func test_hostSummaryShownAfterProseFinished() {
        let prose = AssistantItem(
            id: "p", turnId: "t", type: .assistantMessage, state: .completed,
            body: "Resumed.", startedAtMs: ms(300), finishedAtMs: ms(300)
        )
        let host = DistillLiveStatus.ProgressSummary(
            text: "Host summary.",
            generatedAt: now.addingTimeInterval(-200),
            source: "model"
        )
        XCTAssertEqual(
            AgentChatLiveTurnChrome.preferredProgressSummary(host: host, local: nil, items: [prose]),
            "Host summary."
        )
    }

    /// While the reply is still streaming the agent is talking, so no summary
    /// may appear even when the reply began minutes ago. Deltas never move
    /// startedAtMs, so silence must not be measured from the reply's start.
    func test_streamingProseIsNeverQuiet() {
        let prose = AssistantItem(
            id: "p", turnId: "t", type: .assistantMessage, state: .streaming,
            body: "Still explaining the plan.", startedAtMs: ms(200)
        )
        let items = [
            item("c", .commandExecution, secondsAgo: 250),
            prose,
        ]
        XCTAssertNil(AgentProgressSummary.make(items: items, now: now, activeSubagents: 1))
    }

    func test_subagentWaitAloneIsEnough() {
        let items = [item("p", .assistantMessage, secondsAgo: 130, body: "Delegating.")]
        XCTAssertEqual(
            AgentProgressSummary.make(items: items, now: now, activeSubagents: 2),
            "Automatic summary: in the last 2 min, is waiting on 2 subagents."
        )
    }
}

/// Edits and reads are different work: a file change must never read as a read.
final class AgentProgressSummaryFileKindsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private func item(_ id: String, _ type: AssistantItemType, summary: String? = nil, body: String = "",
                      state: AssistantItemState = .streaming) -> AssistantItem {
        AssistantItem(id: id, turnId: "t", type: type, state: state,
                      summary: summary, body: body, startedAtMs: 999_880_000)
    }

    func test_fileChangeCountsAsEditNotRead() {
        let items = [
            item("p", .assistantMessage, body: "Editing.", state: .completed),
            item("e", .fileChange, summary: "Edit", body: #"{"file_path":"/a.swift"}"#),
        ]
        XCTAssertEqual(
            AgentProgressSummary.make(items: items, now: now, activeSubagents: 0),
            "Automatic summary: in the last 2 min, edited 1 file."
        )
    }

    func test_readToolNamesCountAsReads() {
        let items = [
            item("p", .assistantMessage, body: "Reading.", state: .completed),
            item("r1", .tool, summary: "Read", body: #"{"file_path":"/a.swift"}"#),
            item("r2", .tool, summary: "read_file: /b.swift", body: "{}"),
            item("r3", .tool, summary: "view", body: #"{"path":"/c.swift"}"#),
            item("r4", .tool, summary: "Write", body: #"{"file_path":"/d.swift"}"#),
        ]
        XCTAssertEqual(
            AgentProgressSummary.make(items: items, now: now, activeSubagents: 0),
            "Automatic summary: in the last 2 min, read 3 files."
        )
    }

    /// A web search is not reading a file: its summary is the query, so a query
    /// that starts with a read verb must not inflate the file-read count.
    func test_webSearchQueryIsNotAFileRead() {
        let items = [
            item("p", .assistantMessage, body: "Searching.", state: .completed),
            item("w", .webSearch, summary: "read the docs", state: .completed),
            item("r", .tool, summary: "Read", body: #"{"file_path":"/a.swift"}"#),
        ]
        XCTAssertEqual(
            AgentProgressSummary.make(items: items, now: now, activeSubagents: 0),
            "Automatic summary: in the last 2 min, read 1 file."
        )
    }
}

extension AgentProgressSummaryTests {
    /// A provider that ignores narration must still get an update: silence
    /// starts at the run start when no prose exists.
    func test_noProseRunMeasuresSilenceFromFirstItem() {
        let items = [
            item("e", .fileChange, secondsAgo: 200, body: "", state: .streaming),
        ]
        XCTAssertEqual(
            AgentProgressSummary.make(items: items, now: now, activeSubagents: 0),
            "Automatic summary: in the last 3 min, edited 1 file."
        )
    }

    /// Missing timestamps must not look like an infinitely quiet run.
    func test_missingTimestampsReturnNil() {
        let item = AssistantItem(id: "x", turnId: "t", type: .fileChange, state: .streaming,
                                 startedAtMs: 0, finishedAtMs: nil)
        XCTAssertNil(AgentProgressSummary.make(items: [item], now: now, activeSubagents: 0))
    }

    func test_runStartedAtIsTheFallbackClock() {
        let item = AssistantItem(id: "x", turnId: "t", type: .fileChange, state: .streaming,
                                 startedAtMs: 0, finishedAtMs: nil)
        XCTAssertEqual(
            AgentProgressSummary.make(
                items: [item], now: now, activeSubagents: 0,
                runStartedAt: now.addingTimeInterval(-130)
            ),
            "Automatic summary: in the last 2 min, edited 1 file."
        )
        XCTAssertNil(
            AgentProgressSummary.make(
                items: [item], now: now, activeSubagents: 0,
                runStartedAt: now.addingTimeInterval(-30)
            )
        )
    }
}

extension AgentProgressSummaryTests {
    /// The read count must not depend on whether the name comes from the
    /// summary or the body: a summary that names a tool wins, and the body is
    /// only the fallback when the summary yields no name.
    func test_readCountKeepsSummaryThenBodyPrecedence() {
        let items = [
            item("p", .assistantMessage, secondsAgo: 300, body: "Reading."),
            item("a", .tool, secondsAgo: 200, body: "{}", summary: "Read foo.swift"),
            item("b", .tool, secondsAgo: 200, body: "{}", summary: "read_file x"),
            item("c", .tool, secondsAgo: 200, body: "{}", summary: "Bash ls"),
            item("d", .tool, secondsAgo: 200, body: #"{"name":"Read"}"#),
            item("e", .tool, secondsAgo: 200, body: #"{"tool":"view"}"#, summary: ""),
            item("f", .tool, secondsAgo: 200, body: "not json{"),
            item("g", .tool, secondsAgo: 200, body: #"{"name":"Read"}"#, summary: "Bash ls"),
            item("h", .tool, secondsAgo: 200, body: "{}", summary: "Bash wait", state: .streaming),
        ]
        XCTAssertEqual(
            AgentProgressSummary.make(items: items, now: now, activeSubagents: 0),
            "Automatic summary: in the last 5 min, read 4 files."
        )
    }

    /// The live-turn chrome re-runs this on the main actor every 5 s for the
    /// whole quiet period, so a long run of Bash tool calls with large JSON
    /// bodies must not re-parse every body on each tick.
    /// Measured (debug, 1000 tool items x 50 KB body, 5 warmed samples):
    /// median 65.4 ms before the fix, 1.4 ms after. Budget 10 ms is the
    /// geometric middle of the two.
    func test_quietRunWithManyLargeToolBodiesStaysUnderTickBudget() {
        let padding = String(repeating: "x", count: 50_000)
        let body = #"{"name":"Bash","input":{"command":"ls","blob":""# + padding + #""}}"#
        let items = [item("p", .assistantMessage, secondsAgo: 300, body: "Running.")]
            + (0..<1_000).map { item("t\($0)", .tool, secondsAgo: 200, body: body, summary: "Bash ls \($0)") }
        _ = AgentProgressSummary.make(items: items, now: now, activeSubagents: 1)
        var samples: [Double] = []
        for _ in 0..<5 {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = AgentProgressSummary.make(items: items, now: now, activeSubagents: 1)
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        XCTAssertLessThan(samples.sorted()[2], 10, "a 5 s tick on the main actor must stay far below a frame")
    }
}

/// The strip's step line names the step actually in progress.
final class AgentPlanProgressTests: XCTestCase {
    private func step(_ id: String, _ title: String, _ status: AssistantPlanStepStatus) -> AssistantPlanStep {
        AssistantPlanStep(id: id, title: title, status: status)
    }

    func test_namesTheInProgressStep() {
        let plan = AssistantActivePlan(steps: [
            step("1", "Add parser", .completed),
            step("2", "Wire the view", .completed),
            step("3", "Run tests", .inProgress),
            step("4", "Ship", .pending),
            step("5", "Write notes", .pending),
        ], updatedAtMs: 1)
        XCTAssertEqual(AgentPlanProgress.line(plan), "Step 3 of 5 · Run tests")
    }

    func test_beforeProgressNamesTheFirstPendingStep() {
        let plan = AssistantActivePlan(steps: [
            step("1", "Add parser", .pending),
            step("2", "Wire the view", .pending),
        ], updatedAtMs: 1)
        XCTAssertEqual(AgentPlanProgress.line(plan), "Step 1 of 2 · Add parser")
    }

    func test_noPlanOrAllDoneHasNoLine() {
        XCTAssertNil(AgentPlanProgress.line(nil))
        XCTAssertNil(AgentPlanProgress.line(AssistantActivePlan(steps: [], updatedAtMs: 1)))
        XCTAssertNil(AgentPlanProgress.line(AssistantActivePlan(steps: [
            step("1", "Add parser", .completed),
        ], updatedAtMs: 1)))
    }
}
