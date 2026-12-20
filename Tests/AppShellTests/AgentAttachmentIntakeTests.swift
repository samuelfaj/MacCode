import XCTest
import Foundation
import AgentRuntime
import CoreModel
@testable import Persistence
@testable import Surfaces
@testable import AppShell

@MainActor
final class AgentAttachmentIntakeTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AgentProvider.selectableForTesting = AgentProvider.allCases
    }

    override class func tearDown() {
        AgentProvider.selectableForTesting = nil
        super.tearDown()
    }

    private func supportedSnapshot(_ provider: AgentProvider, id: String = "attach-capable") -> AgentProviderSnapshot {
        AgentProviderSnapshotFactory.snapshot(
            provider: provider,
            models: [AgentModelDescriptor(id: "attach-model", label: "Attach Model", provider: provider)],
            binaryPath: "/usr/bin/true",
            authenticated: true,
            id: id,
            interactionModesOverride: [.default, .plan],
            permissionModesOverride: AgentPermissionMode.allCases,
            capabilitiesOverride: AgentProviderCapabilities(
                supportsAttachments: true,
                supportedAttachmentKinds: [.file, .image],
                supportedAttachmentMediaTypes: ["*/*", "image/png", "image/jpeg"],
                supportsApprovals: true,
                supportsUserInput: true,
                supportsStreaming: true
            )
        )
    }

    private func unsupportedSnapshot(_ provider: AgentProvider, id: String = "no-attachments") -> AgentProviderSnapshot {
        AgentProviderSnapshotFactory.snapshot(
            provider: provider,
            models: [AgentModelDescriptor(id: "no-attach-model", label: "No Attach", provider: provider)],
            binaryPath: "/usr/bin/true",
            authenticated: true,
            id: id,
            interactionModesOverride: [.default, .plan],
            permissionModesOverride: AgentPermissionMode.allCases,
            capabilitiesOverride: .conservative
        )
    }

    private func writeFile(_ name: String, contents: String, in root: URL) throws -> String {
        let url = root.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    func test_attachmentIntakeDedupesBySHA256_evenWhenPathsDiffer() throws {
        // WHY: deduplication is content-based. Two picker paths with identical
        // bytes must produce one chip; path-only dedup stacked duplicates in Bot Desk.
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("rc-intake-dedupe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let a = try writeFile("a.txt", contents: "same bytes", in: root)
        let b = try writeFile("b.txt", contents: "same bytes", in: root)
        let store = AgentAttachmentStore(root: root.appendingPathComponent("store", isDirectory: true))
        let snapshot = supportedSnapshot(.claude)

        let first = AgentAttachmentIntake.stage(
            paths: [a],
            existing: [],
            snapshot: snapshot,
            permissionMode: .fullAccess,
            interactionMode: .default,
            store: store
        )
        XCTAssertNil(first.error)
        XCTAssertEqual(first.attachments.count, 1)

        let second = AgentAttachmentIntake.stage(
            paths: [b],
            existing: first.attachments,
            snapshot: snapshot,
            permissionMode: .fullAccess,
            interactionMode: .default,
            store: store
        )
        XCTAssertNil(second.error)
        XCTAssertEqual(second.attachments.count, 1, "identical content at a different path must not stack")
        XCTAssertNotEqual(a, b)
        XCTAssertNotNil(second.attachments.first?.sha256)
        XCTAssertTrue(second.attachments.first?.path.hasPrefix(store.root.path) == true)
    }

    func test_unsupportedProviderReportsSameTypedError_forThreadAndBotDesk() throws {
        // WHY: Bot Desk must reject exactly what Agent App rejects with the same
        // provider-preflight error, instead of silently staging a file the run cannot send.
        let directory = LightweightBotTestContext.makeDirectory(prefix: "rc-intake-parity")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let file = try writeFile("blocked.txt", contents: "nope", in: URL(fileURLWithPath: directory, isDirectory: true))

        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let vm = BotsViewModel(context: context)
        let bot = try vm.create(name: "Piper", title: "Scout")
        vm.openDesk(bot)
        let provider = vm.deskRouting.provider
        let snapshot = unsupportedSnapshot(provider)
        vm.replaceProvidersForTests([snapshot])
        vm.deskRouting.providerInstanceID = snapshot.id
        vm.deskRouting.permissionMode = .fullAccess
        vm.addAttachments([file])

        let expected = String(describing: AgentProviderRunPreflightError.attachmentsUnsupported(snapshot.displayName))
        XCTAssertEqual(vm.errorMessage, expected)
        XCTAssertTrue(vm.attachments.isEmpty, "a rejected attachment must not appear as a chip")

        let (threadVM, _) = try makeThreadViewModel(directory: directory)
        threadVM.provider = provider
        threadVM.providerInstanceId = snapshot.id
        threadVM.providerSnapshots = [snapshot]
        threadVM.permissionMode = .fullAccess
        threadVM.interactionMode = .default
        threadVM.addAttachments([file])

        XCTAssertEqual(threadVM.statusMessage, expected)
        XCTAssertEqual(vm.errorMessage, threadVM.statusMessage,
                       "thread and Bot Desk must surface the same typed preflight error")
        XCTAssertTrue(threadVM.attachments.isEmpty)
    }

    func test_botDeskStagesAttachmentsWhenProviderSupportsThem_andDedupesByContent() throws {
        // WHY: after routing Bots through the shared intake, a capable provider
        // still stages real files and collapses duplicate content into one chip.
        let directory = LightweightBotTestContext.makeDirectory(prefix: "rc-intake-bot")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let vm = BotsViewModel(context: context)
        let bot = try vm.create(name: "Piper", title: "Scout")
        vm.openDesk(bot)
        let provider = vm.deskRouting.provider
        let snapshot = supportedSnapshot(provider)
        vm.replaceProvidersForTests([snapshot])
        vm.deskRouting.providerInstanceID = snapshot.id
        vm.deskRouting.permissionMode = .fullAccess

        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let a = try writeFile("one.txt", contents: "duplicate", in: root)
        let b = try writeFile("two.txt", contents: "duplicate", in: root)
        vm.addAttachments([a, b])

        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(vm.attachments.count, 1)
        XCTAssertNotEqual(vm.attachments.first?.path, a)
        XCTAssertNotNil(vm.attachments.first?.sha256)
    }

    private func makeThreadViewModel(directory: String) throws -> (AgentAppViewModel, AgentThreadRepository) {
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: directory).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let coordinator = AgentRunCoordinator(
            runRepo: runRepo,
            messageRepo: messageRepo,
            threadRepo: threadRepo,
            providers: [
                .codex: FakeProviderRunner(provider: .codex),
                .claude: FakeProviderRunner(provider: .claude),
                .distill: FakeProviderRunner(provider: .distill)
            ]
        )
        let vm = AgentAppViewModel(
            workspaceID: WorkspaceID(),
            cwd: directory,
            coordinator: coordinator,
            threadRepo: threadRepo,
            messageRepo: messageRepo,
            attachmentStore: AgentAttachmentStore(
                root: URL(fileURLWithPath: directory).appendingPathComponent("agent-attachments")
            )
        )
        return (vm, threadRepo)
    }
}

private enum LightweightBotTestContext {
    static func makeDirectory(prefix: String) -> String {
        let directory = NSTemporaryDirectory() + "\(prefix)-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        return directory
    }
}
