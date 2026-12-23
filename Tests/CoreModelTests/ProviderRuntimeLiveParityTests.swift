import XCTest
import CoreModel

final class ProviderRuntimeLiveParityTests: XCTestCase {
    private func event(method: String, payload: String) -> ProviderRuntimeEvent {
        ProviderRuntimeEvent(provider: .distill, source: "acp", method: method, payloadJSON: payload, receivedAtMs: 0)
    }

    func test_toolCallArgumentChunkIsRecognizedAndOtherNotificationsAreNot() {
        // WHY: these chunks are dropped before persistence so they stop evicting
        // tool items from the replay window. Dropping a subagent or operation
        // update by mistake would blank the live strip instead.
        let chunk = #"{"sessionId":"s","update":{"arguments_delta":"ls","sessionUpdate":"tool_call_delta_chunk","tool_index":1}}"#
        XCTAssertTrue(event(method: "_x.ai/session_notification", payload: chunk).isToolCallArgumentChunk)
        XCTAssertTrue(event(method: "x.ai/session_notification", payload: chunk).isToolCallArgumentChunk)

        let subagent = #"{"sessionId":"s","update":{"sessionUpdate":"subagent_progress","subagent_id":"a"}}"#
        XCTAssertFalse(event(method: "_x.ai/session_notification", payload: subagent).isToolCallArgumentChunk)
        let quoted = #"{"sessionId":"s","update":{"sessionUpdate":"response_completed","text":"tool_call_delta_chunk"}}"#
        XCTAssertFalse(event(method: "_x.ai/session_notification", payload: quoted).isToolCallArgumentChunk,
                       "a body mentioning the name is not a chunk")
        XCTAssertFalse(event(method: "_remotecode/operation", payload: chunk).isToolCallArgumentChunk)
    }

    func test_liveStatusCarrierMatchesTheStripMethods() {
        XCTAssertTrue(ProviderRuntimeEvent.isLiveStatusCarrier(method: "_remotecode/operation"))
        XCTAssertTrue(ProviderRuntimeEvent.isLiveStatusCarrier(method: "remotecode/guest_stage"))
        XCTAssertTrue(ProviderRuntimeEvent.isLiveStatusCarrier(method: "_x.ai/session_notification"))
        XCTAssertTrue(ProviderRuntimeEvent.isLiveStatusCarrier(method: "subagent_spawned"))
        XCTAssertFalse(ProviderRuntimeEvent.isLiveStatusCarrier(method: "available_commands_update"))
        XCTAssertFalse(ProviderRuntimeEvent.isLiveStatusCarrier(method: "_x.ai/mcp/server_status"))
    }

    func test_reasoningSignatureIsLeftOutAndNothingElseIs() throws {
        // WHY: the signature is the provider's encrypted copy of its reasoning. It does not compress, nobody reads it
        // here, and it was most of what a phone downloaded each time it opened a conversation.
        let stored = event(method: "_x.ai/session_notification", payload:
            #"{"sessionId":"s","update":{"sessionUpdate":"response_completed","signature":"EqoB","text":"a \"signature\" b","usage":{"input":1}}}"#)
        let sent = stored.withoutReasoningSignature()
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(sent.payloadJSON.utf8)) as? [String: Any])
        let update = try XCTUnwrap(payload["update"] as? [String: Any])
        XCTAssertNil(update["signature"])
        XCTAssertEqual(update["text"] as? String, #"a "signature" b"#)
        XCTAssertEqual((update["usage"] as? [String: Int])?["input"], 1)
        XCTAssertEqual(payload["sessionId"] as? String, "s")
        XCTAssertEqual(sent.id, stored.id, "the phone matches a replayed event to the live one by its id")

        let other = event(method: "_x.ai/session_notification", payload: #"{"update":{"sessionUpdate":"subagent_progress","note":"\"signature\""}}"#)
        XCTAssertEqual(other.withoutReasoningSignature(), other)
    }
}
