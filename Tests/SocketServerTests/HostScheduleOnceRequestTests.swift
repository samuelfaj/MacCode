import XCTest
import CoreModel
@testable import SocketServer

final class HostScheduleOnceRequestTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// WHY: "daqui a 5 minutos" is a relative request; the task must land
    /// exactly that far ahead, whole seconds, with a readable title.
    func test_delaySecondsBecomesAnAbsoluteInstantAndTitleComesFromThePrompt() throws {
        let request = try HostScheduleOnceRequest(params: [
            "prompt": .string("Email my boss about the deploy\nMention the rollback plan."),
            "delay_seconds": .number(300),
        ], now: now)
        XCTAssertEqual(request.runAt, now.addingTimeInterval(300))
        XCTAssertEqual(request.title, "Email my boss about the deploy")
        XCTAssertNil(request.workspace)
    }

    func test_runAtNeedsATimeZoneAndIsParsedExactly() throws {
        let request = try HostScheduleOnceRequest(params: [
            "prompt": .string("Remind me"),
            "run_at": .string("2027-01-15T09:00:00-03:00"),
            "title": .string("Reminder"),
            "workspace": .string(" elephant "),
        ], now: now)
        XCTAssertEqual(request.runAt, ISO8601DateFormatter().date(from: "2027-01-15T12:00:00Z"))
        XCTAssertEqual(request.title, "Reminder")
        XCTAssertEqual(request.workspace, "elephant")
        XCTAssertThrowsError(try HostScheduleOnceRequest(params: [
            "prompt": .string("Remind me"), "run_at": .string("2027-01-15 09:00"),
        ], now: now), "a wall-clock time without a zone is ambiguous")
    }

    /// WHY: a one-time task in the past or right now never fires, and an
    /// instruction-less task would run an empty prompt.
    func test_rejectsMissingPromptBothOrNeitherTimeAndInstantsOutOfRange() {
        let cases: [[String: JSONValue]] = [
            ["delay_seconds": .number(300)],
            ["prompt": .string("x")],
            ["prompt": .string("x"), "delay_seconds": .number(300), "run_at": .string("2027-01-15T09:00:00Z")],
            ["prompt": .string("x"), "delay_seconds": .number(5)],
            ["prompt": .string("x"), "delay_seconds": .number(-60)],
            ["prompt": .string("x"), "delay_seconds": .number(400 * 86_400)],
            ["prompt": .string("x"), "delay_seconds": .string("300")],
        ]
        for params in cases {
            XCTAssertThrowsError(try HostScheduleOnceRequest(params: params, now: now), "\(params)")
        }
    }

    func test_longTitlesAreShortened() throws {
        let request = try HostScheduleOnceRequest(params: [
            "prompt": .string(String(repeating: "a", count: 200)), "delay_seconds": .number(60),
        ], now: now)
        XCTAssertLessThanOrEqual(request.title.count, 80)
        XCTAssertTrue(request.title.hasSuffix("…"))
    }
}
