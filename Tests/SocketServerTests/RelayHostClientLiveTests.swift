import CryptoKit
import Foundation
import RemoteCodeTreaty
import XCTest
@testable import SocketServer

/// The real client over real sockets against the real relay process.
/// Opt-in: `RC_RELAY_DIR=<private checkout>/relay scripts/isolated-sandbox.sh test --filter RelayHostClientLiveTests`
@MainActor
final class RelayHostClientLiveTests: XCTestCase {
    private var children: [Process] = []
    private let apiPort = Int.random(in: 20_000...29_999)
    private let relayPort = Int.random(in: 30_000...39_999)
    private var client: RelayHostClient!

    override func setUp() async throws {
        let dir = ProcessInfo.processInfo.environment["RC_RELAY_DIR"] ?? ""
        try XCTSkipIf(dir.isEmpty, "set RC_RELAY_DIR to run against the real relay")
        try spawn(["-e", "Bun.serve({hostname:'127.0.0.1',port:\(apiPort),fetch:()=>Response.json({user:{id:'u'}})})"])
        client = RelayHostClient(
            server: DirectHTTPServer(port: 0, loopbackOnly: true, dispatcher: JSONRPCDispatcher(router: FakeRouter()),
                                     auth: nil, serverId: "live-mac", bootEpoch: 1),
            relayBase: URL(string: "ws://127.0.0.1:\(relayPort)")!, serverId: "live-mac",
            hostStatic: Curve25519.KeyAgreement.PrivateKey(), accessToken: { "token" },
            trustedDeviceForRelayKey: { _ in nil }, pingInterval: 0.5, rxTimeout: 2, openTimeout: 1)
    }

    override func tearDown() async throws {
        client?.stop()
        for child in children { kill(child.processIdentifier, SIGKILL) }
        children = []
    }

    @discardableResult
    private func spawn(_ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["bun"] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging([
            "HOST": "127.0.0.1", "PORT": String(relayPort), "PRIVATE_API_BASES": "http://127.0.0.1:\(apiPort)",
        ]) { $1 }
        process.standardOutput = FileHandle.standardError
        try process.run()
        children.append(process)
        return process
    }

    private func startRelay() throws -> Process {
        try spawn(["run", ProcessInfo.processInfo.environment["RC_RELAY_DIR"]! + "/src/server.ts"])
    }

    /// Seconds until the client reports `connected`, or nil.
    private func seconds(until connected: Bool, within limit: Double) async throws -> Double? {
        let started = Date()
        while Date().timeIntervalSince(started) < limit {
            if client.isConnected == connected { return Date().timeIntervalSince(started) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }

    func testComesBackAfterTheRelayIsKilledAndAfterItHangs() async throws {
        var relay = try startRelay()
        client.start()
        let first = try await seconds(until: true, within: 10)
        XCTAssertNotNil(first)

        kill(relay.processIdentifier, SIGKILL)
        let noticed = try await seconds(until: false, within: 5)
        XCTAssertNotNil(noticed)
        try await Task.sleep(nanoseconds: 3_000_000_000)
        relay = try startRelay()
        let afterKill = try await seconds(until: true, within: 10)
        XCTAssertNotNil(afterKill, "the Mac registers again after the relay process died")

        // A frozen process is what an overloaded server looks like: connections open, nothing answers.
        // The Mac gives up on several dials; all of them reach the relay together when it thaws.
        kill(relay.processIdentifier, SIGSTOP)
        let frozen = try await seconds(until: false, within: 6)
        XCTAssertNotNil(frozen, "silence is noticed")
        try await Task.sleep(nanoseconds: 9_000_000_000)
        kill(relay.processIdentifier, SIGCONT)
        let afterHang = try await seconds(until: true, within: 20)
        XCTAssertNotNil(afterHang, "the Mac registers again after the relay thaws")
        // The abandoned dials must not take the place of the live one afterwards.
        try await Task.sleep(nanoseconds: 3_000_000_000)
        XCTAssertTrue(client.isConnected)
        print("LIVE first=\(first ?? -1) noticedKill=\(noticed ?? -1) afterKill=\(afterKill ?? -1) noticedHang=\(frozen ?? -1) afterHang=\(afterHang ?? -1)")
    }
}
