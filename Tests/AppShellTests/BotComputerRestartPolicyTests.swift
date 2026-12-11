import XCTest
@testable import AppShell

/// WHY: a bot container started with `--restart unless-stopped` came back
/// with Docker or the Mac restart and outlived the app, keeping the desktop
/// and its Chromium running. Created containers must never auto-restart, and
/// an idle guest is stopped sooner on battery.
final class BotComputerRestartPolicyTests: XCTestCase {
    func test_idleStopIntervalIsShorterOnBattery() {
        XCTAssertEqual(BotComputerGuestService.idleStopInterval(onBattery: true), 600,
                       "battery stops an idle guest after 10 minutes")
        XCTAssertEqual(BotComputerGuestService.idleStopInterval(onBattery: false), 1800,
                       "AC keeps the 30-minute idle limit")
        XCTAssertEqual(BotComputerGuestService.idleStopInterval, 1800)
    }

    func test_onlyAManagedContainerWithAnotherPolicyIsUpdated() {
        let managed = ["remotecode.managed": "1"]
        XCTAssertTrue(BotComputerGuestService.restartPolicyNeedsUpdate(
            labels: managed, restartPolicy: "unless-stopped"))
        XCTAssertTrue(BotComputerGuestService.restartPolicyNeedsUpdate(
            labels: managed, restartPolicy: ""), "Docker's default is no, but an empty read is not proof")
        XCTAssertFalse(BotComputerGuestService.restartPolicyNeedsUpdate(
            labels: managed, restartPolicy: "no"))
        XCTAssertFalse(BotComputerGuestService.restartPolicyNeedsUpdate(
            labels: [:], restartPolicy: "unless-stopped"),
            "another app's container is not this app's to update")
    }
}
