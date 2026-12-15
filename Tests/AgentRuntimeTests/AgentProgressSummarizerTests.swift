import XCTest
import CoreModel
@testable import AgentRuntime

/// The summary is a paid model call: never fire while the agent is talking,
/// too often, past the per-run budget, or after the user turned it off.
final class ProgressSummaryPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let policy = ProgressSummaryPolicy()

    func test_notBeforeTwoMinutesOfSilence() {
        XCTAssertFalse(policy.allows(
            enabled: true, now: now, lastProseAt: now.addingTimeInterval(-119),
            runStartedAt: now.addingTimeInterval(-600), lastSummaryAt: nil, summaryCount: 0
        ))
        XCTAssertTrue(policy.allows(
            enabled: true, now: now, lastProseAt: now.addingTimeInterval(-120),
            runStartedAt: now.addingTimeInterval(-600), lastSummaryAt: nil, summaryCount: 0
        ))
    }

    func test_noProseMeasuresSilenceFromRunStart() {
        XCTAssertTrue(policy.allows(
            enabled: true, now: now, lastProseAt: nil,
            runStartedAt: now.addingTimeInterval(-121), lastSummaryAt: nil, summaryCount: 0
        ))
        XCTAssertFalse(policy.allows(
            enabled: true, now: now, lastProseAt: nil,
            runStartedAt: now.addingTimeInterval(-30), lastSummaryAt: nil, summaryCount: 1
        ))
    }

    func test_threeMinutesBetweenSummaries() {
        XCTAssertFalse(policy.allows(
            enabled: true, now: now, lastProseAt: now.addingTimeInterval(-400),
            runStartedAt: now.addingTimeInterval(-600),
            lastSummaryAt: now.addingTimeInterval(-179), summaryCount: 1
        ))
        XCTAssertTrue(policy.allows(
            enabled: true, now: now, lastProseAt: now.addingTimeInterval(-400),
            runStartedAt: now.addingTimeInterval(-600),
            lastSummaryAt: now.addingTimeInterval(-180), summaryCount: 1
        ))
    }

    func test_tenSummariesPerRunAtMost() {
        XCTAssertTrue(policy.allows(
            enabled: true, now: now, lastProseAt: now.addingTimeInterval(-400),
            runStartedAt: now.addingTimeInterval(-600), lastSummaryAt: nil, summaryCount: 9
        ))
        XCTAssertFalse(policy.allows(
            enabled: true, now: now, lastProseAt: now.addingTimeInterval(-400),
            runStartedAt: now.addingTimeInterval(-600), lastSummaryAt: nil, summaryCount: 10
        ))
    }

    func test_toggleOffNeverSummarizes() {
        XCTAssertFalse(policy.allows(
            enabled: false, now: now, lastProseAt: now.addingTimeInterval(-400),
            runStartedAt: now.addingTimeInterval(-600), lastSummaryAt: nil, summaryCount: 0
        ))
    }

    func test_debugEnvironmentCanShortenSilenceOnly() {
        #if DEBUG
        XCTAssertEqual(
            ProgressSummaryPolicy.silence(environment: ["RC2_PROGRESS_SUMMARY_SILENCE_SECONDS": "5"]),
            5
        )
        XCTAssertEqual(
            ProgressSummaryPolicy.silence(environment: ["RC2_PROGRESS_SUMMARY_SILENCE_SECONDS": "-1"]),
            ProgressSummaryPolicy.defaultSilence
        )
        #endif
        XCTAssertEqual(ProgressSummaryPolicy.silence(environment: [:]), ProgressSummaryPolicy.defaultSilence)
    }
}

/// The cheap model sees a bounded, id-free window of work in the user's language.
final class ProgressSummaryPromptBuilderTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func item(_ id: String, _ summary: String, type: AssistantItemType = .commandExecution) -> AssistantItem {
        AssistantItem(
            id: id, turnId: "t", type: type, state: .completed,
            summary: summary, startedAtMs: Int64(now.timeIntervalSince1970 * 1_000)
        )
    }

    func test_keepsOnlyTheNewestFortyEvents() {
        let items = (1...50).map { index in
            item("item-\(index)", index == 1 ? "OLDEST-MARKER" : (index == 50 ? "NEWEST-MARKER" : "step \(index)"))
        }
        let prompt = ProgressSummaryPromptBuilder.build(
            items: items, lastUserMessage: "Please fix the tests.", activeSubagents: []
        )
        XCTAssertFalse(prompt.contains("OLDEST-MARKER"), "only the recent window belongs in the prompt")
        XCTAssertTrue(prompt.contains("NEWEST-MARKER"))
    }

    func test_stripsIdsAndJSON() {
        let uuid = "123e4567-e89b-12d3-a456-426614174000"
        let items = [item("x", #"Read {"file_path":"/secret/a.swift","id":"\#(uuid)"}"#)]
        let prompt = ProgressSummaryPromptBuilder.build(
            items: items, lastUserMessage: "Run the tests.", activeSubagents: []
        )
        for forbidden in [uuid, "file_path", "/secret/a.swift", "{"] {
            XCTAssertFalse(prompt.contains(forbidden), "\(forbidden) must never reach the model")
        }
    }

    func test_promptIsBoundedToSixKilobytes() {
        let items = (1...40).map { item("\($0)", String(repeating: "wide work ", count: 400)) }
        let prompt = ProgressSummaryPromptBuilder.build(
            items: items, lastUserMessage: "Keep going.", activeSubagents: []
        )
        XCTAssertLessThanOrEqual(prompt.utf8.count, ProgressSummaryPromptBuilder.maxBytes)
    }

    func test_writeInTheLanguageOfTheLatestUserMessage() {
        let prompt = ProgressSummaryPromptBuilder.build(
            items: [item("x", "Ran tests")],
            lastUserMessage: "Preciso que você rode os testes e me diga o que aconteceu agora, por favor.",
            activeSubagents: []
        )
        XCTAssertTrue(prompt.contains("Portuguese"), "the model must answer in the user's language")
    }

    func test_namesActiveSubagents() {
        let prompt = ProgressSummaryPromptBuilder.build(
            items: [item("x", "Ran tests")],
            lastUserMessage: "Run the tests.",
            activeSubagents: ["Checking the parser"]
        )
        XCTAssertTrue(prompt.contains("Checking the parser"))
    }
}

private struct FailingSummaryWriter: ProgressSummaryWriting {
    func summarize(route: TitioVoiceRoute, prompt: String, timeout: TimeInterval) async throws -> String {
        throw TitioVoiceError.failed("test failure")
    }
}

private struct FixedSummaryWriter: ProgressSummaryWriting {
    let text: String

    func summarize(route: TitioVoiceRoute, prompt: String, timeout: TimeInterval) async throws -> String {
        text
    }
}

final class AgentProgressSummarizerTests: XCTestCase {
    private let route = TitioVoiceRoute(
        provider: .claude, binaryPath: "/usr/bin/false", model: "haiku",
        environment: [:], runAsUser: nil
    )

    func test_failureKeepsDeterministicEventSummary() async {
        let now = Date()
        let item = AssistantItem(
            id: "c", turnId: "t", type: .commandExecution, state: .streaming,
            startedAtMs: Int64(now.addingTimeInterval(-300).timeIntervalSince1970 * 1_000)
        )
        let fallback = AgentProgressSummary.make(items: [item], now: now, activeSubagents: 0)
        XCTAssertNotNil(fallback, "the fixture must produce the deterministic sentence")

        let summarizer = AgentProgressSummarizer(writer: FailingSummaryWriter())
        let result = await summarizer.summarize(route: route, prompt: "prompt", fallback: fallback, now: now)
        XCTAssertEqual(result?.source, .events)
        XCTAssertEqual(result?.text, fallback)
    }

    func test_successIsTheModelText() async {
        let summarizer = AgentProgressSummarizer(writer: FixedSummaryWriter(text: "The agent is running the tests now."))
        let result = await summarizer.summarize(route: route, prompt: "prompt", fallback: "fallback", now: Date())
        XCTAssertEqual(result?.source, .model)
        XCTAssertEqual(result?.text, "The agent is running the tests now.")
    }

    func test_noRouteFallsBackToEvents() async {
        let summarizer = AgentProgressSummarizer(writer: FixedSummaryWriter(text: "Should not run."))
        let result = await summarizer.summarize(route: nil, prompt: "prompt", fallback: "fallback", now: Date())
        XCTAssertEqual(result?.source, .events)
        XCTAssertEqual(result?.text, "fallback")
    }

    func test_cheapModelPerProvider() {
        XCTAssertEqual(AgentProgressSummarizer.cheapModel(for: .distill), "claude/claude-haiku-5-5")
        XCTAssertEqual(AgentProgressSummarizer.cheapModel(for: .claude), "haiku")
        XCTAssertEqual(AgentProgressSummarizer.cheapModel(for: .codex), "gpt-5.4-mini")
        XCTAssertEqual(AgentProgressSummarizer.cheapModel(for: .grok), "grok-4.7-build-fast")
    }

    func test_routeOverridesTheThreadModelOnly() {
        let request = AgentRunRequest(
            threadId: AgentThreadID(),
            provider: .claude,
            model: "claude-opus-expensive",
            cwd: "/tmp",
            prompt: "hello",
            providerBinary: "/usr/bin/false"
        )
        let route = AgentProgressSummarizer.route(for: request)
        XCTAssertEqual(route?.model, "haiku")
        XCTAssertEqual(route?.binaryPath, "/usr/bin/false")
        XCTAssertEqual(route?.provider, .claude)
    }

    func test_wirePayloadHasTextTimeAndSource() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let result = AgentProgressSummaryResult(text: "Running tests.", generatedAt: date, source: .model)
        let json = AgentProgressSummarizer.payloadJSON(result)
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        )
        let summary = try XCTUnwrap(object["progress_summary"] as? [String: Any])
        XCTAssertEqual(summary["text"] as? String, "Running tests.")
        XCTAssertEqual(summary["source"] as? String, "model")
        XCTAssertEqual(
            (summary["generated_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) },
            date
        )

        // The exact event carries the same payload for the iPhone to fold.
        let event = AssistantEvent.providerRuntime(ProviderRuntimeEvent(
            provider: .distill, source: "host", method: "_remotecode/progress_summary",
            payloadJSON: json, receivedAtMs: 1
        ))
        let encoded = try JSONEncoder().encode(event)
        let wire = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(wire.contains("remotecode"))
        XCTAssertTrue(wire.contains("progress_summary"))
        XCTAssertTrue(wire.contains("model"))
    }
}

/// The coordinator gate must not spend a paid model call while the reply is
/// still streaming: a stalled provider is not a quiet run.
final class AgentProgressRunStateStreamingTests: XCTestCase {
    func test_streamingProseBlocksSummaryUntilFinished() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let request = AgentRunRequest(
            threadId: AgentThreadID(), provider: .distill, model: "test", cwd: "/tmp", prompt: "probe", environment: [:]
        )
        let state = AgentProgressRunState(request: request, runStartedAt: t0)
        let policy = ProgressSummaryPolicy()
        state.record(.itemStarted(item: AssistantItem(
            id: "p", turnId: "t", type: .assistantMessage, state: .streaming,
            body: "Resumed.", startedAtMs: Int64(t0.timeIntervalSince1970 * 1_000)
        )), now: t0)

        XCTAssertNil(
            state.beginSummary(now: t0.addingTimeInterval(200), policy: policy, enabled: true),
            "the provider stalled mid-sentence; the reply is not finished, so no summary"
        )

        state.record(.itemCompleted(itemId: "p", finalState: .completed), now: t0.addingTimeInterval(10))
        XCTAssertNotNil(
            state.beginSummary(now: t0.addingTimeInterval(200), policy: policy, enabled: true),
            "once the reply finished and stayed quiet 120 s, the summary gate opens"
        )
    }
}
