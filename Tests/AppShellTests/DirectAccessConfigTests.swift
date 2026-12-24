import RemoteCodeTreaty
import XCTest
import Foundation
@testable import AppShell
import SocketServer

/// Tests for the direct-access configuration surface of `AppDelegate`:
/// the Bonjour TXT record (T021) and the GAP-5 auth-provider retention
/// regression (T019).
///
/// WHY these matter:
///   T021 — the Bonjour TXT record is the *only* data the iOS client reads
///          before connecting. A dropped/renamed key makes this Mac silently
///          undiscoverable or mis-identified on the LAN.
///   T019 — `DirectHTTPServer.auth` is declared `weak` (HTTPServer.swift:150).
///          The app delegate is therefore the *sole* strong owner of the auth
///          provider. If that strong reference is ever dropped or weakened, the
///          provider deallocates the instant launch returns and pairing AND the
///          LAN auth gate silently break. This file pins that ownership.
final class DirectAccessConfigTests: XCTestCase {

    // MARK: - T021: Bonjour TXT record builder (AppDelegate.swift:1010-1024)

    func test_bonjourTXTRecord_hasExactExpectedKeys() {
        // The iOS client reads these keys by name before connecting. Pin the
        // exact set so a rename/drop fails loudly instead of making this Mac
        // undiscoverable or mis-identified.
        let txt = AppDelegate.bonjourTXTRecord(serverId: "SID-1", version: "1.2.3")
        XCTAssertEqual(Set(txt.keys), ["server_id", "app", "version", "api"],
            "TXT record must carry exactly server_id/app/version/api; any extra " +
            "or missing key changes what the iOS discovery layer parses")
    }

    func test_bonjourTXTRecord_encodesValuesAsUTF8() {
        // Values must be the UTF-8 bytes of each field exactly as setTXTRecord
        // requires; a wrong encoding would surface as garbage in the iOS list.
        let txt = AppDelegate.bonjourTXTRecord(serverId: "SID-1", version: "1.2.3")
        XCTAssertEqual(txt["server_id"], Data("SID-1".utf8),
            "server_id must carry the stable id so the client can match the device")
        XCTAssertEqual(txt["app"], Data("remotecode".utf8),
            "app tag must be the literal 'remotecode' so non-RemoteCode services are filtered out")
        XCTAssertEqual(txt["version"], Data("1.2.3".utf8),
            "version must be the running build's short version for the pre-connect display")
        XCTAssertEqual(txt["api"], Data("2".utf8),
            "api must be '2' so the client can gate on protocol compatibility before connecting")
    }

    func test_bonjourTXTRecord_threadsServerIdAndVersionThrough() {
        // The builder must use its arguments, not constants: a regression that
        // hardcoded the id/version would publish the wrong identity for every Mac.
        let txt = AppDelegate.bonjourTXTRecord(serverId: "OTHER-SID", version: "9.9.9")
        XCTAssertEqual(txt["server_id"], Data("OTHER-SID".utf8),
            "server_id value must come from the argument, not a hardcoded constant")
        XCTAssertEqual(txt["version"], Data("9.9.9".utf8),
            "version value must come from the argument, not a hardcoded constant")
    }

    func test_bonjourTXTRecord_carriesBundleVersionWithoutDrift() {
        // QA-mac:82(b) version-drift guard. Feeding the live AppVersion.short
        // (CFBundleShortVersionString, or the 'unknown' fallback under SPM) must
        // surface in the TXT 'version' field byte-for-byte. Together with
        // test_bonjourTXTRecord_threadsServerIdAndVersionThrough (builder uses its
        // argument, not a constant) and AppVersionResolutionTests (short == bundle),
        // this pins the full bundle -> AppVersion.short -> TXT chain: the advertised
        // discovery version can never silently drift from the actual build.
        let advertised = AppVersion.short
        let txt = AppDelegate.bonjourTXTRecord(serverId: "SID", version: advertised)
        XCTAssertEqual(txt["version"], Data(advertised.utf8),
            "the Bonjour TXT version field must carry the live bundle short version " +
            "byte-for-byte; any transform here would drift discovery metadata from the build")
        XCTAssertFalse(advertised.isEmpty,
            "advertised version must be non-empty so iOS version negotiation has a value")
    }

    func test_retryBackoffBase_doublesAndCapsAtThirtySeconds() {
        // WHY: the retry counters must reach the projected cap. A schedule that
        // recomputes from zero on every attempt stays at 1–1.25 s forever.
        XCTAssertEqual(AppDelegate.retryBackoffBase(attempt: 0), 1)
        XCTAssertEqual(AppDelegate.retryBackoffBase(attempt: 1), 2)
        XCTAssertEqual(AppDelegate.retryBackoffBase(attempt: 2), 4)
        XCTAssertEqual(AppDelegate.retryBackoffBase(attempt: 5), 30, "the base must cap at 30 s, not grow without bound")
    }

    func test_relayHostKeyRetry_onlyRetriesRecoverableKeychainFailures() {
        // WHY: a locked Keychain read must re-arm the relay, while a corrupt
        // stored key is never replaced (that would invalidate every paired pin).
        XCTAssertTrue(AppDelegate.shouldRetryRelayHostKey(after: RelayHostKeyStoreError.keychain(-25308)))
        XCTAssertFalse(AppDelegate.shouldRetryRelayHostKey(after: RelayHostKeyStoreError.corrupt))
    }

    func test_theMacStaysOnBothRelaysUnlessToldOtherwise() {
        // WHY: on 2026-12-23 the only relay shared a server that stopped for five hours, and no iPhone got through.
        XCTAssertEqual(AppDelegate.relayBases(environment: [:]).map(\.absoluteString),
                       ["wss://relay.remotecode.io", "wss://relay2.remotecode.io"])
        XCTAssertEqual(AppDelegate.relayBases(environment: ["RC_RELAY_URL": "ws://a:1, ws://b:2"]).map(\.absoluteString),
                       ["ws://a:1", "ws://b:2"])
        XCTAssertEqual(RelayEndpoints.presence(base: RelayEndpoints.defaultBases[1], serverId: "S 1", wait: 45).absoluteString,
                       "https://relay2.remotecode.io/v1/presence?server_id=S%201&wait=45")
    }

    // MARK: - T019 / GAP-5: auth provider strong-retention regression

    @MainActor
    func test_retainAuthProvider_keepsProviderAliveAfterLocalRefDropped() {
        // GAP-5 regression. Production assigns the auth provider via
        // `retainAuthProvider` (AppDelegate.swift:153) and the only strong owner
        // is `AppDelegate.authProvider`. Here we hand the delegate a provider,
        // drop our own strong reference, and confirm the delegate still holds it.
        // If `authProvider` is ever changed to weak/unowned (or the assignment
        // removed), this assertion flips to false and the test FAILS loud.
        let delegate = AppDelegate()
        XCTAssertFalse(delegate.authProviderIsRetained,
            "a fresh delegate must not yet retain any auth provider")

        autoreleasepool {
            let provider = MockAuthProvider()
            delegate.retainAuthProvider(provider)
            // `provider` is the only other strong ref; it goes out of scope here.
        }

        XCTAssertTrue(delegate.authProviderIsRetained,
            "after retainAuthProvider, the delegate must still strongly hold the " +
            "provider even though every other strong reference was dropped — " +
            "DirectHTTPServer.auth is weak, so losing this owner silently disables pairing")
    }

    @MainActor
    func test_weakAuthRefDeallocatesWithoutStrongOwner_documentsGAP5() {
        // Documents the exact bug class GAP-5 guards against: a weak reference
        // (mirroring DirectHTTPServer.auth) does NOT keep a provider alive on its
        // own. This is why AppDelegate.authProvider MUST be a strong owner.
        let holder = WeakAuthHolder()
        autoreleasepool {
            let provider = MockAuthProvider()
            holder.auth = provider
            XCTAssertNotNil(holder.auth,
                "while a strong ref exists the weak holder still sees the provider")
        }
        XCTAssertNil(holder.auth,
            "with no strong owner the weakly-held provider deallocates — exactly the " +
            "silent pairing break GAP-5 prevents by retaining authProvider strongly")
    }
}

/// Mirrors `DirectHTTPServer.auth` (weak var) so the GAP-5 documentation test
/// exercises real ARC weak-reference behavior without the full HTTP stack.
private final class WeakAuthHolder {
    weak var auth: DirectAuthProvider?
}

/// Minimal `DirectAuthProvider` stand-in. Only object lifetime matters for
/// these tests, so every method returns a trivial/empty value.
private final class MockAuthProvider: DirectAuthProvider {
    func verify(token: String) -> Bool { false }
    func createPairingCode() -> String? { nil }
    func redeemPairingCode(_ code: String, deviceName: String) -> (deviceId: String, token: String)? { nil }
    func createPairingRequest(deviceName: String) -> (requestId: String, code: String)? { nil }
    func createPairingRequest(deviceName: String, privateAccountAccessToken: String?) -> (requestId: String, code: String)? { nil }
    func pairingRequestStatus(requestId: String) -> (status: String, deviceId: String?, token: String?)? { nil }
    func cancelPairingRequest(requestId: String) -> Bool { false }
    func listDevices() -> [[String: Any]] { [] }
    func revokeDevice(_ id: String) {}
}
