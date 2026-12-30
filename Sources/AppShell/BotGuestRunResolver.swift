import Foundation
import os
import AgentRuntime
import CoreModel
import Persistence
import SocketServer

private let guestResolverLog = Logger(subsystem: "io.remotecode.agent", category: "bot.guest")

/// The bot container a guest run executes in, once it is current, running and
/// has the run's workspace mounted.
struct BotGuestVM: Equatable, Sendable {
    var container: String
    /// `docker info` Architecture (picks the guest Distill asset).
    var dockerArch: String
    /// Host paths bound at the same path inside the guest.
    var mountedWorkspaces: [String]
}

/// Brings a bot's container up for a guest run. Blocking (Docker CLI); the
/// resolver calls it on a dispatch queue, never on the cooperative pool.
protocol BotGuestVMPreparing: Sendable {
    /// `workspace` nil: a workspace-less (desk) thread, provision only.
    func prepare(
        botID: BotID,
        threadID: AgentThreadID,
        workspace: String?,
        registeredWorkspaces: Set<String>
    ) throws -> BotGuestVM
    /// A run in `container` failed: what `prepare` remembers having verified
    /// about it is verified again on the next run.
    func runFailed(container: String)
}

extension BotGuestVMPreparing {
    func runFailed(container: String) {}
}

/// Decides and prepares, per Distill run, whether it runs inside its bot's
/// Linux guest (plan A).
///
/// Only threads carrying the durable guest marker (`BotGuestRuntime`) on a
/// `.vm` target go to the guest; legacy `.vm` threads keep their Mac sessions.
/// A guest thread never falls back to the Mac: every failure throws.
///
/// Conversations run on one bot VM in parallel. The registry claim
/// (`tryBegin`) is taken here, at the spawn point every send path goes
/// through, and is refused only while a rebuild or stop holds the VM ("The
/// VM is busy"); the coordinator's run-finished callback frees it. A
/// contextual run shares its identity's VM like an ordinary run; delegated
/// runs share it too and keep their claim until guest termination is
/// confirmed. Its lease is per run, so a retry of the same run waits for that
/// run's teardown without blocking other conversations.
///
/// Stop while a run is still preparing (an image build can take minutes)
/// invalidates the run's acceptance permit; preparation then stops at its
/// next step and undoes what it did, so nothing is provisioned, copied or
/// spawned for a run the user already stopped.
final class BotGuestRunResolver: DistillGuestLaunchResolving, @unchecked Sendable {
    struct Dependencies: @unchecked Sendable {
        var threadRepo: AgentThreadRepository
        var botStore: BotStore
        var appSupport: URL
        var registry: BotVMRunRegistry = .shared
        var isDelegatedRun: @Sendable (AgentRunID, AgentThreadID) -> Bool = { _, _ in false }
        var delegatedParentRun: @Sendable (AgentRunID, AgentThreadID) -> AgentRunID? = { _, _ in nil }
        var onVMAvailable: @Sendable (BotID, AgentThreadID) -> Void = { _, _ in }
        var leases = DistillGuestLeases()
        var barrier: DistillGuestLaunchBarrier
        var gateway: BotGuestMCPGateway
        var vm: any BotGuestVMPreparing
        /// In-guest path of the verified Distill binary for a Docker
        /// architecture, given what `latestGuestVersion` answered.
        var binaryGuestPath: @Sendable (_ latest: DistillVersion?, _ dockerArch: String) async throws -> String
        /// Renews the Mac sign-in a run's model uses when it expires soon.
        var refresh: @Sendable (_ hostHome: URL, _ provider: DistillAccountProvider?) async throws -> Void
        var dockerExecutable: @Sendable () throws -> String
        /// Registered workspace roots by id (MainActor state in the app).
        var workspaces: @Sendable () async -> [WorkspaceID: String]
        var prepareContextRuntime: (@Sendable (AgentRunRequest, AgentRunID?, String, Bool) async throws -> BotContextGuestResources)? = nil
        var contextualAdmissions: BotContextRunAdmissions? = nil
        var contextDockerArchitecture: (@Sendable () throws -> String)? = nil
        /// The Mac distill binary, for account renewals (nil: not installed).
        var hostBinary: @Sendable (_ request: AgentRunRequest) -> String?
        /// The latest Distill release, which the guest runs (nil: GitHub
        /// cannot say now). It does not depend on the VM, so it is asked
        /// while the VM comes up.
        var latestGuestVersion: @Sendable () async -> DistillVersion? = { nil }
        /// The Codex client version the Mac's Distill would name to ChatGPT
        /// for a run with this host environment (`DistillCodexClientVersion`);
        /// nil when it would use its built-in default. Runs while the VM
        /// comes up, like `latestGuestVersion`.
        var codexClientVersion: @Sendable (_ hostEnvironment: [String: String]) async -> String? = { _ in nil }
        var gitIdentity: @Sendable () -> GitIdentity?
        /// The app's own environment, under the run's (DISTILL_HOME, model keys).
        var processEnvironment: [String: String] = ProcessInfo.processInfo.environment
        var heartbeatInterval: TimeInterval = BotGuestLeaseHeartbeat.interval
        /// How long a run start waits for the other sign-ins to be renewed.
        var otherSignInWait: TimeInterval = 3
        /// How often a host home's credential mirror renews the sign-ins of live runs.
        var credentialRefreshInterval: TimeInterval = 5 * 60
        /// False in a process that does not own the app's bot guests (the
        /// scheduled-task agent): its guest threads fail instead of racing
        /// the app for the same bot.
        var hostsGuestRuns = true
    }

    private let deps: Dependencies
    private let lock = NSLock()
    private var mirrors: [String: DistillGuestCredentialMirror] = [:]
    /// The latest prepare's binary and environment per host home, read by the mirror's renewals.
    private var renewalInputs: [String: (binary: String?, environment: [String: String])] = [:]
    /// Plans handed out and not yet torn down, by run id.
    private var livePlans: [String: (plan: DistillGuestLaunchPlan, threadID: AgentThreadID, retainsVMClaim: Bool)] = [:]

    init(_ dependencies: Dependencies) {
        self.deps = dependencies
    }

    func retainsExclusiveVMClaim(runID: AgentRunID) -> Bool {
        lock.withLock { livePlans[runID.value.uuidString.lowercased()]?.retainsVMClaim == true }
    }

    // MARK: - DistillGuestLaunchResolving


    func isGuestThread(_ threadId: AgentThreadID) -> Bool {
        (try? deps.threadRepo.guestPlacement(of: threadId))??.runsInGuest == true
    }

    func preservesSessionIdentity(_ threadId: AgentThreadID) -> Bool {
        guard deps.contextualAdmissions?.hasAdmission(threadID: threadId) == true else { return false }
        do { return try deps.botStore.conversationContextPin(linkedTo: threadId) != nil }
        catch { return true }
    }

    var supportsGuestRecovery: Bool { deps.hostsGuestRuns }

    func resynchronizeGuest(_ request: AgentRunRequest) async throws -> Bool {
        try Task.checkCancellation()
        guard deps.hostsGuestRuns,
              request.runAsUser.map({ $0.uid == getuid() }) ?? true,
              deps.contextualAdmissions?.hasAdmission(for: request.runId) != true,
              deps.contextualAdmissions?.hasAdmission(threadID: request.threadId) != true,
              try deps.botStore.conversationContextPin(linkedTo: request.threadId) == nil,
              let placement = try deps.threadRepo.guestPlacement(of: request.threadId), placement.runsInGuest,
              let thread = try deps.threadRepo.get(id: request.threadId) else { return false }
        let botID = try dockerBot(of: thread)
        let destination = try deps.botStore.threadExecutionDestination(thread.id)
            ?? deps.botStore.executionDestination(botID: botID)
        guard destination.target == .vm else { return false }
        try deps.botStore.validateExecutionDestination(destination, botID: botID, workspaceID: thread.workspaceId, contextPin: nil)
        let resourceID = try deps.botStore.guestResourceID(botID: botID, threadID: thread.id)
        guard !BotComputerControl.shared.isControlledByUser(botID, resourceID: resourceID),
              deps.registry.claim(botID: botID, threadID: thread.id, resourceID: resourceID)?.runID == request.runId else { return false }
        let environment = deps.processEnvironment.merging(request.environment) { _, run in run }
        let hostHome = DistillProvisioner.homeURL(environment: environment)
        let runID = request.runId.value.uuidString.lowercased()
        // Only re-copy current credentials; token renewal remains owned by normal preflight.
        return try lock.withLock {
            guard let plan = livePlans[runID]?.plan, plan.container == BotComputerGuestSpec.containerName(botID: resourceID),
                  let mirror = mirrors[hostHome.path] else { return false }
            try Task.checkCancellation()
            return try mirror.resynchronize(runID: runID)
        }
    }

    func prepare(
        _ request: AgentRunRequest,
        progress: @escaping @Sendable (DistillGuestStage) -> Void
    ) async throws -> DistillGuestLaunchPlan? {
        if deps.contextualAdmissions?.hasAdmission(for: request.runId) == true,
           try deps.botStore.conversationContextPin(linkedTo: request.threadId) != nil {
            let work = Task {
                try await self.preparePinnedContextRuntime(request, progress: progress)
            }
            request.acceptancePermit?.onInvalidate { work.cancel() }
            return try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
        }
        guard let placement = try deps.threadRepo.guestPlacement(of: request.threadId),
              placement.runsInGuest else { return nil }
        let stamps = BotGuestPrepareIntervals()
        let work = Task {
            // Covers the launch barrier and the run claim, until the first
            // stage is reported.
            stamps.begin(.starting)
            defer { stamps.end() }
            return try await self.prepareGuestRun(request, placement: placement) { stage in
                stamps.begin(stage)
                progress(stage)
            }
        }
        request.acceptancePermit?.onInvalidate { work.cancel() }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private func preparePinnedContextRuntime(
        _ request: AgentRunRequest,
        progress: @escaping @Sendable (DistillGuestStage) -> Void
    ) async throws -> DistillGuestLaunchPlan {
        let unavailable = DistillGuestLaunchError.unavailable(
            L("Contextual execution is unavailable until runtime isolation is verified.")
        )
        guard deps.hostsGuestRuns else { throw unavailable }
        try await deps.barrier.wait()
        try Task.checkCancellation()
        guard let prepareContextRuntime = deps.prepareContextRuntime else { throw unavailable }
        guard let admissions = deps.contextualAdmissions else {
            let resources = try await prepareContextRuntime(request, nil, "", false)
            if resources.hasCredentialMaterial { progress(.preparingAgent) }
            try await Self.blocking { try resources.cancel() }
            throw unavailable
        }
        guard let admission = try admissions.consume(request) else {
            let resources = try await prepareContextRuntime(request, nil, "", false)
            if resources.hasCredentialMaterial { progress(.preparingAgent) }
            try await Self.blocking { try resources.cancel() }
            throw unavailable
        }
        let identity = try deps.botStore.contextRuntimeIdentity(pin: admission.pin, threadID: request.threadId)
        guard !BotComputerControl.shared.isControlledByUser(admission.pin.botID, resourceID: identity.storageBotID) else {
            throw DistillGuestLaunchError.unavailable(L("You are controlling this VM. Return control before starting a conversation."))
        }
        let claim = BotVMRunRegistry.Entry(threadID: request.threadId, runID: request.runId,
            title: (try deps.threadRepo.get(id: request.threadId))?.title ?? L("Conversation"), workspace: request.cwd)
        if let holder = deps.registry.tryBegin(botID: admission.pin.botID, entry: claim, resourceID: identity.storageBotID,
                                              allowsSameThreadExclusive: false,
                                              parentRunID: deps.delegatedParentRun(request.runId, request.threadId)) {
            throw DistillGuestLaunchError.busy(L("The VM is busy in %1$@", holder.title))
        }
        let lease = try await deps.leases.acquire(Self.contextLeaseKey(identity: identity, runID: request.runId))
        var resources: BotContextGuestResources?
        var heartbeat: BotGuestLeaseHeartbeat?
        do {
            func validate() throws {
                try Task.checkCancellation()
                guard admission.validates() else { throw unavailable }
            }
            try validate()
            guard request.providerBinary == nil,
                  request.extraArgs.isEmpty, request.providerThreadId == admission.resumeCursor,
                  !admission.model.isEmpty, request.model == admission.model,
                  let architecture = deps.contextDockerArchitecture else { throw unavailable }
            progress(.preparingAgent)
            let latestGuestVersion = await deps.latestGuestVersion()
            try validate()
            let dockerArch = try architecture()
            let binaryPath = try await deps.binaryGuestPath(latestGuestVersion, dockerArch)
            try validate()
            let dockerExecutable = try deps.dockerExecutable()
            progress(.startingVM)
            let prepared = try await prepareContextRuntime(request, admission.parentRunID, admission.providerConfiguration, true)
            resources = prepared
            try validate()
            guard let envFile = prepared.envFileURL else { throw unavailable }
            let runID = request.runId.value.uuidString.lowercased()
            let guestHome = BotComputerGuestSpec.guestHomeURL(appSupport: deps.appSupport, botID: prepared.identity.storageBotID)
            let leaseHeartbeat = try BotGuestLeaseHeartbeat(guestHome: guestHome, runID: runID, interval: deps.heartbeatInterval)
            heartbeat = leaseHeartbeat
            let computedGuestCwd: String
            switch admission.pin.context {
            case .general: computedGuestCwd = BotComputerGuestSpec.guestUserHome
            case .workspace: computedGuestCwd = request.cwd
            }
            let guestCwd = Self.guestResumeCwd(request, guestHome: guestHome, computed: computedGuestCwd, mounted: [])
            let guestCommand = try DistillGuestLaunchPlan.guestCommand(binaryPath: binaryPath, for: request)
            try validate()
            progress(.launching)
            try validate()
            let plan = DistillGuestLaunchPlan(
                runID: runID, dockerExecutable: dockerExecutable, container: prepared.container,
                guestCwd: guestCwd, guestCommand: guestCommand, envFileURL: envFile, lease: lease,
                teardown: { [weak self] _ in
                    leaseHeartbeat.stop()
                    do { try await Self.blocking { try prepared.cancel() } }
                    catch { guestResolverLog.error("bot.context.finish_failed run=\(runID, privacy: .public)") }
                    self?.forgetPlan(runID: runID)
                },
                onSessionOpened: admission.recordOpened
            )
            lock.withLock { livePlans[runID] = (plan, request.threadId, false) }
            return plan
        } catch {
            heartbeat?.stop()
            if let resources {
                do { try await Self.blocking { try resources.cancel() } }
                catch { guestResolverLog.error("bot.context.prepare_cleanup_failed run=\(request.runId.value.uuidString.lowercased(), privacy: .public)") }
            }
            await lease.release()
            throw Self.launchError(error)
        }
    }

    static func contextLeaseKey(identity: BotContextRuntimeIdentity, runID: AgentRunID) -> String {
        "\(identity.storageBotID.value.uuidString.lowercased()):\(runID.value.uuidString.lowercased())"
    }

    private func prepareGuestRun(
        _ request: AgentRunRequest,
        placement: AgentThreadGuestPlacement,
        progress: @escaping @Sendable (DistillGuestStage) -> Void
    ) async throws -> DistillGuestLaunchPlan {
        guard placement.guestRuntime == BotGuestRuntime.distillV1 else {
            throw DistillGuestLaunchError.unavailable(
                L("this conversation was set up by a newer MacCode; update MacCode to run it.")
            )
        }
        guard deps.hostsGuestRuns else {
            throw DistillGuestLaunchError.unavailable(L("bot Linux VM runs only start from the MacCode app."))
        }
        // The guest gets the app user's own sign-ins; a run meant for another
        // macOS user must not run with them.
        if let runAsUser = request.runAsUser, runAsUser.uid != getuid() {
            throw DistillGuestLaunchError.unavailable(
                L("this conversation runs as the macOS user %1$@; bot Linux VM runs use only your own accounts.", runAsUser.shortName)
            )
        }
        guard let thread = try deps.threadRepo.get(id: request.threadId) else {
            throw DistillGuestLaunchError.unavailable(L("the conversation no longer exists."))
        }
        let botID = try dockerBot(of: thread)
        let destination = try deps.botStore.threadExecutionDestination(thread.id)
            ?? deps.botStore.executionDestination(botID: botID)
        try deps.botStore.validateExecutionDestination(
            destination, botID: botID, workspaceID: thread.workspaceId,
            contextPin: deps.botStore.conversationContextPin(linkedTo: thread.id)
        )
        let machine = try destination.virtualMachineID.flatMap { try deps.botStore.virtualMachine(id: $0) }
        if let workspaceID = machine?.workspaceID, await deps.workspaces()[workspaceID] == nil {
            throw DistillGuestLaunchError.unavailable(L("This VM's workspace is no longer available."))
        }
        let resourceID = try deps.botStore.guestResourceID(botID: botID, threadID: thread.id)
        guard !BotComputerControl.shared.isControlledByUser(botID, resourceID: resourceID) else {
            throw DistillGuestLaunchError.unavailable(L("You are controlling this VM. Return control before starting a conversation."))
        }
        try await deps.barrier.wait()

        let delegated = deps.isDelegatedRun(request.runId, request.threadId)
        let claim = BotVMRunRegistry.Entry(
            threadID: request.threadId, runID: request.runId, title: thread.title, workspace: request.cwd
        )
        if let holder = deps.registry.tryBegin(botID: botID, entry: claim, resourceID: resourceID,
                                              allowsSameThreadExclusive: false,
                                              parentRunID: deps.delegatedParentRun(request.runId, request.threadId)) {
            throw DistillGuestLaunchError.busy(L("The VM is busy in %1$@", holder.title))
        }
        // Failed preparation leaves release to the coordinator. A prepared
        // delegated run shares the VM and keeps its claim until guest
        // termination is confirmed; all runs stay shared.
        let leaseKey = resourceID.value.uuidString.lowercased()
        let runID = request.runId.value.uuidString.lowercased()
        var undo: [() -> Void] = []
        do {
            // A lease handed over just before a Stop is this run's to free.
            try Task.checkCancellation()
            progress(.startingVM)
            var workspace = try await workspaceRoot(of: thread)
            if workspace == nil, let workspaceID = machine?.workspaceID {
                workspace = await deps.workspaces()[workspaceID]
            }
            let mount = workspace
            let registered = Set(await deps.workspaces().values)
            let vmPreparer = deps.vm
            // Runs while the VM comes up: it needs nothing from the VM. Not
            // awaited when the VM fails or the send is stopped, so neither
            // waits on a request that hangs. The sign-in renewal stays
            // after the VM: a stopped or failed start renews nothing.
            let hostBinary = deps.hostBinary(request)
            let latestGuestVersion = Task { [ask = deps.latestGuestVersion] in await ask() }
            // The same holds for the Codex version the guest asks ChatGPT as.
            let hostEnvironment = deps.processEnvironment.merging(request.environment) { _, run in run }
            let resolveCodexClientVersion = deps.codexClientVersion
            let codexClientVersionProbe = Task { await resolveCodexClientVersion(hostEnvironment) }
            let vm = try await Self.blocking {
                try vmPreparer.prepare(
                    botID: resourceID, threadID: request.threadId,
                    workspace: mount, registeredWorkspaces: registered
                )
            }
            try Task.checkCancellation()
            // A workspace-pinned Bot conversation runs in the Bot's Mac home like a
            // desk one; that path is never mounted, so it runs in the guest home.
            let guestHome = BotComputerGuestSpec.guestHomeURL(appSupport: deps.appSupport, botID: resourceID)
            let computedGuestCwd = try Self.guestCwd(
                requestCwd: thread.workspaceId == nil ? (workspace ?? request.cwd) : request.cwd,
                workspace: Self.isBotHome(request.cwd, appSupport: deps.appSupport) ? nil : workspace,
                mounted: vm.mountedWorkspaces
            )
            let guestCwd = Self.guestResumeCwd(
                request, guestHome: guestHome, computed: computedGuestCwd, mounted: vm.mountedWorkspaces
            )
            let sideFork = try await pendingSideFork(
                thread, childSessionID: request.providerThreadId, guestHome: guestHome, fallbackCwd: guestCwd
            )

            progress(.preparingAgent)
            let binaryPath = try await deps.binaryGuestPath(await latestGuestVersion.value, vm.dockerArch)
            let dockerExecutable = try deps.dockerExecutable()
            try Task.checkCancellation()

            progress(.signingIn)
            let hostHome = DistillProvisioner.homeURL(environment: hostEnvironment)
            let hostConfig = (try? String(
                contentsOf: hostHome.appendingPathComponent("config.toml"), encoding: .utf8
            )) ?? ""
            let provider = DistillGuestCredentials.accountProvider(model: request.model, hostConfig: hostConfig)
            let accounts = try DistillGuestCredentials.accountsForRun(
                model: request.model, hostConfig: hostConfig, hostHome: hostHome)
            if accounts.isEmpty { try await deps.refresh(hostHome, provider) }
            else {
                var prepared = false
                var lastError: Error?
                for account in accounts {
                    // A token request is not cut by Stop, so it returns normally.
                    try Task.checkCancellation()
                    do {
                        try await Self.prepareAccount(account, hostHome: hostHome, binary: hostBinary,
                            environment: hostEnvironment, refresh: deps.refresh)
                        prepared = true
                    } catch is CancellationError { throw CancellationError() }
                    catch { lastError = error }
                }
                if !prepared, let lastError { throw lastError }
            }
            // Best effort: the run's own sign-in is ready, so another one
            // that cannot be renewed now must not stop it, and a slow one
            // must not hold it. Waited for briefly, because the guest loads
            // each account's models once, when it starts. Never cancelled,
            // by Stop or by the wait ending: a renewal that is cut may
            // already have spent the refresh token. A late renewal reaches
            // the guest through the mirror's watcher.
            let used = Set(accounts.map(\.provider) + [provider].compactMap { $0 })
            let others = DistillHostCredentialRefresher.otherSignIns(hostHome: hostHome, excluding: used)
            if !others.isEmpty {
                let refresh = deps.refresh
                let wait = deps.otherSignInWait
                let (renewed, signal) = AsyncStream<Void>.makeStream()
                Task {
                    for other in others {
                        do { try await refresh(hostHome, other) } catch {
                            let reason = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                            guestResolverLog.error(
                                "bot.guest.credentials.other_refresh_failed provider=\(other.rawValue, privacy: .public) error=\(reason, privacy: .public)"
                            )
                        }
                    }
                    signal.finish()
                }
                let deadline = Task {
                    try? await Task.sleep(for: .milliseconds(Int(wait * 1000)))
                    signal.finish()
                }
                // Ends when the renewals do, at the deadline, or on Stop.
                for await _ in renewed {}
                deadline.cancel()
            }
            try Task.checkCancellation()
            let guestDistillHome = DistillGuestCredentials.distillHome(guestHome: guestHome)
            let mirror = mirror(hostHome: hostHome, binary: hostBinary, environment: hostEnvironment)
            try mirror.begin(runID: runID, guestDistillHome: guestDistillHome, provider: provider, accounts: accounts)
            undo.append { mirror.end(runID: runID) }

            let gateway = deps.gateway
            let issued = try gateway.issue(BotGuestMCPGateway.Binding(
                runID: runID,
                hostEnvironment: BotGuestMCPGateway.Binding.hostEnvironment(fromRunEnvironment: request.environment)
            ))
            undo.append { gateway.revoke(runID: runID) }
            let rendered = DistillGuestConfig.render(
                hostConfig: hostConfig, gatewayPort: issued.port, hostEnvironment: hostEnvironment
            )
            if let reason = rendered.droppedModels[request.model] {
                throw DistillGuestLaunchError.unavailable(
                    L("the model %1$@ cannot run in the bot's Linux VM: %2$@", request.model, reason)
                )
            }
            let envFile = try DistillGuestEnvironment.writeRunFiles(
                rendered: rendered,
                configDirectory: guestDistillHome,
                guestDistillHome: DistillGuestEnvironment.distillHome,
                providerEnvironment: request.environment,
                runID: runID,
                gatewayToken: issued.token,
                gitIdentity: deps.gitIdentity(),
                codexClientVersion: await codexClientVersionProbe.value,
                runsDirectory: DistillGuestEnvironment.runsDirectory(appSupport: deps.appSupport)
            )
            undo.append { unlink(envFile.path) }
            // Before the agent starts: its reaper ends a run with no lease.
            let heartbeat = try BotGuestLeaseHeartbeat(
                guestHome: guestHome, runID: runID, interval: deps.heartbeatInterval
            )
            undo.append { heartbeat.stop() }
            let guestCommand = try DistillGuestLaunchPlan.guestCommand(binaryPath: binaryPath, for: request)
            try Task.checkCancellation()

            progress(.launching)
            guestResolverLog.info(
                "bot.guest.prepared run=\(runID, privacy: .public) bot=\(leaseKey, privacy: .public) binary=\(binaryPath, privacy: .public)"
            )
            let onTerminationConfirmed: (@Sendable () -> Void)?
            if delegated {
                onTerminationConfirmed = { [weak self, registry = deps.registry, onVMAvailable = deps.onVMAvailable] in
                    let next = registry.releaseAndNextWaiter(runID: request.runId)
                    self?.forgetPlan(runID: runID)
                    if let next { onVMAvailable(next.botID, next.threadID) }
                }
            } else {
                onTerminationConfirmed = nil
            }
            let plan = DistillGuestLaunchPlan(
                runID: runID,
                dockerExecutable: dockerExecutable,
                container: vm.container,
                guestCwd: guestCwd,
                guestCommand: guestCommand,
                envFileURL: envFile,
                lease: nil,
                teardown: { [weak self] status in
                    heartbeat.stop()
                    if status == .failed { vmPreparer.runFailed(container: vm.container) }
                    if !delegated { self?.forgetPlan(runID: runID) }
                    mirror.end(runID: runID)
                    gateway.revoke(runID: runID)
                },
                onTerminationConfirmed: onTerminationConfirmed,
                sideFork: sideFork
            )
            lock.withLock { livePlans[runID] = (plan, request.threadId, delegated) }
            return plan
        } catch {
            undo.reversed().forEach { $0() }
            if error is CancellationError {
                guestResolverLog.info(
                    "bot.guest.prepare_stopped run=\(runID, privacy: .public) bot=\(leaseKey, privacy: .public)"
                )
            } else {
                guestResolverLog.error(
                    "bot.guest.prepare_failed run=\(runID, privacy: .public) bot=\(leaseKey, privacy: .public)"
                )
            }
            throw Self.launchError(error)
        }
    }

    // MARK: - Side chats

    /// What a side chat still has to copy: nil once its session is complete in
    /// the guest (Distill publishes `summary.json` last). Forking again after
    /// the parent moved to another session would be refused.
    private func pendingSideFork(
        _ thread: AgentThread, childSessionID: String?, guestHome: URL, fallbackCwd: String
    ) async throws -> DistillGuestSideFork? {
        guard thread.isEphemeral, let parent = thread.parentThreadId,
              let childSessionID, !childSessionID.isEmpty else { return nil }
        if Self.guestSessionGroups(guestHome: guestHome, sessionID: childSessionID, { session, _ in
            session.entries().contains("summary.json")
        }).contains(true) { return nil }
        // Stop does not wait for the guest's kill: end this thread's earlier runs before removing what they wrote.
        for plan in lock.withLock({ livePlans.values.filter { $0.threadID == thread.id }.map(\.plan) }) {
            await plan.finish(.cancelled).value
        }
        // Distill will not continue a partial copy once the parent has moved to another session.
        try deleteGuestSession(childSessionID, of: thread.id)
        guard let source = try deps.threadRepo.providerThreadId(of: parent), !source.isEmpty else {
            throw DistillGuestLaunchError.unavailable(L("the conversation no longer exists."))
        }
        let sessionsRoot = DistillGuestCredentials.distillHome(guestHome: guestHome)
            .appendingPathComponent("sessions", isDirectory: true)
        let stored = DistillACPAdapter.storedSessionCwd(sessionsRoot: sessionsRoot, sessionId: source)
        return DistillGuestSideFork(sourceSessionId: source, sourceCwd: stored ?? fallbackCwd)
    }

    func deleteGuestSession(_ sessionId: String, of threadId: AgentThreadID) throws {
        // The name comes from a stored row and is removed recursively.
        guard UUID(uuidString: sessionId) != nil else {
            throw DistillGuestLaunchError.unavailable("not a session id")
        }
        guard let thread = try deps.threadRepo.get(id: threadId) else { return }
        let resourceID = try deps.botStore.guestResourceID(botID: try dockerBot(of: thread), threadID: threadId)
        let guestHome = BotComputerGuestSpec.guestHomeURL(appSupport: deps.appSupport, botID: resourceID)
        _ = Self.guestSessionGroups(guestHome: guestHome, sessionID: sessionId) { _, group in
            group.removeTree(sessionId)
        }
    }

    /// Runs `body` on each `.distill/sessions/<folder>/<sessionID>`. The guest
    /// owns these folders, so none is reached through a symlink.
    private static func guestSessionGroups<T>(
        guestHome: URL, sessionID: String, _ body: (PrivateDirectory, PrivateDirectory) -> T
    ) -> [T] {
        guard let home = try? PrivateDirectory(guestHome, create: false) else { return [] }
        defer { home.close() }
        guard let distill = try? home.child(".distill", create: false) else { return [] }
        defer { distill.close() }
        guard let sessions = try? distill.child("sessions", create: false) else { return [] }
        defer { sessions.close() }
        return sessions.entries().compactMap { name in
            guard let group = try? sessions.child(name, create: false) else { return nil }
            defer { group.close() }
            guard let session = try? group.child(sessionID, create: false) else { return nil }
            defer { session.close() }
            return body(session, group)
        }
    }

    // MARK: - App termination

    /// App quit, synchronous: ends every guest run this app still owns
    /// (including one whose turn is still ending, which the adapter no longer
    /// tracks) with a fire-and-forget `kill-agent`, stops renewing their
    /// sign-in copies, and deletes every copy, env file and lease, as the
    /// next launch would. A run whose kill does not land is ended by its
    /// guest reaper once its lease stops changing. A process that does not
    /// host guest runs (the scheduled-task agent) leaves the app's alone.
    func endRunsForAppTermination() {
        guard deps.hostsGuestRuns else { return }
        let (plans, mirrors) = lock.withLock { (livePlans.values.map(\.plan), Array(self.mirrors.values)) }
        plans.forEach { $0.killGuestDetached() }
        mirrors.forEach { $0.endAll() }
        BotGuestLaunchSweep.removeLeftovers(appSupport: deps.appSupport)
        guestResolverLog.info("bot.guest.app_termination runs=\(plans.count, privacy: .public)")
    }

    private func forgetPlan(runID: String) {
        lock.withLock { _ = livePlans.removeValue(forKey: runID) }
    }

    // MARK: - Rules

    /// The bot whose Docker desktop runs this thread.
    private func dockerBot(of thread: AgentThread) throws -> BotID {
        let linked = thread.actor.botID ?? (try? deps.botStore.conversationLinked(to: thread.id))??.botID
        guard let botID = linked,
              let bot = try deps.botStore.get(id: botID), bot.deletedAt == nil else {
            throw DistillGuestLaunchError.unavailable(L("the bot of this conversation no longer exists."))
        }
        let revision = try bot.currentRevisionID.flatMap { try deps.botStore.getRevision(id: $0) }
        let pinned = try deps.botStore.threadExecutionDestination(thread.id)
        guard pinned?.target == .vm || revision?.desktopKind == .dockerDesktop else {
            throw DistillGuestLaunchError.unavailable(L("this bot no longer has a Docker desktop."))
        }
        return botID
    }

    /// The registered workspace root a workspace thread mounts; nil for a
    /// workspace-less (desk) thread.
    private func workspaceRoot(of thread: AgentThread) async throws -> String? {
        guard let workspaceID = thread.workspaceId else { return nil }
        guard let root = await deps.workspaces()[workspaceID] else {
            throw DistillGuestLaunchError.unavailable(L("this conversation's workspace is no longer open in MacCode."))
        }
        return root
    }

    /// Where the agent runs inside the guest. A desk thread runs in the guest
    /// user's home. A workspace thread runs at its own path, which must be
    /// the mounted workspace or inside it; anything else fails rather than
    /// silently running somewhere else. A linked git worktree also needs the
    /// repository its `.git` file points at to be mounted, or git fails inside.
    static func guestCwd(requestCwd: String, workspace: String?, mounted: [String]) throws -> String {
        guard workspace != nil else { return BotComputerGuestSpec.guestUserHome }
        let cwd = URL(fileURLWithPath: requestCwd).resolvingSymlinksInPath().standardizedFileURL.path
        guard let mount = mountContaining(cwd, mounted) else {
            throw DistillGuestLaunchError.unavailable(
                L("this conversation's folder %1$@ is not inside a folder mounted in the bot's Linux VM.", cwd)
            )
        }
        if let gitDir = linkedGitDir(from: cwd, upTo: mount), mountContaining(gitDir, mounted) == nil {
            throw DistillGuestLaunchError.unavailable(
                L("this conversation's git worktree belongs to a repository at %1$@, which is not mounted in the bot's Linux VM.", gitDir)
            )
        }
        return cwd
    }

    /// A resumed guest session must run in the cwd Distill stored it under:
    /// `session/load` fails when the cwd differs. Keep the stored cwd only when
    /// it is the guest home or inside a mounted workspace; otherwise keep `computed`.
    static func resumeGuestCwd(computed: String, stored: String?, mounted: [String]) -> String {
        guard let stored, stored != computed else { return computed }
        if stored == BotComputerGuestSpec.guestUserHome || mountContaining(stored, mounted) != nil {
            return stored
        }
        return computed
    }

    /// `resumeGuestCwd` for a run; reads the stored session from the guest's `.distill`.
    static func guestResumeCwd(
        _ request: AgentRunRequest, guestHome: URL, computed: String, mounted: [String]
    ) -> String {
        guard let sessionId = request.providerThreadId, !sessionId.isEmpty else { return computed }
        let sessionsRoot = DistillGuestCredentials.distillHome(guestHome: guestHome)
            .appendingPathComponent("sessions", isDirectory: true)
        let stored = DistillACPAdapter.storedSessionCwd(sessionsRoot: sessionsRoot, sessionId: sessionId)
        let resumed = resumeGuestCwd(computed: computed, stored: stored, mounted: mounted)
        if resumed != computed {
            guestResolverLog.info(
                "bot.guest.resume_cwd_switched run=\(request.runId.value.uuidString.lowercased(), privacy: .public) thread=\(request.threadId.description, privacy: .public)"
            )
        }
        return resumed
    }

    /// A Bot home: under the running app's bots root, or at
    /// `…/RemoteCode*/bots/<uuid>/e<N>` from another channel's or an override's
    /// Application Support.
    static func isBotHome(_ cwd: String, appSupport: URL) -> Bool {
        let root = BotHome.botsRootURL(appSupportDirectory: appSupport).resolvingSymlinksInPath().standardizedFileURL.path
        let path = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().standardizedFileURL.path
        return mountContaining(path, [root]) != nil || hasBotHomeLayout(path)
    }

    static func hasBotHomeLayout(_ path: String) -> Bool {
        let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard parts.count >= 4 else { return false }
        return (1..<(parts.count - 2)).contains { index in
            parts[index] == "bots"
                && parts[index - 1].hasPrefix("RemoteCode")
                && UUID(uuidString: parts[index + 1]) != nil
                && parts[index + 2].range(of: #"^e\d+$"#, options: .regularExpression) != nil
        }
    }


    private static func mountContaining(_ path: String, _ mounted: [String]) -> String? {
        mounted.first { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
    }

    /// The git directory a `.git` file (`gitdir: <path>`) between `path` and
    /// `root` points at; nil when the nearest `.git` is a directory or absent.
    static func linkedGitDir(from path: String, upTo root: String) -> String? {
        var directory = URL(fileURLWithPath: path, isDirectory: true)
        while true {
            let dotGit = directory.appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) {
                guard !isDirectory.boolValue,
                      let text = try? String(contentsOf: dotGit, encoding: .utf8),
                      let line = text.split(whereSeparator: \.isNewline).first,
                      line.hasPrefix("gitdir:") else { return nil }
                let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                let url = target.hasPrefix("/")
                    ? URL(fileURLWithPath: target)
                    : directory.appendingPathComponent(target)
                return url.resolvingSymlinksInPath().standardizedFileURL.path
            }
            if directory.path == root || directory.path == "/" { return nil }
            directory.deleteLastPathComponent()
        }
    }

    // MARK: - Helpers

    /// Grok's scoped CLI owns its OIDC refresh chain; do not duplicate that transport in Swift.
    private static func prepareAccount(
        _ account: DistillAccountStatus, hostHome: URL, binary: String?, environment: [String: String],
        refresh: @Sendable (URL, DistillAccountProvider?) async throws -> Void
    ) async throws {
        let credentialHome = try DistillAccounts.credentialHome(account: account, home: hostHome)
        do { try await refresh(credentialHome, account.provider) }
        catch DistillGuestCredentialError.grokLoginExpiring where !account.legacy {
            guard let binary else { throw DistillGuestCredentialError.notSignedIn(.grok) }
            let accounts = DistillAccounts(home: hostHome, binaryPath: binary, environment: environment, openURL: { _ in })
            _ = try await accounts.refreshUsage(id: account.id)
            // The CLI may retain a still-valid token outside its renewal window. Keep preflight honest.
            try await refresh(credentialHome, account.provider)
        }
    }

    /// Renews a named account for the mirror of `hostHome`, with the binary and
    /// environment of the latest prepare: the mirror outlives the run that made it.
    private func renewAccount(hostHome: URL, account: DistillAccountStatus) async throws {
        let inputs = lock.withLock { renewalInputs[hostHome.path] }
        try await Self.prepareAccount(account, hostHome: hostHome, binary: inputs?.binary,
            environment: inputs?.environment ?? [:], refresh: deps.refresh)
    }

    private func mirror(hostHome: URL, binary: String?, environment: [String: String]) -> DistillGuestCredentialMirror {
        lock.withLock {
            renewalInputs[hostHome.path] = (binary, environment)
            if let mirror = mirrors[hostHome.path] { return mirror }
            let refresh = deps.refresh
            let mirror = DistillGuestCredentialMirror(
                hostHome: hostHome,
                refresh: { provider in try await refresh(hostHome, provider) },
                refreshAccount: { [weak self] account in
                    try await self?.renewAccount(hostHome: hostHome, account: account)
                },
                onRefreshFailure: { runIDs, _ in
                    guestResolverLog.error("bot.guest.credentials.refresh_failed runs=\(runIDs.count, privacy: .public)")
                },
                refreshInterval: deps.credentialRefreshInterval
            )
            mirrors[hostHome.path] = mirror
            return mirror
        }
    }

    static func launchError(_ error: Error) -> Error {
        if error is DistillAutoRoutingError || error is DistillGuestLaunchError || error is CancellationError { return error }
        let reason = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        return DistillGuestLaunchError.unavailable(reason)
    }

    /// Runs Docker and file work on a dispatch queue: it blocks for seconds,
    /// which would starve Swift's cooperative pool.
    static func blocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try body() })
            }
        }
    }
}

/// `bot_guest_prepare` signpost intervals on `io.remotecode.perf`, one per
/// preparation stage and named by it: a stage ends where the next one begins,
/// or where preparation returns or throws.
private final class BotGuestPrepareIntervals: @unchecked Sendable {
    private let lock = NSLock()
    private var open: OSSignpostIntervalState?

    func begin(_ stage: DistillGuestStage) {
        end()
        let signposter = PerfSwitchMetrics.signposter
        let interval = signposter.beginInterval(
            "bot_guest_prepare",
            id: signposter.makeSignpostID(),
            "\(stage.rawValue, privacy: .public)"
        )
        lock.withLock { open = interval }
    }

    func end() {
        let interval = lock.withLock { () -> OSSignpostIntervalState? in
            defer { open = nil }
            return open
        }
        if let interval { PerfSwitchMetrics.signposter.endInterval("bot_guest_prepare", interval) }
    }
}

/// Renews `<guest home>/.rc-runs/<runId>.lease` while the Mac owns a guest
/// run. The guest's reaper (run-agent) ends a run whose lease has not changed
/// for 45 s, which is what stops it after the app crashes or is killed. Each
/// renewal re-creates the file (temp + rename): the agent can delete it.
/// The agent owns `.rc-runs` too and can swap it for a symlink to a Mac
/// folder, so every write and delete goes through a no-follow descriptor
/// reopened each time; a swapped `.rc-runs` makes renewals fail (and the
/// reaper end the run), never write into the Mac folder.
final class BotGuestLeaseHeartbeat: @unchecked Sendable {
    static let interval: TimeInterval = 10

    let fileURL: URL
    private let directoryURL: URL
    private let queue = DispatchQueue(label: "io.remotecode.bot-guest.lease", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var renewals = 0
    private var activity: NSObjectProtocol?

    /// Writes the lease once before returning; throws when it cannot.
    init(guestHome: URL, runID: String, interval: TimeInterval = BotGuestLeaseHeartbeat.interval) throws {
        directoryURL = guestHome.appendingPathComponent(".rc-runs", isDirectory: true)
        fileURL = directoryURL.appendingPathComponent("\(runID).lease")
        try queue.sync { try renew() }
        // This lease is a correctness deadline, not discretionary background work.
        // App Nap must not defer it past the guest reaper's 45-second bound.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Keep the active bot VM run lease current"
        )
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            do {
                try self.renew()
            } catch {
                guestResolverLog.error("bot.guest.lease.renew_failed file=\(self.fileURL.lastPathComponent, privacy: .public)")
            }
        }
        self.timer = timer
        timer.resume()
    }

    deinit {
        timer?.cancel()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
    }

    /// Idempotent. Removes the lease so a leftover agent is reaped.
    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            timer?.cancel()
            timer = nil
            if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
            guard let directory = try? PrivateDirectory(directoryURL, create: false) else { return }
            directory.remove(fileURL.lastPathComponent)
            directory.close()
        }
    }

    private func renew() throws {
        renewals += 1
        let directory = try PrivateDirectory(directoryURL, create: true)
        defer { directory.close() }
        // The guest reads the live bind mount. Persisting a heartbeat through
        // a host power loss is useless, and fsync can stall past its deadline
        // while the Mac is paging or busy with other disk writes.
        try directory.writeAtomically(Data("\(renewals)\n".utf8), to: fileURL.lastPathComponent, synchronize: false)
    }
}

/// The production `BotGuestVMPreparing`: Docker up, container current and
/// running (an outdated one is replaced: this run is the bot's only one),
/// workspace mounted, and the agent's tools present.
final class BotGuestDockerVM: BotGuestVMPreparing, @unchecked Sendable {
    /// What the in-guest agent and its MCP servers execute (run-agent's
    /// reaper needs setsid; linux-use needs the X11 tools and ImageMagick).
    static let requiredTools = ["setsid", "git", "python3", "xdotool", "wmctrl", "xwd", "playwright-mcp"]

    private let appSupport: URL
    private let docker: any BotComputerDockerClienting
    private let service: BotComputerGuestService
    private let lock = NSLock()
    /// Container name → image whose tools passed the probe. Tools come from
    /// the image, so a container keeps its result until it is recreated.
    private var probedImages: [String: String] = [:]
    /// Container name → the state it resolved names in. Its DNS can only
    /// break when one of these changes, so it is probed again only then.
    private var resolutionProofs: [String: ResolutionProof] = [:]
    private let resolveExecutable: (@Sendable () throws -> String)?
    private let hostResolves: @Sendable (String) -> Bool
    private let hostResolvConf: @Sendable () -> String
    private let engineName: @Sendable () -> String
    private let useDNSStrategy: @Sendable (BotComputerDNSStrategy?, String) -> Void
    private let restartEngine: @Sendable (String) throws -> Void
    /// Whether another Bot has a run that restarting the engine would end.
    private let otherBotsRun: @Sendable (BotID) -> Bool
    private let pause: @Sendable (TimeInterval) -> Void
    /// Engine name → when a DNS repair last restarted it.
    private var engineRestartedAt: [String: Date] = [:]
    /// A failed send is retried on its own; one engine restart per this long
    /// keeps those retries from restarting it again and again.
    static let engineRestartCooldown: TimeInterval = 10 * 60
    /// How long a restarted engine gets to answer `docker info` again.
    static let engineRestartReadyTimeout: TimeInterval = 120
    /// Engine name → the DNS strategy that last made a guest resolve there,
    /// as kept in `dnsStrategiesURL`.
    private var keptDNSStrategies: [String: BotComputerDNSStrategy] = [:]

    private struct ResolutionProof: Equatable {
        var startedAt: String
        var hostResolvConf: String
    }

    static func dnsStrategiesURL(appSupport: URL) -> URL {
        appSupport.appendingPathComponent("bot-computer-dns.json", isDirectory: false)
    }

    init(
        appSupport: URL,
        docker: any BotComputerDockerClienting,
        service: BotComputerGuestService,
        resolveExecutable: (@Sendable () throws -> String)? = nil,
        hostResolves: @escaping @Sendable (String) -> Bool = BotGuestDockerVM.macResolves,
        hostResolvConf: @escaping @Sendable () -> String = {
            (try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8)) ?? ""
        },
        engineName: @escaping @Sendable () -> String = { BotComputerDockerCLI.engineName },
        useDNSStrategy: @escaping @Sendable (BotComputerDNSStrategy?, String) -> Void = BotComputerDockerCLI.setDNSStrategy,
        restartEngine: @escaping @Sendable (String) throws -> Void = { try BotComputerDockerCLI.restartEngine($0) },
        otherBotsRun: @escaping @Sendable (BotID) -> Bool = { BotVMRunRegistry.shared.hasRuns(otherThan: $0) },
        pause: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        self.appSupport = appSupport
        self.docker = docker
        self.service = service
        self.resolveExecutable = resolveExecutable
        self.hostResolves = hostResolves
        self.hostResolvConf = hostResolvConf
        self.engineName = engineName
        self.useDNSStrategy = useDNSStrategy
        self.restartEngine = restartEngine
        self.otherBotsRun = otherBotsRun
        self.pause = pause
        // Every Bot container created from now on, by a run or the desktop,
        // gets the DNS that worked last time.
        let kept = (try? Data(contentsOf: Self.dnsStrategiesURL(appSupport: appSupport)))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        for (engine, raw) in kept {
            guard let strategy = BotComputerDNSStrategy(rawValue: raw) else { continue }
            keptDNSStrategies[engine] = strategy
            useDNSStrategy(strategy, engine)
        }
    }

    func prepare(
        botID: BotID,
        threadID: AgentThreadID,
        workspace: String?,
        registeredWorkspaces: Set<String>
    ) throws -> BotGuestVM {
        var reused: String?
        do {
            return try prepare(botID: botID, threadID: threadID, workspace: workspace,
                               registeredWorkspaces: registeredWorkspaces, reused: &reused)
        } catch BotComputerDockerError.provisioningFailed where reused != nil {
            // A running VM accepted without proof did not work: prove it, once.
            guestResolverLog.error("bot.guest.recover.reprepare container=\(reused ?? "", privacy: .public)")
            service.markUnproven(botID: botID)
            runFailed(container: reused ?? "")
            return try prepare(botID: botID, threadID: threadID, workspace: workspace,
                               registeredWorkspaces: registeredWorkspaces, reused: &reused)
        }
    }

    private func prepare(
        botID: BotID,
        threadID: AgentThreadID,
        workspace: String?,
        registeredWorkspaces: Set<String>,
        reused: inout String?
    ) throws -> BotGuestVM {
        let arch: String
        do {
            _ = try resolveExecutable?()
            arch = try dockerArchitecture()
        } catch BotComputerDockerError.daemonUnavailable {
            try service.startEngineIfDown()
            _ = try resolveExecutable?()
            arch = try dockerArchitecture()
        }
        var container: String
        var image: String
        var recreated: Bool
        var startedAt: String
        if let running = try? service.runningCurrentContainer(
            botID: botID, workspace: workspace,
            registered: registeredWorkspaces, requestingThreadID: threadID, contextualNetworkPolicy: false
        ) {
            container = BotComputerGuestSpec.containerName(botID: botID)
            reused = container
            image = running.imageID
            recreated = false
            startedAt = running.startedAt
        } else {
            // Anything but running and current takes the path every send took
            // before. It starts with `docker info`, which is what names a
            // daemon that is down.
            let ready = try service.provisionEscalating(
                botID: botID, requestingThreadID: threadID,
                workspace: workspace, registered: registeredWorkspaces
            )
            container = ready.containerID
            image = ready.imageReference
            recreated = !ready.resumed
            startedAt = ready.startedAt
        }
        let hostResolvers = hostResolvConf()
        if lock.withLock({ resolutionProofs[container] })
            != ResolutionProof(startedAt: startedAt, hostResolvConf: hostResolvers) {
            var resolved = try namesResolve(in: container)
            // When the Mac cannot resolve the name either, the guest's DNS is
            // not what is broken and the container is left alone.
            if !resolved, hostResolves(Self.resolutionProbeHost) {
                // Recreate the container with each DNS strategy in turn and
                // keep the first that resolves, for every later container.
                // A container this call created already has the current one.
                let engine = engineName()
                let kept = lock.withLock { keptDNSStrategies[engine] }
                let current = kept ?? BotComputerDNSStrategy.order(engine: engine)[0]
                defer { if !resolved { useDNSStrategy(kept, engine) } }
                // False when another conversation runs in the container, so it was kept.
                func tryStrategies(_ candidates: [BotComputerDNSStrategy]) throws -> Bool {
                    for strategy in candidates {
                        guestResolverLog.error("bot.guest.dns.replacing container=\(container, privacy: .public) strategy=\(strategy.rawValue, privacy: .public)")
                        useDNSStrategy(strategy, engine)
                        let ready = try service.provision(botID: botID, requestingThreadID: threadID, replacing: true)
                        container = ready.containerID
                        image = ready.imageReference
                        recreated = !ready.resumed
                        startedAt = ready.startedAt
                        // Kept while another conversation runs in it: nothing to try.
                        guard recreated else { return false }
                        if try namesResolve(in: container) {
                            resolved = true
                            if strategy != kept { keepDNSStrategy(strategy, engine: engine) }
                            return true
                        }
                    }
                    return true
                }
                let order = BotComputerDNSStrategy.order(engine: engine)
                let replaceable = try tryStrategies((recreated ? [] : [current]) + order.filter { $0 != current })
                // No DNS works in any new container: the engine's own network is
                // broken, which only an engine restart fixes. It stops every
                // container on the engine, so it waits until no other run would end.
                if !resolved, replaceable, !otherBotsRun(botID), claimEngineRestart(engine) {
                    guestResolverLog.error("bot.guest.dns.restarting-engine engine=\(engine, privacy: .public)")
                    do {
                        try restartEngine(engine)
                        try waitForEngine()
                        _ = try tryStrategies([kept ?? order[0]] + order.filter { $0 != (kept ?? order[0]) })
                    } catch {
                        guestResolverLog.error("bot.guest.dns.engine-restart-failed engine=\(engine, privacy: .public) error=\(String(describing: error), privacy: .public)")
                    }
                }
                guard resolved else {
                    guestResolverLog.error("bot.guest.dns.unresolved container=\(container, privacy: .public)")
                    throw DistillGuestLaunchError.unavailable(Self.unresolvedNamesMessage)
                }
            }
            if resolved {
                lock.withLock {
                    resolutionProofs[container] = ResolutionProof(startedAt: startedAt, hostResolvConf: hostResolvers)
                }
            }
        }
        try checkTools(container: container, image: image, recreated: recreated)
        let manifest = BotComputerGuestSpec.workspacesURL(appSupport: appSupport, botID: botID)
        let mounted = (try? Data(contentsOf: manifest))
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        return BotGuestVM(container: container, dockerArch: arch, mountedWorkspaces: mounted)
    }

    private func dockerArchitecture() throws -> String {
        let info = try docker.info()
        guard let arch = DistillGuestBinaryProvisioner.dockerArchitecture(fromInfo: info) else {
            throw DistillGuestLaunchError.unavailable(L("Docker did not report its CPU architecture."))
        }
        return arch
    }

    /// Records the restart and returns true unless one ran within the cooldown.
    private func claimEngineRestart(_ engine: String) -> Bool {
        lock.withLock {
            if let last = engineRestartedAt[engine], Date().timeIntervalSince(last) < Self.engineRestartCooldown {
                return false
            }
            engineRestartedAt[engine] = Date()
            return true
        }
    }

    private func waitForEngine() throws {
        let deadline = Date().addingTimeInterval(Self.engineRestartReadyTimeout)
        while true {
            do {
                _ = try docker.info()
                return
            } catch {
                guard Date() < deadline else { throw error }
                pause(2)
            }
        }
    }

    func runFailed(container: String) {
        lock.withLock { resolutionProofs[container] = nil }
    }

    private func keepDNSStrategy(_ strategy: BotComputerDNSStrategy, engine: String) {
        let kept = lock.withLock { () -> [String: BotComputerDNSStrategy] in
            keptDNSStrategies[engine] = strategy
            return keptDNSStrategies
        }
        guestResolverLog.info("bot.guest.dns.kept engine=\(engine, privacy: .public) strategy=\(strategy.rawValue, privacy: .public)")
        // The container already works; a failed write only means the next
        // app launch repairs again.
        if let data = try? JSONEncoder().encode(kept.mapValues(\.rawValue)) {
            try? data.write(to: Self.dnsStrategiesURL(appSupport: appSupport), options: .atomic)
        }
    }

    /// The name a guest must resolve before a run, when the Mac resolves it.
    /// A container's DNS is fixed when it is created and stops working when
    /// the engine's networking mode, a VPN or the Mac's network changes after
    /// that. Its agent then cannot reach any provider, which Distill reports
    /// as no account being able to serve the model. A guest that does not
    /// resolve the name is recreated, which gives it the DNS that works now.
    static let resolutionProbeHost = "github.com"
    static var unresolvedNamesMessage: String { L(TransientNetworkRetry.unresolvedGuestNamesKey) }
    /// Prints `ok` when the guest resolves the host within 6 s, and when its
    /// image has no `getent` or `timeout` to ask with (a missing tool is not
    /// broken DNS). Exits 0 either way. 6 s: Docker gives one resolver that
    /// does not answer about 4 s before it asks the next, and the guest's own
    /// lookups give up after 5 s.
    static let resolutionProbeScript =
        "if ! command -v getent >/dev/null 2>&1 || ! command -v timeout >/dev/null 2>&1 "
        + "|| timeout 6 getent ahostsv4 \(resolutionProbeHost) >/dev/null 2>&1; then printf ok; fi"

    private func namesResolve(in container: String) throws -> Bool {
        let output = try docker.exec(
            name: container,
            command: ["sh", "-c", Self.resolutionProbeScript],
            user: BotComputerGuestSpec.agentUser,
            detach: false
        )
        return String(decoding: output, as: UTF8.self) == "ok"
    }

    /// Whether this Mac resolves `host` within 5 s; a lookup that hangs counts as no.
    static func macResolves(_ host: String) -> Bool {
        let resolved = OSAllocatedUnfairLock(initialState: false)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var hints = addrinfo()
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_STREAM
            var result: UnsafeMutablePointer<addrinfo>?
            if getaddrinfo(host, nil, &hints, &result) == 0 {
                freeaddrinfo(result)
                resolved.withLock { $0 = true }
            }
            done.signal()
        }
        return done.wait(timeout: .now() + 5) == .success && resolved.withLock { $0 }
    }

    static let toolsProbeScript =
        "for t in " + requiredTools.joined(separator: " ")
        + "; do command -v \"$t\" >/dev/null 2>&1 || printf '%s ' \"$t\"; done; "
        + "command -v convert >/dev/null 2>&1 || command -v magick >/dev/null 2>&1 || printf 'convert '"

    private func checkTools(container: String, image: String, recreated: Bool) throws {
        let cached = lock.withLock { () -> Bool in
            if recreated { probedImages[container] = nil }
            return probedImages[container] == image
        }
        if cached { return }
        let output = try docker.exec(
            name: container,
            command: ["sh", "-c", Self.toolsProbeScript],
            user: BotComputerGuestSpec.agentUser,
            detach: false
        )
        let missing = (String(data: output, encoding: .utf8) ?? "")
            .split(separator: " ").map(String.init).filter { !$0.isEmpty }
        guard missing.isEmpty else {
            throw DistillGuestLaunchError.unavailable(
                L("the bot's Linux image lacks %1$@.", missing.joined(separator: ", ")) + " "
                    + L("Add them to the bot's Dockerfile, or restore the default one, and rebuild.")
            )
        }
        lock.withLock { probedImages[container] = image }
    }
}

extension AppContext {
    /// The app's guest resolver. In the app (`hostsGuestRuns`), launch
    /// cleanup runs off the main thread and then opens the barrier guest runs
    /// wait on; elsewhere guest threads fail.
    func makeBotGuestRunResolver(hostsGuestRuns: Bool) -> BotGuestRunResolver {
        let appSupport = appSupportDirectory
        let docker = guestDocker
        let guestService = BotComputerGuestService(
            appSupport: appSupport,
            docker: docker,
            recipeContext: AppShellResourceBundle.computerGuestRecipeURL()
        )
        let binaries = distillGuestBinaries
        let settings = settingsRepo
        let barrier = botGuestLaunchBarrier
        if hostsGuestRuns {
            // A guest run reads the Mac's `codex` version through the
            // login-shell PATH, and nothing else starts that capture before
            // the first agent turn. Unit tests never start the user's shell.
            if !AppContext.isRunningUnitTests,
               ProcessInfo.processInfo.environment["RC_LOGIN_SHELL_ENV_IMPORT"] != "0" {
                LoginShellEnvironment.prewarm()
            }
            // Unit tests never reach the user's Docker daemon.
            let sweepDocker: (any BotComputerDockerClienting)? = AppContext.isRunningUnitTests ? nil : docker
            let store = botStore
            // Unit tests keep whatever their fixtures cached.
            let trimGuestCache: @Sendable () async -> Void = AppContext.isRunningUnitTests ? {} : {
                await binaries.collectGarbage()
            }
            DispatchQueue.global(qos: .utility).async {
                var botIDs: [BotID] = []
                if sweepDocker != nil {
                    do {
                        botIDs = try store.list(includeHidden: true, includeDeleted: true).map(\.id)
                            + store.listVirtualMachines().map(\.storageID)
                    } catch {
                        // Fail open: the barrier still opens; a leftover
                        // agent then ends only by its lease reaper (~50 s).
                        guestResolverLog.error(
                            "bot.guest.launch_sweep skipped=bot_list_failed error=\(String(describing: error), privacy: .public)"
                        )
                    }
                }
                BotGuestLaunchSweep.run(
                    docker: sweepDocker, appSupport: appSupport, botIDs: botIDs, barrier: barrier,
                    contextStore: store, beforeOpening: trimGuestCache
                )
                if let sweepDocker {
                    BotGuestLaunchSweep.startStoppedDesktops(docker: sweepDocker, store: store)
                }
            }
        }
        let contextStore = botStore
        let contextThreadRepo = threadRepo
        let contextHostID = liveActivityHostIdentity.serverId
        return BotGuestRunResolver(BotGuestRunResolver.Dependencies(
            threadRepo: threadRepo,
            botStore: botStore,
            appSupport: appSupport,
            isDelegatedRun: { [weak coordinator = coordinator] runID, threadID in
                coordinator?.isDelegatedRun(runID, threadId: threadID) == true
            },
            delegatedParentRun: { [weak coordinator = coordinator] runID, threadID in
                coordinator?.delegatedParentRunId(runID, threadId: threadID)
            },
            onVMAvailable: { [weak self] botID, threadID in
                Task { @MainActor [weak self] in
                    await self?.router?.handOffBotVM(botID: botID, to: threadID)
                }
            },
            barrier: barrier,
            gateway: botGuestMCPGateway,
            vm: BotGuestDockerVM(
                appSupport: appSupport,
                docker: docker,
                service: guestService,
                resolveExecutable: { try BotComputerDockerResolver.shared.resolveHealthyExecutable() }
            ),
            binaryGuestPath: { latest, arch in
                try await binaries.resolve(latest: latest, dockerArch: arch).guestPath
            },
            refresh: { hostHome, provider in
                try await DistillHostCredentialRefresher(hostHome: hostHome).prepare(provider: provider)
            },
            dockerExecutable: { try BotComputerDockerResolver.shared.resolveHealthyExecutable() },
            workspaces: { [weak self] in
                await MainActor.run {
                    self?.state.workspaces.mapValues(\.cwd) ?? [:]
                }
            },
            prepareContextRuntime: { [weak self] request, parentRunID, providerConfiguration, persistentSession in
                guard let context = self else {
                    throw DistillGuestLaunchError.unavailable(
                        L("Contextual execution is unavailable until runtime isolation is verified.")
                    )
                }
                let pin = try await BotGuestRunResolver.blocking {
                    try contextStore.conversationContextPin(linkedTo: request.threadId)
                }
                let (workspace, registeredWorkspaces) = await MainActor.run { () -> (Workspace?, Set<String>) in
                    let workspaces = context.state.workspaces
                    let workspace: Workspace?
                    if let pin, case .workspace(let workspaceID) = pin.context {
                        workspace = workspaces[workspaceID]
                    } else {
                        workspace = nil
                    }
                    return (workspace, Set(workspaces.values.map(\.cwd)))
                }
                return try await BotGuestRunResolver.blocking {
                    try BotContextGuestResources.prepare(
                        request: request,
                        hostID: contextHostID,
                        store: contextStore,
                        threadRepo: contextThreadRepo,
                        service: guestService,
                        appSupport: appSupport,
                        workspace: workspace,
                        registeredWorkspaces: registeredWorkspaces,
                        secretStore: context.contextualSecretStore,
                        parentRunID: parentRunID,
                        providerConfiguration: providerConfiguration,
                        persistentSession: persistentSession
                    )
                }
            },
            contextualAdmissions: contextualRunAdmissions,
            contextDockerArchitecture: {
                let info = try docker.info()
                guard let architecture = DistillGuestBinaryProvisioner.dockerArchitecture(fromInfo: info) else {
                    throw DistillGuestLaunchError.unavailable(L("Docker did not report its CPU architecture."))
                }
                return architecture
            },
            hostBinary: { request in
                DistillProvisioner.resolveInstalledBinary(
                    override: request.providerBinary ?? (try? settings.get("cli.distill.path"))
                )
            },
            latestGuestVersion: { await binaries.latestVersion() },
            codexClientVersion: { hostEnvironment in
                // What the Mac's Distill is started with (ProviderSubprocessLauncher):
                // the login-shell PATH is where `codex` usually is, a GUI app's has none.
                await DistillCodexClientVersion.resolve(environment: CodexRunner.processEnvironment(
                    overrides: hostEnvironment, purpose: .agentTurn(.distill)
                ))
            },
            gitIdentity: { BotComputerGuestService.gitIdentity() },
            hostsGuestRuns: hostsGuestRuns
        ))
    }
}

/// App launch: no guest run survives a quit, so nothing a previous run left
/// is live. Quit runs `removeLeftovers` too.
enum BotGuestLaunchSweep {
    /// The launch cleanup, blocking: ends leftover in-guest agents and stray
    /// `bash -lc` shells, then deletes the Mac-side leftovers (sign-in
    /// copies, env files, leases), then opens `barrier`, so no guest run
    /// starts before its bot's leftovers are gone and the cleanup never
    /// touches a new run (whose tools run under `bash -lc` too).
    /// `docker` nil skips the in-guest step. `beforeOpening` trims the guest
    /// distill cache after the leftovers are ended and before `barrier`
    /// opens, the only moment no guest executes a cached build.
    @discardableResult
    static func run(
        docker: (any BotComputerDockerClienting)?,
        appSupport: URL,
        botIDs: [BotID],
        barrier: DistillGuestLaunchBarrier,
        contextStore: BotStore? = nil,
        beforeOpening: @escaping @Sendable () async -> Void = {}
    ) -> BotContextGuestRecovery.Report {
        let recovery = BotContextGuestRecovery.reconcile(docker: docker, appSupport: appSupport)
        guestResolverLog.info("bot.context.launch_recovery reconciled=\(recovery.reconciled.count, privacy: .public) uncertain=\(recovery.failures.count, privacy: .public)")
        var report = recovery
        if recovery.failures.isEmpty, let contextStore {
            do {
                let roots = Set(try contextStore.contextDelegations().map(\.parentRunID))
                for runID in roots {
                    _ = try contextStore.closeContextDelegationTree(runID: runID)
                }
            } catch {
                var failures = report.failures
                failures["context-lineage"] = String(describing: error)
                report = BotContextGuestRecovery.Report(reconciled: report.reconciled, failures: failures)
            }
        }
        if let docker { endLeftoverRuns(docker: docker, appSupport: appSupport, botIDs: botIDs) }
        removeLeftovers(appSupport: appSupport)
        Task {
            await beforeOpening()
            await barrier.open()
        }
        return report
    }

    /// Ends what a previous session of this app left running in the
    /// containers of this database's bots, whatever their desktop kind is
    /// now: in-guest agents (`kill-agent --all` as the guest user, only where
    /// a run's lease survived, i.e. the app crashed or was killed; quit and
    /// the previous launch delete them), then `bash -lc` shells whose
    /// `docker exec` client died with the app (`BotVMOrphanScan`, as root).
    /// Another app sharing the Docker daemon (the installed app beside a
    /// debug sandbox) has its own bots and its own Application Support, so a
    /// container counts only when this app has a guest home for its bot, its
    /// name and bot label match one of `botIDs`, and its home is bound from
    /// that guest home. Docker down: no container runs, so there is nothing
    /// to end. Blocking; returns the containers whose agents were ended.
    @discardableResult
    static func endLeftoverRuns(
        docker: any BotComputerDockerClienting,
        appSupport: URL,
        botIDs: [BotID]
    ) -> [String] {
        // No guest home here: no container of this app is bound from it, so
        // bots that never had a Docker desktop cost no Docker call.
        let candidates = botIDs.filter {
            FileManager.default.fileExists(atPath: BotComputerGuestSpec.guestHomeURL(appSupport: appSupport, botID: $0).path)
        }
        guard !candidates.isEmpty else { return [] }
        guard (try? docker.info()) != nil else {
            guestResolverLog.info("bot.guest.launch_sweep skipped=docker_unavailable")
            return []
        }
        var swept: [String] = []
        var reaped = 0
        var inspectFailures = 0
        for botID in candidates {
            let name = BotComputerGuestSpec.containerName(botID: botID)
            let container: BotComputerContainerInspect
            do {
                container = try docker.inspect(name: name)
            } catch {
                // Usually a removed container; counted so a failing Docker shows.
                inspectFailures += 1
                continue
            }
            guard container.running,
                  container.labels[BotComputerGuestSpec.botIDLabelKey] == botID.value.uuidString.lowercased(),
                  let source = container.homeSource,
                  samePath(source, BotComputerGuestSpec.guestHomeURL(appSupport: appSupport, botID: botID).path)
            else { continue }
            if mayHaveLeftoverRuns(appSupport: appSupport, botID: botID) {
                do {
                    _ = try docker.exec(
                        name: name,
                        command: [BotComputerGuestSpec.killAgentPath, "--all"],
                        user: BotComputerGuestSpec.agentUser,
                        detach: false
                    )
                    swept.append(name)
                } catch {
                    // A run that survived KILL is left to its reaper, which
                    // ends it once its lease stops changing.
                    guestResolverLog.error("bot.guest.launch_sweep.kill_failed container=\(name, privacy: .public)")
                }
            }
            reaped += BotVMOrphanScan.reap(docker: docker, names: [name]).count
        }
        guestResolverLog.info(
            "bot.guest.launch_sweep containers=\(swept.count, privacy: .public) orphan_shells=\(reaped, privacy: .public) inspect_failed=\(inspectFailures, privacy: .public)"
        )
        return swept
    }

    /// Whether an agent a previous session started may still run in
    /// `botID`'s guest: a lease outlives its run only when the app did not
    /// end it. A `.rc-runs` that is not a plain folder (the guest owns it and
    /// may swap it for a symlink) cannot be read safely, so it counts.
    static func mayHaveLeftoverRuns(appSupport: URL, botID: BotID) -> Bool {
        let leases = BotComputerGuestSpec.guestHomeURL(appSupport: appSupport, botID: botID)
            .appendingPathComponent(".rc-runs", isDirectory: true)
        do {
            let directory = try PrivateDirectory(leases, create: false)
            defer { directory.close() }
            return try directory.entriesChecked().contains { $0.hasSuffix(".lease") }
        } catch DistillGuestCredentialError.writeFailed(_, let code) where code == ENOENT {
            return false
        } catch {
            return true
        }
    }

    private static func samePath(_ a: String, _ b: String) -> Bool {
        func canonical(_ path: String) -> String {
            URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        }
        return canonical(a) == canonical(b)
    }

    /// Starts the Docker desktop of each live bot whose container exists but is
    /// stopped, so the bot's desktop is up without a run. Creates nothing;
    /// best-effort, a failure is logged and skipped.
    static func startStoppedDesktops(docker: any BotComputerDockerClienting, store: BotStore) {
        let bots: [BotDefinition]
        do {
            bots = try store.list(includeHidden: true)
        } catch {
            guestResolverLog.error("bot.guest.desktop_start skipped=bot_list_failed error=\(String(describing: error), privacy: .public)")
            return
        }
        for bot in bots {
            guard let revisionID = bot.currentRevisionID,
                  (try? store.getRevision(id: revisionID))??.desktopKind == .dockerDesktop else { continue }
            let name = BotComputerGuestSpec.containerName(botID: bot.id)
            guard let container = try? docker.inspect(name: name), !container.running else { continue }
            do {
                try docker.start(name: name)
            } catch {
                guestResolverLog.error("bot.guest.desktop_start_failed container=\(name, privacy: .public) error=\(String(describing: error), privacy: .public)")
            }
        }
    }

    static func removeLeftovers(appSupport: URL, fileManager: FileManager = .default) {
        let guestHomes = BotComputerGuestSpec.guestHomeRoot(appSupport: appSupport)
        DistillGuestCredentials.removeAllCopies(guestHomeRoot: guestHomes)
        let runs = DistillGuestEnvironment.runsDirectory(appSupport: appSupport)
        for name in (try? fileManager.contentsOfDirectory(atPath: runs.path)) ?? [] where name.hasSuffix(".env") {
            unlink(runs.appendingPathComponent(name).path)
        }
        // A lease nobody renews makes the guest reaper end a leftover agent
        // `endLeftoverRuns` could not reach (up to ~50 s later). The guest
        // owns `.rc-runs`: a symlinked one is skipped, never followed.
        for bot in (try? fileManager.contentsOfDirectory(atPath: guestHomes.path)) ?? [] {
            let leases = guestHomes.appendingPathComponent(bot, isDirectory: true)
                .appendingPathComponent("home/.rc-runs", isDirectory: true)
            guard let directory = try? PrivateDirectory(leases, create: false) else { continue }
            for name in directory.entries() where name.hasSuffix(".lease") {
                directory.remove(name)
            }
            directory.close()
        }
    }
}
