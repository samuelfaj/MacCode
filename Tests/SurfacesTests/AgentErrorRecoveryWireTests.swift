import XCTest
import CoreModel
@testable import Surfaces

/// Paired clients (iOS) render the host's recovery action instead of guessing
/// from error text, so the wire value must come from the same classifier the
/// Mac error row uses, and the display text must not leak machine markers.
final class AgentErrorRecoveryWireTests: XCTestCase {
    private let freshSessionError = "[fresh-session:incompatible-history] The model rejected this Distill session's history; Retry starts a new Distill session: Distill ACP RPC error: API error (status 400 Bad Request): Invalid `signature` in `thinking` block"

    func test_wireValue_followsTheMacClassifierForEveryAction() {
        // WHY: an expired login must open sign-in on iOS, not loop Retry.
        XCTAssertEqual(AgentErrorRecoveryAction.pairedWireValue(message: "[auth-required] 401 Unauthorized", recoverable: false), "sign_in")
        // WHY: a broken resume cursor must not be retried on the same session.
        XCTAssertEqual(AgentErrorRecoveryAction.pairedWireValue(message: "Grok ACP session/load failed: session not found", recoverable: false), "start_fresh")
        XCTAssertEqual(AgentErrorRecoveryAction.pairedWireValue(message: "Grok ACP RPC error: rate limit exceeded", recoverable: false), "retry")
        XCTAssertEqual(AgentErrorRecoveryAction.pairedWireValue(message: "anything", recoverable: true), "retry",
                       "a provider-marked recoverable failure stays retryable on iOS like on the Mac")
        XCTAssertNil(AgentErrorRecoveryAction.pairedWireValue(message: "invalid request payload", recoverable: false),
                     "a fatal error must not offer a misleading action on iOS either")
    }

    private let spentRoute = "[retryable:rate-limit] No Distill account can serve this model now (quota used up or unavailable). Choose Auto or another model, or wait for the quota reset: Distill ACP RPC error: Authentication required: No available account route for this session"

    func test_spentAccountRoute_offersRetryAndNoSignIn() {
        // WHY: a used-up quota is not fixed by signing in, but the row had no action at all, also when the
        // cause was a model list that loaded again seconds later. Old stored runs carry the auth tag.
        let stored = "[auth-required] Distill authentication failed: Distill ACP RPC error: Authentication required: No available account route for this session"
        for message in [stored, spentRoute, spentRoute + ": Empath: signed out"] {
            XCTAssertEqual(AgentAppViewModel.errorRecoveryAction(message: message, recoverable: false), .retry, message)
            XCTAssertEqual(AgentErrorRecoveryAction.pairedWireValue(message: message, recoverable: false), "retry", message)
        }
        XCTAssertEqual(AgentAppViewModel.errorRecoveryAction(message: "[auth-required] Distill authentication failed: token expired", recoverable: false), .signIn)
    }

    func test_spentAccountRoute_isShownInPlainWords() {
        // WHY: on 2026-12-23 the row read "[retryable:rate-limit] … Choose Auto … Authentication required" on a
        // thread that already used Auto.
        XCTAssertEqual(
            AgentErrorRecoveryAction.displayText(spentRoute),
            "None of your AI accounts can answer right now. Try again, or check Accounts & Auto in Settings."
        )
        XCTAssertEqual(
            AgentErrorRecoveryAction.displayText(spentRoute + ": chatgpt (default): quota used up, resets 2026-12-26 14:20; me@mail.com: its sign-in could not be renewed; Work: chatgpt/gpt-6.2-sol is not available right now; Old: signed out"),
            """
            None of your AI accounts can answer right now:
            • chatgpt (default): quota used up, resets 2026-12-26 14:20
            • me@mail.com: the sign-in could not be renewed
            • Work: chatgpt/gpt-6.2-sol is not available right now
            • Old: signed out
            """
        )
        XCTAssertEqual(
            AgentErrorRecoveryAction.displayText("x: Selected model has no available account: every account that can run this model has used up its quota"),
            "Every account that can run this model has used up its quota. Choose Auto or another model."
        )
    }

    func test_wireText_keepsTheWordingInstalledIPhonesLookFor() {
        // WHY: released iPhone builds translate this error by its first words.
        XCTAssertTrue(AgentErrorRecoveryAction.wireText(spentRoute)
            .hasPrefix("[retryable:rate-limit] No Distill account can serve this model now"))
        XCTAssertFalse(AgentErrorRecoveryAction.wireText(freshSessionError).contains("[fresh-session:"))
    }

    func test_displayText_hidesEveryMachineTag() {
        for tag in ["[retryable:network]", "[retryable:timeout]", "[auth-required]", "[start-fresh:invalid-resume]", "[Retryable:rate-limit]"] {
            XCTAssertEqual(AgentErrorRecoveryAction.displayText(tag + " Distill request failed: [404] not found"),
                           "Distill request failed: [404] not found", tag)
        }
    }

    func test_freshSessionFailure_isNewSessionOnTheWireButRetryOnTheMac() {
        // WHY: the host already retired the rejected session; iOS must retry on
        // the SAME thread (a bot desk keeps its link), and can say a new session
        // starts. The Mac classifier keeps its Retry for this case.
        XCTAssertEqual(AgentErrorRecoveryAction.pairedWireValue(message: freshSessionError, recoverable: false), "new_session")
        XCTAssertEqual(AgentAppViewModel.errorRecoveryAction(provider: .distill, message: freshSessionError, recoverable: false), .retry)
    }

    func test_displayText_stripsOnlyTheFreshSessionMarker() {
        let shown = AgentErrorRecoveryAction.displayText(freshSessionError)
        XCTAssertFalse(shown.contains("[fresh-session:"), "the machine tag must not be shown to people")
        XCTAssertTrue(shown.hasPrefix("The model rejected this Distill session's history"), shown)
        XCTAssertTrue(shown.hasSuffix("Invalid `signature` in `thinking` block"), "the provider's reason must survive")
        let plain = "Grok ACP RPC error: rate limit exceeded"
        XCTAssertEqual(AgentErrorRecoveryAction.displayText(plain), plain, "text without the marker is unchanged")
        // WHY: the row strips for display only; classification still runs on the
        // raw message, so stripping must never change the action.
        XCTAssertNotEqual(
            AgentErrorRecoveryAction.pairedWireValue(message: shown, recoverable: false),
            AgentErrorRecoveryAction.pairedWireValue(message: freshSessionError, recoverable: false)
        )
    }

    func test_markerCasing_neverChangesTheActionOrLeaksTheTag() {
        // WHY: the classifier lowercases, so a differently cased marker is still
        // a fresh-session failure; the wire and display must agree with it.
        let upper = "[FRESH-SESSION:incompatible-history] rejected"
        XCTAssertEqual(AgentErrorRecoveryAction.pairedWireValue(message: upper, recoverable: false), "new_session")
        XCTAssertEqual(AgentErrorRecoveryAction.displayText(upper), "rejected")
    }

    func test_workLogErrorDetail_hidesTheMarker_otherKindsUnchanged() {
        // WHY: the work log is the second place the Mac shows the error text.
        let error = AssistantWorkActivity(id: "e", kind: .error, title: "Agent error", detail: freshSessionError, createdAtMs: 0)
        let shown = AgentAppView.workLogDetailText(error)
        XCTAssertEqual(shown, AgentErrorRecoveryAction.displayText(freshSessionError))
        XCTAssertFalse(shown?.contains("[fresh-session:") ?? true)
        let tool = AssistantWorkActivity(id: "t", kind: .tool, title: "Ran", detail: "[fresh-session:x] literal", createdAtMs: 0)
        XCTAssertEqual(AgentAppView.workLogDetailText(tool), "[fresh-session:x] literal", "only error rows are rewritten")
    }

    func test_freshSessionNoticeRow_isLabelledNewSessionNotCompacted() {
        // WHY: Distill's replacement-session notice rides as .contextCompaction for
        // decoder compatibility; calling it "Compacted" tells the user the wrong thing.
        let notice = AssistantItem(
            id: "distill-fresh-session-sess-1", turnId: "t", type: .contextCompaction, state: .completed,
            summary: "Switched model family - started a new Distill session",
            body: "Switched model family - started a new Distill session", startedAtMs: 0
        )
        let presentation = AgentTimelineItemPresentation.make(for: notice)
        XCTAssertEqual(presentation.verb, "New session")
        XCTAssertEqual(presentation.icon, "arrow.triangle.2.circlepath")
        XCTAssertTrue(AgentTimelineItemPresentation.toolAccessibilityLabel(for: notice).hasPrefix("New session"))

        let compaction = AssistantItem(
            id: "compact-1", turnId: "t", type: .contextCompaction, state: .completed,
            summary: "Context compacted", body: "", startedAtMs: 0
        )
        XCTAssertEqual(AgentTimelineItemPresentation.make(for: compaction).verb, "Compacted",
                       "a real provider compaction keeps its label")
        XCTAssertEqual(AgentTimelineItemPresentation.make(for: compaction).icon, "rectangle.compress.vertical")
    }
}
