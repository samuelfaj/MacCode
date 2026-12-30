import XCTest
import os
import AgentRuntime
@testable import CoreModel
import Persistence
import SocketServer
@testable import AppShell

/// A Docker daemon scripted at the command line. Every element of `launches`
/// is one `docker` process the app would have spawned.
final class ScriptedDockerDaemon: @unchecked Sendable {
    struct Image {
        var id: String
        var labels: [String: String]
    }

    struct Container {
        var running: Bool
        var imageID: String
        var networks: [String]
        var labels: [String: String]
        /// Docker's `.State.StartedAt`: a new value at every start.
        var startedAt = "start-0"
        /// `--restart` the container was created with; empty for an old build.
        var restartPolicy = ""
        var paused = false
    }

    static let png = BotComputerGuestObserve.pngSignature + Data(repeating: 1, count: 16)

    private let lock = NSLock()
    private var recorded: [[String]] = []
    private var builds = 0
    var images: [String: Image] = [:]
    var containers: [String: Container] = [:]
    var networks: Set<String> = []
    /// The daemon stopped answering: every command fails as the real CLI's does.
    var down = false
    var context = "default"
    /// Screenshots that fail before the desktop answers.
    var screenFailures = 0
    /// Commands run in a container whose processes were frozen fail this often.
    var toolsProbeFailures = 0
    var architecture = "aarch64"
    /// No desktop comes up: every screenshot fails.
    var screenDown = false
    /// Runs when a `docker stop` arrives, while its container is still running.
    var beforeStop: (() throws -> Void)?
    /// No container resolves internet names: their DNS, fixed at create, went stale.
    var dnsBroken = false
    /// A container created now gets DNS that works.
    var createRestoresDNS = true
    /// When set, a container created now resolves only with one of these.
    var resolvingStrategies: Set<BotComputerDNSStrategy>?
    /// The strategy new containers get (nil: the engine's first).
    var dnsStrategy: BotComputerDNSStrategy?
    /// Every strategy a create was made with, in order.
    var createdWith: [BotComputerDNSStrategy] = []
    private var starts = 0

    var launches: [[String]] { lock.withLock { recorded } }
    func forgetLaunches() { lock.withLock { recorded.removeAll() } }

    func run(_ args: [String]) throws -> Data {
        lock.withLock { recorded.append(args) }
        if down, args.first != "context" {
            throw args.first == "info"
                ? BotComputerDockerError.daemonUnavailable
                : BotComputerDockerError.provisioningFailed
        }
        let last = args.last ?? ""
        if args.first == "exec", args.contains(where: { containers[$0]?.paused == true }) {
            throw BotComputerDockerError.provisioningFailed
        }
        switch args.first {
        case "context":
            return Data("\(context)\n".utf8)
        case "unpause":
            guard containers[last]?.paused == true else { throw BotComputerDockerError.provisioningFailed }
            containers[last]?.paused = false
            return Data()
        case "info":
            return Data("Server Version: 29.4.0\n Architecture: \(architecture)\n".utf8)
        case "image":
            return try inspectImages(args)
        case "inspect":
            return try inspect(format: args[2], name: args[3])
        case "network":
            if args[1] == "create" {
                guard networks.insert(last).inserted else { throw BotComputerDockerError.provisioningFailed }
            } else if args[1] == "inspect" {
                guard networks.contains(last) else { throw BotComputerDockerError.provisioningFailed }
            }
            return Data()
        case "build":
            // Docker's layer cache: an unchanged recipe (the digest label)
            // builds to the image the tag already has.
            let tag = value(after: "-t", in: args) ?? ""
            let stamped = labels(in: args)
            if images[tag]?.labels != stamped {
                builds += 1
                images[tag] = Image(id: "sha256:built-\(builds)", labels: stamped)
            }
            return Data()
        case "create":
            let strategy = dnsStrategy ?? BotComputerDNSStrategy.order(engine: "Kiri")[0]
            createdWith.append(strategy)
            if let resolving = resolvingStrategies {
                dnsBroken = !resolving.contains(strategy)
            } else if createRestoresDNS {
                dnsBroken = false
            }
            let name = value(after: "--name", in: args) ?? ""
            containers[name] = Container(
                running: false,
                imageID: images[last]?.id ?? "",
                networks: value(after: "--network", in: args).map { [$0] } ?? [],
                labels: labels(in: args),
                restartPolicy: value(after: "--restart", in: args) ?? ""
            )
            return Data(name.utf8)
        case "start":
            if containers[last]?.paused == true { throw BotComputerDockerError.provisioningFailed }
            starts += 1
            containers[last]?.running = true
            containers[last]?.startedAt = "start-\(starts)"
            return Data()
        case "stop":
            try beforeStop?()
            containers[last]?.running = false
            containers[last]?.paused = false
            return Data()
        case "rename":
            containers[last] = containers.removeValue(forKey: args[1])
            return Data()
        case "rm":
            containers[last] = nil
            return Data()
        case "ps":
            // `ps -aq --filter name=^/<name>$`: an id when that container exists.
            let exists = containers.keys.contains { last == "name=^/\($0)$" }
            return Data((exists ? "id\n" : "").utf8)
        case "exec":
            // The name-resolution probe prints `ok` when the guest resolves.
            if last == BotGuestDockerVM.resolutionProbeScript { return Data((dnsBroken ? "" : "ok").utf8) }
            // The screenshot; any other exec (the tools probe) prints nothing.
            guard args.contains("import") else {
                if toolsProbeFailures > 0 { toolsProbeFailures -= 1; throw BotComputerDockerError.provisioningFailed }
                return Data()
            }
            if screenFailures > 0 { screenFailures -= 1; throw BotComputerDockerError.provisioningFailed }
            if screenDown { throw BotComputerDockerError.provisioningFailed }
            return Self.png
        default:
            return Data()
        }
    }

    /// `docker image inspect`. With a format it prints one line per image that
    /// exists; the real CLI's runner keeps that output when another tag has no
    /// image and docker exits non-zero.
    private func inspectImages(_ args: [String]) throws -> Data {
        guard args.starts(with: ["image", "inspect", "-f"]) else {
            guard images[args[2]] != nil else { throw BotComputerDockerError.provisioningFailed }
            return Data("[]".utf8)
        }
        var lines: [String] = []
        for tag in args.dropFirst(4) {
            guard let image = images[tag] else { continue }
            let tags = String(decoding: try JSONEncoder().encode([tag]), as: UTF8.self)
            let config = String(decoding: try JSONEncoder().encode(["Labels": image.labels]), as: UTF8.self)
            lines.append("\(tags)\t\(image.id)\t\(config)")
        }
        guard !lines.isEmpty else { throw BotComputerDockerError.provisioningFailed }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    /// `docker inspect -f <format> <name>`: an image's id, one image label, or a container.
    private func inspect(format: String, name: String) throws -> Data {
        if format == "{{.Id}}" {
            guard let image = images[name] else { throw BotComputerDockerError.provisioningFailed }
            return Data(image.id.utf8)
        }
        if format.hasPrefix("{{index .Config.Labels") {
            guard let image = images[name] else { throw BotComputerDockerError.provisioningFailed }
            let key = format.split(separator: "\"").dropFirst().first.map(String.init) ?? ""
            return Data((image.labels[key] ?? "").utf8)
        }
        guard let container = containers[name] else { throw BotComputerDockerError.provisioningFailed }
        let labels = String(decoding: try JSONEncoder().encode(container.labels), as: UTF8.self)
        let networks = container.networks.map { $0 + "," }.joined()
        return Data("\(container.running) \(container.imageID) 49152 \(networks) \(labels)\n\n\(container.startedAt)\n\(container.restartPolicy)\n\(container.paused)".utf8)
    }

    private func value(after flag: String, in args: [String]) -> String? {
        args.firstIndex(of: flag).map { args[$0 + 1] }
    }

    private func labels(in args: [String]) -> [String: String] {
        var found: [String: String] = [:]
        for (index, arg) in args.enumerated() where arg == "--label" {
            let pair = args[index + 1].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            found[String(pair[0])] = pair.count > 1 ? String(pair[1]) : ""
        }
        return found
    }
}

/// The Mac distill binary the resolver is told about.
private let hostDistill = "/usr/local/bin/distill"

private final class GatedGuestVM: BotGuestVMPreparing, @unchecked Sendable {
    private let lock = NSLock()
    private var entered = 0
    var error: Error?
    let gate = DispatchSemaphore(value: 0)

    var calls: Int { lock.withLock { entered } }

    func prepare(
        botID: BotID, threadID: AgentThreadID, workspace: String?, registeredWorkspaces: Set<String>
    ) throws -> BotGuestVM {
        lock.withLock { entered += 1 }
        gate.wait()
        if let error { throw error }
        return BotGuestVM(container: "remotecode-bot-test", dockerArch: "aarch64", mountedWorkspaces: [])
    }
}

private final class Recorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []
    func append(_ value: Value) { lock.withLock { storage.append(value) } }
    var values: [Value] { lock.withLock { storage } }
}

/// C10 (P1-02, P1-13): what a send to a bot with a Docker desktop costs
/// before its agent starts. Counted in `docker` processes and in which steps
/// overlap, never in milliseconds.
@MainActor
final class BotGuestPrepareCallCountTests: XCTestCase {
    private var root: URL!
    private var gateways: [BotGuestMCPGateway] = []

    override class func setUp() {
        super.setUp()
        AgentProvider.selectableForTesting = AgentProvider.allCases
    }

    override class func tearDown() {
        AgentProvider.selectableForTesting = nil
        super.tearDown()
    }

    override func setUpWithError() throws {
        // Resolved: a workspace path is only mounted when it has no symlink in it (/var → /private/var).
        root = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("RC2GuestPrepare-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        gateways.forEach { $0.stop() }
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Docker calls per send (P1-02)

    private struct Guest {
        let daemon: ScriptedDockerDaemon
        let docker: BotComputerDockerCLI
        let service: BotComputerGuestService
        let runs: BotVMRunRegistry
        let support: URL
        let recipe: URL
        let botID: BotID

        var container: String { BotComputerGuestSpec.containerName(botID: botID) }
    }

    /// A bot whose container is running on its own network, from the current
    /// image and the current create options: what every send after the first finds.
    private func makeRunningGuest(workspaces: [String] = []) throws -> Guest {
        let support = root.appendingPathComponent("support-\(UUID().uuidString)", isDirectory: true)
        let recipe = root.appendingPathComponent("recipe", isDirectory: true)
        try FileManager.default.createDirectory(at: recipe, withIntermediateDirectories: true)
        try "FROM scratch\n".write(to: recipe.appendingPathComponent("Dockerfile"), atomically: true, encoding: .utf8)
        let botID = BotID()
        let network = BotComputerGuestSpec.networkName(botID: botID)
        let daemon = ScriptedDockerDaemon()
        daemon.images[BotComputerGuestSpec.imageTag] = .init(id: "sha256:base", labels: [
            BotComputerGuestSpec.recipeLabelKey: BotComputerGuestSpec.recipeRevision,
            BotComputerGuestSpec.recipeDigestLabelKey: BotComputerGuestSpec.recipeDigest(context: recipe),
        ])
        daemon.networks = [network]
        daemon.containers[BotComputerGuestSpec.containerName(botID: botID)] = .init(
            running: true, imageID: "sha256:base", networks: [network],
            labels: [
                BotComputerGuestSpec.workspacesLabelKey: BotComputerGuestSpec.workspacesLabel(workspaces),
                BotComputerGuestSpec.runtimeLabelKey: BotComputerGuestSpec.runtimeRevision,
            ]
        )
        if !workspaces.isEmpty {
            let manifest = BotComputerGuestSpec.workspacesURL(appSupport: support, botID: botID)
            try FileManager.default.createDirectory(
                at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try JSONEncoder().encode(workspaces).write(to: manifest)
        }
        let docker = BotComputerDockerCLI(run: { try daemon.run($0) })
        let runs = BotVMRunRegistry()
        let service = BotComputerGuestService(
            appSupport: support, docker: docker, recipeContext: recipe,
            observeAttempts: 1, observeDelay: 0, vmRuns: runs
        )
        return Guest(
            daemon: daemon, docker: docker, service: service, runs: runs,
            support: support, recipe: recipe, botID: botID
        )
    }

    /// `macResolves` and `macResolvConf` stand for the Mac's own DNS: no test asks the real one.
    private func makeVM(
        _ guest: Guest,
        rememberingArchitecture: Bool = true,
        macResolves: Bool = true,
        macResolvConf: @escaping @Sendable () -> String = { "nameserver 192.0.2.1\n" },
        restartEngine: @escaping @Sendable (String) throws -> Void = { _ in throw BotComputerDockerError.cliMissing },
        otherBotsRun: Bool = false
    ) -> BotGuestDockerVM {
        let daemon = guest.daemon
        return BotGuestDockerVM(
            appSupport: guest.support, docker: guest.docker, service: guest.service,
            resolveExecutable: rememberingArchitecture ? { "/usr/local/bin/docker" } : nil,
            hostResolves: { _ in macResolves }, hostResolvConf: macResolvConf,
            engineName: { "Kiri" }, useDNSStrategy: { strategy, _ in daemon.dnsStrategy = strategy },
            restartEngine: restartEngine, otherBotsRun: { _ in otherBotsRun }, pause: { _ in }
        )
    }

    @discardableResult
    private func prepare(_ vm: BotGuestDockerVM, _ guest: Guest, workspace: String? = nil) throws -> BotGuestVM {
        try vm.prepare(
            botID: guest.botID, threadID: AgentThreadID(),
            workspace: workspace, registeredWorkspaces: Set([workspace].compactMap { $0 })
        )
    }

    private func verbs(_ guest: Guest) -> [String] {
        guest.daemon.launches.map { launch in
            switch launch.first {
            case "image", "network": return launch.prefix(2).joined(separator: " ")
            case "exec": return launch.contains("import") ? "screenshot" : "exec"
            default: return launch.first ?? ""
            }
        }
    }

    // MARK: self-healing

    private func service(
        _ guest: Guest, control: BotComputerControl = BotComputerControl(), runs: BotVMRunRegistry,
        startEngine: @escaping @Sendable (String) throws -> Void = { _ in }
    ) -> BotComputerGuestService {
        BotComputerGuestService(
            appSupport: guest.support, docker: guest.docker, observeAttempts: 1, sleep: { _ in },
            control: control, notificationCenter: NotificationCenter(), vmRuns: runs, startEngine: startEngine
        )
    }

    private func claim(_ runs: BotVMRunRegistry, _ botID: BotID, thread: AgentThreadID = AgentThreadID()) {
        _ = runs.tryBegin(botID: botID, entry: .init(threadID: thread, runID: AgentRunID(), title: "other", workspace: ""))
    }

    private func healing(_ guest: Guest, _ service: BotComputerGuestService) -> BotGuestDockerVM {
        BotGuestDockerVM(
            appSupport: guest.support, docker: guest.docker, service: service,
            resolveExecutable: nil, hostResolves: { _ in true }, hostResolvConf: { "" },
            engineName: { "Kiri" }, useDNSStrategy: { _, _ in },
            restartEngine: { _ in }, otherBotsRun: { _ in false }, pause: { _ in }
        )
    }

    private func freeze(_ guest: Guest) -> String {
        let name = BotComputerGuestSpec.containerName(botID: guest.botID)
        guest.daemon.containers[name]?.paused = true
        guest.daemon.forgetLaunches()
        return name
    }

    private func count(_ verb: String, _ guest: Guest) -> Int { verbs(guest).filter { $0 == verb }.count }

    func test_aFrozenFreeVMIsStoppedStartedAndProvenBeforeTheRun() throws {
        // WHY: every exec into a paused container fails, and waking it would
        // let whatever was frozen inside carry on.
        let guest = try makeRunningGuest()
        let name = freeze(guest)
        try prepare(healing(guest, service(guest, runs: BotVMRunRegistry())), guest)
        XCTAssertEqual(verbs(guest).filter { ["stop", "start", "unpause", "rm", "create"].contains($0) }, ["stop", "start"])
        XCTAssertGreaterThan(count("screenshot", guest), 0)
        XCTAssertEqual(guest.daemon.containers[name]?.paused, false)
    }

    func test_aFrozenVMAnotherRunHoldsIsOnlyUnpaused() throws {
        // WHY: a stop would kill the other conversation's run.
        let guest = try makeRunningGuest()
        _ = freeze(guest)
        let runs = BotVMRunRegistry()
        claim(runs, guest.botID)
        try prepare(healing(guest, service(guest, runs: runs)), guest)
        XCTAssertEqual(count("unpause", guest), 1)
        XCTAssertEqual(count("stop", guest) + count("rm", guest), 0)
    }

    func test_aFrozenVMTheUserControlsIsOnlyUnpaused() throws {
        // WHY: a stop would throw away what the user is doing in that desktop.
        let guest = try makeRunningGuest()
        let name = freeze(guest)
        let control = BotComputerControl()
        control.take(guest.botID)
        try service(guest, control: control, runs: BotVMRunRegistry())
            .resumeIfPaused(botID: guest.botID, requestingThreadID: nil)
        XCTAssertEqual(count("unpause", guest), 1)
        XCTAssertEqual(count("stop", guest) + count("start", guest) + count("rm", guest), 0)
        XCTAssertEqual(guest.daemon.containers[name]?.paused, false)
    }

    func test_aToolCallOnItsRunsFrozenVMOnlyUnpauses() throws {
        // WHY: the caller is a run inside that VM; a restart would kill it.
        let guest = try makeRunningGuest()
        _ = freeze(guest)
        let runs = BotVMRunRegistry()
        claim(runs, guest.botID)
        _ = try service(guest, runs: runs).observe(botID: guest.botID)
        XCTAssertEqual(count("unpause", guest), 1)
        XCTAssertEqual(count("stop", guest) + count("rm", guest), 0)
        // A healthy tool call costs one inspect.
        guest.daemon.forgetLaunches()
        _ = try service(guest, runs: runs).observe(botID: guest.botID)
        XCTAssertEqual(count("inspect", guest), 1)
    }

    func test_claimedSendsPreparingABrokenVMTogetherRepairItOnce() throws {
        // WHY: routines fire together on a shared VM; if each counts the other
        // waiting ones as running in it, nobody ever repairs it.
        let guest = try makeRunningGuest()
        guest.daemon.screenDown = true
        guest.daemon.beforeStop = { guest.daemon.screenDown = false }
        XCTAssertEqual(try prepareTogether(guest, runs: BotVMRunRegistry()), [])
        XCTAssertEqual(count("stop", guest), 1)
        XCTAssertEqual(count("rm", guest), 0)
    }

    func test_claimedSendsMeetingAFrozenUnusedVMRestartItOnce() throws {
        // WHY: none of them is inside yet, so what was frozen must not wake up.
        let guest = try makeRunningGuest()
        _ = freeze(guest)
        XCTAssertEqual(try prepareTogether(guest, runs: BotVMRunRegistry()), [])
        XCTAssertEqual(count("stop", guest), 1)
        XCTAssertEqual(count("start", guest), 1)
        XCTAssertEqual(count("unpause", guest), 0)
    }

    func test_claimedSendsNeverRestartAFrozenVMARunIsUsing() throws {
        // WHY: the fourth claim is a run already inside; a stop would kill it.
        let guest = try makeRunningGuest()
        _ = freeze(guest)
        let runs = BotVMRunRegistry()
        claim(runs, guest.botID)
        XCTAssertEqual(try prepareTogether(guest, runs: runs), [])
        XCTAssertEqual(count("unpause", guest), 1)
        XCTAssertEqual(count("stop", guest) + count("rm", guest), 0)
    }

    /// Three claimed threads preparing the guest at once; returns their errors.
    private func prepareTogether(_ guest: Guest, runs: BotVMRunRegistry) throws -> [String] {
        let threads = (0..<3).map { _ in AgentThreadID() }
        for thread in threads {
            _ = runs.tryBegin(botID: guest.botID, entry: .init(threadID: thread, runID: AgentRunID(), title: "r", workspace: ""))
        }
        let daemon = guest.daemon
        let serial = NSLock()
        let first = Recorder<Bool>()
        let docker = BotComputerDockerCLI { args in
            // Holds the first inspect so every thread has arrived before it answers.
            if args.first == "inspect", first.values.isEmpty {
                first.append(true)
                Thread.sleep(forTimeInterval: 0.5)
            }
            return try serial.withLock { try daemon.run(args) }
        }
        let service = BotComputerGuestService(
            appSupport: guest.support, docker: docker, observeAttempts: 1, observeDelay: 0, sleep: { _ in },
            notificationCenter: NotificationCenter(), vmRuns: runs
        )
        let failures = Recorder<String>()
        let group = DispatchGroup()
        for thread in threads {
            DispatchQueue.global().async(group: group) {
                do { _ = try service.provisionEscalating(botID: guest.botID, requestingThreadID: thread) }
                catch { failures.append("\(error)") }
            }
        }
        group.wait()
        return failures.values
    }

    func test_aBrokenVMIsRestartedThenRecreated() throws {
        // WHY: repeating the same failing step never repairs a wedged desktop.
        let guest = try makeRunningGuest()
        guest.daemon.screenDown = true
        guest.daemon.containers[BotComputerGuestSpec.containerName(botID: guest.botID)]?.running = false
        XCTAssertThrowsError(try prepare(healing(guest, service(guest, runs: BotVMRunRegistry())), guest))
        XCTAssertEqual(verbs(guest).filter { ["stop", "start", "rm", "create"].contains($0) },
                       ["start", "stop", "start", "rm", "create", "start"])
    }

    func test_aBrokenVMThatAnotherRunHoldsOrTheUserDrivesIsNeverRestarted() throws {
        // WHY: the restart would kill that run or pull the desktop from the user.
        for userDrives in [false, true] {
            let guest = try makeRunningGuest()
            guest.daemon.screenDown = true
            guest.daemon.containers[BotComputerGuestSpec.containerName(botID: guest.botID)]?.running = false
            let runs = BotVMRunRegistry()
            let control = BotComputerControl()
            if userDrives { control.take(guest.botID) } else { claim(runs, guest.botID) }
            XCTAssertThrowsError(try prepare(healing(guest, service(guest, control: control, runs: runs)), guest))
            XCTAssertEqual(count("stop", guest) + count("rm", guest), 0, "userDrives=\(userDrives)")
        }
    }

    func test_aReusedVMThatFailsPreparationIsPreparedAgain() throws {
        // WHY: a send reuses a running VM without proving it; a broken one
        // would otherwise fail every run.
        let guest = try makeRunningGuest()
        guest.daemon.toolsProbeFailures = 1
        try prepare(healing(guest, service(guest, runs: BotVMRunRegistry())), guest)
        XCTAssertGreaterThan(count("screenshot", guest), 0)
    }

    func test_aStoppedEngineOfAKnownContextIsStarted() throws {
        // WHY: the run should not fail only because the engine app is closed.
        for context in ["kiri", "orbstack", "desktop-linux"] {
            let guest = try makeRunningGuest()
            let daemon = guest.daemon
            daemon.down = true
            daemon.context = context
            let started = Recorder<String>()
            try prepare(healing(guest, service(guest, runs: BotVMRunRegistry(), startEngine: {
                started.append($0); daemon.down = false
            })), guest)
            XCTAssertEqual(started.values, [context])
        }
    }

    func test_anUnknownContextOrARunningEngineGetsNoEngineCommand() throws {
        // WHY: starting the wrong engine, or cycling a live one, stops the
        // owner's other containers.
        let started = Recorder<String>()
        let unknown = try makeRunningGuest()
        unknown.daemon.down = true
        XCTAssertThrowsError(try service(unknown, runs: BotVMRunRegistry(), startEngine: { started.append($0) })
            .provision(botID: unknown.botID)) { XCTAssertEqual($0 as? BotComputerDockerError, .daemonUnavailable) }
        let running = try makeRunningGuest()
        running.daemon.context = "kiri"
        running.daemon.screenDown = true
        XCTAssertThrowsError(try service(running, runs: BotVMRunRegistry(), startEngine: { started.append($0) })
            .provision(botID: running.botID))
        XCTAssertEqual(started.values, [])
    }

    func test_passivePathsNeverResumeAFrozenVM() throws {
        // WHY: a paired viewer or the idle timer is not a request to use it.
        let guest = try makeRunningGuest()
        let name = freeze(guest)
        let service = service(guest, runs: BotVMRunRegistry())
        XCTAssertThrowsError(try service.remoteFrame(botID: guest.botID)) {
            XCTAssertEqual($0 as? BotComputerGuestError, .notReady)
        }
        _ = service.sweepIdleGuests(idleAfter: 0)
        XCTAssertEqual(count("unpause", guest) + count("stop", guest) + count("start", guest) + count("exec", guest), 0)
        XCTAssertEqual(guest.daemon.containers[name]?.paused, true)
    }

    func test_twoCallersResumingOneFrozenVMStopAndStartItOnce() throws {
        // WHY: several sends arrive at once; a second stop would kill the
        // desktop the first one just brought back.
        let guest = try makeRunningGuest()
        _ = freeze(guest)
        let service = service(guest, runs: BotVMRunRegistry())
        let failures = Recorder<String>()
        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            do { _ = try service.provision(botID: guest.botID) } catch { failures.append("\(error)") }
        }
        XCTAssertEqual(failures.values, [])
        XCTAssertEqual(count("stop", guest), 1)
        XCTAssertEqual(count("start", guest), 1)
    }

    func test_aSendToARunningCurrentGuest_spawnsAtMostThreeDockerProcesses_andTakesNoScreenshot() throws {
        // WHY (P1-02): a guest agent ends with its turn, so every message to a
        // Docker-desktop bot prepares the container again. With the container
        // already running and current that was 11 or 12 serial `docker`
        // processes, one of them a full-screen PNG of the guest, before the
        // agent could start. The checks stay; Docker is asked fewer times.
        let guest = try makeRunningGuest()
        let vm = makeVM(guest, rememberingArchitecture: false)
        try prepare(vm, guest) // the first prepare also probes name resolution and the image's tools, once per container start and image
        guest.daemon.forgetLaunches()

        let prepared = try prepare(vm, guest)

        XCTAssertEqual(prepared, BotGuestVM(container: guest.container, dockerArch: "aarch64", mountedWorkspaces: []))
        XCTAssertLessThanOrEqual(guest.daemon.launches.count, 3, "\(verbs(guest))")
        XCTAssertEqual(verbs(guest), ["info", "image inspect", "inspect"])
        XCTAssertEqual(guest.daemon.launches.dropFirst().first, [
            "image", "inspect", "-f", "{{json .RepoTags}}\t{{.Id}}\t{{json .Config}}",
            BotComputerGuestSpec.imageTag, BotComputerGuestSpec.botImageTag(botID: guest.botID),
        ], "the base image and the bot's own image are read in one inspect")
    }

    func test_sameExecutableDaemonArchitectureSwitchUsesCurrentArchitectureOnRunningGuest() throws {
        // WHY: Docker context can switch daemon CPU architecture without
        // changing the executable or the already-running container.
        let guest = try makeRunningGuest()
        let vm = makeVM(guest)
        XCTAssertEqual(try prepare(vm, guest).dockerArch, "aarch64")

        guest.daemon.architecture = "x86_64"
        guest.daemon.forgetLaunches()
        let prepared = try prepare(vm, guest)

        XCTAssertEqual(prepared.container, guest.container)
        XCTAssertEqual(prepared.dockerArch, "x86_64")
        XCTAssertEqual(verbs(guest), ["info", "image inspect", "inspect"])
    }

    func test_anOutdatedImageNetworkOrLabelStillReplacesTheContainer_andANewContainerIsStillScreenshotted() throws {
        // WHY: the short path must not skip a freshness check. Anything that
        // made the old path recreate the container still does, and a container
        // this call created is still proven by a screenshot before the agent
        // is started in it.
        try assertReplaced("an image rebuilt under the same tag") { guest in
            guest.daemon.images[BotComputerGuestSpec.imageTag]?.id = "sha256:rebuilt"
        }
        try assertReplaced("a container on another network") { guest in
            guest.daemon.containers[guest.container]?.networks = ["bridge"]
        }
        try assertReplaced("a container from older create options") { guest in
            guest.daemon.containers[guest.container]?.labels[BotComputerGuestSpec.runtimeLabelKey] = "1"
        }
        try assertReplaced("a base image built from another recipe") { guest in
            guest.daemon.images[BotComputerGuestSpec.imageTag]?
                .labels[BotComputerGuestSpec.recipeDigestLabelKey] = "another-recipe"
        }
        try assertReplaced("the bot's own image, built after its container") { guest in
            guest.daemon.images[BotComputerGuestSpec.botImageTag(botID: guest.botID)] = .init(
                id: "sha256:own",
                labels: [BotComputerGuestSpec.recipeLabelKey: BotComputerGuestSpec.recipeRevision]
            )
        }
    }

    private func assertReplaced(_ what: String, _ outdate: (Guest) -> Void, line: UInt = #line) throws {
        let guest = try makeRunningGuest()
        let vm = makeVM(guest)
        try prepare(vm, guest)
        outdate(guest)
        guest.daemon.forgetLaunches()

        XCTAssertEqual(try prepare(vm, guest).container, guest.container, what, line: line)

        let replaced = verbs(guest)
        for verb in ["rm", "create", "start"] {
            XCTAssertTrue(replaced.contains(verb), "\(what) must still be replaced: \(replaced)", line: line)
        }
        XCTAssertTrue(replaced.contains("screenshot"), "\(what): a new container is still screenshotted: \(replaced)", line: line)
        // The replacement is current: the next send is the short one.
        guest.daemon.forgetLaunches()
        try prepare(vm, guest)
        XCTAssertEqual(verbs(guest), ["info", "image inspect", "inspect"], what, line: line)
    }

    func test_aStoppedGuestIsStartedAndScreenshotted_andOnlyThenTakesTheShortPath() throws {
        // WHY: the screenshot is what proves a desktop this call started is
        // up. It is skipped only for a container that was already running.
        let guest = try makeRunningGuest()
        let vm = makeVM(guest)
        try prepare(vm, guest)
        guest.daemon.containers[guest.container]?.running = false
        guest.daemon.forgetLaunches()

        try prepare(vm, guest)

        // The short check (3 launches, including `docker info`) comes first
        // and the path every send took before follows whole: a send that is not short costs 2 more
        // launches than it did. Pinned so that cost cannot grow unseen.
        XCTAssertEqual(verbs(guest), [
            "info", "image inspect", "inspect",
            "image inspect", "inspect", "inspect", "network create", "network inspect",
            // No `update`: this container was created with `--restart no`; only
            // older containers without that policy pay for one update.
            "image inspect", "inspect", "inspect", "start", "screenshot", "inspect",
            // A container that started again resolves names again before a run (2026-12-02).
            "exec",
        ], "a stopped container is started and screenshotted, not recreated")
        guest.daemon.forgetLaunches()
        try prepare(vm, guest)
        XCTAssertEqual(verbs(guest), ["info", "image inspect", "inspect"])
    }

    func test_anOldManagedContainerWithAnAlwaysRestartPolicyGetsOneUpdate() throws {
        // WHY: containers from older builds came back after the app quit; one
        // `docker update --restart no` fixes them, and only that case pays.
        let guest = try makeRunningGuest()
        var container = try XCTUnwrap(guest.daemon.containers[guest.container])
        container.running = false
        container.restartPolicy = "unless-stopped"
        container.labels["remotecode.managed"] = "1"
        guest.daemon.containers[guest.container] = container
        guest.daemon.forgetLaunches()

        try prepare(makeVM(guest), guest)

        XCTAssertEqual(verbs(guest).filter { $0 == "update" }.count, 1)
    }

    func test_aContainerAMountRestarted_isScreenshottedOnceBeforeTheShortPathTrustsIt() throws {
        // WHY: before a send, the preflight mounts a thread's folder by
        // replacing the bot's container, on its own service instance and with
        // no screenshot. The short path skips the screenshot only for a
        // desktop already seen up; taking that replacement for one would turn
        // "Could not start the Linux desktop" into a vague failure of the
        // agent's exec.
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let guest = try makeRunningGuest()
        let vm = makeVM(guest)
        try prepare(vm, guest)
        guest.daemon.forgetLaunches()
        let preflight = BotComputerGuestService(
            appSupport: guest.support, docker: guest.docker, recipeContext: guest.recipe,
            observeAttempts: 1, observeDelay: 0, vmRuns: BotVMRunRegistry()
        )
        try preflight.ensureWorkspaceMounted(
            botID: guest.botID, workspace: project.path, registered: [project.path]
        )
        let mounted = verbs(guest)
        XCTAssertTrue(mounted.contains("create") && mounted.contains("start"), "\(mounted)")
        XCTAssertFalse(mounted.contains("screenshot"), "the mount itself proves nothing: \(mounted)")
        guest.daemon.forgetLaunches()

        XCTAssertEqual(try prepare(vm, guest, workspace: project.path).mountedWorkspaces, [project.path])

        let proven = verbs(guest)
        XCTAssertTrue(proven.contains("screenshot"), "a container nothing has screenshotted yet: \(proven)")
        XCTAssertFalse(proven.contains("create") || proven.contains("rm"), "it is proven, not replaced again: \(proven)")
        guest.daemon.forgetLaunches()
        try prepare(vm, guest, workspace: project.path)
        XCTAssertEqual(verbs(guest), ["info", "image inspect", "inspect"], "proven once, then short")
    }

    func test_aContainerAFailedRebuildRestarted_isScreenshottedOnceBeforeTheShortPathTrustsIt() throws {
        // WHY: a rebuild stops the bot's desktop before it starts the new
        // one, so two Chromiums never write one profile. When the new one
        // does not come up, the old container is started again with no
        // screenshot. Rebuilding an unchanged recipe gives the same image, so
        // that container is still current: the short path would take it for
        // a desktop already seen up and start the agent in one nobody saw
        // come back.
        let guest = try makeRunningGuest()
        let ownTag = BotComputerGuestSpec.botImageTag(botID: guest.botID)
        _ = try guest.service.rebuild(botID: guest.botID)
        let ownImage = try XCTUnwrap(guest.daemon.images[ownTag]?.id)
        let vm = makeVM(guest)
        guest.daemon.forgetLaunches()
        try prepare(vm, guest)
        XCTAssertFalse(verbs(guest).contains("screenshot"), "a successful rebuild leaves its desktop proven")
        guest.daemon.forgetLaunches()
        try prepare(vm, guest)
        XCTAssertEqual(verbs(guest), ["info", "image inspect", "inspect"], "a rebuilt desktop was proven: its sends are short")

        guest.daemon.screenDown = true
        guest.daemon.forgetLaunches()
        XCTAssertThrowsError(try guest.service.rebuild(botID: guest.botID))
        guest.daemon.screenDown = false

        let rolledBack = guest.daemon.launches
        XCTAssertTrue(rolledBack.contains(["stop", guest.container]), "\(verbs(guest))")
        XCTAssertEqual(rolledBack.last, ["start", guest.container], "started again, and nothing screenshots it")
        XCTAssertEqual(guest.daemon.containers[guest.container]?.imageID, ownImage)
        XCTAssertEqual(
            guest.daemon.images[ownTag]?.id, ownImage,
            "an unchanged recipe builds to the same image, so the old container is still current"
        )
        guest.daemon.forgetLaunches()

        try prepare(vm, guest)

        let proven = verbs(guest)
        XCTAssertTrue(proven.contains("screenshot"), "a desktop nothing has screenshotted since its restart: \(proven)")
        XCTAssertNotEqual(proven, ["image inspect", "inspect"])
        XCTAssertFalse(proven.contains("create") || proven.contains("rm"), "it is proven, not replaced: \(proven)")
        guest.daemon.forgetLaunches()
        try prepare(vm, guest)
        XCTAssertEqual(verbs(guest), ["info", "image inspect", "inspect"], "proven once, then short")
    }

    func test_aScreenshotTakenWhileARebuildStopsTheContainer_doesNotProveTheOneStartedAgain() throws {
        // WHY: opening the bot's desktop screenshots its container whether or
        // not a rebuild is under way. One taken just before the rebuild stops
        // that container shows a desktop about to go down. It must not count
        // for the container a failed rebuild starts again after it.
        let guest = try makeRunningGuest()
        _ = try guest.service.rebuild(botID: guest.botID)
        let vm = makeVM(guest)
        try prepare(vm, guest)
        guest.daemon.beforeStop = {
            _ = try guest.service.provision(botID: guest.botID)
            guest.daemon.screenDown = true
        }
        guest.daemon.forgetLaunches()
        XCTAssertThrowsError(try guest.service.rebuild(botID: guest.botID))
        guest.daemon.beforeStop = nil
        guest.daemon.screenDown = false
        XCTAssertEqual(
            verbs(guest).filter { $0 == "screenshot" }.count, 2,
            "one of the running desktop as it is stopped, one the new container fails: \(verbs(guest))"
        )
        XCTAssertEqual(guest.daemon.launches.last, ["start", guest.container], "started again, and nothing screenshots it")
        guest.daemon.forgetLaunches()

        try prepare(vm, guest)

        let proven = verbs(guest)
        XCTAssertTrue(proven.contains("screenshot"), "its only screenshot predates its restart: \(proven)")
        XCTAssertFalse(proven.contains("create") || proven.contains("rm"), "it is proven, not replaced: \(proven)")
    }

    func test_aContainerStartedWhoseScreenshotFailed_isScreenshottedAgainBeforeTheShortPathTrustsIt() throws {
        // WHY: a send that starts or creates the container and gets no
        // screenshot fails with the desktop's own error, and leaves the
        // container running. The next send must ask for the screenshot again,
        // as every send did before the short path, instead of taking a
        // desktop that never showed its screen for one already seen up.
        try assertProvenAfterAFailedScreenshot("a stopped container started again") { guest in
            guest.daemon.containers[guest.container]?.running = false
        }
        try assertProvenAfterAFailedScreenshot("a container created in place of an outdated one") { guest in
            guest.daemon.images[BotComputerGuestSpec.imageTag]?.id = "sha256:rebuilt"
        }
    }

    private func assertProvenAfterAFailedScreenshot(
        _ what: String, _ change: (Guest) -> Void, line: UInt = #line
    ) throws {
        let guest = try makeRunningGuest()
        let vm = makeVM(guest)
        try prepare(vm, guest)
        change(guest)
        guest.daemon.screenDown = true
        XCTAssertThrowsError(try prepare(vm, guest), what, line: line)
        guest.daemon.screenDown = false
        XCTAssertEqual(guest.daemon.containers[guest.container]?.running, true, what, line: line)
        guest.daemon.forgetLaunches()

        try prepare(vm, guest)

        let proven = verbs(guest)
        XCTAssertTrue(proven.contains("screenshot"), "\(what): no screenshot has proven it yet: \(proven)", line: line)
        XCTAssertFalse(
            proven.contains("create") || proven.contains("rm"),
            "\(what): it is proven, not replaced again: \(proven)", line: line
        )
        guest.daemon.forgetLaunches()
        try prepare(vm, guest)
        XCTAssertEqual(verbs(guest), ["info", "image inspect", "inspect"], what, line: line)
    }

    func test_aBoundFolderThatWasDeleted_isDroppedNotMountedAgain_andTheSendStillSaysItIsNotMounted() throws {
        // WHY: Docker creates a missing bind source as an empty folder. A
        // send from a thread whose folder was deleted used to drop the bind
        // and fail with "...is not inside a folder mounted in the bot's Linux
        // VM". The short check must leave the manifest alone, or the old path
        // no longer finds the folder in it and mounts the deleted path again.
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let guest = try makeRunningGuest(workspaces: [project.path])
        let vm = makeVM(guest)
        try prepare(vm, guest, workspace: project.path)
        try FileManager.default.removeItem(at: project)
        guest.daemon.forgetLaunches()

        let prepared = try prepare(vm, guest, workspace: project.path)

        XCTAssertEqual(prepared.mountedWorkspaces, [])
        let creates = guest.daemon.launches.filter { $0.first == "create" }
        XCTAssertEqual(creates.count, 1, "\(verbs(guest))")
        XCTAssertFalse(
            creates.contains { $0.contains { $0.contains(project.path) } },
            "the deleted folder must not be bound again: \(creates)"
        )
        // The short check, then exactly what this send launched before (the
        // last two are the name-resolution and tools probes of a new container).
        XCTAssertEqual(verbs(guest), [
            "info", "image inspect", "inspect",
            "inspect", "image inspect", "inspect", "inspect", "network create", "network inspect",
            "image inspect", "inspect", "rm", "create", "start", "screenshot", "inspect", "exec", "exec",
        ])
        XCTAssertThrowsError(try BotGuestRunResolver.guestCwd(
            requestCwd: project.path, workspace: project.path, mounted: prepared.mountedWorkspaces
        )) { error in
            XCTAssertEqual(error as? DistillGuestLaunchError, .unavailable(
                "this conversation's folder \(project.path) is not inside a folder mounted in the bot's Linux VM."
            ))
        }
    }

    // MARK: - Name resolution before a run

    /// The engine restarted its VM: every container started again, and the
    /// DNS each was created with no longer answers.
    private func restartEngineWithStaleDNS(_ guest: Guest) {
        guest.daemon.dnsBroken = true
        guest.daemon.containers[guest.container]?.startedAt = "after-engine-restart"
    }

    func test_aGuestThatCannotResolveWhatTheMacResolves_isRecreatedBeforeItsRun() throws {
        // WHY: a container's DNS is fixed when it is created. After Kiri's VM
        // restarted with shared NAT off (the mode that works under a VPN) the
        // Bot's running, current container resolved nothing: its agent could
        // reach no provider and the send failed with "No Distill account can
        // serve this model now". A new container gets the DNS that works now.
        let guest = try makeRunningGuest()
        let vm = makeVM(guest)
        try prepare(vm, guest)
        restartEngineWithStaleDNS(guest)
        guest.daemon.forgetLaunches()

        XCTAssertEqual(try prepare(vm, guest).container, guest.container)

        let launched = verbs(guest)
        for verb in ["rm", "create", "start", "screenshot"] {
            XCTAssertTrue(launched.contains(verb), "a guest that resolves nothing must be recreated: \(launched)")
        }
        XCTAssertFalse(guest.daemon.dnsBroken)
        guest.daemon.forgetLaunches()
        try prepare(vm, guest)
        XCTAssertEqual(verbs(guest), ["info", "image inspect", "inspect"], "it resolves again: the next send is short")
    }

    func test_aGuestThatStillResolvesNothingAfterBeingRecreated_failsTheSendNamingDNS() throws {
        // WHY: when a new container does not help, the engine itself cannot
        // resolve. The send must say so, not start an agent that then reports
        // an account or quota problem that does not exist.
        let guest = try makeRunningGuest()
        let vm = makeVM(guest)
        try prepare(vm, guest)
        restartEngineWithStaleDNS(guest)
        guest.daemon.createRestoresDNS = false
        guest.daemon.forgetLaunches()

        XCTAssertThrowsError(try prepare(vm, guest)) { error in
            XCTAssertEqual(error as? DistillGuestLaunchError, .unavailable(BotGuestDockerVM.unresolvedNamesMessage))
        }
        XCTAssertEqual(
            guest.daemon.createdWith, BotComputerDNSStrategy.order(engine: "Kiri"),
            "each DNS strategy tried once, Kiri's usual one first, never in a loop"
        )
        XCTAssertNil(guest.daemon.dnsStrategy, "nothing worked: later containers keep the usual DNS")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: BotGuestDockerVM.dnsStrategiesURL(appSupport: guest.support).path
        ))
    }

    func test_whenNoDNSWorksInANewContainer_theEngineIsRestartedOnce_andTheSendGoesThrough() throws {
        // WHY: when every DNS strategy fails in a fresh container, the engine's
        // own network is broken and only an engine restart fixes it. The send
        // used to fail asking the user to restart the engine by hand; MacCode
        // must do it and go on.
        let guest = try makeRunningGuest()
        let restarts = OSAllocatedUnfairLock(initialState: [String]())
        let daemon = guest.daemon
        let vm = makeVM(guest, restartEngine: { engine in
            restarts.withLock { $0.append(engine) }
            daemon.createRestoresDNS = true
        })
        try prepare(vm, guest)
        restartEngineWithStaleDNS(guest)
        guest.daemon.createRestoresDNS = false
        guest.daemon.createdWith = []

        XCTAssertEqual(try prepare(vm, guest).container, guest.container)

        XCTAssertEqual(restarts.withLock { $0 }, ["Kiri"])
        let order = BotComputerDNSStrategy.order(engine: "Kiri")
        XCTAssertEqual(guest.daemon.createdWith, order + [order[0]],
                       "every strategy once, then the usual one again on the restarted engine")
        XCTAssertFalse(guest.daemon.dnsBroken)
    }

    func test_anEngineRestartThatDoesNotHelp_failsTheSend_andIsNotRepeatedByTheAutomaticRetry() throws {
        // WHY: a failed send is retried on its own. Restarting the engine on
        // every retry would stop every container on it again and again.
        let guest = try makeRunningGuest()
        let restarts = OSAllocatedUnfairLock(initialState: 0)
        let vm = makeVM(guest, restartEngine: { _ in restarts.withLock { $0 += 1 } })
        try prepare(vm, guest)
        restartEngineWithStaleDNS(guest)
        guest.daemon.createRestoresDNS = false

        for _ in 0..<2 {
            XCTAssertThrowsError(try prepare(vm, guest)) { error in
                XCTAssertEqual(error as? DistillGuestLaunchError, .unavailable(BotGuestDockerVM.unresolvedNamesMessage))
            }
        }
        XCTAssertEqual(restarts.withLock { $0 }, 1)
    }

    func test_whileAnotherBotRuns_theEngineIsNotRestarted() throws {
        // WHY: an engine restart stops every container on it, which would end
        // the other Bot's run.
        let guest = try makeRunningGuest()
        let restarts = OSAllocatedUnfairLock(initialState: 0)
        let vm = makeVM(guest, restartEngine: { _ in restarts.withLock { $0 += 1 } }, otherBotsRun: true)
        try prepare(vm, guest)
        restartEngineWithStaleDNS(guest)
        guest.daemon.createRestoresDNS = false

        XCTAssertThrowsError(try prepare(vm, guest))
        XCTAssertEqual(restarts.withLock { $0 }, 0)
    }

    func test_whenKirisUsualDNSFails_theFirstStrategyThatResolvesIsKept_evenAfterARelaunch() throws {
        // WHY: under a VPN Kiri's VM may carry only TCP out, or its resolver
        // may fail; which DNS works depends on the Mac. The send must find
        // the one that works by itself, and keep it so the next container
        // (and the next app launch) starts with it instead of failing again.
        let guest = try makeRunningGuest()
        let vm = makeVM(guest)
        try prepare(vm, guest)
        restartEngineWithStaleDNS(guest)
        guest.daemon.resolvingStrategies = [.macAndPublicOverTCP]
        guest.daemon.createdWith = []

        XCTAssertEqual(try prepare(vm, guest).container, guest.container)

        XCTAssertEqual(guest.daemon.createdWith, [.engineThenMac, .engineThenMacOverTCP, .macAndPublicOverTCP])
        XCTAssertFalse(guest.daemon.dnsBroken)
        XCTAssertEqual(guest.daemon.dnsStrategy, .macAndPublicOverTCP, "later containers get the DNS that worked")
        let kept = try Data(contentsOf: BotGuestDockerVM.dnsStrategiesURL(appSupport: guest.support))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: kept), ["Kiri": "mac-public-tcp"])

        // The app launches again: the kept DNS applies before any run.
        guest.daemon.dnsStrategy = nil
        let relaunched = makeVM(guest)
        XCTAssertEqual(guest.daemon.dnsStrategy, .macAndPublicOverTCP)

        // The container's DNS goes stale again: the kept strategy is tried first.
        restartEngineWithStaleDNS(guest)
        guest.daemon.createdWith = []
        try prepare(relaunched, guest)
        XCTAssertEqual(guest.daemon.createdWith, [.macAndPublicOverTCP])
        XCTAssertFalse(guest.daemon.dnsBroken)
    }

    func test_whenTheMacCannotResolveEither_theGuestIsNotRecreated_andIsAskedAgainNextSend() throws {
        // WHY: offline, nothing resolves anywhere. Recreating the container
        // would end everything running in it for nothing; the run starts and
        // fails as it would on the Mac. Not resolving is never remembered.
        let guest = try makeRunningGuest()
        let vm = makeVM(guest, macResolves: false)
        try prepare(vm, guest)
        restartEngineWithStaleDNS(guest)
        guest.daemon.forgetLaunches()

        XCTAssertEqual(try prepare(vm, guest).container, guest.container)

        XCTAssertEqual(verbs(guest), ["info", "image inspect", "inspect", "exec"])
        guest.daemon.forgetLaunches()
        try prepare(vm, guest)
        XCTAssertEqual(verbs(guest), ["info", "image inspect", "inspect", "exec"], "asked again while it does not resolve")
    }

    func test_aGuestAnotherConversationRunsIn_isNotRecreated_andTheSendNamesDNS() throws {
        // WHY: recreating the container would kill the other conversation's
        // agent. This send still must not start an agent that cannot reach
        // its provider.
        let guest = try makeRunningGuest()
        let vm = makeVM(guest)
        try prepare(vm, guest)
        XCTAssertNil(guest.runs.tryBegin(botID: guest.botID, entry: .init(
            threadID: AgentThreadID(), runID: AgentRunID(), title: "Other conversation", workspace: ""
        )))
        restartEngineWithStaleDNS(guest)
        guest.daemon.forgetLaunches()

        XCTAssertThrowsError(try prepare(vm, guest)) { error in
            XCTAssertEqual(error as? DistillGuestLaunchError, .unavailable(BotGuestDockerVM.unresolvedNamesMessage))
        }
        let launched = verbs(guest)
        XCTAssertFalse(launched.contains("rm") || launched.contains("create"), "\(launched)")
    }

    func test_nameResolutionIsAskedAgainOnlyAfterARestartAResolverChangeOrAFailedRun() throws {
        // WHY (P1-02): asking on every send would be a fourth docker process.
        // A guest's DNS only stops working when its container (or the engine
        // under it) starts again or the Mac's network changes; a failed run
        // asks again because it may be the first sign of anything else.
        let guest = try makeRunningGuest()
        let resolvConf = OSAllocatedUnfairLock(initialState: "nameserver 192.0.2.1\n")
        let vm = makeVM(guest, macResolvConf: { resolvConf.withLock { $0 } })
        try prepare(vm, guest)
        let short = ["info", "image inspect", "inspect"]

        guest.daemon.forgetLaunches()
        try prepare(vm, guest)
        XCTAssertEqual(verbs(guest), short, "nothing changed: not asked")

        guest.daemon.containers[guest.container]?.startedAt = "started-again"
        guest.daemon.forgetLaunches()
        try prepare(vm, guest)
        XCTAssertEqual(verbs(guest), short + ["exec"], "the container started again")

        resolvConf.withLock { $0 = "nameserver 198.51.100.1\n" }
        guest.daemon.forgetLaunches()
        try prepare(vm, guest)
        XCTAssertEqual(verbs(guest), short + ["exec"], "the Mac's resolvers changed")

        vm.runFailed(container: guest.container)
        guest.daemon.forgetLaunches()
        try prepare(vm, guest)
        XCTAssertEqual(verbs(guest), short + ["exec"], "a run failed")

        guest.daemon.forgetLaunches()
        try prepare(vm, guest)
        XCTAssertEqual(verbs(guest), short, "resolving in this state: not asked again")
    }

    func test_aDaemonThatWentDownStillFailsAsDockerNotRunning_andNothingElseIsTried() throws {
        // WHY: `docker info` is what names a daemon that is down ("Docker is
        // not running. Start Docker..."). Remembering the architecture must
        // not turn that into a build attempt and a vaguer error.
        let guest = try makeRunningGuest()
        let vm = makeVM(guest)
        try prepare(vm, guest)
        guest.daemon.down = true
        guest.daemon.forgetLaunches()

        XCTAssertThrowsError(try prepare(vm, guest)) { error in
            XCTAssertEqual(error as? BotComputerDockerError, .daemonUnavailable)
        }
        XCTAssertEqual(verbs(guest), ["info", "info", "info", "context"])
    }

    func test_aWorkspaceThreadWithItsFolderMountedIsAsShort_andAnUnmountedFolderIsNotWavedThrough() throws {
        // WHY: a workspace thread's send checked the mount with its own
        // inspect before the rest. The mount check stays (a folder that is not
        // bound in the container must still be remounted), without a third
        // look at the same container.
        let project = root.appendingPathComponent("project", isDirectory: true)
        let other = root.appendingPathComponent("other", isDirectory: true)
        for folder in [project, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let guest = try makeRunningGuest(workspaces: [project.path])
        let vm = makeVM(guest)
        try prepare(vm, guest, workspace: project.path)
        guest.daemon.forgetLaunches()

        XCTAssertEqual(try prepare(vm, guest, workspace: project.path).mountedWorkspaces, [project.path])
        XCTAssertEqual(verbs(guest), ["info", "image inspect", "inspect"])

        XCTAssertNil(try guest.service.runningCurrentContainer(
            botID: guest.botID, workspace: other.path,
            registered: [project.path, other.path], requestingThreadID: nil
        ), "a folder the container does not bind goes through ensureWorkspaceMounted")
    }

    func test_oneImageInspectAnswersForEveryTag_andALineItCannotAttributeIsNotReadAsAMissingImage() throws {
        // WHY: the single inspect prints nothing for a tag with no image, so
        // each line has to say which tag it answers for. Reading an
        // unattributed line as "the bot has no image of its own" would keep a
        // container built from an older image.
        let both = BotComputerDockerCLI { _ in
            // b's config has no Labels key: Kiri stores no image labels.
            Data("[\"docker.io/a:1\"]\tsha256:a\t{\"Labels\":{\"k\":\"v\"}}\n[\"b:1\",\"b:2\"]\tsha256:b\t{\"User\":\"remotecode\"}\n".utf8)
        }
        XCTAssertEqual(try both.imageStates(tags: ["a:1", "b:2", "c:1"]), [
            "a:1": BotComputerImageState(id: "sha256:a", labels: ["k": "v"]),
            "b:2": BotComputerImageState(id: "sha256:b"),
        ])
        let unattributed = BotComputerDockerCLI { _ in Data("[\"other:1\"]\tsha256:a\t{}\n".utf8) }
        XCTAssertThrowsError(try unattributed.imageStates(tags: ["a:1", "b:2"]))
    }

    func test_whatDockerPrintedBeforeExitingNonZeroForAMissingTag_isTheAnswer_forThatInspectOnly() throws {
        // WHY: a bot normally has no image of its own, so on every send the
        // one inspect names a tag Docker does not have: Docker prints the
        // base image's line and exits non-zero. If the real runner dropped
        // that output, every send would run the short check and then the
        // whole old path, more launches than before, and no scripted daemon
        // would show it: a fake never goes through the real runner.
        let args = BotComputerDockerCLI.imageStatesArguments(tags: ["a:1", "b:1"])
        let line = Data("[\"a:1\"]\tsha256:a\t{}\n".utf8)
        XCTAssertEqual(BotComputerDockerCLI.partialImageStates(args: args, status: 1, stdout: line), line)
        XCTAssertNil(
            BotComputerDockerCLI.partialImageStates(args: args, status: 1, stdout: Data()),
            "nothing printed: Docker could not tell, which is a failure"
        )
        for other in [["image", "inspect", "a:1"], ["inspect", "-f", "{{.Id}}", "a:1"], ["info"]] {
            XCTAssertNil(
                BotComputerDockerCLI.partialImageStates(args: other, status: 1, stdout: line),
                "any other failed command stays a failure: \(other)"
            )
        }
        // The real runner has no seam for a fake docker, so its use of the
        // rule is read from the source: the answer is returned before the
        // failure path forgets the docker executable.
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/CoreModel/BotComputerDockerClient.swift"),
            encoding: .utf8
        )
        let runner = try XCTUnwrap(source.range(of: "public static func defaultRun("))
        let answered = try XCTUnwrap(source.range(of: "= partialImageStates(args: args, status: result.terminationStatus"))
        let forgotten = try XCTUnwrap(source.range(of: "invalidateIfMatches(executable)", range: runner.upperBound..<source.endIndex))
        XCTAssertLessThan(runner.upperBound, answered.lowerBound)
        XCTAssertLessThan(answered.lowerBound, forgotten.lowerBound)
    }

    func test_theImageInspectOfEverySend_givesUpAsSoonAsDockerInfoDoes() {
        // WHY: with the architecture remembered this inspect is the first
        // thing a send asks Docker. Under the 15 s limit of other commands a
        // daemon that hangs was named after 15 s + `info`'s 5 s, where it had
        // been 5 s. It is still asked before `info`, so the wait is 5 s + 5 s.
        XCTAssertEqual(
            BotComputerDockerCLI.timeoutForArguments(BotComputerDockerCLI.imageStatesArguments(tags: ["a:1", "b:1"])),
            BotComputerDockerCLI.timeoutForArguments(["info"])
        )
        XCTAssertEqual(BotComputerDockerCLI.timeoutForArguments(["image", "inspect", "a:1"]), 15)
    }

    func test_liveDockerAnswersForTheImageThatExists_whenTheOtherTagHasNone() throws {
        // WHY: a bot normally has no image of its own, so on every send the
        // one inspect names a tag Docker does not have and Docker exits
        // non-zero after printing the base image's line. If that output were
        // dropped, every send would pay the short check and then the old path:
        // slower than before. Only a real Docker shows what it prints.
        guard ProcessInfo.processInfo.environment["RC_LIVE_DOCKER"] == "1" else {
            throw XCTSkip("set RC_LIVE_DOCKER=1 to read two image tags from the real Docker (read-only)")
        }
        let listed = String(decoding: try BotComputerDockerCLI.defaultRun(
            ["image", "ls", "--format", "{{.Repository}}:{{.Tag}}"]
        ), as: UTF8.self)
        guard let existing = listed.split(whereSeparator: \.isNewline).map(String.init)
            .first(where: { !$0.contains("<none>") }) else {
            throw XCTSkip("this Docker has no tagged image to read")
        }
        let missing = "remotecode/computer:no-such-\(UUID().uuidString.lowercased())"

        let states = try BotComputerDockerCLI().imageStates(tags: [existing, missing])

        XCTAssertEqual(Array(states.keys), [existing])
        XCTAssertEqual(states[existing]?.id.hasPrefix("sha256:"), true)
    }

    // MARK: - Steps that run together (P1-13)

    private struct ResolverFixture {
        let ctx: AppContext
        let router: AppCommandRouter
        let bot: BotDefinition
        let thread: AgentThread
        let vm: GatedGuestVM
        let leases: DistillGuestLeases
        let refreshes: Recorder<DistillAccountProvider?>
        /// One entry per time the latest Distill release was asked for.
        let releaseLookups: Recorder<String>
        /// While true, that lookup does not return (GitHub does not answer).
        let releaseLookupHeld: OSAllocatedUnfairLock<Bool>
        let binaries: Recorder<String>
        let resolver: BotGuestRunResolver
    }

    /// A desk conversation locked to a Docker-desktop bot's guest, with the
    /// VM start held at `vm.gate`.
    private func makeResolverFixture() async throws -> ResolverFixture {
        let ctx = try AppContext(channel: .debug, appSupportOverride: root.appendingPathComponent("support").path)
        let router = AppCommandRouter(context: ctx)
        ctx.router = router
        let workspaceDir = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        let workspace = try router.createWorkspace(name: "ws", cwd: workspaceDir.path)
        let bot = try ctx.botStore.create(
            name: "Vera", title: "", description: "", desktopKind: .dockerDesktop, workspaceID: workspace.id
        )
        // Provisioning creates the bot's guest home; the fake VM does not.
        try FileManager.default.createDirectory(
            at: BotComputerGuestSpec.guestHomeURL(appSupport: ctx.appSupportDirectory, botID: bot.id),
            withIntermediateDirectories: true
        )
        let hostHome = root.appendingPathComponent("host-distill", isDirectory: true)
        try FileManager.default.createDirectory(at: hostHome, withIntermediateDirectories: true)
        try """
            [models]
            default = "claude/claude-sonnet-4-5"

            [model.local]
            base_url = "http://127.0.0.1:8000/v1"
            api_key = "sk-local-secret"
            """.write(to: hostHome.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        try #"{"access_token":"at-1","refresh_token":"rt-host-only","expires_at":4102444800000}"#
            .write(to: hostHome.appendingPathComponent("claude-auth.json"), atomically: true, encoding: .utf8)

        let thread = try router.createAgentThread(
            workspace: nil, title: "Desk chat", provider: .distill,
            model: "claude/claude-sonnet-4-5", permissionMode: .supervised, reasoningEffort: .medium,
            routingConfiguration: nil, quiet: true
        )
        XCTAssertTrue(try ctx.threadRepo.setActor(
            id: thread.id, actor: .bot(bot.id), lockedAt: Date(), executionTarget: .vm
        ))
        XCTAssertTrue(try ctx.threadRepo.setGuestRuntime(id: thread.id, BotGuestRuntime.distillV1))

        let vm = GatedGuestVM()
        let leases = DistillGuestLeases()
        let barrier = DistillGuestLaunchBarrier()
        await barrier.open()
        let refreshes = Recorder<DistillAccountProvider?>()
        let releaseLookups = Recorder<String>()
        let releaseLookupHeld = OSAllocatedUnfairLock(initialState: false)
        let binaries = Recorder<String>()
        let gateway = BotGuestMCPGateway()
        gateways.append(gateway)
        let workspaces = [workspace.id: workspaceDir.path]
        let resolver = BotGuestRunResolver(BotGuestRunResolver.Dependencies(
            threadRepo: ctx.threadRepo,
            botStore: ctx.botStore,
            appSupport: ctx.appSupportDirectory,
            registry: BotVMRunRegistry(),
            leases: leases,
            barrier: barrier,
            gateway: gateway,
            vm: vm,
            binaryGuestPath: { latest, arch in
                binaries.append("\(latest?.description ?? "unknown") \(arch)")
                return "/opt/remotecode-agent/distill/2.0.31/distill-linux-aarch64"
            },
            refresh: { _, provider in refreshes.append(provider) },
            dockerExecutable: { "/usr/bin/true" },
            workspaces: { workspaces },
            hostBinary: { _ in hostDistill },
            latestGuestVersion: {
                releaseLookups.append("latest")
                while releaseLookupHeld.withLock({ $0 }) { try? await Task.sleep(nanoseconds: 5_000_000) }
                return DistillVersion(2, 0, 31)
            },
            gitIdentity: { GitIdentity(name: "Ada", email: "ada@example.com") },
            processEnvironment: ["DISTILL_HOME": hostHome.path],
            heartbeatInterval: 0.05
        ))
        return ResolverFixture(
            ctx: ctx, router: router, bot: bot, thread: thread, vm: vm, leases: leases,
            refreshes: refreshes, releaseLookups: releaseLookups, releaseLookupHeld: releaseLookupHeld,
            binaries: binaries, resolver: resolver
        )
    }

    private func request(_ f: ResolverFixture, permit: AgentRunAcceptancePermit? = nil) -> AgentRunRequest {
        AgentRunRequest(
            threadId: f.thread.id, provider: .distill, model: "claude/claude-sonnet-4-5",
            cwd: root.appendingPathComponent("BotHome").path, prompt: "uname -a",
            environment: [BotSecretEnvironment.botIDEnvironmentKey: "bot", "PATH": "/usr/bin"],
            runAsUser: nil,
            acceptancePermit: permit
        )
    }

    /// The VM is still held at its gate and the latest Distill release has
    /// already been asked for: the two run together.
    private func waitUntilBothAreInFlight(_ f: ResolverFixture) async throws {
        try await waitUntil { f.vm.calls == 1 && f.releaseLookups.values.count == 1 }
    }

    func test_theLatestReleaseIsAskedWhileTheVMComesUp_andTheGuestBinaryStillWaitsForTheVM() async throws {
        // WHY (P1-13): asking which Distill release is the latest is a network
        // request that needs nothing from the VM, so it must not wait for the
        // VM to be up. The guest binary itself still needs the VM's
        // architecture, and every later step keeps its order. The guest runs
        // the release that was answered, not the Mac's own Distill version.
        let f = try await makeResolverFixture()
        let stages = Recorder<DistillGuestStage>()
        let req = request(f)
        let run = Task { try await f.resolver.prepare(req) { stages.append($0) } }
        try await waitUntilBothAreInFlight(f)
        XCTAssertTrue(f.binaries.values.isEmpty, "the guest binary is picked by the VM's architecture")
        f.vm.gate.signal()

        let prepared = try await run.value
        let plan = try XCTUnwrap(prepared, "expected a guest launch plan")
        XCTAssertEqual(f.binaries.values, ["2.0.31 aarch64"])
        XCTAssertEqual(f.releaseLookups.values.count, 1, "the resolver asks for the latest release once")
        XCTAssertEqual(stages.values, [.startingVM, .preparingAgent, .signingIn, .launching])
        XCTAssertEqual(f.refreshes.values, [.claude])
        await plan.finish(.completed).value
    }

    func test_stopWhileTheVMStartsAndTheLatestReleaseIsAsked_stillLeavesNothingBehind() async throws {
        // WHY: two steps are now in flight when Stop arrives. The stopped send
        // must end as before: no launch plan, no sign-in renewal, no guest
        // binary resolved, and the bot's lease free for the next send.
        let f = try await makeResolverFixture()
        let permit = AgentRunAcceptancePermit()
        let req = request(f, permit: permit)
        let run = Task { try await f.resolver.prepare(req) { _ in } }
        try await waitUntilBothAreInFlight(f)
        permit.invalidate() // what the coordinator's Stop does to a pending start
        f.vm.gate.signal()
        do {
            let plan = try await run.value
            XCTFail("a stopped run must not get a launch plan")
            await plan?.finish(.cancelled).value
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertTrue(f.refreshes.values.isEmpty, "no sign-in renewal for a stopped run")
        XCTAssertTrue(f.binaries.values.isEmpty)
        let leaseHeld = await f.leases.isHeld(f.bot.id.value.uuidString.lowercased())
        XCTAssertFalse(leaseHeld, "a stopped start must not keep the bot")
    }

    func test_aVMThatFailsWhileTheLatestReleaseIsAsked_failsTheSendWithTheSameError() async throws {
        // WHY: running the two together must not change what a failed VM
        // start tells the user, nor leave the bot's lease held.
        let f = try await makeResolverFixture()
        f.vm.error = BotComputerGuestError.dockerUnavailable
        let run = Task { try await f.resolver.prepare(self.request(f)) { _ in } }
        try await waitUntilBothAreInFlight(f)
        f.vm.gate.signal()
        do {
            let plan = try await run.value
            XCTFail("a failed VM start must not get a launch plan")
            await plan?.finish(.cancelled).value
        } catch {
            XCTAssertEqual(
                error as? DistillGuestLaunchError,
                .unavailable(BotComputerGuestError.dockerUnavailable.description)
            )
        }
        XCTAssertTrue(f.refreshes.values.isEmpty)
        XCTAssertTrue(f.binaries.values.isEmpty)
        let leaseHeld = await f.leases.isHeld(f.bot.id.value.uuidString.lowercased())
        XCTAssertFalse(leaseHeld, "a failed start must not keep the bot")
    }

    func test_aVMThatFails_isReportedAndFreesTheBot_withoutWaitingForAReleaseLookupThatHangs() async throws {
        // WHY: the release lookup is a request with a 5 s limit. A send whose
        // VM start failed already has its answer: the error and the bot's
        // lease must not wait behind a GitHub that does not answer.
        let f = try await makeResolverFixture()
        f.releaseLookupHeld.withLock { $0 = true }
        defer { f.releaseLookupHeld.withLock { $0 = false } }
        f.vm.error = BotComputerGuestError.dockerUnavailable
        let req = request(f)
        let failures = Recorder<DistillGuestLaunchError?>()
        let run = Task {
            do {
                let plan = try await f.resolver.prepare(req) { _ in }
                await plan?.finish(.cancelled).value
            } catch {
                failures.append(error as? DistillGuestLaunchError)
            }
        }
        try await waitUntilBothAreInFlight(f)
        f.vm.gate.signal()

        try await waitUntil { !failures.values.isEmpty }

        XCTAssertTrue(f.releaseLookupHeld.withLock { $0 }, "the release lookup is still held")
        XCTAssertEqual(failures.values, [.unavailable(BotComputerGuestError.dockerUnavailable.description)])
        let leaseHeld = await f.leases.isHeld(f.bot.id.value.uuidString.lowercased())
        XCTAssertFalse(leaseHeld, "a failed start must not keep the bot")
        f.releaseLookupHeld.withLock { $0 = false }
        await run.value
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
