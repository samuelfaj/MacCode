import XCTest
import CoreModel
import Persistence
@testable import AppShell

@MainActor
final class ConfigureAgentThreadModelSelectionTests: XCTestCase {
    private func fixture() throws -> (root: URL, context: AppContext, router: AppCommandRouter) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConfigureAgentThreadModelSelectionTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let context = try AppContext(channel: .debug, appSupportOverride: root.appendingPathComponent("support").path, performLaunchRunReconciliation: false)
        let router = AppCommandRouter(context: context)
        context.router = router
        return (root, context, router)
    }

    private func storedDistillThread() -> AgentThread {
        AgentThread(
            title: "Distill",
            provider: .distill,
            model: "test",
            modelSelection: AgentModelSelection(
                provider: .distill,
                modelId: "test",
                distillMainEffortSelection: .fixed(.high),
                distillReasoningEffortSelection: .fixed(.low),
                distillExecutionMode: .x100
            )
        )
    }

    func test_configureWithoutModelSelectionKeepsStoredDistillModeAndPins() throws {
        // WHY: approvals and remote sends that only carry a permission mode must not
        // silently reset the user's Distill mode or effort pins for the next run.
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thread = storedDistillThread()
        try f.context.threadRepo.upsert(thread)

        _ = try f.router.configureAgentThread(
            thread: thread.id, provider: nil, model: nil,
            permissionMode: .autoAcceptEdits, reasoningEffort: nil, modelSelection: nil
        )

        let reread = try f.context.threadRepo.threadWithoutRouting(of: thread.id)
        let stored = try XCTUnwrap(reread).modelSelection
        XCTAssertEqual(stored.distillExecutionMode, .x100)
        XCTAssertEqual(stored.distillMainEffortSelection, .fixed(.high))
        XCTAssertEqual(stored.distillReasoningEffortSelection, .fixed(.low))
    }

    func test_configureWithExplicitModelSelectionReplacesStoredDistillState() throws {
        // WHY: a client that sends a full selection chose these values; they must win
        // over the stored ones, so the picker can still change the mode.
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let thread = storedDistillThread()
        try f.context.threadRepo.upsert(thread)

        _ = try f.router.configureAgentThread(
            thread: thread.id, provider: nil, model: nil,
            permissionMode: nil, reasoningEffort: nil,
            modelSelection: AgentModelSelection(provider: .distill, modelId: "test", distillExecutionMode: .auto)
        )

        let reread = try f.context.threadRepo.threadWithoutRouting(of: thread.id)
        let stored = try XCTUnwrap(reread).modelSelection
        XCTAssertEqual(stored.distillExecutionMode, .auto)
        XCTAssertNil(stored.distillMainEffortSelection)
        XCTAssertNil(stored.distillReasoningEffortSelection)
    }
}
