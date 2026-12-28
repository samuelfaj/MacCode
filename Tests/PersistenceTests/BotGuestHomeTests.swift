import XCTest
import CoreModel
@testable import Persistence

final class BotGuestHomeTests: XCTestCase {
    func test_newInstallHidesGuestHomesFromSpotlightAndExistingInstallKeepsItsPath() throws {
        // WHY: Spotlight indexed every guest node_modules. Existing containers
        // bind `bot-guests`, so moving that folder would detach their homes.
        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("rc-guest-root-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        func rootName() -> String { BotComputerGuestSpec.guestHomeRoot(appSupport: support).lastPathComponent }

        XCTAssertEqual(rootName(), "bot-guests.noindex")

        let legacy = support.appendingPathComponent("bot-guests", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        XCTAssertEqual(rootName(), "bot-guests")

        // An older app version run once after this one leaves an empty legacy folder.
        try FileManager.default.createDirectory(
            at: support.appendingPathComponent("bot-guests.noindex"), withIntermediateDirectories: true
        )
        XCTAssertEqual(rootName(), "bot-guests.noindex")
    }

    func test_ensureCreatesMode700HomeOutsideBotHome() throws {
        // WHY: BotHome can move to another folder (its epoch). Guest Chromium
        // profile must not move with it and stay out of SOUL.md.
        let support = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("rc-guest-home-\(UUID().uuidString)", isDirectory: true)
        let botID = BotID()
        let home = try BotGuestHome.ensure(appSupport: support, botID: botID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.path))
        XCTAssertTrue(home.path.contains("bot-guests"))
        XCTAssertFalse(home.path.contains("/bots/"))
        let mode = try FileManager.default.attributesOfItem(atPath: home.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o700)
        let viewerToken = BotComputerGuestSpec.viewerTokenURL(appSupport: support, botID: botID)
        try Data("test-token".utf8).write(to: viewerToken)
        XCTAssertFalse(
            viewerToken.path.hasPrefix(home.path + "/"),
            "the Bot-writable bind must not own its viewer bearer"
        )
        try BotGuestHome.wipe(appSupport: support, botID: botID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: viewerToken.path))
        try? FileManager.default.removeItem(at: support)
    }
}
