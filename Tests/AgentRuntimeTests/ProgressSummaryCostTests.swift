import CoreModel
import Persistence
import XCTest
@testable import AgentRuntime

/// Each progress sentence of a model starts the provider's whole CLI, about ten CPU-seconds with Distill 2.0.97.
final class ProgressSummaryCostTests: XCTestCase {
    private final class QuietRunner: AgentProviderRunner, @unchecked Sendable {
        let provider: AgentProvider = .distill
        private var emit: (@Sendable (AgentRunEvent) -> Void)?
        func listModels() async -> [AgentModelDescriptor] { [] }
        func startRun(
            _ request: AgentRunRequest,
            onEvent: @escaping @Sendable (AgentRunEvent) -> Void
        ) async throws -> AgentRunHandle {
            emit = onEvent
            onEvent(.status(.running))
            return AgentRunHandle(runId: request.runId, process: nil) {}
        }

        /// A command that has run for five minutes without a word from the agent.
        func work() {
            emit?(.event(.itemStarted(item: AssistantItem(
                id: "tests", turnId: "turn", type: .commandExecution, state: .streaming, summary: "swift test",
                startedAtMs: Int64(Date().addingTimeInterval(-300).timeIntervalSince1970 * 1_000)
            ))))
        }
    }

    private final class Summaries: AgentRunObserver, @unchecked Sendable {
        private let lock = NSLock()
        private var payloads: [[String: Any]] = []
        var all: [[String: Any]] { lock.withLock { payloads } }
        func runCoordinator(_ c: AgentRunCoordinator, didReceive event: AssistantEvent, run: AgentRunID, threadId: AgentThreadID) {
            guard case .providerRuntime(let runtime) = event, runtime.method == "_remotecode/progress_summary",
                  let payload = try? JSONSerialization.jsonObject(with: Data(runtime.payloadJSON.utf8)) as? [String: Any],
                  let summary = payload["progress_summary"] as? [String: Any] else { return }
            lock.withLock { payloads.append(summary) }
        }
        func runCoordinator(_ c: AgentRunCoordinator, didFinish runId: AgentRunID, threadId: AgentThreadID, status: AgentRunStatus, finalMessage: String?, providerThreadId: String?) {}
        func runCoordinator(_ c: AgentRunCoordinator, didChangeStatus status: AgentRunStatus, runId: AgentRunID, threadId: AgentThreadID) {}
    }

    /// Runs one attempt with a provider CLI that records each of its starts.
    private func attempt(onBattery: Bool, viewed: Bool) async throws -> (starts: Int, summaries: [[String: Any]]) {
        setenv("RC2_PROGRESS_SUMMARY_SILENCE_SECONDS", "0", 1)
        defer { unsetenv("RC2_PROGRESS_SUMMARY_SILENCE_SECONDS") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rc2-summary-cost-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let starts = directory.appendingPathComponent("starts")
        let cli = directory.appendingPathComponent("distill")
        try "#!/bin/sh\necho started >> '\(starts.path)'\necho 'The agent is running the tests.'\n"
            .write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)

        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: directory.path).run()
        let threads = AgentThreadRepository(db: db)
        let thread = AgentThread(title: "t", provider: .distill, model: "m")
        try threads.upsert(thread)
        let runner = QuietRunner()
        let coordinator = AgentRunCoordinator(
            runRepo: AgentRunRepository(db: db), messageRepo: AgentMessageRepository(db: db), threadRepo: threads,
            providerSessionRepo: ProviderSessionRuntimeRepository(db: db), providers: [.distill: runner]
        )
        coordinator.isOnBattery = { onBattery }
        coordinator.isThreadViewed = { $0 == thread.id && viewed }
        let summaries = Summaries()
        coordinator.addObserver(summaries)
        let run = try await coordinator.startRun(AgentRunRequest(
            threadId: thread.id, provider: .distill, model: "m", cwd: directory.path, prompt: "run the tests",
            providerBinary: cli.path, environment: [:]
        ))
        runner.work()
        await coordinator.attemptProgressSummary(runId: run, threadId: thread.id)
        let log = (try? String(contentsOf: starts, encoding: .utf8)) ?? ""
        return (log.split(separator: "\n").count, summaries.all)
    }

    func test_onMainsAViewedConversationGetsTheSentenceOfAModel() async throws {
        let result = try await attempt(onBattery: false, viewed: true)
        XCTAssertEqual(result.starts, 1)
        XCTAssertEqual(result.summaries.map { $0["source"] as? String }, ["model"])
        XCTAssertEqual(result.summaries.first?["text"] as? String, "The agent is running the tests.")
    }

    func test_nobodyLooksAtTheConversation_startsNoProviderProcess() async throws {
        let result = try await attempt(onBattery: false, viewed: false)
        XCTAssertEqual(result.starts, 0)
        XCTAssertTrue(result.summaries.isEmpty)
    }

    func test_onBatteryTheSentenceIsCountedFromTheEvents_startsNoProviderProcess() async throws {
        let result = try await attempt(onBattery: true, viewed: true)
        XCTAssertEqual(result.starts, 0)
        XCTAssertEqual(result.summaries.map { $0["source"] as? String }, ["events"])
        let text = try XCTUnwrap(result.summaries.first?["text"] as? String)
        XCTAssertTrue(text.contains(L("ran %1$@ command", 1)), text)
    }
}
