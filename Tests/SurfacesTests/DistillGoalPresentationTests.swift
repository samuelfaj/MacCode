import XCTest
import CoreModel
@testable import Surfaces

/// The goal strip must say what the goal is, how long it has run, and offer
/// Resume only where `/goal resume` does something.
final class DistillGoalPresentationTests: XCTestCase {
    private func goal(
        status: String = "active",
        objective: String = "ship it",
        elapsedMs: Int = 90_000,
        updatedAt: Date = Date(timeIntervalSince1970: 1_000),
        autoRetryAt: Date? = nil,
        planning: Bool = false
    ) -> DistillLiveStatus.Goal {
        DistillLiveStatus.Goal(
            id: "g1", objective: objective, status: status, phase: "executing",
            tokensUsed: 0, tokenBudget: nil, elapsedMs: elapsedMs, rounds: 0,
            planning: planning, autoRetryAt: autoRetryAt, updatedAt: updatedAt
        )
    }

    func test_activeGoal_clockKeepsCountingWhileTheRunIsLive() {
        let g = goal()
        let now = Date(timeIntervalSince1970: 1_030)
        XCTAssertEqual(DistillGoalPresentation.elapsedSeconds(g, running: true, now: now), 120)
        XCTAssertEqual(DistillGoalPresentation.elapsedSeconds(g, running: false, now: now), 90,
                       "an idle thread must not invent time the host did not report")
    }

    func test_pausedGoal_clockStopsAtTheReportedTime() {
        let g = goal(status: "user_paused")
        XCTAssertEqual(DistillGoalPresentation.elapsedSeconds(g, running: true, now: Date(timeIntervalSince1970: 9_999)), 90)
    }

    func test_resumeIsOfferedOnlyForAGoalThatCanContinue() {
        XCTAssertFalse(DistillGoalPresentation.canResume(goal(status: "active")))
        XCTAssertTrue(DistillGoalPresentation.canResume(goal(status: "infra_paused")))
        XCTAssertTrue(DistillGoalPresentation.canResume(goal(status: "blocked")))
        XCTAssertFalse(DistillGoalPresentation.canResume(goal(status: "complete")))
        XCTAssertFalse(DistillGoalPresentation.isShown(goal(status: "complete")))
    }

    func test_objectiveDropsLeadingSkillAndCommandTokens() {
        let g = goal(objective: "/sam-goal\n\nUsando a skill   do trello")
        XCTAssertEqual(DistillGoalPresentation.objectiveText(g), "Usando a skill do trello")
        XCTAssertEqual(DistillGoalPresentation.objectiveText(goal(objective: "/goal")), "/goal",
                       "a bare command is kept rather than shown empty")
    }

    func test_titleAndToneFollowStatus() {
        XCTAssertEqual(DistillGoalPresentation.title(goal(planning: true)), L("Planning goal"))
        XCTAssertEqual(DistillGoalPresentation.title(goal()), L("Pursuing goal"))
        XCTAssertEqual(DistillGoalPresentation.title(goal(status: "no_progress_paused")), L("Goal paused"))
        XCTAssertEqual(DistillGoalPresentation.title(goal(status: "power_paused")), L("Goal waits for the charger"))
        XCTAssertTrue(DistillGoalPresentation.canResume(goal(status: "power_paused")), "Resume goes on without the charger")
        XCTAssertEqual(DistillGoalPresentation.tone(goal(status: "budget_limited")), .blocked)
        XCTAssertEqual(DistillGoalPresentation.tone(goal(status: "infra_paused")), .paused)
    }

    func test_retryCountdownShowsOnlyBeforeTheRetry() {
        let g = goal(status: "infra_paused", autoRetryAt: Date(timeIntervalSince1970: 1_042))
        XCTAssertEqual(DistillGoalPresentation.retryText(g, now: Date(timeIntervalSince1970: 1_000)),
                       L("Retrying in %1$@", "42s"))
        XCTAssertNil(DistillGoalPresentation.retryText(g, now: Date(timeIntervalSince1970: 1_043)))
    }
}
