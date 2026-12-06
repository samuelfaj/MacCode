import Foundation
import XCTest
import CoreModel
@testable import AgentRuntime

final class DistillAutoRoutingAdmissionTests: XCTestCase {
    func test_autoRoutingRequiresEnabledOptionsAndConnectedReferencedAccountsWithoutWritingFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DistillAutoAdmission-\(UUID().uuidString)")
        let home = root.appendingPathComponent("distill")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func save(enabled: Bool, options: [DistillAutoOption], connected: Bool = true) throws {
            let account = DistillAccountStatus(provider: .chatgpt, connected: true, id: "acct", legacy: false)
            let registry = DistillAccountRegistry(version: 1, accounts: [account],
                routing: DistillAutoRouting(enabled: enabled, options: options))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(registry).write(to: home.appendingPathComponent("accounts.json"), options: .atomic)
            let accountHome = home.appendingPathComponent("accounts/acct", isDirectory: true)
            try FileManager.default.createDirectory(at: accountHome, withIntermediateDirectories: true)
            if connected {
                try Data(#"{"tokens":{"access_token":"connected"}}"#.utf8)
                    .write(to: accountHome.appendingPathComponent("codex-auth.json"), options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: accountHome.appendingPathComponent("codex-auth.json"))
            }
        }
        let option = DistillAutoOption(id: "route", accountID: "acct", mainModel: "chatgpt/model")
        func error(_ expected: DistillAutoRoutingError, file: StaticString = #filePath, line: UInt = #line) throws {
            do { _ = try DistillAccounts.autoRoutingAccounts(home: home); XCTFail("Expected \(expected)", file: file, line: line) }
            catch { XCTAssertEqual(error as? DistillAutoRoutingError, expected, file: file, line: line) }
        }

        try save(enabled: false, options: [option])
        try error(.disabled)
        try save(enabled: true, options: [])
        try error(.missingOptions)
        try save(enabled: true, options: [option], connected: false)
        try error(.noConnectedAccounts)
        try save(enabled: true, options: [DistillAutoOption(id: "route", accountID: "absent", mainModel: "m")])
        let beforeUnreferenced = try Data(contentsOf: home.appendingPathComponent("accounts.json"))
        try error(.noConnectedAccounts)
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("accounts.json")), beforeUnreferenced)

        try save(enabled: true, options: [option])
        let registryBytes = try Data(contentsOf: home.appendingPathComponent("accounts.json"))
        let accounts = try DistillAccounts.autoRoutingAccounts(home: home)
        XCTAssertEqual(accounts.map(\.id), ["acct"])
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("accounts.json")), registryBytes)
        XCTAssertEqual(try DistillGuestCredentials.accountsForRun(model: "auto", hostConfig: "", hostHome: home).map(\.id), ["acct"])
    }

    func test_startSessionRejectsDisabledAutoBeforeAttemptingProviderSpawn() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DistillAutoPreflight-\(UUID().uuidString)")
        let home = root.appendingPathComponent("distill")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let adapter = DistillACPAdapter(binaryNameOverride: root.appendingPathComponent("missing-binary").path)
        do {
            _ = try await adapter.startSession(AgentRunRequest(threadId: AgentThreadID(), provider: .distill,
                model: "auto", cwd: root.path, prompt: "Run", environment: ["DISTILL_HOME": home.path])) { _ in }
            XCTFail("Disabled Auto must fail before provider launch")
        } catch {
            XCTAssertEqual(error as? DistillAutoRoutingError, .disabled)
        }
    }

    /// Leaves `free` descriptors open for the next opens: a directory open then
    /// succeeds and the dup() inside its listing fails with EMFILE. Closes every
    /// descriptor it opened and restores the limit, also when `body` throws.
    /// Skips the test when the limit cannot be lowered.
    private func withDescriptorsLeft(_ free: Int, _ body: () throws -> Void) throws {
        var previous = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &previous) == 0 else { throw XCTSkip("getrlimit failed") }
        var highest: Int32 = 0
        for fd in Int32(0)..<4096 where fcntl(fd, F_GETFD) != -1 { highest = fd }
        var lowered = previous
        lowered.rlim_cur = rlim_t(highest) + 8
        guard setrlimit(RLIMIT_NOFILE, &lowered) == 0 else { throw XCTSkip("setrlimit failed") }
        var opened: [Int32] = []
        defer {
            opened.forEach { Darwin.close($0) }
            _ = setrlimit(RLIMIT_NOFILE, &previous)
        }
        var fd = open("/dev/null", O_RDONLY)
        while fd >= 0 { opened.append(fd); fd = open("/dev/null", O_RDONLY) }
        guard opened.count >= free else { throw XCTSkip("too few descriptors to leave \(free) free") }
        for _ in 0..<free { Darwin.close(opened.removeLast()) }
        try body()
    }

    /// A user with Auto on must never be told "Auto routing is off" because the
    /// accounts directory could not be listed. The listing failure must throw a
    /// read error (errno logged), not the disabled-routing error.
    func test_autoRoutingSurfacesListingErrorInsteadOfReportingAutoOff() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DistillAutoFDs-\(UUID().uuidString)")
        let home = root.appendingPathComponent("distill")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"version":1,"accounts":[],"routing":{"enabled":true,"strategy":"ordered_first","options":[]}}"#.utf8)
            .write(to: home.appendingPathComponent("accounts.json"))

        try withDescriptorsLeft(1) {
            do { _ = try DistillAccounts.readRegistry(home: home); XCTFail("listing error read as missing accounts.json") }
            catch DistillAccountError.failed(_) {}
            catch { XCTFail("listing error surfaced as \(error), not DistillAccountError.failed") }
        }
        try withDescriptorsLeft(1) {
            do { _ = try DistillAccounts.autoRoutingAccounts(home: home); XCTFail("Auto ran with a listing error") }
            catch DistillAccountError.failed(_) {}
            catch { XCTFail("listing error surfaced as \(error), not DistillAccountError.failed") }
        }
    }

    /// An unlistable host registry is not "no accounts". The sync must throw
    /// instead of returning as if the host were signed out, and the guest
    /// registry must go with it (fail closed).
    func test_guestSyncThrowsAndRemovesRegistryWhenHostListingFails() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DistillGuestSyncFDs-\(UUID().uuidString)")
        let host = root.appendingPathComponent("host/distill")
        let guest = root.appendingPathComponent("guest/distill")
        try FileManager.default.createDirectory(at: host, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: guest.appendingPathComponent("accounts/acct"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"version":1,"accounts":[{"provider":"chatgpt","connected":true,"id":"acct","legacy":false}],"routing":{"enabled":true,"strategy":"ordered_first","options":[]}}"#.utf8)
            .write(to: host.appendingPathComponent("accounts.json"))
        try Data("guest-registry".utf8).write(to: guest.appendingPathComponent("accounts.json"))
        let copy = guest.appendingPathComponent("accounts/acct/codex-auth.json")
        try Data("guest-copy".utf8).write(to: copy)

        // Guest dir, host dir and the registry read each take one descriptor; the listing's dup() has none left.
        try withDescriptorsLeft(3) {
            do { _ = try DistillGuestCredentials.sync(hostHome: host, guestDistillHome: guest); XCTFail("sync treated an unlistable host as signed out") }
            catch DistillAccountError.failed(_) {}
            catch { XCTFail("unlistable host surfaced as \(error), not DistillAccountError.failed") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: guest.appendingPathComponent("accounts.json").path))
    }

    /// A listing that fails after the registry read must fail closed too: the
    /// guest keeps neither accounts.json nor the accounts tree, or it keeps
    /// routing to accounts the Mac may have signed out. The descriptor count
    /// is chosen so the registry read and the accounts-tree listing succeed,
    /// and the listing of the account directory fails.
    func test_guestSyncRemovesRegistryAndAccountsWhenLaterListingFails() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DistillGuestSyncLater-\(UUID().uuidString)")
        let host = root.appendingPathComponent("host/distill")
        let guest = root.appendingPathComponent("guest/distill")
        try FileManager.default.createDirectory(at: host, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: guest.appendingPathComponent("accounts/acct"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = DistillAccountRegistry(version: 1,
            accounts: [DistillAccountStatus(provider: .chatgpt, connected: true, id: "acct", legacy: false)],
            routing: DistillAutoRouting(enabled: true, options: []))
        try JSONEncoder().encode(registry).write(to: host.appendingPathComponent("accounts.json"), options: .atomic)
        try Data("guest-registry".utf8).write(to: guest.appendingPathComponent("accounts.json"))

        // Guest and host dirs take two, the registry read and the accounts-tree listing fit, and the account directory's dup() finds none left.
        try withDescriptorsLeft(4) {
            do { _ = try DistillGuestCredentials.sync(hostHome: host, guestDistillHome: guest); XCTFail("sync accepted a later listing failure") }
            catch DistillGuestCredentialError.writeFailed(_, let code) { XCTAssertEqual(code, EMFILE) }
            catch { XCTFail("later listing failure surfaced as \(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: guest.appendingPathComponent("accounts.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: guest.appendingPathComponent("accounts").path))
    }

    /// Guest cleanup runs at launch to end every copy. A listing failure must
    /// surface as an error, not return as if the guest home had nothing to remove.
    func test_guestCredentialCleanupReportsListingFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DistillGuestCleanupFDs-\(UUID().uuidString)")
        let guest = root.appendingPathComponent("distill")
        try FileManager.default.createDirectory(at: guest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("guest-copy".utf8).write(to: guest.appendingPathComponent("codex-auth.json"))

        try withDescriptorsLeft(1) {
            do { try DistillGuestCredentials.removeCopies(guestDistillHome: guest); XCTFail("cleanup reported success after a listing failure") }
            catch DistillGuestCredentialError.writeFailed(_, let code) { XCTAssertEqual(code, EMFILE) }
        }
    }

    /// Cleanup must not report success while an account's copies are still on
    /// disk: an unremovable accounts tree is an error, so the caller logs it
    /// instead of treating the Linux agent's sign-in copies as gone.
    func test_guestCredentialCleanupThrowsWhenAccountsTreeStaysBehind() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DistillGuestCleanupTree-\(UUID().uuidString)")
        let guest = root.appendingPathComponent("distill")
        let account = guest.appendingPathComponent("accounts/acct", isDirectory: true)
        try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)
        try Data("guest-copy".utf8).write(to: account.appendingPathComponent("codex-auth.json"))
        // Top-level copies are still removed when the accounts tree cannot be.
        try Data("top-copy".utf8).write(to: guest.appendingPathComponent("codex-auth.json"))
        try Data("temp-copy".utf8).write(to: guest.appendingPathComponent(".rc-credential-stale.tmp"))
        defer { try? FileManager.default.removeItem(at: root) }
        defer { _ = chmod(account.path, 0o700) }
        guard chmod(account.path, 0) == 0 else { throw XCTSkip("chmod failed") }
        guard access(account.path, R_OK) != 0 else { throw XCTSkip("account directory stays readable (running as root)") }

        XCTAssertThrowsError(try DistillGuestCredentials.removeCopies(guestDistillHome: guest)) { error in
            guard case DistillGuestCredentialError.writeFailed(_, let code) = error else { return XCTFail("unexpected \(error)") }
            XCTAssertEqual(code, ENOTEMPTY)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: guest.appendingPathComponent("codex-auth.json").path),
            "top-level provider copy survived the throw")
        XCTAssertFalse(FileManager.default.fileExists(atPath: guest.appendingPathComponent(".rc-credential-stale.tmp").path),
            "temp copy survived the throw")
    }
}
