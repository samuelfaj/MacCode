import Foundation
import XCTest
@testable import AppShell

/// WHY: Disconnect is the user's explicit sign-out. While its logout request is
/// in flight the panel still shows Refresh. A Refresh started then used to read
/// the session that was about to be cleared and save it again once its own
/// request returned, so the Mac silently stayed signed in to the account.
@MainActor
final class PrivateAccountDisconnectRaceTests: XCTestCase {
    private var directories: [String] = []

    override func tearDown() {
        for directory in directories {
            try? FileManager.default.removeItem(atPath: directory)
        }
        directories = []
        super.tearDown()
    }

    func testRefreshPressedDuringDisconnectDoesNotSignBackIn() async throws {
        let directory = NSTemporaryDirectory() + "RC2PrivateDisconnectRace-" + UUID().uuidString
        directories.append(directory)
        let ctx = try AppContext(channel: .debug, appSupportOverride: directory)
        let accountStore = PrivateAccountSessionStore(repo: ctx.settingsRepo)
        XCTAssertTrue(accountStore.save(Self.session), "fixture: the panel must start signed in")
        let api = GatedPrivateAccountAPI(user: Self.session.user)
        let vm = SettingsViewModel(context: ctx, privateAccountAPI: api)

        let disconnect = Task { await vm.disconnectPrivateAccount() }
        try await waitUntil { api.logoutStarted }
        XCTAssertTrue(api.logoutStarted, "fixture: Disconnect must be waiting on logout")
        XCTAssertTrue(vm.privateAccountBusy, "the panel must be busy while Disconnect logs out")
        let refresh = Task { await vm.refreshPrivateAccount() }
        // Let the refresh run as far as it can before the logout returns.
        try await waitUntil(orTimeout: 0.3) { api.currentUserStarted }

        api.releaseLogout()
        await disconnect.value
        api.releaseCurrentUser()
        await refresh.value

        XCTAssertNil(accountStore.load(), "the disconnected session must stay cleared")
        XCTAssertNil(vm.privateAccountUser, "the panel must stay signed out")
    }

    private func waitUntil(
        orTimeout timeout: TimeInterval = 5,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private static let session = PrivateAccountSession(
        accessToken: "access-token",
        refreshToken: "refresh-token",
        user: PrivateAccountUser(
            daysRemaing: nil,
            daysRemaining: 30,
            email: "subscriber@example.com",
            id: "account-1",
            subscribed: true
        )
    )
}

/// `logout` and `currentUser` wait until the test releases them; both succeed.
private final class GatedPrivateAccountAPI: PrivateAccountAPI, @unchecked Sendable {
    private let lock = NSLock()
    private let user: PrivateAccountUser
    private var logoutGate: CheckedContinuation<Void, Never>?
    private var currentUserGate: CheckedContinuation<Void, Never>?
    private var logoutReleased = false
    private var currentUserReleased = false
    private var _logoutStarted = false
    private var _currentUserStarted = false

    init(user: PrivateAccountUser) { self.user = user }

    var logoutStarted: Bool { lock.withLock { _logoutStarted } }
    var currentUserStarted: Bool { lock.withLock { _currentUserStarted } }

    func releaseLogout() {
        lock.withLock { () -> CheckedContinuation<Void, Never>? in
            logoutReleased = true
            defer { logoutGate = nil }
            return logoutGate
        }?.resume()
    }

    func releaseCurrentUser() {
        lock.withLock { () -> CheckedContinuation<Void, Never>? in
            currentUserReleased = true
            defer { currentUserGate = nil }
            return currentUserGate
        }?.resume()
    }

    func logout(refreshToken: String) async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                _logoutStarted = true
                if logoutReleased { return true }
                logoutGate = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func currentUser(accessToken: String) async throws -> PrivateAccountUser {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                _currentUserStarted = true
                if currentUserReleased { return true }
                currentUserGate = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
        return user
    }

    func login(email: String, password: String) async throws -> PrivateAccountSession {
        throw PrivateAccountAPIError.invalidResponse
    }

    func refresh(refreshToken: String) async throws -> PrivateAccountSession {
        throw PrivateAccountAPIError.invalidResponse
    }

    func billingOverview(accessToken: String) async throws -> PrivateBillingOverview {
        throw PrivateAccountAPIError.invalidResponse
    }

    func createPortal(accessToken: String) async throws -> URL {
        throw PrivateAccountAPIError.invalidResponse
    }

    func deliverAlert(
        accessToken: String,
        title: String,
        body: String,
        data: [String: String],
        pushToken: String,
        pushTokenType: String,
        idempotencyKey: String,
        silent: Bool
    ) async throws -> PrivatePushDeliveryResult {
        throw PrivateAccountAPIError.invalidResponse
    }

    func deliverLiveActivity(
        accessToken: String,
        event: String,
        contentState: PrivateLiveActivityContentState,
        timestampSeconds: Int64,
        liveActivityToken: String,
        pushToken: String,
        pushTokenType: String,
        idempotencyKey: String
    ) async throws -> PrivatePushDeliveryResult {
        throw PrivateAccountAPIError.invalidResponse
    }
}
