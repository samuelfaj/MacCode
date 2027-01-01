import XCTest
@testable import AgentRuntime

/// WHY: the virtual machine runs every Bot. Left slow after the charger is back, or slowed while a run starts, it
/// would make Bots look broken; and a wrong process id would slow somebody else's program.
final class BotVMPriorityTests: XCTestCase {
    private final class Machine: @unchecked Sendable {
        var mode = LowPowerMode(isEnabled: true, isMacSavingEnergy: true, isOnBattery: true)
        var pid: pid_t? = 41
        var changes: [String] = []

        func priority() -> BotVMPriority {
            BotVMPriority(
                mode: { self.mode }, findMachine: { self.pid }, isMachine: { $0 == self.pid },
                setBackground: { self.changes.append("\($0) \($1 ? "slow" : "full")") }
            )
        }
    }

    private let start = Date(timeIntervalSince1970: 1_000)
    private var warm: Date { start.addingTimeInterval(BotVMPriority.fullSpeedStart) }

    func test_theMachineSlowsAfterTheStartOfTheRunAndRecoversWithTheLastOne() {
        let machine = Machine()
        let priority = machine.priority()
        priority.runStarted("a", now: start)
        priority.refresh(now: start.addingTimeInterval(20))
        XCTAssertEqual(machine.changes, [], "a run starts at full speed")

        priority.refresh(now: warm)
        priority.refresh(now: warm.addingTimeInterval(10))
        XCTAssertEqual(machine.changes, ["41 slow"], "once, not at every heartbeat")

        priority.runIsComing(now: warm.addingTimeInterval(20))
        XCTAssertEqual(machine.changes, ["41 slow", "41 full"], "another run gets ready at full speed")
        priority.refresh(now: warm.addingTimeInterval(100))
        priority.runStarted("b", now: warm.addingTimeInterval(110))
        priority.refresh(now: warm.addingTimeInterval(130))
        XCTAssertEqual(machine.changes.count, 2, "and starts at full speed")

        priority.refresh(now: warm.addingTimeInterval(200))
        priority.runEnded("a", now: warm.addingTimeInterval(210))
        XCTAssertEqual(machine.changes.last, "41 slow", "b still works")
        priority.runEnded("b", now: warm.addingTimeInterval(220))
        XCTAssertEqual(machine.changes.last, "41 full")
        priority.runEnded("b", now: warm.addingTimeInterval(230))
        XCTAssertEqual(machine.changes.count, 4)
    }

    func test_theChargerTheSwitchAndADarkDisplayRestoreFullSpeed() {
        for change in [
            { (mode: inout LowPowerMode) in mode.isOnBattery = false },
            { $0.isEnabled = false },
            { $0.isMacSavingEnergy = false },
            { $0.isDisplayAsleep = true },
        ] {
            let machine = Machine()
            let priority = machine.priority()
            priority.runStarted("a", now: start)
            priority.refresh(now: warm)
            change(&machine.mode)
            priority.refresh(now: warm.addingTimeInterval(10))
            XCTAssertEqual(machine.changes, ["41 slow", "41 full"], "\(machine.mode)")
        }
    }

    func test_aRestartedEngineIsSlowedAgainAndItsOldProcessIsLeftAlone() {
        let machine = Machine()
        let priority = machine.priority()
        priority.runStarted("a", now: start)
        priority.refresh(now: warm)
        machine.pid = 77
        priority.refresh(now: warm.addingTimeInterval(10))
        XCTAssertEqual(machine.changes, ["41 slow", "77 slow"])
        machine.pid = nil
        priority.runEnded("a", now: warm.addingTimeInterval(20))
        XCTAssertEqual(machine.changes, ["41 slow", "77 slow"], "a process id that is gone may be another program's")
    }
}
