import XCTest
@testable import SocketServer
import CoreModel

@MainActor
final class BotAgentAttachmentImportRPCAdmissionTests: XCTestCase {
    func test_agentAttachmentImportRejectsMixedAndMissingTargetForms() async {
        // WHY: the RPC accepts exactly one target form; a mixed request must
        // fail closed instead of guessing whether the Bot or workspace wins.
        let router = FakeRouter()
        let dispatcher = JSONRPCDispatcher(router: router)
        let botID = UUID().uuidString
        let combined = await dispatcher.dispatch(JSONRPCRequest(jsonrpc: "2.0", id: .number(1), method: "agent.attachment.import", params: [
            "workspace_id": .string(UUID().uuidString),
            "relative_path": .string("notes.txt"),
            "bot_id": .string(botID),
            "root_handle": .string("root"),
            "handle": .string("file"),
        ]))
        XCTAssertEqual(combined.error?.code, -32602)
        let neither = await dispatcher.dispatch(JSONRPCRequest(jsonrpc: "2.0", id: .number(2), method: "agent.attachment.import", params: [:]))
        XCTAssertEqual(neither.error?.code, -32602)
        let partialBot = await dispatcher.dispatch(JSONRPCRequest(jsonrpc: "2.0", id: .number(3), method: "agent.attachment.import", params: [
            "bot_id": .string(botID),
            "root_handle": .string("root"),
        ]))
        XCTAssertEqual(partialBot.error?.code, -32602)
        XCTAssertTrue(router.botImportCalls.isEmpty, "rejected forms must never reach the router")
    }

    func test_agentAttachmentImportBotFormRoutesToBotImportWithWorkspaceResultKeys() async {
        // WHY: Bot callers post the Bot target form; paired clients read the
        // same result shape as the workspace form.
        let router = FakeRouter()
        let dispatcher = JSONRPCDispatcher(router: router)
        let botID = UUID().uuidString
        let bot = await dispatcher.dispatch(JSONRPCRequest(jsonrpc: "2.0", id: .number(1), method: "agent.attachment.import", params: [
            "bot_id": .string(botID),
            "root_handle": .string("root"),
            "handle": .string("file"),
        ]))
        XCTAssertNil(bot.error)
        XCTAssertEqual(router.botImportCalls.count, 1)
        XCTAssertEqual(router.botImportCalls.first?.0.value.uuidString.lowercased(), botID.lowercased())
        XCTAssertEqual(router.botImportCalls.first?.1, "root")
        XCTAssertEqual(router.botImportCalls.first?.2, "file")
        let workspace = await dispatcher.dispatch(JSONRPCRequest(jsonrpc: "2.0", id: .number(2), method: "agent.attachment.import", params: [
            "workspace_id": .string(UUID().uuidString),
            "relative_path": .string("notes.txt"),
        ]))
        XCTAssertNil(workspace.error)
        let botKeys = Set((bot.result?.objectValue ?? [:]).keys)
        let workspaceKeys = Set((workspace.result?.objectValue ?? [:]).keys)
        XCTAssertEqual(botKeys, workspaceKeys)
    }

    func test_agentAttachmentImportContractAdmitsEitherFormAndRejectsMalformed() {
        // WHY: syntax preflight must admit both documented target forms and
        // reject malformed shapes before the dispatcher runs.
        let botID = UUID().uuidString
        let workspaceID = UUID().uuidString
        XCTAssertNoThrow(try HostMutationContract.preflight(method: "agent.attachment.import", params: [
            "workspace_id": .string(workspaceID), "relative_path": .string("notes.txt"),
        ]))
        XCTAssertNoThrow(try HostMutationContract.preflight(method: "agent.attachment.import", params: [
            "bot_id": .string(botID), "root_handle": .string("root"), "handle": .string("file"),
        ]))
        XCTAssertThrowsError(try HostMutationContract.preflight(method: "agent.attachment.import", params: [
            "relative_path": .string("notes.txt"),
        ]))
        XCTAssertThrowsError(try HostMutationContract.preflight(method: "agent.attachment.import", params: [
            "bot_id": .string(botID), "root_handle": .bool(true),
        ]))
        XCTAssertThrowsError(try HostMutationContract.preflight(method: "agent.attachment.import", params: [
            "bot_id": .string(botID), "root_handle": .string(""), "handle": .string("file"),
        ]))
        XCTAssertThrowsError(try HostMutationContract.preflight(method: "agent.attachment.import", params: [
            "bot_id": .string(botID), "root_handle": .string("root"), "handle": .number(1),
        ]))
    }
}
