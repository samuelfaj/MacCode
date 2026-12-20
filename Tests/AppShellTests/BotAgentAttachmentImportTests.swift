import XCTest
@testable import AppShell
@testable import CoreModel
@testable import SocketServer
import Persistence

@MainActor
final class BotAgentAttachmentImportTests: XCTestCase {
    private func make() throws -> (AppContext, AppCommandRouter) {
        let dir = NSTemporaryDirectory() + "RC2BotAttachmentImport-" + UUID().uuidString
        let ctx = try AppContext(channel: .debug, appSupportOverride: dir)
        let router = AppCommandRouter(context: ctx)
        ctx.router = router
        return (ctx, router)
    }

    private func createBot(_ ctx: AppContext, files: [String: String]) throws -> (BotID, URL) {
        let bot = try ctx.botStore.create(name: "Piper", title: "Scout", description: "", provider: .claude)
        let home = BotHome(appSupportDirectory: ctx.appSupportDirectory, bot: bot)
        try FileManager.default.createDirectory(at: home.root, withIntermediateDirectories: true)
        for (name, text) in files {
            try text.write(to: home.root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        return (bot.id, home.root)
    }

    private func listHandles(
        router: AppCommandRouter,
        botID: BotID
    ) async throws -> (root: String, files: [String: String]) {
        let listed = try await router.dispatchPairedBotRemote(method: "bot.files.list", params: [
            "bot_id": .string(botID.value.uuidString),
            "host_id": .string("host-a"),
        ])
        let root = try XCTUnwrap(listed.objectValue?["root_handle"]?.stringValue)
        var handles: [String: String] = [:]
        for entry in listed.objectValue?["entries"]?.arrayValue ?? [] {
            guard let path = entry.objectValue?["path"]?.stringValue,
                  let handle = entry.objectValue?["handle"]?.stringValue else { continue }
            handles[path] = handle
        }
        return (root, handles)
    }

    private func resultKeys(_ result: AgentAttachmentUploadResult) throws -> Set<String> {
        let data = try JSONEncoder().encode(result)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return Set(object.keys)
    }

    func test_botFormImportStagesBotFileUnderComposerPathsWithWorkspaceFormShape() async throws {
        // WHY: iOS imports a Bot thread's Mac file through agent.attachment.import;
        // the Bot form must hand the agent a readable composer host path and keep
        // the exact result contract the workspace form already returns.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RC2BotImportWS-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (ctx, router) = try make()
        let ws = try router.createWorkspace(name: "w", cwd: dir.path)
        try "workspace bytes".write(to: dir.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let (botID, _) = try createBot(ctx, files: ["report.md": "bot report"])
        let handles = try await listHandles(router: router, botID: botID)

        let workspace = try await router.importAgentAttachment(workspace: ws.id, relativePath: "notes.txt")
        let bot = try await router.importBotAgentAttachment(
            botID: botID,
            rootHandle: handles.root,
            handle: try XCTUnwrap(handles.files["report.md"])
        )

        let storeRoot = ctx.appSupportDirectory
            .appendingPathComponent("agent-attachments", isDirectory: true)
            .resolvingSymlinksInPath()
        let insertion = URL(fileURLWithPath: bot.composerInsertionText).resolvingSymlinksInPath()
        XCTAssertTrue(
            insertion.path.hasPrefix(storeRoot.appendingPathComponent("composer-paths").path + "/"),
            "Bot composer text must be a composer-paths hardlink, got \(bot.composerInsertionText)"
        )
        XCTAssertEqual(insertion.lastPathComponent, "report.md")
        XCTAssertEqual(try String(contentsOf: insertion), "bot report")
        XCTAssertEqual(bot.displayName, "report.md")
        XCTAssertEqual(bot.sizeBytes, 10)
        XCTAssertEqual(
            workspace.composerInsertionText,
            dir.resolvingSymlinksInPath().appendingPathComponent("notes.txt").path
        )
        XCTAssertEqual(
            try resultKeys(bot),
            try resultKeys(workspace),
            "Bot and workspace imports must return the same key set"
        )
    }

    func test_botFormImportRejectsMissingHandleSymlinkEscapeAndRootHandle() async throws {
        // WHY: the Bot import must reuse the Bot file authority's containment and
        // opaque-handle checks; a forged handle, a root handle, or a symlink that
        // leaves the Bot home must never expose a host file to the composer.
        let (ctx, router) = try make()
        let (botID, home) = try createBot(ctx, files: ["report.md": "bot report"])
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("RC2BotOutside-\(UUID().uuidString).txt")
        try "secret".write(to: outside, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent("escape.md"),
            withDestinationURL: outside
        )
        let handles = try await listHandles(router: router, botID: botID)

        XCTAssertNil(
            handles.files["escape.md"],
            "a symlink escaping the Bot home must never receive an importable handle"
        )
        for (label, handle, code) in [
            ("missing handle", "forged-handle", -32602),
            ("root handle is not a file", handles.root, -32084),
            ("path escape", "../outside.txt", -32602),
        ] {
            do {
                _ = try await router.importBotAgentAttachment(
                    botID: botID, rootHandle: handles.root, handle: handle
                )
                XCTFail("\(label) must be rejected")
            } catch {
                XCTAssertEqual((error as? JSONRPCError)?.code, code, label)
            }
        }
    }

    func test_botFormImportMapsAuthorityRejectionToInvalidParams() async throws {
        // WHY: a foreign Bot id or unknown root handle must fail as an RPC
        // invalid-params error, not leak a host path or crash the dispatcher.
        let (ctx, router) = try make()
        let (botID, _) = try createBot(ctx, files: ["report.md": "bot report"])
        let handles = try await listHandles(router: router, botID: botID)
        do {
            _ = try await router.importBotAgentAttachment(
                botID: BotID(),
                rootHandle: handles.root,
                handle: try XCTUnwrap(handles.files["report.md"])
            )
            XCTFail("a handle from another Bot must be rejected")
        } catch {
            XCTAssertEqual((error as? JSONRPCError)?.code, -32044)
        }
    }
}
