import XCTest
import RemoteCodeTreaty
import CoreModel
import Persistence
@testable import SocketServer

/// WHY: the iPhone fetches screenshot thumbnails with a read-scoped device
/// (and inside its read-only batch), and only on hosts that advertise the
/// RPC; it must never be a ledger mutation, or a viewer would need write access.
final class AgentAttachmentGetRPCAdmissionTests: XCTestCase {
    func test_getIsReadScopedBatchableAndNotAMutation() {
        XCTAssertTrue(JSONRPCDispatcher.isReadOnlyBatchMethod("agent.attachment.get"))
        XCTAssertEqual(JSONRPCDispatcher.requiredCapability(for: "agent.attachment.get"), "read")
        XCTAssertFalse(JSONRPCDispatcher.hostMutationMethods.contains("agent.attachment.get"))
        XCTAssertEqual(AgentAttachmentGet.method, "agent.attachment.get")
    }

    /// Deliberate scope decision: a read-only device may download attachment
    /// bytes (screenshots and files on threads it can already read) without
    /// `file`, while every other host file stays behind `file`.
    func test_readScopeIncludesAttachmentBytesButNotHostFiles() {
        XCTAssertTrue(JSONRPCDispatcher.isAuthorized(method: "agent.attachment.get", grantedCapabilities: "read"))
        XCTAssertFalse(JSONRPCDispatcher.isAuthorized(method: "agent.attachment.get", grantedCapabilities: "file"))
        XCTAssertFalse(JSONRPCDispatcher.isAuthorized(method: "fs.workspace.read", grantedCapabilities: "read"))
    }

    @MainActor
    func test_capabilitiesAdvertiseAttachmentGetOnBothAuthorities() async throws {
        let payload = DirectHTTPServer.capabilitiesProjection(loopbackOnly: false)
            .authenticatedPayload(serverID: "host-1", bootEpoch: 42)
        let capabilities = try XCTUnwrap(payload["capabilities"] as? [String: Any])
        let agent = try XCTUnwrap(capabilities["agent"] as? [String: Any])
        XCTAssertEqual(agent["attachment_get_v1"] as? Bool, true)
        let decoded = try JSONDecoder().decode(
            HostCapabilities.Agent.self,
            from: JSONSerialization.data(withJSONObject: agent)
        )
        XCTAssertTrue(decoded.attachmentGetV1, "the treaty type the iPhone gates on reads the same flag")

        let response = await JSONRPCDispatcher(router: FakeRouter()).dispatch(JSONRPCRequest(
            jsonrpc: "2.0", id: .number(1), method: "system.capabilities", params: nil
        ))
        XCTAssertEqual(response.result?.objectValue?["agent"]?.objectValue?["attachment_get_v1"], .bool(true))
    }

    func test_olderHostWithoutFlagDecodesAsUnsupported() throws {
        let decoded = try JSONDecoder().decode(
            HostCapabilities.Agent.self,
            from: Data(#"{"providers":["codex"],"supports_stream_events":true,"supports_resume":true}"#.utf8)
        )
        XCTAssertFalse(decoded.attachmentGetV1)
    }

    func test_errorKindsMapFromTheirDomain() {
        func kind(_ code: Int, _ value: String) -> RemoteCodeError.Kind {
            RemoteCodeError(code: code, message: "", data: .object([
                "domain": .string("attachment"), "kind": .string(value),
            ])).kind
        }
        XCTAssertEqual(kind(AgentAttachmentGetWire.notFoundCode, "not_found"), .attachmentNotFound)
        XCTAssertEqual(kind(AgentAttachmentGetWire.tooLargeCode, "too_large"), .attachmentTooLarge)
        XCTAssertEqual(kind(AgentAttachmentGetWire.unavailableCode, "unavailable"), .attachmentUnavailable)
    }

    /// An `rpc.batch` error item has no `data`, so the code alone must still
    /// tell the phone "too large" apart from "gone" for a batched thumbnail.
    func test_errorKindsMapFromCodeAloneWithoutData() {
        func kind(_ code: Int) -> RemoteCodeError.Kind {
            RemoteCodeError(code: code, message: "", data: nil).kind
        }
        XCTAssertEqual(kind(AgentAttachmentGetWire.notFoundCode), .attachmentNotFound)
        XCTAssertEqual(kind(AgentAttachmentGetWire.tooLargeCode), .attachmentTooLarge)
        XCTAssertEqual(kind(AgentAttachmentGetWire.unavailableCode), .attachmentUnavailable)
    }

    func test_paramsClampToCeilingAndPixelRange() throws {
        let base: [String: JSONValue] = [
            "thread_id": .string(UUID().uuidString),
            "message_id": .string(UUID().uuidString),
            "attachment_id": .string("abc"),
        ]
        let defaults = try AgentAttachmentGetWire.request(from: base)
        XCTAssertNil(defaults.thumbnailMaxPixels, "no thumbnail unless asked")
        XCTAssertEqual(defaults.maxBytes, AgentAttachmentGetWire.maxBytesCeiling)

        var asked = base
        asked["thumbnail"] = .bool(true)
        asked["thumbnail_max_pixels"] = .number(100_000)
        asked["max_bytes"] = .number(Double(AgentAttachmentGetWire.maxBytesCeiling * 10))
        let clamped = try AgentAttachmentGetWire.request(from: asked)
        XCTAssertEqual(clamped.thumbnailMaxPixels, AgentAttachmentGetWire.thumbnailMaxPixelsRange.upperBound)
        XCTAssertEqual(clamped.maxBytes, AgentAttachmentGetWire.maxBytesCeiling)

        asked["thumbnail_max_pixels"] = .number(1)
        XCTAssertEqual(try AgentAttachmentGetWire.request(from: asked).thumbnailMaxPixels,
                       AgentAttachmentGetWire.thumbnailMaxPixelsRange.lowerBound)
        asked.removeValue(forKey: "thumbnail_max_pixels")
        XCTAssertEqual(try AgentAttachmentGetWire.request(from: asked).thumbnailMaxPixels,
                       AgentAttachmentGetWire.defaultThumbnailMaxPixels)
    }

    func test_repeatedThumbnailGetReusesTheEncodedReply() throws {
        // WHY: a phone scrolling a thread re-requests the same attachment
        // thumbnail; the verified blob is unchanged, so the JPEG encoding must
        // not be redone for every request.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("attachment-get-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AgentAttachmentStore(root: root)
        let attachment = try store.stage(
            data: Self.onePixelPNG,
            displayName: "shot.png",
            kind: .image,
            mimeType: "image/png"
        )
        let threadID = AgentThreadID()
        let message = AgentMessage(
            threadId: threadID,
            role: .assistant,
            content: "see shot",
            attachments: [attachment]
        )
        let request = try AgentAttachmentGetWire.request(from: [
            "thread_id": .string(threadID.value.uuidString),
            "message_id": .string(message.id.value.uuidString),
            "attachment_id": .string(try XCTUnwrap(attachment.id)),
            "thumbnail": .bool(true),
            "thumbnail_max_pixels": .number(512),
        ])
        AgentAttachmentGetWire.responseCache.reset()

        let first = try AgentAttachmentGetWire.load(request, message: message, store: store)
        let second = try AgentAttachmentGetWire.load(request, message: message, store: store)

        XCTAssertEqual(first, second)
        XCTAssertEqual(AgentAttachmentGetWire.responseCache.hits, 1)
    }

    func test_sameAttachmentOnAForkedMessageEchoesItsOwnIdentity() throws {
        // WHY: forking a thread copies the source message's attachment value.
        // The reply cache is keyed by blob identity, so a hit must not replay
        // the source message's thread_id/message_id on the forked message.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("attachment-get-fork-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AgentAttachmentStore(root: root)
        let attachment = try store.stage(
            data: Self.onePixelPNG,
            displayName: "shot.png",
            kind: .image,
            mimeType: "image/png"
        )
        let attachmentID = try XCTUnwrap(attachment.id)
        let sourceThread = AgentThreadID()
        let sourceMessage = AgentMessage(
            threadId: sourceThread,
            role: .assistant,
            content: "see shot",
            attachments: [attachment]
        )
        let forkedThread = AgentThreadID()
        let forkedMessage = AgentMessage(
            threadId: forkedThread,
            role: .assistant,
            content: "see shot",
            attachments: [attachment]
        )
        let sourceRequest = try AgentAttachmentGetWire.request(from: [
            "thread_id": .string(sourceThread.value.uuidString),
            "message_id": .string(sourceMessage.id.value.uuidString),
            "attachment_id": .string(attachmentID),
            "thumbnail": .bool(true),
        ])
        let forkedRequest = try AgentAttachmentGetWire.request(from: [
            "thread_id": .string(forkedThread.value.uuidString),
            "message_id": .string(forkedMessage.id.value.uuidString),
            "attachment_id": .string(attachmentID),
            "thumbnail": .bool(true),
        ])
        AgentAttachmentGetWire.responseCache.reset()

        let sourceReply = try AgentAttachmentGetWire.load(sourceRequest, message: sourceMessage, store: store)
        let forkedReply = try AgentAttachmentGetWire.load(forkedRequest, message: forkedMessage, store: store)

        XCTAssertEqual(sourceReply.objectValue?["thread_id"]?.stringValue, sourceThread.value.uuidString)
        XCTAssertEqual(forkedReply.objectValue?["thread_id"]?.stringValue, forkedThread.value.uuidString)
        XCTAssertEqual(forkedReply.objectValue?["message_id"]?.stringValue, forkedMessage.id.value.uuidString)
    }

    private static let onePixelPNG = Data(
        base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    )!
}
