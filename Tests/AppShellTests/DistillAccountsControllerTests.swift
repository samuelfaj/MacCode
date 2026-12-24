import XCTest
@testable import AppShell
import AgentRuntime
import SocketServer
import CoreModel

@MainActor
final class DistillAccountsControllerTests: XCTestCase {
    private final class Accounts: DistillAccountManaging, @unchecked Sendable {
        var statusesValue = DistillAccountProvider.allCases.map { DistillAccountStatus(provider: $0, connected: false) }
        var quotaByID: [String: DistillAccountQuota] = [:]
        var refreshedIDs: [String] = []
        var holdUsage = false
        var usageContinuation: CheckedContinuation<Void, Never>?
        var loginCount = 0
        var fail = false
        var delay = false

        func statuses() -> [DistillAccountStatus] { statusesValue }
        var routing = DistillAutoRouting()
        var lastID: String?
        var loadContinuation: CheckedContinuation<DistillAccountsState, Error>?
        var holdLoad = false
        var holdSave = false
        var saveCount = 0
        var saveContinuation: CheckedContinuation<Void, Never>?
        var loadError: Error?
        func loadState() async throws -> DistillAccountsState {
            if let loadError { throw loadError }
            if holdLoad { return try await withCheckedThrowingContinuation { loadContinuation = $0 } }
            return .init(accounts: statusesValue, routing: routing)
        }
        func add(id: String, provider: DistillAccountProvider, label: String) async throws {
            lastID = id
            statusesValue.append(.init(provider: provider, connected: false, id: id, label: label, legacy: false))
        }
        func rename(id: String, label: String) async throws { lastID = id }
        func remove(id: String) async throws { lastID = id; statusesValue.removeAll { $0.id == id } }
        func refreshUsage(id: String) async throws -> DistillAccountQuota {
            lastID = id
            refreshedIDs.append(id)
            if holdUsage { await withCheckedContinuation { usageContinuation = $0 } }
            guard let quota = quotaByID[id] else { throw DistillAccountError.failed("Quota unavailable") }
            statusesValue = statusesValue.map {
                $0.id == id ? .init(provider: $0.provider, connected: $0.connected, id: id, label: $0.label, quota: quota) : $0
            }
            return quota
        }
        func saveRouting(_ routing: DistillAutoRouting) async throws {
            if holdSave { await withCheckedContinuation { saveContinuation = $0 } }
            saveCount += 1
            self.routing = routing
        }
        func login(id: String, onURL: @escaping @Sendable (URL) -> Void) async throws {
            lastID = id
            loginCount += 1
            if delay { try await Task.sleep(nanoseconds: 10_000_000_000) }
            if fail { throw DistillAccountError.failed("login failed") }
            statusesValue = statusesValue.map { $0.id == id ? DistillAccountStatus(provider: $0.provider, connected: true, id: id, label: $0.label, legacy: $0.legacy) : $0 }
        }
        func logout(id: String) async throws {
            lastID = id
            statusesValue = statusesValue.map { $0.id == id ? DistillAccountStatus(provider: $0.provider, connected: false, id: id, label: $0.label, legacy: $0.legacy) : $0 }
        }
    }

    func test_sidebarFollowsBackgroundUsageRefreshAndRecovery() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let context = try AppContext(channel: .debug, appSupportOverride: support.path)
        let accounts = Accounts()
        accounts.statusesValue = [.init(provider: .claude, connected: true, id: "a")]
        accounts.holdUsage = true
        let controller = DistillAccountsController(accounts: accounts)
        context.distillAccountsController = controller
        let sidebar = SidebarViewModel(context: context, router: AppCommandRouter(context: context))
        let refresh = Task { await controller.refreshAllUsage() }
        for _ in 0..<100 where accounts.usageContinuation == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(sidebar.accountUsageIsRefreshing, "Periodic and Settings probes must show in the popover")
        accounts.usageContinuation?.resume()
        let failed = await refresh.value
        XCTAssertFalse(failed)
        XCTAssertFalse(sidebar.accountUsageIsRefreshing)
        XCTAssertNotNil(sidebar.accountUsageRefreshError)
        XCTAssertNil(sidebar.accountUsageLastUpdated)

        accounts.holdUsage = false
        accounts.quotaByID["a"] = .init(accountID: "a", checkedAt: "now", status: "available", remainingPercent: 60)
        let now = Date()
        let recovered = await controller.refreshAllUsage(now: now)
        XCTAssertTrue(recovered)
        XCTAssertNil(sidebar.accountUsageRefreshError, "Recovery outside the popover must clear its old error")
        XCTAssertEqual(sidebar.accountUsageLastUpdated, now)
        XCTAssertEqual(sidebar.accountUsageEntries.first?.usage?.ringPercent, 40)
        let skipped = await controller.refreshAllUsage(
            minimumInterval: DistillAccountsController.periodicUsageProbeInterval, now: now.addingTimeInterval(1))
        XCTAssertFalse(skipped)
        XCTAssertNil(sidebar.accountUsageRefreshError, "Skipping a recent probe is not a refresh failure")
        XCTAssertEqual(sidebar.accountUsageLastUpdated, now)
        XCTAssertEqual(accounts.refreshedIDs, ["a", "a"])
    }

    func test_usageRefreshLoadsAccountsAndSkipsPrepaidAndDisconnectedAccounts() async {
        let accounts = Accounts()
        let controller = DistillAccountsController(accounts: accounts)
        accounts.statusesValue = [
            .init(provider: .claude, connected: true, id: "a"),
            .init(provider: .claude, connected: true, id: "b"),
            .init(provider: .openrouter, connected: true),
            .init(provider: .grok, connected: false)
        ]
        accounts.quotaByID = Dictionary(uniqueKeysWithValues: ["a", "b"].map {
            ($0, DistillAccountQuota(accountID: $0, checkedAt: "now", status: "available", remainingPercent: 0))
        })
        let refreshed = await controller.refreshAllUsage()
        XCTAssertTrue(refreshed)
        XCTAssertEqual(accounts.refreshedIDs, ["a", "b"], "Load current logins before probing, not the initial disconnected list")
        XCTAssertEqual(AccountUsageEntry.entries(controller.statuses).compactMap { $0.usage?.ringPercent }, [100, 100])
    }

    func test_failedQuotaDoesNotReportSuccessButOtherAccountsStillRefresh() async {
        let accounts = Accounts()
        accounts.statusesValue = [.init(provider: .claude, connected: true, id: "a"), .init(provider: .claude, connected: true, id: "b")]
        accounts.quotaByID["b"] = .init(accountID: "b", checkedAt: "now", status: "available", remainingPercent: 0)
        let controller = DistillAccountsController(accounts: accounts)
        let refreshed = await controller.refreshAllUsage()
        XCTAssertFalse(refreshed, "A CLI error must fail the refresh without skipping other accounts")
        XCTAssertEqual(accounts.refreshedIDs, ["a", "b"])
    }

    func test_unavailableCachedQuotaIsNotASuccessfulRefresh() async {
        let accounts = Accounts()
        accounts.statusesValue = [.init(provider: .claude, connected: true, id: "a")]
        accounts.quotaByID["a"] = .init(accountID: "a", checkedAt: "now", status: "unavailable", remainingPercent: 6)
        let controller = DistillAccountsController(accounts: accounts)
        let refreshed = await controller.refreshAllUsage()
        XCTAssertFalse(refreshed, "The CLI can return successfully while retaining an unavailable cached quota")
        XCTAssertTrue(AccountUsageEntry.entries(controller.statuses)[0].usageIsStale)
    }

    func test_periodicUsageProbeIsThrottledButUserRefreshIsNot() async {
        // WHY: probing every Claude account each minute hit Anthropic's 429 and
        // left every quota stale; the user's refresh must still probe at once.
        let accounts = Accounts()
        accounts.statusesValue = [.init(provider: .claude, connected: true, id: "a")]
        accounts.quotaByID["a"] = .init(accountID: "a", checkedAt: "now", status: "available", remainingPercent: 50)
        let controller = DistillAccountsController(accounts: accounts)
        let start = Date()
        let interval = DistillAccountsController.periodicUsageProbeInterval
        let first = await controller.refreshAllUsage(minimumInterval: interval, now: start)
        let throttled = await controller.refreshAllUsage(minimumInterval: interval, now: start.addingTimeInterval(60))
        XCTAssertTrue(first)
        XCTAssertFalse(throttled)
        XCTAssertEqual(accounts.refreshedIDs, ["a"], "A periodic tick inside the interval must not probe again")
        let manual = await controller.refreshAllUsage(now: start.addingTimeInterval(61))
        let later = await controller.refreshAllUsage(minimumInterval: interval, now: start.addingTimeInterval(61 + interval))
        XCTAssertTrue(manual)
        XCTAssertTrue(later)
        XCTAssertEqual(accounts.refreshedIDs, ["a", "a", "a"])
        XCTAssertFalse(controller.isRefreshingUsage)
    }

    func test_overlappingUsageRefreshesShareOneProbe() async {
        let accounts = Accounts()
        accounts.statusesValue = [.init(provider: .claude, connected: true, id: "a")]
        accounts.quotaByID["a"] = .init(accountID: "a", checkedAt: "now", status: "available", remainingPercent: 0)
        accounts.holdUsage = true
        let controller = DistillAccountsController(accounts: accounts)
        let first = Task { await controller.refreshAllUsage() }
        for _ in 0..<100 where accounts.usageContinuation == nil { await Task.yield() }
        let second = Task { await controller.refreshAllUsage() }
        for _ in 0..<10 { await Task.yield() }
        accounts.usageContinuation?.resume()
        let results = await (first.value, second.value)
        XCTAssertTrue(results.0 && results.1)
        XCTAssertEqual(accounts.refreshedIDs, ["a"], "The timer and open popover must not issue duplicate quota requests")
    }

    func test_missingDistillInstallsOnceAndRefreshesAfterSuccess() async {
        var installerCalls = 0
        var refreshCalls = 0
        let accounts = Accounts()
        accounts.loadError = DistillAccountError.failed("Distill is not installed.")
        let controller = DistillAccountsController(
            accounts: accounts,
            installer: { installerCalls += 1; return "/tmp/distill" },
            resolveBinary: { nil },
            didChange: { _, succeeded in if succeeded { refreshCalls += 1 } }
        )
        await controller.refreshAndWait()
        XCTAssertNotNil(controller.lastError)
        accounts.loadError = nil
        controller.ensureDistillInstalled()
        XCTAssertEqual(controller.installState, .installing)
        for _ in 0..<100 where controller.installState == .installing {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(controller.installState, .installed)
        XCTAssertEqual(installerCalls, 1)
        XCTAssertEqual(refreshCalls, 1)
        await controller.refreshAndWait()
        XCTAssertTrue(controller.hasLoadedState, "The same controller must read the installed CLI without restarting")
        XCTAssertNil(controller.lastError, "The pre-install read failure must disappear after recovery")
    }

    func test_installIsSingleFlightWhileInstallerWaits() async {
        let entered = expectation(description: "installer started off the main actor")
        let semaphore = DispatchSemaphore(value: 0)
        var installerCalls = 0
        defer { semaphore.signal() }
        let controller = DistillAccountsController(
            accounts: Accounts(),
            installer: {
                installerCalls += 1
                entered.fulfill()
                semaphore.wait()
                return "/tmp/distill"
            },
            resolveBinary: { nil }
        )
        controller.ensureDistillInstalled()
        controller.ensureDistillInstalled()
        controller.ensureDistillInstalled()
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertEqual(controller.installState, .installing)
        XCTAssertEqual(installerCalls, 1)
    }

    func test_installFailureShowsOfficialCommandAndRetryRunsInstallerAgain() async {
        var installerCalls = 0
        let controller = DistillAccountsController(
            accounts: Accounts(),
            installer: {
                installerCalls += 1
                throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "network unavailable"])
            },
            resolveBinary: { nil }
        )
        controller.ensureDistillInstalled()
        for _ in 0..<100 where controller.installState == .installing {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        guard case .failed(let message) = controller.installState else { return XCTFail("expected failed state") }
        XCTAssertTrue(message.contains(DistillProvisioner.installPlan().commandLine))
        controller.retryDistillInstall()
        for _ in 0..<100 where controller.installState == .installing {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(installerCalls, 2)
    }

    func test_alreadyInstalledSkipsInstallerAndRefreshesOnce() async {
        var installerCalls = 0
        var refreshCalls = 0
        let controller = DistillAccountsController(
            accounts: Accounts(),
            installer: { installerCalls += 1; return "/tmp/distill" },
            resolveBinary: { "/tmp/distill" },
            didChange: { _, succeeded in if succeeded { refreshCalls += 1 } }
        )
        controller.ensureDistillInstalled()
        controller.ensureDistillInstalled()
        for _ in 0..<100 where !controller.hasLoadedState {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(controller.installState, .installed)
        XCTAssertEqual(installerCalls, 0)
        XCTAssertEqual(refreshCalls, 1, "An installation discovered after setup must refresh the catalog exactly once")
        XCTAssertTrue(controller.hasLoadedState)
    }

    func test_loginAllowsOnlyOneOperationAndCancelClearsBusyState() async {
        let accounts = Accounts()
        accounts.delay = true
        let controller = DistillAccountsController(accounts: accounts)
        controller.login(.grok)
        XCTAssertEqual(controller.busyProvider, .grok)
        for _ in 0..<50 where accounts.loginCount == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        controller.login(.claude)
        XCTAssertEqual(accounts.loginCount, 1)
        controller.cancel()
        XCTAssertNil(controller.busyProvider)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertNil(controller.busyProvider)
    }

    func test_loginSuccessRefreshesStatusAndPublishesProviderUpdate() async throws {
        let accounts = Accounts()
        let providerEvents = expectation(description: "agent.provider.updated carries account operation start, refresh, and end")
        providerEvents.expectedFulfillmentCount = 3
        let eventToken = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { event in
            guard event.kind == "agent.provider.updated",
                  event.payload.objectValue?["provider"] == .string("claude") else { return }
            providerEvents.fulfill()
        }
        defer { EventBus.shared.unsubscribe(eventToken) }
        var successfulRefreshes = 0
        let controller = DistillAccountsController(accounts: accounts) { _, succeeded in
            if succeeded { successfulRefreshes += 1 }
        }
        controller.login(.claude)
        for _ in 0..<50 where controller.busyProvider != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(controller.busyProvider)
        XCTAssertEqual(controller.statuses.first { $0.provider == .claude }?.connected, true)
        XCTAssertEqual(successfulRefreshes, 1)
        await fulfillment(of: [providerEvents], timeout: 2)
    }

    func test_loginFailureSurfacesErrorAndClearsBusyState() async throws {
        let accounts = Accounts()
        accounts.fail = true
        let controller = DistillAccountsController(accounts: accounts)
        controller.login(.grok)
        for _ in 0..<50 where controller.busyProvider != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(controller.lastError, "login failed")
        XCTAssertNil(controller.busyProvider)
        await controller.refreshAndWait()
        XCTAssertEqual(controller.lastError, "login failed", "Background recovery must not dismiss an unrelated sign-in failure")
    }
    func test_namedRowsUseExactIDAndRejectLateRefreshAfterCancel() async throws {
        let accounts = Accounts()
        accounts.statusesValue = [
            .init(provider: .chatgpt, connected: false, id: "first", label: "Personal", legacy: false),
            .init(provider: .chatgpt, connected: false, id: "second", label: "Work", legacy: false)
        ]
        let controller = DistillAccountsController(accounts: accounts)
        controller.login(accountID: "second")
        XCTAssertEqual(controller.busyAccountID, "second")
        for _ in 0..<50 where controller.isBusy { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(accounts.lastID, "second")
        XCTAssertFalse(controller.statuses[0].connected)
        XCTAssertTrue(controller.statuses[1].connected)
        accounts.holdLoad = true
        controller.refresh()
        for _ in 0..<50 where accounts.loadContinuation == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        let late = accounts.loadContinuation
        accounts.holdLoad = false
        accounts.delay = true
        controller.login(accountID: "first")
        controller.cancel()
        late?.resume(returning: .init(accounts: [], routing: .init(enabled: true)))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(controller.statuses.count, 2)
        XCTAssertFalse(controller.routing.enabled)
        XCTAssertFalse(controller.isBusy)
    }

    func test_addGeneratesNamedIDAndQuotaFailureKeepsIdentity() async throws {
        let accounts = Accounts()
        let controller = DistillAccountsController(accounts: accounts)
        controller.add(provider: .claude, label: "Work")
        XCTAssertTrue(controller.isBusy)
        for _ in 0..<50 where controller.isBusy { try await Task.sleep(nanoseconds: 10_000_000) }
        let id = try XCTUnwrap(accounts.lastID)
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertEqual(id, id.lowercased())
        XCTAssertEqual(controller.statuses.last?.label, "Work")
        controller.refreshUsage(accountID: id)
        XCTAssertEqual(controller.busyAccountID, id)
        for _ in 0..<50 where controller.isBusy { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(controller.lastError, "Quota unavailable")
        XCTAssertFalse(controller.isBusy)
    }

    func test_routingSaveStaysBusyWithoutAccountUntilAuthoritativeRefresh() async throws {
        let accounts = Accounts()
        accounts.holdSave = true
        let controller = DistillAccountsController(accounts: accounts)
        await controller.refreshAndWait()
        _ = await controller.discoverModels {
            [AgentModelDescriptor(id: "discovered", label: "Discovered", provider: .distill, accountProvider: "chatgpt"),
             AgentModelDescriptor(id: "other", label: "Other", provider: .distill, accountProvider: "claude")]
        }
        let draft = DistillAutoRouting(enabled: true, options: [
            .init(id: "option", accountID: "legacy-chatgpt", mainModel: "discovered", workerFallbackModel: "other"),
            .init(id: "second", accountID: "legacy-claude", mainModel: "other", workerModel: "discovered")
        ])
        var invalid = draft
        invalid.options[0].mainModel = "auto"
        controller.saveRouting(invalid)
        XCTAssertFalse(controller.isBusy)
        XCTAssertNotNil(controller.lastError)
        XCTAssertNil(accounts.saveContinuation)
        controller.saveRouting(draft)
        XCTAssertTrue(controller.isBusy)
        XCTAssertNil(controller.busyAccountID)
        XCTAssertNil(controller.busyProvider)
        XCTAssertFalse(controller.routing.enabled)
        for _ in 0..<50 where accounts.saveContinuation == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        accounts.saveContinuation?.resume()
        for _ in 0..<50 where controller.isBusy { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(controller.routing, draft)
        XCTAssertFalse(controller.isBusy)
        XCTAssertNil(controller.lastError)

        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let context = try AppContext(channel: .debug, appSupportOverride: support.path)
        context.distillAccountsController = controller
        let readback = try await AppCommandRouter(context: context).getDistillRouting()
        let options = try XCTUnwrap(readback.objectValue?["options"]?.arrayValue)
        XCTAssertEqual(options.map { $0.objectValue?["worker_fallback_model"] }, [.string("other"), .null])
    }

    // WHY: the path was read once, at launch. After it was corrected in Settings, sign-in, Auto routing
    // and usage kept calling the old program until MacCode was started again, while runs used the new one.
    func test_accountsUseTheDistillPathOfSettings_becauseTheControllerOutlivesAChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try AppContext(channel: .debug, appSupportOverride: root.appendingPathComponent("support").path)
        func program(_ name: String, _ body: String) throws -> String {
            let file = root.appendingPathComponent(name)
            try ("#!/bin/sh\n" + body).write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            return file.path
        }
        try context.settingsRepo.set("cli.distill.path", program("wrong", "echo '{}'\n"))
        let controller = context.distillAccountsController
        await controller.refreshAndWait()
        XCTAssertFalse(controller.hasLoadedState, "precondition: the first program is not Distill")

        let right = try program("right", """
        case "$*" in
          "accounts list") echo '[{"id":"work","provider":"grok","connected":true,"label":"Work","legacy":false}]';;
          *) echo '{"enabled":false,"strategy":"ordered_first","options":[]}';;
        esac
        """)
        SettingsViewModel(context: context).setDistillPath(right)
        await controller.refreshAndWait()

        XCTAssertEqual(controller.statuses.map(\.id), ["work"])
        XCTAssertNil(controller.lastError)
        // A Bot in a VM renews its Mac sign-in with this program when its run names none (Auto).
        let run = AgentRunRequest(threadId: AgentThreadID(), provider: .distill, model: "auto", cwd: root.path, prompt: "x")
        let resolver = try XCTUnwrap(context.botGuestRunResolver)
        let guest = try XCTUnwrap(Mirror(reflecting: resolver).descendant("deps") as? BotGuestRunResolver.Dependencies)
        XCTAssertEqual(guest.hostBinary(run), right)
    }

    // The Auto profile is shared; tapping Auto must turn it on without a guide round trip.
    func test_enableAutoSavesEnabledProfileWithSavedOptions() async {
        let accounts = Accounts()
        accounts.routing = DistillAutoRouting(enabled: false, options: [.init(id: "option", accountID: "legacy-chatgpt", mainModel: "m")])
        let controller = DistillAccountsController(accounts: accounts)
        let enabled = await controller.enableAuto()
        XCTAssertTrue(enabled)
        XCTAssertEqual(accounts.saveCount, 1)
        XCTAssertTrue(accounts.routing.enabled)
        XCTAssertEqual(accounts.routing.options.count, 1)
        XCTAssertTrue(controller.routing.enabled)
        XCTAssertFalse(controller.isBusy)
    }

    // Without options there is nothing to enable; the caller must open the guide instead.
    func test_enableAutoWithoutOptionsReturnsFalseAndDoesNotSave() async {
        let accounts = Accounts()
        let controller = DistillAccountsController(accounts: accounts)
        let enabled = await controller.enableAuto()
        XCTAssertFalse(enabled)
        XCTAssertEqual(accounts.saveCount, 0)
        XCTAssertFalse(accounts.routing.enabled)
    }

    // Tapping Auto when the profile is already on must not rewrite the shared accounts file.
    func test_enableAutoWhenAlreadyEnabledReturnsTrueWithoutSaving() async {
        let accounts = Accounts()
        accounts.routing = DistillAutoRouting(enabled: true, options: [.init(id: "option", accountID: "legacy-chatgpt", mainModel: "m")])
        let controller = DistillAccountsController(accounts: accounts)
        let enabled = await controller.enableAuto()
        XCTAssertTrue(enabled)
        XCTAssertEqual(accounts.saveCount, 0)
    }
}
