import XCTest
@testable import CoreModel

final class ChromeHostBrowserBridgeTests: XCTestCase {
    private final class FakeProcess: ManagedChromeHostProcess, @unchecked Sendable {
        // Locked: a quit thread terminates the process while a launch thread polls it.
        private let stateLock = NSLock()
        private var running = true
        private var terminations = 0

        var isRunning: Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return running
        }

        var terminationCount: Int {
            stateLock.lock()
            defer { stateLock.unlock() }
            return terminations
        }

        func terminate() {
            stateLock.lock()
            defer { stateLock.unlock() }
            terminations += 1
            running = false
        }
    }

    private final class ErrorBox: @unchecked Sendable {
        var error: Error?
    }

    private final class FakeNativeClient: NativeChromeHostBrowsing, @unchecked Sendable {
        private(set) var calls: [String] = []
        let endpoint: ChromeDevToolsEndpoint
        var stateSequence: [String] = []
        var titleSequence: [String] = []
        var readinessSequence: [Bool] = []
        var documentSequence: [String] = []
        private var currentURL = "https://example.test/current"

        init(endpoint: ChromeDevToolsEndpoint) {
            self.endpoint = endpoint
        }

        var opensDocumentLoad = true
        var entrySequence: [String] = []
        // Main-frame load script. started is sticky from poll `startedAtPoll` on.
        // stopScript gives the latest main-frame event per navigationStopped call
        // (the last entry repeats). staleStopBeforeArm models a stop buffered by a
        // pre-click read: it is reported until armNavigationWatch drops it.
        var startedAtPoll: Int?
        var stopScript: [Bool] = []
        var staleStopBeforeArm = false
        var entryReads = 0
        private var armed = false
        private var startPolls = 0
        private var stopCalls = 0

        func open(botID: BotID, url: String, title: String?) throws -> Bool {
            calls.append("open")
            currentURL = url
            return opensDocumentLoad
        }

        func navigationEntryID(botID: BotID) throws -> String {
            entryReads += 1
            return entrySequence.isEmpty ? "entry-1" : entrySequence.removeFirst()
        }

        func beginNavigationWatch(botID: BotID) throws -> String {
            "main-frame"
        }

        func armNavigationWatch(botID: BotID) throws {
            armed = true
            startPolls = 0
            stopCalls = 0
        }

        func navigationStarted(botID: BotID, mainFrameID: String) throws -> Bool {
            startPolls += 1
            return startedAtPoll.map { startPolls >= $0 } ?? false
        }

        func navigationStopped(botID: BotID, mainFrameID: String) throws -> Bool {
            if staleStopBeforeArm, !armed { return true }
            stopCalls += 1
            guard !stopScript.isEmpty else { return false }
            return stopScript[min(stopCalls, stopScript.count) - 1]
        }

        func state(botID: BotID) throws -> ChromeDevToolsPageState {
            calls.append("state")
            let url = stateSequence.isEmpty ? currentURL : stateSequence.removeFirst()
            let title = titleSequence.isEmpty ? "Current" : titleSequence.removeFirst()
            let isReady = readinessSequence.isEmpty ? true : readinessSequence.removeFirst()
            let documentID = documentSequence.isEmpty ? nil : documentSequence.removeFirst()
            return ChromeDevToolsPageState(url: url, title: title, isReady: isReady, documentID: documentID)
        }

        func snapshot(botID: BotID) throws -> ChromeDevToolsSnapshot {
            calls.append("snapshot")
            let target = ChromeDevToolsTarget(
                botID: botID,
                targetID: "target-1",
                webSocketURL: endpoint.browserWebSocketURL
            )
            return ChromeDevToolsSnapshot(
                target: target,
                token: "token-1",
                elements: [ChromeDevToolsElement(ref: "token-1.0", role: "button", name: "Continue")]
            )
        }

        func perform(
            botID: BotID,
            action: String,
            ref: String?,
            text: String,
            deltaX: Double,
            deltaY: Double
        ) throws -> ChromeDevToolsActionResult {
            calls.append("perform:\(action):\(ref ?? "")")
            let target = ChromeDevToolsTarget(
                botID: botID,
                targetID: "target-1",
                webSocketURL: endpoint.browserWebSocketURL
            )
            return ChromeDevToolsActionResult(target: target, action: action, ref: ref)
        }
    }

    private final class FakePlaywright: BotBrowserBridging, @unchecked Sendable {
        private(set) var calls: [BotBrowserRoute] = []

        func perform(
            botID: BotID,
            route: BotBrowserRoute,
            kind: String,
            action: String,
            ref: String,
            text: String,
            url: String,
            appSupport: URL,
            deadline: Date?
        ) throws -> [String: Any] {
            calls.append(route)
            return ["url": url, "title": "Playwright", "content": "delegated"]
        }
    }

    private final class RecordingCDPTransport: ChromeDevToolsTransport, @unchecked Sendable {
        private(set) var createdTargetIDs: [String] = []
        private(set) var createdBrowserContextIDs: [String] = []
        private(set) var targetContextIDs: [String: String] = [:]

        func takeLoadEvents(webSocketURL: URL) -> [ChromeDevToolsLoadEvent] {
            []
        }

        func send(
            method: String,
            parameters: [String: Any],
            webSocketURL: URL
        ) throws -> [String: Any] {
            if method == "Target.createBrowserContext" {
                let contextID = "context-\(createdBrowserContextIDs.count + 1)"
                createdBrowserContextIDs.append(contextID)
                return ["result": ["browserContextId": contextID]]
            }
            guard method == "Target.createTarget" else {
                return ["result": [String: Any]()]
            }
            let targetID = "target-\(createdTargetIDs.count + 1)"
            createdTargetIDs.append(targetID)
            if let contextID = parameters["browserContextId"] as? String {
                targetContextIDs[targetID] = contextID
            }
            return [
                "result": [
                    "targetId": targetID,
                    "webSocketDebuggerUrl": "ws://127.0.0.1:9223/devtools/page/\(targetID)",
                ]
            ]
        }
    }

    private func endpoint() -> ChromeDevToolsEndpoint {
        ChromeDevToolsEndpoint(
            httpBaseURL: URL(string: "http://127.0.0.1:9223")!,
            browserWebSocketURL: URL(string: "ws://127.0.0.1:9223/devtools/browser/test")!
        )
    }

    private func activePortData() -> Data {
        Data("9223\n/devtools/browser/test\n".utf8)
    }

    func test_logicalRouteAndActivePortParsingAreNativeAndPrivate() {
        // WHY: logical Desktop must be the only route that can reach the
        // native bridge; DevToolsActivePort is the app-owned endpoint seam.
        XCTAssertEqual(BotBrowserRoute.forPublished(.logicalExecutionSpace), .chromeHost)
        XCTAssertEqual(BotBrowserRoute.forPublished(.botOwnedBrowser), .playwrightLocal)
        XCTAssertEqual(BotBrowserRoute.forPublished(.dockerDesktop), .playwrightGuest)
        XCTAssertTrue({
            guard let parsed = ManagedChromeHostBrowserBridge.endpoint(
                fromActivePort: String(data: activePortData(), encoding: .utf8)!
            ) else { return false }
            return parsed.httpBaseURL.absoluteString == "http://127.0.0.1:9223"
                && parsed.browserWebSocketURL.absoluteString == "ws://127.0.0.1:9223/devtools/browser/test"
        }())
        XCTAssertNil(ManagedChromeHostBrowserBridge.endpoint(fromActivePort: "not-a-port\n/nope"))
    }

    func test_chromeHostLaunchesOneHeadlessProfileAndMapsEveryAction() throws {
        // WHY: the app must start its own hidden Chrome endpoint, never depend
        // on a user debug flag, preserve the established payload shape, and
        // accept a changed OAuth/redirect URL only after the CDP page reports
        // a complete document, so a matching URL cannot expose an empty title.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeHost-\(UUID().uuidString)", isDirectory: true)
        let executable = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        let process = FakeProcess()
        let playwright = FakePlaywright()
        let clientBox = LockedClientBox()
        let sleepCounter = CallCounter()
        let launchRecorder = LaunchRecorder()
        let activePort = ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport)
        let bridge = ManagedChromeHostBrowserBridge(
            playwright: playwright,
            resolveExecutable: { executable },
            launchProcess: { url, arguments in
                launchRecorder.record(executable: url, arguments: arguments)
                return process
            },
            makeClient: { endpoint in
                let client = FakeNativeClient(endpoint: endpoint)
                client.stateSequence = [
                    "https://prior.test",
                    "https://oauth.example/callback",
                    "https://oauth.example/callback",
                ]
                client.titleSequence = ["Current", "", "Current"]
                client.readinessSequence = [true, false, true]
                clientBox.client = client
                return client
            },
            readFile: { url in url == activePort ? Data("9223\n/devtools/browser/test\n".utf8) : nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in sleepCounter.increment() },
            endpointTimeout: 0,
            endpointPollInterval: 0,
            navigationTimeout: 1,
            navigationPollInterval: 0.01,
            // The click lands on no navigation here; a zero window keeps the call list exact.
            actionSettleTimeout: 0
        )

        let botID = BotID()
        let open = try bridge.perform(
            botID: botID,
            route: .chromeHost,
            kind: "bot_browser_open",
            action: "",
            ref: "",
            text: "",
            url: "https://example.test",
            appSupport: appSupport
        )
        _ = try bridge.perform(
            botID: botID,
            route: .chromeHost,
            kind: "state",
            action: "",
            ref: "",
            text: "",
            url: "",
            appSupport: appSupport
        )
        let snapshot = try bridge.perform(
            botID: botID,
            route: .chromeHost,
            kind: "bot_browser_snapshot",
            action: "",
            ref: "",
            text: "",
            url: "",
            appSupport: appSupport
        )
        let act = try bridge.perform(
            botID: botID,
            route: .chromeHost,
            kind: "bot_browser_act",
            action: "click",
            ref: "token-1.0",
            text: "",
            url: "",
            appSupport: appSupport
        )

        XCTAssertEqual(open["url"] as? String, "https://oauth.example/callback")
        XCTAssertEqual(open["title"] as? String, "Current")
        XCTAssertNotNil(open["content"])
        XCTAssertTrue((snapshot["content"] as? String)?.contains("token-1.0") == true)
        XCTAssertEqual(act["url"] as? String, "https://example.test")
        XCTAssertNotNil(act["content"])
        XCTAssertEqual(launchRecorder.executable, executable)
        XCTAssertEqual(launchRecorder.arguments.count, 1)
        let arguments = try XCTUnwrap(launchRecorder.arguments.first)
        XCTAssertTrue(arguments.contains("--headless=new"))
        XCTAssertTrue(arguments.contains("--remote-debugging-port=0"))
        XCTAssertTrue(arguments.contains("--no-first-run"))
        XCTAssertTrue(arguments.contains("--no-default-browser-check"))
        XCTAssertTrue(arguments.contains("about:blank"))
        XCTAssertTrue(arguments.contains("--user-data-dir=\(ManagedChromeHostBrowserBridge.profileDirectory(appSupport: appSupport).path)"))
        XCTAssertEqual(
            clientBox.client?.calls,
            [
                "state", "open", "state", "state", "snapshot", "state", "snapshot",
                "state", "state", "perform:click:token-1.0", "state", "snapshot",
            ]
        )
        XCTAssertEqual(sleepCounter.count, 1, "open polls a bounded settle window before returning a snapshot")
        XCTAssertEqual(playwright.calls, [])
    }

    func test_missingActivePortFailsLoudAndTerminatesManagedProcess() {
        // WHY: no endpoint must never fall back to the user's active Chrome or
        // a visible browser; the managed process is cleaned up fail-closed.
        let process = FakeProcess()
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeHostMissing-\(UUID().uuidString)", isDirectory: true)
        let bridge = ManagedChromeHostBrowserBridge(
            resolveExecutable: { URL(fileURLWithPath: "/fake/Google Chrome") },
            launchProcess: { _, _ in process },
            readFile: { _ in nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in },
            endpointTimeout: 0,
            endpointPollInterval: 0
        )

        XCTAssertThrowsError(
            try bridge.perform(
                botID: BotID(), route: .chromeHost, kind: "bot_browser_open", action: "",
                ref: "", text: "", url: "https://example.test", appSupport: appSupport
            )
        ) { error in
            XCTAssertEqual(error as? ManagedChromeHostBrowserBridgeError, .endpointUnavailable)
        }
        XCTAssertEqual(process.terminationCount, 1)
    }

    func test_shutdownIsTerminal_noChromeLaunchesAfterQuit() throws {
        // WHY: quit runs shutdown on main while a Bot browser action can still be
        // queued on a background lane. A Chrome launched after quit outlives the
        // app and keeps the profile lock, so the next MacCode cannot start its
        // own Bot browser.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeQuit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let launches = CallCounter()
        let bridge = ManagedChromeHostBrowserBridge(
            playwright: FakePlaywright(),
            resolveExecutable: { URL(fileURLWithPath: "/fake/Google Chrome") },
            launchProcess: { _, _ in
                launches.increment()
                return FakeProcess()
            },
            makeClient: { endpoint in FakeNativeClient(endpoint: endpoint) },
            readFile: { _ in nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in },
            endpointTimeout: 0,
            endpointPollInterval: 0
        )

        bridge.shutdown(timeout: 0)

        XCTAssertThrowsError(try bridge.perform(
            botID: BotID(), route: .chromeHost, kind: "state", action: "", ref: "", text: "",
            url: "", appSupport: appSupport
        ), "a Bot action after quit must fail instead of starting Chrome")
        XCTAssertEqual(launches.count, 0, "shutdown is terminal: no Chrome may launch after quit")
    }

    func test_shutdownDuringChromeStartupStopsTheLaunchWithoutWaitingForTheEndpoint() throws {
        // WHY: quit calls shutdown on main while the first Bot browser action is
        // still waiting for Chrome's DevTools port. Shutdown must stop that launch
        // at once. If it waited out the 5 s endpoint timeout, quit would overrun
        // the SIGTERM grace, the app would die before its reap, and the Chrome
        // launched here would never be terminated and would outlive MacCode.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeStartup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let process = FakeProcess()
        let launched = DispatchSemaphore(value: 0)
        let bridge = ManagedChromeHostBrowserBridge(
            playwright: FakePlaywright(),
            resolveExecutable: { URL(fileURLWithPath: "/fake/Google Chrome") },
            launchProcess: { _, _ in
                launched.signal()
                return process
            },
            makeClient: { endpoint in FakeNativeClient(endpoint: endpoint) },
            readFile: { _ in nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { Thread.sleep(forTimeInterval: $0) },
            makeWatcher: { _ in nil },
            endpointTimeout: 5,
            endpointPollInterval: 0.01
        )
        let performed = DispatchSemaphore(value: 0)
        let performFailure = ErrorBox()
        DispatchQueue.global(qos: .utility).async {
            do {
                _ = try bridge.perform(
                    botID: BotID(), route: .chromeHost, kind: "state", action: "", ref: "", text: "",
                    url: "", appSupport: appSupport
                )
            } catch {
                performFailure.error = error
            }
            performed.signal()
        }
        XCTAssertEqual(
            launched.wait(timeout: .now() + 2), .success,
            "the action must reach the Chrome launch before quit"
        )

        let started = Date()
        bridge.shutdown(timeout: 0)
        let shutdownElapsed = Date().timeIntervalSince(started)

        XCTAssertLessThan(
            shutdownElapsed, 1,
            "quit must not wait for the 5 s endpoint timeout of a Chrome that is still starting"
        )
        XCTAssertFalse(process.isRunning, "shutdown must terminate the Chrome that is still starting")
        XCTAssertEqual(
            performed.wait(timeout: .now() + 1), .success,
            "the stopped action must finish instead of hanging"
        )
        XCTAssertNotNil(performFailure.error, "the stopped action must fail, not hand back a session")
    }

    func test_existingCDPClientKeepsDistinctTargetsForDistinctBots() throws {
        // WHY: one private headless Chrome profile may serve many Bots, but
        // the existing client must never reuse one Bot's CDP target for another.
        let transport = RecordingCDPTransport()
        let endpoint = self.endpoint()
        let client = ChromeDevToolsHostClient(
            endpointDiscovery: { endpoint },
            transport: transport
        )
        _ = try client.open(botID: BotID(), url: "https://one.example")
        _ = try client.open(botID: BotID(), url: "https://two.example")
        XCTAssertEqual(transport.createdTargetIDs, ["target-1", "target-2"])
        XCTAssertEqual(transport.createdBrowserContextIDs, ["context-1", "context-2"])
        XCTAssertEqual(
            transport.targetContextIDs,
            ["target-1": "context-1", "target-2": "context-2"],
            "Each Bot's distinct BrowserContext must reach its own distinct target."
        )
    }

    func test_liveManagedChromeCreatesIsolatedPrivateTargetsWhenOptedIn() throws {
        guard ProcessInfo.processInfo.environment["RC_RUN_LIVE_CHROME"] == "1" else {
            throw XCTSkip("Set RC_RUN_LIVE_CHROME=1 to run the live managed-Chrome acceptance test.")
        }
        guard ManagedChromeHostBrowserBridge.installedChromeExecutable() != nil else {
            throw XCTSkip("Google Chrome is not installed on this Mac.")
        }

        // WHY: this opt-in acceptance test proves the shipped default bridge
        // starts its own headless Chrome, creates isolated hidden targets, and
        // keeps each Bot's page state independent without touching user focus.
        let fileManager = FileManager.default
        let appSupport = fileManager.temporaryDirectory
            .appendingPathComponent("RemoteCodeLiveChrome-\(UUID().uuidString)", isDirectory: true)
        var bridge: ManagedChromeHostBrowserBridge? = ManagedChromeHostBrowserBridge()
        func cleanup() {
            let managedChromeExited = bridge?.shutdown(timeout: 5) ?? true
            bridge = nil
            XCTAssertTrue(
                managedChromeExited,
                "All app-managed Chrome processes must exit before profile disposal."
            )
            let deadline = Date().addingTimeInterval(5)
            while fileManager.fileExists(atPath: appSupport.path), Date() < deadline {
                do {
                    try fileManager.removeItem(at: appSupport)
                } catch {
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
            XCTAssertFalse(
                fileManager.fileExists(atPath: appSupport.path),
                "The fresh live-test profile must be disposed after managed Chrome exits."
            )
        }
        defer {
            cleanup()
        }

        let firstBot = BotID(UUID(uuidString: "11111111-1111-1111-1111-111111111111")!)
        let secondBot = BotID(UUID(uuidString: "22222222-2222-2222-2222-222222222222")!)
        let firstURL = "data:text/html;base64,PHRpdGxlPmJvdC1vbmU8L3RpdGxlPjxidXR0b24+b25lPC9idXR0b24+"
        let secondURL = "data:text/html;base64,PHRpdGxlPmJvdC10d288L3RpdGxlPjxidXR0b24+dHdvPC9idXR0b24+"

        func perform(
            botID: BotID,
            kind: String,
            url: String = ""
        ) throws -> [String: Any] {
            try bridge!.perform(
                botID: botID,
                route: .chromeHost,
                kind: kind,
                action: "",
                ref: "",
                text: "",
                url: url,
                appSupport: appSupport
            )
        }

        let firstOpen = try perform(botID: firstBot, kind: BotBrowserPlaywrightKind.open, url: firstURL)
        let secondOpen = try perform(botID: secondBot, kind: BotBrowserPlaywrightKind.open, url: secondURL)
        let firstState = try perform(botID: firstBot, kind: BotBrowserPlaywrightKind.state)
        let secondState = try perform(botID: secondBot, kind: BotBrowserPlaywrightKind.state)
        let firstSnapshot = try perform(botID: firstBot, kind: BotBrowserPlaywrightKind.snapshot)
        let secondSnapshot = try perform(botID: secondBot, kind: BotBrowserPlaywrightKind.snapshot)

        XCTAssertEqual(firstOpen["url"] as? String, firstURL)
        XCTAssertEqual(secondOpen["url"] as? String, secondURL)
        XCTAssertEqual(firstOpen["title"] as? String, "bot-one")
        XCTAssertEqual(secondOpen["title"] as? String, "bot-two")
        XCTAssertEqual(firstState["title"] as? String, "bot-one",
                      "The first Bot must retain its own page after the second Bot opens another page.")
        XCTAssertEqual(secondState["title"] as? String, "bot-two")
        XCTAssertTrue((firstSnapshot["content"] as? String)?.contains("button \"one\"") == true,
                      "The first Bot snapshot must come from its own hidden target.")
        XCTAssertTrue((secondSnapshot["content"] as? String)?.contains("button \"two\"") == true,
                      "The second Bot snapshot must come from its own hidden target.")
        XCTAssertTrue(
            fileManager.fileExists(atPath: ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport).path),
            "The live endpoint must be under the fresh app-owned profile."
        )
    }

    func test_liveManagedChromeActSettlesEveryClickKindWhenOptedIn() throws {
        guard ProcessInfo.processInfo.environment["RC_RUN_LIVE_CHROME"] == "1" else {
            throw XCTSkip("Set RC_RUN_LIVE_CHROME=1 to run the live managed-Chrome acceptance test.")
        }
        guard ManagedChromeHostBrowserBridge.installedChromeExecutable() != nil else {
            throw XCTSkip("Google Chrome is not installed on this Mac.")
        }

        // WHY: fakes cannot show whether real Chrome emits the Page load events and
        // history entries that act settling relies on. Each click kind must end on
        // the document it really produced, or return the page without waiting past
        // its bound. Returning the pre-click page or timing out is the bug.
        let fileManager = FileManager.default
        let appSupport = fileManager.temporaryDirectory
            .appendingPathComponent("RemoteCodeLiveAct-\(UUID().uuidString)", isDirectory: true)
        let scriptURL = fileManager.temporaryDirectory
            .appendingPathComponent("RemoteCodeLiveActServer-\(UUID().uuidString).py")
        try Self.liveActServerScript.write(to: scriptURL, atomically: true, encoding: .utf8)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["python3", scriptURL.path]
        let serverOut = Pipe()
        server.standardOutput = serverOut
        try server.run()
        var bridge: ManagedChromeHostBrowserBridge? = ManagedChromeHostBrowserBridge()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
            try? fileManager.removeItem(at: scriptURL)
            let managedChromeExited = bridge?.shutdown(timeout: 5) ?? true
            bridge = nil
            XCTAssertTrue(managedChromeExited, "All app-managed Chrome processes must exit.")
            try? fileManager.removeItem(at: appSupport)
        }

        let portText = String(decoding: serverOut.fileHandleForReading.availableData, as: UTF8.self)
        guard let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return XCTFail("The live act server did not report a port: \(portText)")
        }
        let base = "http://127.0.0.1:\(port)"
        let bot = BotID()

        func perform(_ kind: String, url: String = "", ref: String = "") throws -> [String: Any] {
            try bridge!.perform(
                botID: bot,
                route: .chromeHost,
                kind: kind,
                action: kind == BotBrowserPlaywrightKind.act ? "click" : "",
                ref: ref,
                text: "",
                url: url,
                appSupport: appSupport
            )
        }

        // Opens the page fresh, snapshots it, and returns the ref of the named element.
        func clickRef(_ name: String, on path: String) throws -> String {
            _ = try perform(BotBrowserPlaywrightKind.open, url: base + path)
            let content = try XCTUnwrap(perform(BotBrowserPlaywrightKind.snapshot)["content"] as? String)
            let line = try XCTUnwrap(content.split(separator: "\n").first { $0.contains("\"\(name)\" [ref=") })
            return try XCTUnwrap(line.components(separatedBy: "[ref=").last?.replacingOccurrences(of: "]", with: ""))
        }

        // Normal navigation: the click starts a load and commits /confirmed.
        let normalRef = try clickRef("go", on: "/form")
        let normal = try perform(BotBrowserPlaywrightKind.act, ref: normalRef)
        XCTAssertEqual(normal["url"] as? String, base + "/confirmed", "normal: must return the committed page")

        // Delayed commit: /slow answers after 1.5 s, past the 1 s action window.
        let slowRef = try clickRef("slow", on: "/form")
        let slowStart = Date()
        let slow = try perform(BotBrowserPlaywrightKind.act, ref: slowRef)
        print("LIVE_ACT slow elapsed=\(Date().timeIntervalSince(slowStart))")
        XCTAssertEqual(slow["url"] as? String, base + "/confirmed", "slow: must wait for the delayed commit")

        // Reload: same URL and entry, new document (server counts loads: load-1 then load-2).
        let reloadRef = try clickRef("reload", on: "/reload")
        let reload = try perform(BotBrowserPlaywrightKind.act, ref: reloadRef)
        XCTAssertEqual(reload["title"] as? String, "load-2", "reload: must return the reloaded document")
        XCTAssertEqual(reload["url"] as? String, base + "/reload")

        // HTTP 204: the load starts and stops without a commit; must not wait for the deadline.
        let noContentRef = try clickRef("nocontent", on: "/form")
        let noContentStart = Date()
        let noContent = try perform(BotBrowserPlaywrightKind.act, ref: noContentRef)
        let noContentElapsed = Date().timeIntervalSince(noContentStart)
        print("LIVE_ACT 204 elapsed=\(noContentElapsed)")
        XCTAssertEqual(noContent["url"] as? String, base + "/form", "204: must return the current page")
        XCTAssertLessThan(noContentElapsed, 3, "204: must return well before the 5 s navigation deadline")

        // No-op button: no navigation starts; the 1 s action window returns the page.
        let noopRef = try clickRef("noop", on: "/form")
        let noopStart = Date()
        let noop = try perform(BotBrowserPlaywrightKind.act, ref: noopRef)
        let noopElapsed = Date().timeIntervalSince(noopStart)
        print("LIVE_ACT noop elapsed=\(noopElapsed)")
        XCTAssertEqual(noop["url"] as? String, base + "/form", "no-op: must return the current page")
        XCTAssertLessThan(noopElapsed, 2, "no-op: must return within about the 1 s action window")
    }

    /// Serves the pages for the live act test on 127.0.0.1 and prints its port.
    /// Every page is answered by this process, so the test terminates it on exit.
    private static let liveActServerScript = #"""
import http.server, socketserver, time

FORM = b'<title>form</title><a href="/confirmed">go</a><a href="/slow">slow</a><a href="/nocontent">nocontent</a><button>noop</button>'
RELOAD_COUNT = [0]

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_html(self, body):
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/form":
            self.send_html(FORM)
        elif self.path == "/reload":
            RELOAD_COUNT[0] += 1
            self.send_html(('<title>load-%d</title><button onclick="location.reload()">reload</button>' % RELOAD_COUNT[0]).encode())
        elif self.path == "/confirmed":
            self.send_html(b"<title>confirmed</title><p>done</p>")
        elif self.path == "/slow":
            time.sleep(1.5)
            self.send_response(302)
            self.send_header("Location", "/confirmed")
            self.send_header("Content-Length", "0")
            self.end_headers()
        elif self.path == "/nocontent":
            self.send_response(204)
            self.end_headers()
        else:
            self.send_error(404)

class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True

server = Server(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
"""#

    func test_playwrightRoutesRemainDelegatedWithoutChromeLaunch() throws {
        // WHY: native host integration must not change local Playwright or
        // guest behavior, including their route-specific bridge ownership.
        let playwright = FakePlaywright()
        let bridge = ManagedChromeHostBrowserBridge(
            playwright: playwright,
            resolveExecutable: { XCTFail("Playwright route must not resolve Chrome"); return nil }
        )
        let payload = try bridge.perform(
            botID: BotID(), route: .playwrightGuest, kind: "bot_browser_open", action: "",
            ref: "", text: "", url: "https://guest.test", appSupport: FileManager.default.temporaryDirectory
        )
        XCTAssertEqual(payload["content"] as? String, "delegated")
        XCTAssertEqual(playwright.calls, [.playwrightGuest])
    }

    func test_anotherBotsSlowChromeCallDoesNotDelayThisBot_becauseEachBotHasItsOwnLane() throws {
        // WHY: every bot shared one serial bridge queue, so one bot stuck in a
        // Chrome state read or navigation parked an unrelated bot's snapshot.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeLanes-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let slowBot = BotID()
        let client = LaneClient(endpoint: endpoint(), blockedBot: slowBot)
        let bridge = laneBridge(process: FakeProcess(), client: client)

        // Warm the shared session so this measures lanes, not the one launch.
        _ = try bridge.perform(
            botID: BotID(), route: .chromeHost, kind: "state", action: "", ref: "", text: "",
            url: "", appSupport: appSupport
        )

        let slowDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            _ = try? bridge.perform(
                botID: slowBot, route: .chromeHost, kind: "state", action: "", ref: "", text: "",
                url: "", appSupport: appSupport
            )
            slowDone.signal()
        }
        XCTAssertEqual(client.entered.wait(timeout: .now() + 5), .success, "the slow bot reached Chrome")

        let fastDone = DispatchSemaphore(value: 0)
        let started = Date()
        DispatchQueue.global(qos: .utility).async {
            _ = try? bridge.perform(
                botID: BotID(), route: .chromeHost, kind: "state", action: "", ref: "", text: "",
                url: "", appSupport: appSupport
            )
            fastDone.signal()
        }
        XCTAssertEqual(
            fastDone.wait(timeout: .now() + 3), .success,
            "an unrelated bot must not wait behind another bot's slow Chrome call"
        )
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertEqual(client.peakConcurrency, 2, "different bots' Chrome work must overlap")
        client.gate.signal()
        XCTAssertEqual(slowDone.wait(timeout: .now() + 5), .success)
    }

    func test_expiredDeadlineWhileQueuedBehindSameBotCallNeverReachesChrome() throws {
        // WHY: a bot's click can queue behind its own slower Chrome call. Once
        // the bot's wait has ended the click must not land on the page later.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeDeadline-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let bot = BotID()
        let client = LaneClient(endpoint: endpoint(), blockedBot: bot)
        let bridge = laneBridge(process: FakeProcess(), client: client)

        let slowDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            _ = try? bridge.perform(
                botID: bot, route: .chromeHost, kind: "state", action: "", ref: "", text: "",
                url: "", appSupport: appSupport, deadline: nil
            )
            slowDone.signal()
        }
        XCTAssertEqual(client.entered.wait(timeout: .now() + 5), .success, "the slow call reached Chrome")

        let thrown = ErrorBox()
        let queuedDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            do {
                _ = try bridge.perform(
                    botID: bot, route: .chromeHost, kind: BotBrowserPlaywrightKind.act, action: "click",
                    ref: "e1", text: "", url: "", appSupport: appSupport,
                    deadline: Date().addingTimeInterval(0.3)
                )
            } catch {
                thrown.error = error
            }
            queuedDone.signal()
        }
        Thread.sleep(forTimeInterval: 0.5)
        // Two releases: the queued call would block on the same gate if it reached Chrome.
        client.gate.signal()
        client.gate.signal()
        XCTAssertEqual(slowDone.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(queuedDone.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(client.entries, 1, "only the call started before the deadline reached Chrome")
        XCTAssertEqual(thrown.error.map { String(describing: $0) }, BotBrowserDeadline.expiredMessage)
    }

    func test_expiredDeadlineDuringOpenProbeNeverNavigates() throws {
        // WHY: the open reads the current page before navigating. That read can
        // block on a slow Chrome target past the bot's wait; navigating after it
        // would move the user's logged-in page after the bot already got a failure.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeOpenProbe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let bot = BotID()
        let client = LaneClient(endpoint: endpoint(), blockedBot: bot)
        let bridge = laneBridge(process: FakeProcess(), client: client)

        let thrown = ErrorBox()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            do {
                _ = try bridge.perform(
                    botID: bot, route: .chromeHost, kind: BotBrowserPlaywrightKind.open, action: "", ref: "",
                    text: "", url: "https://login.example.test/in", appSupport: appSupport,
                    deadline: Date().addingTimeInterval(0.3)
                )
            } catch {
                thrown.error = error
            }
            done.signal()
        }
        XCTAssertEqual(client.entered.wait(timeout: .now() + 5), .success, "the open probe reached Chrome")
        Thread.sleep(forTimeInterval: 0.5)
        // Two releases: a navigation that wrongly ran would block on the same gate.
        client.gate.signal()
        client.gate.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(client.entries, 1, "only the probe ran; no navigation after the caller stopped waiting")
        XCTAssertEqual(thrown.error.map { String(describing: $0) }, BotBrowserDeadline.expiredMessage)
    }

    func test_openSettlesOnNewDocumentWhenRedirectLandsOnTheAlreadyOpenURL() throws {
        // WHY: a bot that opens a site already open in its tab (bare origin that
        // Chrome serializes with a trailing slash, or a redirect back to the
        // current page) must get the loaded page, not a false timeout. The URL
        // stays equal to the prior one, so only a new document shows the navigation.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeNavIdentity-\(UUID().uuidString)", isDirectory: true)
        let activePort = ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport)
        let clientBox = LockedClientBox()
        let bridge = ManagedChromeHostBrowserBridge(
            playwright: FakePlaywright(),
            resolveExecutable: { URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome") },
            launchProcess: { _, _ in FakeProcess() },
            makeClient: { endpoint in
                let client = FakeNativeClient(endpoint: endpoint)
                client.stateSequence = ["https://app.test/dashboard", "https://app.test/dashboard"]
                client.documentSequence = ["document-old", "document-new"]
                clientBox.client = client
                return client
            },
            readFile: { url in url == activePort ? Data("9223\n/devtools/browser/test\n".utf8) : nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in },
            endpointTimeout: 0,
            endpointPollInterval: 0,
            navigationTimeout: 0,
            navigationPollInterval: 0.01
        )

        let open = try bridge.perform(
            botID: BotID(),
            route: .chromeHost,
            kind: "bot_browser_open",
            action: "",
            ref: "",
            text: "",
            url: "https://app.test",
            appSupport: appSupport
        )

        XCTAssertEqual(open["url"] as? String, "https://app.test/dashboard")
    }

    func test_openKeepsWaitingWhileThePriorDocumentIsStillAnswering() throws {
        // WHY: until the new document commits, Chrome keeps answering from the old
        // one. Returning that page as the navigation result would hand the bot the
        // pre-navigation content as if the redirect had completed.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeNavPending-\(UUID().uuidString)", isDirectory: true)
        let activePort = ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport)
        let clientBox = LockedClientBox()
        let bridge = ManagedChromeHostBrowserBridge(
            playwright: FakePlaywright(),
            resolveExecutable: { URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome") },
            launchProcess: { _, _ in FakeProcess() },
            makeClient: { endpoint in
                let client = FakeNativeClient(endpoint: endpoint)
                client.stateSequence = Array(repeating: "https://app.test/dashboard", count: 4)
                client.documentSequence = ["document-old", "document-old", "document-old", "document-new"]
                clientBox.client = client
                return client
            },
            readFile: { url in url == activePort ? Data("9223\n/devtools/browser/test\n".utf8) : nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in },
            endpointTimeout: 0,
            endpointPollInterval: 0,
            navigationTimeout: 1,
            navigationPollInterval: 0.01
        )

        let open = try bridge.perform(
            botID: BotID(),
            route: .chromeHost,
            kind: "bot_browser_open",
            action: "",
            ref: "",
            text: "",
            url: "https://app.test",
            appSupport: appSupport
        )

        XCTAssertEqual(open["url"] as? String, "https://app.test/dashboard")
        XCTAssertEqual(
            clientBox.client?.calls.filter { $0 == "state" }.count,
            4,
            "one prior probe plus three settle reads: the old document keeps the wait going until the new one commits"
        )
    }

    func test_openOfTheCurrentFragmentURLSettlesWithoutANewDocument() throws {
        // WHY: reopening the exact URL the bot already has (a fragment anchor) is a
        // same-document navigation. Chrome keeps the document and its timeOrigin, so
        // waiting for a new document would time out a navigation that already
        // completed, and the bot would be told the page failed to load.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeSameDocument-\(UUID().uuidString)", isDirectory: true)
        let activePort = ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport)
        let clientBox = LockedClientBox()
        let bridge = ManagedChromeHostBrowserBridge(
            playwright: FakePlaywright(),
            resolveExecutable: { URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome") },
            launchProcess: { _, _ in FakeProcess() },
            makeClient: { endpoint in
                let client = FakeNativeClient(endpoint: endpoint)
                client.stateSequence = ["https://app.test/page#section", "https://app.test/page#section"]
                client.documentSequence = ["document-1", "document-1"]
                client.opensDocumentLoad = false
                clientBox.client = client
                return client
            },
            readFile: { url in url == activePort ? Data("9223\n/devtools/browser/test\n".utf8) : nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in },
            endpointTimeout: 0,
            endpointPollInterval: 0,
            navigationTimeout: 0,
            navigationPollInterval: 0.01
        )

        let open = try bridge.perform(
            botID: BotID(),
            route: .chromeHost,
            kind: "bot_browser_open",
            action: "",
            ref: "",
            text: "",
            url: "https://app.test/page#section",
            appSupport: appSupport
        )

        XCTAssertEqual(open["url"] as? String, "https://app.test/page#section")
    }

    func test_clickThatNavigatesReturnsTheNewDocumentNotTheOldOne() throws {
        // WHY: a click on a link starts a navigation that commits later. The old
        // document keeps answering until then. Returning it hands the bot the
        // pre-click URL and snapshot, and every ref from that snapshot is stale.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeActNav-\(UUID().uuidString)", isDirectory: true)
        let activePort = ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport)
        let clientBox = LockedClientBox()
        let bridge = ManagedChromeHostBrowserBridge(
            playwright: FakePlaywright(),
            resolveExecutable: { URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome") },
            launchProcess: { _, _ in FakeProcess() },
            makeClient: { endpoint in
                let client = FakeNativeClient(endpoint: endpoint)
                // One prior entry read, then one entry+page read per settle poll.
                client.stateSequence = ["https://app.test/form", "https://app.test/form", "https://app.test/confirmed"]
                client.entrySequence = ["entry-1", "entry-1", "entry-2"]
                clientBox.client = client
                return client
            },
            readFile: { url in url == activePort ? Data("9223\n/devtools/browser/test\n".utf8) : nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in },
            endpointTimeout: 0,
            endpointPollInterval: 0,
            navigationTimeout: 0,
            navigationPollInterval: 0.01,
            actionSettleTimeout: 1
        )

        let act = try bridge.perform(
            botID: BotID(),
            route: .chromeHost,
            kind: "bot_browser_act",
            action: "click",
            ref: "token-1.0",
            text: "",
            url: "",
            appSupport: appSupport
        )

        XCTAssertEqual(act["url"] as? String, "https://app.test/confirmed")
    }

    func test_clickThatDoesNotNavigateReturnsThePageAfterTheBoundedWindow() throws {
        // WHY: most clicks change nothing in the page. Waiting for a commit must end
        // after the window with the current page, not throw, or every plain click
        // would fail for the bot.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeActStay-\(UUID().uuidString)", isDirectory: true)
        let activePort = ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport)
        let clientBox = LockedClientBox()
        let bridge = ManagedChromeHostBrowserBridge(
            playwright: FakePlaywright(),
            resolveExecutable: { URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome") },
            launchProcess: { _, _ in FakeProcess() },
            makeClient: { endpoint in
                let client = FakeNativeClient(endpoint: endpoint)
                client.stateSequence = Array(repeating: "https://app.test/form", count: 20)
                clientBox.client = client
                return client
            },
            readFile: { url in url == activePort ? Data("9223\n/devtools/browser/test\n".utf8) : nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in },
            endpointTimeout: 0,
            endpointPollInterval: 0,
            navigationTimeout: 0,
            navigationPollInterval: 0.05,
            actionSettleTimeout: 0.2
        )

        let act = try bridge.perform(
            botID: BotID(),
            route: .chromeHost,
            kind: "bot_browser_act",
            action: "click",
            ref: "token-1.0",
            text: "",
            url: "",
            appSupport: appSupport
        )

        XCTAssertEqual(act["url"] as? String, "https://app.test/form")
    }

    func test_clickWhoseNavigationCommitsAfterTheActionWindowReturnsTheCommittedDocument() throws {
        // WHY: a slow server delays the commit past the short action window. The
        // navigation has started, so the old page is not the click's result; returning
        // it hands the bot a stale snapshot and refs that the new document replaces.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeActDelayed-\(UUID().uuidString)", isDirectory: true)
        let activePort = ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport)
        let clientBox = LockedClientBox()
        let bridge = ManagedChromeHostBrowserBridge(
            playwright: FakePlaywright(),
            resolveExecutable: { URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome") },
            launchProcess: { _, _ in FakeProcess() },
            makeClient: { endpoint in
                let client = FakeNativeClient(endpoint: endpoint)
                // Prior entry, then ten polls on the old entry and page, then the commit.
                client.entrySequence = ["entry-1"] + Array(repeating: "entry-1", count: 10) + ["entry-2"]
                client.stateSequence = Array(repeating: "https://app.test/form", count: 11) + ["https://app.test/confirmed"]
                client.startedAtPoll = 1
                clientBox.client = client
                return client
            },
            readFile: { url in url == activePort ? Data("9223\n/devtools/browser/test\n".utf8) : nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in },
            endpointTimeout: 0,
            endpointPollInterval: 0,
            navigationTimeout: 1,
            navigationPollInterval: 0.01,
            actionSettleTimeout: 0.05
        )

        let act = try bridge.perform(
            botID: BotID(),
            route: .chromeHost,
            kind: "bot_browser_act",
            action: "click",
            ref: "token-1.0",
            text: "",
            url: "",
            appSupport: appSupport
        )

        XCTAssertEqual(act["url"] as? String, "https://app.test/confirmed")
    }

    func test_clickWhoseNavigationIsNotReadyAfterCommitThrowsTimeout() throws {
        // WHY: once the new entry is committed, the document can still be loading.
        // Returning it as success hands the bot an incomplete page as the click's
        // result; the navigation deadline must fail the act instead.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeActUnready-\(UUID().uuidString)", isDirectory: true)
        let activePort = ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport)
        let clientBox = LockedClientBox()
        let bridge = ManagedChromeHostBrowserBridge(
            playwright: FakePlaywright(),
            resolveExecutable: { URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome") },
            launchProcess: { _, _ in FakeProcess() },
            makeClient: { endpoint in
                let client = FakeNativeClient(endpoint: endpoint)
                client.entrySequence = ["entry-1", "entry-2"]
                client.stateSequence = Array(repeating: "https://app.test/confirmed", count: 50)
                client.readinessSequence = Array(repeating: false, count: 50)
                client.startedAtPoll = 1
                clientBox.client = client
                return client
            },
            readFile: { url in url == activePort ? Data("9223\n/devtools/browser/test\n".utf8) : nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in },
            endpointTimeout: 0,
            endpointPollInterval: 0,
            navigationTimeout: 0.05,
            navigationPollInterval: 0.01,
            actionSettleTimeout: 0.05
        )

        XCTAssertThrowsError(try bridge.perform(
            botID: BotID(),
            route: .chromeHost,
            kind: "bot_browser_act",
            action: "click",
            ref: "token-1.0",
            text: "",
            url: "",
            appSupport: appSupport
        )) { error in
            XCTAssertEqual(error as? ChromeDevToolsHostClientError, .timeout)
        }
    }

    func test_clickThatReloadsTheSameURLReturnsTheNewDocument() throws {
        // WHY: a reload keeps the history entry, so the entry never changes. The
        // document is replaced, and the bot needs that new document and its refs.
        // Waiting for an entry change here would fail a click that worked.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeActReload-\(UUID().uuidString)", isDirectory: true)
        let activePort = ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport)
        let clientBox = LockedClientBox()
        let bridge = ManagedChromeHostBrowserBridge(
            playwright: FakePlaywright(),
            resolveExecutable: { URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome") },
            launchProcess: { _, _ in FakeProcess() },
            makeClient: { endpoint in
                let client = FakeNativeClient(endpoint: endpoint)
                // Prior read (old document), then the new document on every poll.
                client.stateSequence = Array(repeating: "https://app.test/form", count: 3)
                client.titleSequence = ["Old", "Reloaded", "Reloaded"]
                client.documentSequence = ["doc-1", "doc-2", "doc-2"]
                client.startedAtPoll = 1
                clientBox.client = client
                return client
            },
            readFile: { url in url == activePort ? Data("9223\n/devtools/browser/test\n".utf8) : nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in },
            endpointTimeout: 0,
            endpointPollInterval: 0,
            navigationTimeout: 0.05,
            navigationPollInterval: 0.01,
            actionSettleTimeout: 0.05
        )

        let act = try bridge.perform(
            botID: BotID(),
            route: .chromeHost,
            kind: "bot_browser_act",
            action: "click",
            ref: "token-1.0",
            text: "",
            url: "",
            appSupport: appSupport
        )

        XCTAssertEqual(act["url"] as? String, "https://app.test/form")
        XCTAssertEqual(act["title"] as? String, "Reloaded")
    }

    func test_clickWhoseLoadStopsWithoutCommitReturnsThePageWithoutWaitingForTheDeadline() throws {
        // WHY: a click that starts a download or gets HTTP 204 loads nothing new. The
        // load stops with the same entry and document; the bot must get the current
        // page now, not an error after the navigation deadline.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeActNoCommit-\(UUID().uuidString)", isDirectory: true)
        let activePort = ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport)
        let clientBox = LockedClientBox()
        let bridge = ManagedChromeHostBrowserBridge(
            playwright: FakePlaywright(),
            resolveExecutable: { URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome") },
            launchProcess: { _, _ in FakeProcess() },
            makeClient: { endpoint in
                let client = FakeNativeClient(endpoint: endpoint)
                client.stateSequence = Array(repeating: "https://app.test/form", count: 10)
                client.documentSequence = Array(repeating: "doc-1", count: 10)
                client.startedAtPoll = 1
                client.stopScript = [true]
                clientBox.client = client
                return client
            },
            readFile: { url in url == activePort ? Data("9223\n/devtools/browser/test\n".utf8) : nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in },
            endpointTimeout: 0,
            endpointPollInterval: 0,
            navigationTimeout: 1,
            navigationPollInterval: 0.01,
            actionSettleTimeout: 0.05
        )

        let act = try bridge.perform(
            botID: BotID(),
            route: .chromeHost,
            kind: "bot_browser_act",
            action: "click",
            ref: "token-1.0",
            text: "",
            url: "",
            appSupport: appSupport
        )

        XCTAssertEqual(act["url"] as? String, "https://app.test/form")
        // The navigation deadline is 100 polls; a settle that waits for it reads the page far more often.
        XCTAssertLessThan(clientBox.client?.calls.filter { $0 == "state" }.count ?? Int.max, 10)
    }

    private func actBridge(
        appSupport: URL,
        clientBox: LockedClientBox,
        actionSettleTimeout: TimeInterval = 0.05,
        configure: @escaping (FakeNativeClient) -> Void
    ) -> ManagedChromeHostBrowserBridge {
        let activePort = ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport)
        return ManagedChromeHostBrowserBridge(
            playwright: FakePlaywright(),
            resolveExecutable: { URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome") },
            launchProcess: { _, _ in FakeProcess() },
            makeClient: { endpoint in
                let client = FakeNativeClient(endpoint: endpoint)
                configure(client)
                clientBox.client = client
                return client
            },
            readFile: { url in url == activePort ? Data("9223\n/devtools/browser/test\n".utf8) : nil },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in },
            endpointTimeout: 0,
            endpointPollInterval: 0,
            navigationTimeout: 1,
            navigationPollInterval: 0.01,
            actionSettleTimeout: actionSettleTimeout
        )
    }

    func test_clickThatStopsThenRestartsLoadingReturnsTheCommittedDocument() throws {
        // WHY: Chrome can stop a superseded load and start the click's own load in
        // the same window. Only the latest main-frame event may finish the wait; a
        // stop that a later start superseded must not return the previous page while
        // the new navigation is still running.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeActRestart-\(UUID().uuidString)", isDirectory: true)
        let clientBox = LockedClientBox()
        let bridge = actBridge(appSupport: appSupport, clientBox: clientBox) { client in
            client.startedAtPoll = 1
            // Stop at the first poll, then the restarted load reports no stop.
            client.stopScript = [true, false]
            client.entrySequence = ["entry-1", "entry-1", "entry-1", "entry-1", "entry-2"]
            client.stateSequence = Array(repeating: "https://app.test/form", count: 4) + ["https://app.test/confirmed"]
        }

        let act = try bridge.perform(
            botID: BotID(), route: .chromeHost, kind: "bot_browser_act", action: "click",
            ref: "token-1.0", text: "", url: "", appSupport: appSupport
        )

        XCTAssertEqual(act["url"] as? String, "https://app.test/confirmed")
    }

    func test_clickIgnoresAStopBufferedBeforeTheClick() throws {
        // WHY: a page still finishing its load when the bot clicks emits its stop
        // during the pre-click reads. That stop belongs to the previous page; counting
        // it returns the old page before the click's navigation commits.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeActStaleStop-\(UUID().uuidString)", isDirectory: true)
        let clientBox = LockedClientBox()
        let bridge = actBridge(appSupport: appSupport, clientBox: clientBox) { client in
            client.staleStopBeforeArm = true
            client.startedAtPoll = 2
            client.entrySequence = ["entry-1", "entry-1", "entry-1", "entry-1", "entry-2"]
            client.stateSequence = Array(repeating: "https://app.test/form", count: 4) + ["https://app.test/confirmed"]
        }

        let act = try bridge.perform(
            botID: BotID(), route: .chromeHost, kind: "bot_browser_act", action: "click",
            ref: "token-1.0", text: "", url: "", appSupport: appSupport
        )

        XCTAssertEqual(act["url"] as? String, "https://app.test/confirmed")
    }

    func test_clickWithNoNavigationIgnoresAStopBufferedBeforeTheClick() throws {
        // WHY: a stale stop must not end a click that navigates nothing early. The
        // non-navigating fallback keeps polling for its full action window.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeActStaleOnly-\(UUID().uuidString)", isDirectory: true)
        let clientBox = LockedClientBox()
        let bridge = actBridge(appSupport: appSupport, clientBox: clientBox) { client in
            client.staleStopBeforeArm = true
            client.stateSequence = Array(repeating: "https://app.test/form", count: 20)
        }

        let act = try bridge.perform(
            botID: BotID(), route: .chromeHost, kind: "bot_browser_act", action: "click",
            ref: "token-1.0", text: "", url: "", appSupport: appSupport
        )

        XCTAssertEqual(act["url"] as? String, "https://app.test/form")
        // Prior read plus one read per poll of the 0.05 s window at 0.01 s polls.
        XCTAssertGreaterThanOrEqual(clientBox.client?.entryReads ?? 0, 6,
                                    "A click with no navigation must poll the whole action window.")
    }

    func test_oneBotsChromeWorkStaysSerialized_becauseItsActionsMustNotReorder() throws {
        // WHY: per-bot lanes may not let one bot's snapshot race its own act.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeSerial-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let client = LaneClient(endpoint: endpoint(), blockedBot: nil)
        client.holdInterval = 0.05
        let bridge = laneBridge(process: FakeProcess(), client: client)
        let bot = BotID()

        let finished = DispatchSemaphore(value: 0)
        for _ in 0..<4 {
            DispatchQueue.global(qos: .utility).async {
                _ = try? bridge.perform(
                    botID: bot, route: .chromeHost, kind: "state", action: "", ref: "", text: "",
                    url: "", appSupport: appSupport
                )
                finished.signal()
            }
        }
        for _ in 0..<4 {
            XCTAssertEqual(finished.wait(timeout: .now() + 10), .success)
        }
        XCTAssertEqual(client.peakConcurrency, 1, "one bot's browser actions keep their order")
    }

    func test_chromeEndpointIsDetectedOnThePortFileWrite_becauseLaunchMustNotPoll() throws {
        // WHY: the launch wait slept 50 ms between reads for up to 5 s, adding
        // that latency to the first open; the file write itself wakes the wait.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeWatch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let profile = ManagedChromeHostBrowserBridge.profileDirectory(appSupport: appSupport)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let activePort = ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport)
        let intervalSleeps = CallCounter()
        let portWrittenAt = DateBox()
        let client = LaneClient(endpoint: endpoint(), blockedBot: nil)
        let bridge = ManagedChromeHostBrowserBridge(
            resolveExecutable: { URL(fileURLWithPath: "/fake/Google Chrome") },
            launchProcess: { _, _ in FakeProcess() },
            makeClient: { _ in client },
            readFile: { url in try? Data(contentsOf: url) },
            createDirectory: { url in
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            },
            removeFile: { _ in },
            sleep: { _ in intervalSleeps.increment() },
            endpointTimeout: 2,
            endpointPollInterval: 0.05
        )
        DispatchQueue.global(qos: .utility).async {
            // Chrome writes many profile files before the port file; these must
            // not be counted as consumed launch attempts.
            for index in 0..<50 {
                try? Data("profile-file".utf8).write(
                    to: profile.appendingPathComponent("burst-\(index)")
                )
            }
            Thread.sleep(forTimeInterval: 0.2)
            try? Data("9223\n/devtools/browser/test\n".utf8).write(to: activePort, options: .atomic)
            portWrittenAt.set(Date())
        }

        let payload = try bridge.perform(
            botID: BotID(), route: .chromeHost, kind: "state", action: "", ref: "", text: "",
            url: "", appSupport: appSupport
        )
        XCTAssertEqual(payload["url"] as? String, "https://state.test")
        XCTAssertEqual(
            intervalSleeps.count, 0,
            "the port-file write must wake the wait instead of a fixed 50 ms sleep"
        )
        let wakeLatency = try XCTUnwrap(portWrittenAt.value).timeIntervalSinceNow * -1
        XCTAssertLessThan(
            wakeLatency, 1.0,
            "the port-file write must wake the wait well before the 2 s endpoint deadline"
        )
    }

    func test_manyDirectoryEventsBeforeThePortFileStillFindTheEndpoint_becauseWakeupsAreNotAttempts() throws {
        // WHY: Chrome writes many profile files while launching. Counting those
        // wakeups as attempts exhausted the wait before DevToolsActivePort
        // existed, failing the first open.
        let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RCChromeBurst-\\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let profile = ManagedChromeHostBrowserBridge.profileDirectory(appSupport: appSupport)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let activePort = ManagedChromeHostBrowserBridge.activePortFile(appSupport: appSupport)
        let watcher = BurstWatcher()
        let client = LaneClient(endpoint: endpoint(), blockedBot: nil)
        let bridge = ManagedChromeHostBrowserBridge(
            resolveExecutable: { URL(fileURLWithPath: "/fake/Google Chrome") },
            launchProcess: { _, _ in FakeProcess() },
            makeClient: { _ in client },
            readFile: { url in
                guard url == activePort else { return nil }
                // The port file appears only after more unrelated wakeups than
                // the old attempt budget allowed.
                return watcher.wakeups >= 150 ? Data("9223\n/devtools/browser/test\n".utf8) : nil
            },
            createDirectory: { url in
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            },
            removeFile: { _ in },
            sleep: { _ in },
            makeWatcher: { _ in watcher },
            endpointTimeout: 5,
            endpointPollInterval: 0.05
        )

        let payload = try bridge.perform(
            botID: BotID(), route: .chromeHost, kind: "state", action: "", ref: "", text: "",
            url: "", appSupport: appSupport
        )
        XCTAssertEqual(payload["url"] as? String, "https://state.test")
        XCTAssertGreaterThanOrEqual(watcher.wakeups, 150)
    }

    private func laneBridge(
        process: FakeProcess,
        client: LaneClient
    ) -> ManagedChromeHostBrowserBridge {
        ManagedChromeHostBrowserBridge(
            resolveExecutable: { URL(fileURLWithPath: "/fake/Google Chrome") },
            launchProcess: { _, _ in process },
            makeClient: { _ in client },
            readFile: { _ in Data("9223\n/devtools/browser/test\n".utf8) },
            createDirectory: { _ in },
            removeFile: { _ in },
            sleep: { _ in },
            endpointTimeout: 0,
            endpointPollInterval: 0
        )
    }

    /// Records how many bot calls reach Chrome at once and can hold one bot
    /// inside Chrome so another bot's call can be timed against it.
    private final class LaneClient: NativeChromeHostBrowsing, @unchecked Sendable {
        let endpoint: ChromeDevToolsEndpoint
        let blockedBot: BotID?
        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        var holdInterval: TimeInterval = 0
        private let lock = NSLock()
        private var concurrent = 0
        private var peak = 0

        init(endpoint: ChromeDevToolsEndpoint, blockedBot: BotID?) {
            self.endpoint = endpoint
            self.blockedBot = blockedBot
        }

        var peakConcurrency: Int {
            lock.lock()
            defer { lock.unlock() }
            return peak
        }

        private(set) var entries = 0

        private func enter() {
            lock.lock()
            concurrent += 1
            entries += 1
            peak = max(peak, concurrent)
            lock.unlock()
        }

        private func leave() {
            lock.lock()
            concurrent -= 1
            lock.unlock()
        }

        private func hold(_ botID: BotID) {
            if botID == blockedBot {
                entered.signal()
                gate.wait()
            }
            if holdInterval > 0 {
                Thread.sleep(forTimeInterval: holdInterval)
            }
        }

        private func target(botID: BotID) -> ChromeDevToolsTarget {
            ChromeDevToolsTarget(botID: botID, targetID: "target-1", webSocketURL: endpoint.browserWebSocketURL)
        }

        func navigationEntryID(botID: BotID) throws -> String {
            "entry-1"
        }

        func beginNavigationWatch(botID: BotID) throws -> String {
            "main-frame"
        }

        func armNavigationWatch(botID: BotID) throws {}

        func navigationStarted(botID: BotID, mainFrameID: String) throws -> Bool {
            false
        }

        func navigationStopped(botID: BotID, mainFrameID: String) throws -> Bool {
            false
        }

        func open(botID: BotID, url: String, title: String?) throws -> Bool {
            enter()
            defer { leave() }
            hold(botID)
            return true
        }

        func state(botID: BotID) throws -> ChromeDevToolsPageState {
            enter()
            defer { leave() }
            hold(botID)
            return ChromeDevToolsPageState(url: "https://state.test", title: "State", isReady: true)
        }

        func snapshot(botID: BotID) throws -> ChromeDevToolsSnapshot {
            enter()
            defer { leave() }
            hold(botID)
            return ChromeDevToolsSnapshot(target: target(botID: botID), token: "token-1", elements: [])
        }

        func perform(
            botID: BotID,
            action: String,
            ref: String?,
            text: String,
            deltaX: Double,
            deltaY: Double
        ) throws -> ChromeDevToolsActionResult {
            enter()
            defer { leave() }
            hold(botID)
            return ChromeDevToolsActionResult(target: target(botID: botID), action: action, ref: ref)
        }
    }

    private final class LockedClientBox: @unchecked Sendable {
        var client: FakeNativeClient?
    }

    private final class BurstWatcher: DirectoryChangeWatching, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var wakeups: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }

        func wait(timeout: TimeInterval) -> Bool {
            lock.lock()
            count += 1
            lock.unlock()
            return true
        }

        func cancel() {}
    }

    private final class DateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Date?

        var value: Date? {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func set(_ date: Date) {
            lock.lock()
            stored = date
            lock.unlock()
        }
    }

    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var count = 0

        func increment() {
            lock.lock()
            count += 1
            lock.unlock()
        }
    }

    private final class LaunchRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var executable: URL?
        private(set) var arguments: [[String]] = []

        func record(executable: URL, arguments: [String]) {
            lock.lock()
            self.executable = executable
            self.arguments.append(arguments)
            lock.unlock()
        }
    }

}
