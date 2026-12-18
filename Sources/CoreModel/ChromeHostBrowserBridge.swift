import Foundation
import os

private let chromeHostBrowserLog = Logger(
    subsystem: "io.remotecode.app",
    category: "chrome-host-browser"
)

/// Process seam for the app-owned headless Chrome instance. Tests inject a
/// recorder; the product launcher never asks the user to start debugging.
public protocol ManagedChromeHostProcess: AnyObject, Sendable {
    var isRunning: Bool { get }
    func terminate()
}

/// The small client surface needed by the composite bridge. Keeping this
/// protocol here lets routing tests exercise translation without a socket.
public protocol NativeChromeHostBrowsing: AnyObject, Sendable {
    /// Returns true when Chrome started a new document load, false for a same-document navigation.
    func open(botID: BotID, url: String, title: String?) throws -> Bool
    func state(botID: BotID) throws -> ChromeDevToolsPageState
    func navigationEntryID(botID: BotID) throws -> String
    /// Enables load events for the Bot's target and returns its main frame id.
    func beginNavigationWatch(botID: BotID) throws -> String
    /// Starts a fresh main-frame load watch. Call after the last read before the click.
    func armNavigationWatch(botID: BotID) throws
    /// True when the main frame started a load since the watch was armed.
    func navigationStarted(botID: BotID, mainFrameID: String) throws -> Bool
    /// True when the latest main-frame load event since the watch was armed is a stop.
    func navigationStopped(botID: BotID, mainFrameID: String) throws -> Bool
    func snapshot(botID: BotID) throws -> ChromeDevToolsSnapshot
    func perform(
        botID: BotID,
        action: String,
        ref: String?,
        text: String,
        deltaX: Double,
        deltaY: Double
    ) throws -> ChromeDevToolsActionResult
}

extension ChromeDevToolsHostClient: NativeChromeHostBrowsing {}

public enum ManagedChromeHostBrowserBridgeError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case chromeExecutableMissing
    case endpointUnavailable
    case processExited

    public var description: String {
        switch self {
        case .chromeExecutableMissing:
            return "Google Chrome is not installed on this Mac. The native browser bridge cannot start."
        case .endpointUnavailable:
            return "The app-managed Google Chrome DevTools endpoint did not become available."
        case .processExited:
            return "The app-managed Google Chrome process exited before its DevTools endpoint became available."
        }
    }

    public var errorDescription: String? { description }
}

/// Composite bridge used by AppCommandRouter. Playwright routes retain their
/// existing child implementation; logical Desktop gets one app-owned,
/// headless Chrome process and one native CDP target per Bot.
public final class ManagedChromeHostBrowserBridge: BotBrowserBridging, @unchecked Sendable {
    public typealias LaunchProcess = @Sendable (URL, [String]) throws -> any ManagedChromeHostProcess
    public typealias MakeClient = @Sendable (ChromeDevToolsEndpoint) -> any NativeChromeHostBrowsing
    public typealias ReadFile = @Sendable (URL) -> Data?
    public typealias CreateDirectory = @Sendable (URL) throws -> Void
    public typealias RemoveFile = @Sendable (URL) throws -> Void
    public typealias Sleep = @Sendable (TimeInterval) -> Void
    public typealias MakeWatcher = @Sendable (URL) -> (any DirectoryChangeWatching)?

    private struct Session {
        let process: any ManagedChromeHostProcess
        let client: any NativeChromeHostBrowsing
    }

    private let playwright: any BotBrowserBridging
    private let resolveExecutable: @Sendable () -> URL?
    private let launchProcess: LaunchProcess
    private let makeClient: MakeClient
    private let readFile: ReadFile
    private let createDirectory: CreateDirectory
    private let removeFile: RemoveFile
    private let sleep: Sleep
    private let makeWatcher: MakeWatcher
    private let endpointTimeout: TimeInterval
    private let endpointPollInterval: TimeInterval
    private let navigationTimeout: TimeInterval
    private let navigationPollInterval: TimeInterval
    private let actionSettleTimeout: TimeInterval
    /// One lane per bot: a bot's own actions keep their order, while another
    /// bot never waits behind this bot's navigation or snapshot.
    private let lanes = BotBrowserSerialLanes(label: "io.remotecode.bot-browser-composite")
    /// One shared Chrome session per app-support root. Creation is guarded so
    /// concurrent first calls cannot launch two processes or two targets.
    private let sessionLock = NSLock()
    private var sessions: [String: Session] = [:]
    /// Short hold only: never taken across a launch or an endpoint wait, so
    /// shutdown can always take it to stop a Chrome that is still starting.
    private let stopLock = NSLock()
    private var isShutDown = false
    private var launching: [UUID: any ManagedChromeHostProcess] = [:]

    public init(
        playwright: any BotBrowserBridging = BotBrowserPlaywrightHost(),
        resolveExecutable: @escaping @Sendable () -> URL? = {
            ManagedChromeHostBrowserBridge.installedChromeExecutable()
        },
        launchProcess: @escaping LaunchProcess = { executable, arguments in
            try ManagedChromeHostBrowserBridge.defaultLaunchProcess(executable: executable, arguments: arguments)
        },
        makeClient: @escaping MakeClient = { endpoint in
            let discovery = ClosureChromeDevToolsEndpointDiscovery(
                discover: { endpoint },
                targetWebSocketURL: { targetID, endpoint in
                    try URLSessionChromeDevToolsEndpointDiscovery(
                        baseURL: endpoint.httpBaseURL
                    ).targetWebSocketURL(for: targetID, endpoint: endpoint)
                }
            )
            return ChromeDevToolsHostClient(
                endpointDiscovery: discovery,
                transport: URLSessionChromeDevToolsTransport()
            )
        },
        readFile: @escaping ReadFile = { url in
            try? Data(contentsOf: url, options: [.mappedIfSafe])
        },
        createDirectory: @escaping CreateDirectory = { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        },
        removeFile: @escaping RemoveFile = { url in
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            try FileManager.default.removeItem(at: url)
        },
        sleep: @escaping Sleep = { interval in
            Thread.sleep(forTimeInterval: interval)
        },
        makeWatcher: @escaping MakeWatcher = { directory in
            DirectoryChangeWatcher(directory: directory)
        },
        endpointTimeout: TimeInterval = 5,
        endpointPollInterval: TimeInterval = 0.05,
        navigationTimeout: TimeInterval = 5,
        navigationPollInterval: TimeInterval = 0.05,
        actionSettleTimeout: TimeInterval = 1
    ) {
        self.playwright = playwright
        self.resolveExecutable = resolveExecutable
        self.launchProcess = launchProcess
        self.makeClient = makeClient
        self.readFile = readFile
        self.createDirectory = createDirectory
        self.removeFile = removeFile
        self.sleep = sleep
        self.makeWatcher = makeWatcher
        self.endpointTimeout = max(0, endpointTimeout)
        self.endpointPollInterval = max(0, endpointPollInterval)
        self.navigationTimeout = max(0, navigationTimeout)
        self.navigationPollInterval = max(0, navigationPollInterval)
        self.actionSettleTimeout = max(0, actionSettleTimeout)
    }

    public static func defaultLaunchProcess(
        executable: URL,
        arguments: [String]
    ) throws -> any ManagedChromeHostProcess {
        try FoundationManagedChromeHostProcess.launch(executable: executable, arguments: arguments)
    }

    deinit {
        sessionLock.lock()
        let sessions = sessions.values
        self.sessions.removeAll()
        sessionLock.unlock()
        for session in sessions {
            session.process.terminate()
        }
    }

    /// Stops every app-owned Chrome process and waits for its process seam to
    /// report exit. Shutdown is terminal: no Chrome is launched afterwards.
    /// Chrome still starting is terminated first and not waited on, so quit
    /// never blocks behind an endpoint wait. This is intentionally scoped to
    /// this bridge's private sessions; it cannot affect the user's Chrome
    /// profile or focus.
    @discardableResult
    public func shutdown(timeout: TimeInterval = 5) -> Bool {
        stopLock.lock()
        isShutDown = true
        let starting = Array(launching.values)
        stopLock.unlock()
        starting.forEach { $0.terminate() }
        sessionLock.lock()
        let processes: [any ManagedChromeHostProcess] = sessions.values.map { $0.process }
        sessions.removeAll()
        sessionLock.unlock()
        processes.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        for process in processes {
            while process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        return processes.allSatisfy { !$0.isRunning }
    }

    /// One stable app-owned profile per app-support root, shared by all Bots.
    public static func profileDirectory(appSupport: URL) -> URL {
        appSupport
            .appendingPathComponent("BotBrowsers", isDirectory: true)
            .appendingPathComponent("chrome-host", isDirectory: true)
    }

    public static func activePortFile(appSupport: URL) -> URL {
        profileDirectory(appSupport: appSupport).appendingPathComponent("DevToolsActivePort")
    }

    /// The flags deliberately select a private, headless process and never
    /// attach to the user's active Chrome profile or tab.
    public static func launchArguments(profileDirectory: URL) -> [String] {
        [
            "--headless=new",
            "--remote-debugging-port=0",
            "--user-data-dir=\(profileDirectory.path)",
            "--no-first-run",
            "--no-default-browser-check",
            "about:blank",
        ]
    }

    /// Parses Chrome's two-line DevToolsActivePort file without network or UI
    /// work. The second line is normally `/devtools/browser/<uuid>`.
    public static func endpoint(fromActivePort raw: String) -> ChromeDevToolsEndpoint? {
        let lines = raw.split(whereSeparator: \.isNewline).map(String.init)
        guard let port = lines.first.flatMap(Int.init), (1...65_535).contains(port),
              let path = lines.dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else {
            return nil
        }
        let webSocketURL: URL?
        if path.hasPrefix("ws://") || path.hasPrefix("wss://") {
            webSocketURL = URL(string: path)
        } else {
            let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
            webSocketURL = URL(string: "ws://127.0.0.1:\(port)\(normalizedPath)")
        }
        guard let webSocketURL, webSocketURL.scheme == "ws" || webSocketURL.scheme == "wss" else {
            return nil
        }
        return ChromeDevToolsEndpoint(
            httpBaseURL: URL(string: "http://127.0.0.1:\(port)")!,
            browserWebSocketURL: webSocketURL
        )
    }

    /// Foundation-only executable lookup. No NSWorkspace activation or user
    /// prompt is involved, and an absent binary fails loudly at first use.
    public static func installedChromeExecutable(
        fileManager: FileManager = .default,
        homeDirectory: String = NSHomeDirectory()
    ) -> URL? {
        let candidates = [
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "/Applications/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing",
            "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
            "\(homeDirectory)/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "\(homeDirectory)/Applications/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing",
        ]
        return candidates
            .map { URL(fileURLWithPath: $0) }
            .first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    public func perform(
        botID: BotID,
        route: BotBrowserRoute,
        kind: String,
        action: String,
        ref: String,
        text: String,
        url: String,
        appSupport: URL,
        deadline: Date? = nil
    ) throws -> [String: Any] {
        try lanes.sync(key: botID.value.uuidString) {
            // The lane wait can outlast the caller; re-check once it is ours.
            try BotBrowserDeadline.ensureLive(deadline)
            switch route {
            case .chromeHost:
                return try performChrome(
                    botID: botID,
                    kind: kind,
                    action: action,
                    ref: ref,
                    text: text,
                    url: url,
                    appSupport: appSupport,
                    deadline: deadline
                )
            case .playwrightLocal, .playwrightGuest:
                return try playwright.perform(
                    botID: botID,
                    route: route,
                    kind: kind,
                    action: action,
                    ref: ref,
                    text: text,
                    url: url,
                    appSupport: appSupport,
                    deadline: deadline
                )
            case .refused(let message):
                throw BotBrowserPlaywrightBridgeError.invalid(message)
            }
        }
    }

    private func performChrome(
        botID: BotID,
        kind: String,
        action: String,
        ref: String,
        text: String,
        url: String,
        appSupport: URL,
        deadline: Date?
    ) throws -> [String: Any] {
        let client = try client(for: appSupport)
        // Launching Chrome can outlast the caller; nothing may reach the page after that.
        try BotBrowserDeadline.ensureLive(deadline)
        switch kind {
        case BotBrowserPlaywrightKind.open:
            // Read the current target before navigating so an unchanged old
            // page cannot masquerade as a successful redirect. A first-use
            // target may not answer yet, so this probe is deliberately best
            // effort and the settle loop remains bounded.
            let priorPage = try? client.state(botID: botID)
            // The probe above can block past the caller's wait; navigation must not follow it.
            try BotBrowserDeadline.ensureLive(deadline)
            let startsDocumentLoad = try client.open(botID: botID, url: url, title: nil)
            let page = try settleNavigation(
                client: client,
                botID: botID,
                expectedURL: url,
                priorURL: priorPage?.url,
                priorDocumentID: priorPage?.documentID,
                startsDocumentLoad: startsDocumentLoad
            )
            let snapshot = try client.snapshot(botID: botID)
            return Self.payload(page: page, content: Self.snapshotContent(snapshot, page: page))
        case BotBrowserPlaywrightKind.state:
            let page = try client.state(botID: botID)
            return Self.payload(page: page, content: "")
        case BotBrowserPlaywrightKind.snapshot:
            let snapshot = try client.snapshot(botID: botID)
            let page = try client.state(botID: botID)
            return Self.payload(page: page, content: Self.snapshotContent(snapshot, page: page))
        case BotBrowserPlaywrightKind.act:
            // Watch loads and read the entry before the click: a navigating click emits
            // a load start and commits a new entry, while the old document keeps answering.
            let mainFrameID = try client.beginNavigationWatch(botID: botID)
            let priorEntryID = try client.navigationEntryID(botID: botID)
            // Best effort, as in open: an unanswering target leaves the document check off.
            var priorDocumentID: String?
            do {
                priorDocumentID = try client.state(botID: botID).documentID
            } catch {
                chromeHostBrowserLog.error("bot_browser_act prior state read failed reason=\(String(describing: error), privacy: .public)")
            }
            if priorDocumentID == nil {
                chromeHostBrowserLog.notice("bot_browser_act prior document id missing; a reload settles only on its load stop")
            }
            // Arm after the last pre-click read: load events those reads buffered belong to earlier documents.
            try client.armNavigationWatch(botID: botID)
            _ = try client.perform(
                botID: botID,
                action: action,
                ref: ref.isEmpty ? nil : ref,
                text: text,
                deltaX: 0,
                deltaY: 600
            )
            let page = try settleAction(
                client: client,
                botID: botID,
                priorEntryID: priorEntryID,
                priorDocumentID: priorDocumentID,
                mainFrameID: mainFrameID
            )
            let snapshot = try client.snapshot(botID: botID)
            return Self.payload(page: page, content: Self.snapshotContent(snapshot, page: page))
        default:
            throw BotBrowserPlaywrightBridgeError.invalid("unknown bot browser action kind: \(kind)")
        }
    }

    private func client(for appSupport: URL) throws -> any NativeChromeHostBrowsing {
        let key = appSupport.standardizedFileURL.path
        // Fast path: established sessions serve every bot concurrently.
        if let session = liveSession(for: key) {
            return session.client
        }
        // Slow path: exactly one caller launches the shared Chrome session per
        // app-support root; the rest wait for that one session.
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if let session = sessions[key], session.process.isRunning {
            return session.client
        }
        if let stale = sessions.removeValue(forKey: key) {
            stale.process.terminate()
        }
        guard let executable = resolveExecutable() else {
            throw ManagedChromeHostBrowserBridgeError.chromeExecutableMissing
        }
        let profile = Self.profileDirectory(appSupport: appSupport)
        try createDirectory(profile)
        let activePort = Self.activePortFile(appSupport: appSupport)
        try removeFile(activePort)
        stopLock.lock()
        let stopped = isShutDown
        stopLock.unlock()
        guard !stopped else {
            throw ManagedChromeHostBrowserBridgeError.processExited
        }
        let process = try launchProcess(executable, Self.launchArguments(profileDirectory: profile))
        let launchID = UUID()
        stopLock.lock()
        if isShutDown {
            stopLock.unlock()
            process.terminate()
            throw ManagedChromeHostBrowserBridgeError.processExited
        }
        launching[launchID] = process
        stopLock.unlock()
        defer {
            stopLock.lock()
            launching.removeValue(forKey: launchID)
            stopLock.unlock()
        }
        do {
            guard process.isRunning else {
                throw ManagedChromeHostBrowserBridgeError.processExited
            }
            guard let endpoint = waitForEndpoint(activePort: activePort, process: process) else {
                throw ManagedChromeHostBrowserBridgeError.endpointUnavailable
            }
            let client = makeClient(endpoint)
            sessions[key] = Session(process: process, client: client)
            return client
        } catch {
            process.terminate()
            throw error
        }
    }

    private func liveSession(for key: String) -> Session? {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard let session = sessions[key], session.process.isRunning else { return nil }
        return session
    }

    private func waitForEndpoint(
        activePort: URL,
        process: any ManagedChromeHostProcess
    ) -> ChromeDevToolsEndpoint? {
        let interval = endpointPollInterval
        // Chrome writes many profile files before it publishes DevToolsActivePort,
        // and every directory event wakes the watcher. Re-read on each wake until
        // the deadline instead of counting wakeups as attempts, or unrelated
        // profile writes would exhaust the wait before the port file exists.
        let deadline = Date().addingTimeInterval(endpointTimeout)
        let watcher = interval > 0 ? makeWatcher(activePort.deletingLastPathComponent()) : nil
        defer { watcher?.cancel() }
        while true {
            guard process.isRunning else { return nil }
            if let data = readFile(activePort),
               let raw = String(data: data, encoding: .utf8),
               let endpoint = Self.endpoint(fromActivePort: raw) {
                return endpoint
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return nil }
            let pause = interval > 0 ? min(interval, remaining) : remaining
            if let watcher {
                _ = watcher.wait(timeout: pause)
            } else {
                sleep(pause)
            }
        }
    }

    /// Returns the page once the click's navigation has finished. A click that shows
    /// no navigation start or entry change inside the action window navigated
    /// nothing, and the current page is returned. Once a navigation starts, the page
    /// is returned when it is ready and the history entry or document changed. It is
    /// also returned when the latest main-frame event stays a stop, with neither
    /// changed, for two consecutive polls (no commit, such as a download or HTTP 204).
    /// A stop followed by a new start is not a finish. Only a load still running at
    /// the navigation deadline throws.
    /// Known limits: a navigation that starts after the action window is not attributed
    /// to the click, and a start that arrives after the window's last poll is not seen.
    private func settleAction(
        client: any NativeChromeHostBrowsing,
        botID: BotID,
        priorEntryID: String,
        priorDocumentID: String?,
        mainFrameID: String
    ) throws -> ChromeDevToolsPageState {
        let interval = navigationPollInterval
        // A navigation that starts after this window (timer-driven) is not attributed to the click.
        let windowAttempts = max(0, Int(ceil(actionSettleTimeout / max(interval, 0.001))))
        var attempt = 0
        var started = false
        var stopped = false
        var entryID = priorEntryID
        var page: ChromeDevToolsPageState
        while true {
            // Load events before entry and page: a stop seen here means the reads below follow it.
            started = try client.navigationStarted(botID: botID, mainFrameID: mainFrameID)
            stopped = try client.navigationStopped(botID: botID, mainFrameID: mainFrameID)
            entryID = try client.navigationEntryID(botID: botID)
            page = try client.state(botID: botID)
            if started || entryID != priorEntryID { break }
            guard attempt < windowAttempts else { return page }
            attempt += 1
            if interval > 0 { sleep(interval) }
        }
        let attempts = max(0, Int(ceil(navigationTimeout / max(interval, 0.001))))
        attempt = 0
        var quietPolls = 0
        while true {
            let documentChanged = priorDocumentID != nil && page.documentID != nil
                && page.documentID != priorDocumentID
            let entryChanged = entryID != priorEntryID
            if page.isReady, entryChanged || documentChanged { return page }
            let quiet = stopped && page.isReady && !entryChanged && !documentChanged
            quietPolls = quiet ? quietPolls + 1 : 0
            if quietPolls >= 2 { return page }
            guard attempt < attempts else { throw ChromeDevToolsHostClientError.timeout }
            attempt += 1
            if interval > 0 { sleep(interval) }
            stopped = try client.navigationStopped(botID: botID, mainFrameID: mainFrameID)
            entryID = try client.navigationEntryID(botID: botID)
            page = try client.state(botID: botID)
        }
    }

    private func settleNavigation(
        client: any NativeChromeHostBrowsing,
        botID: BotID,
        expectedURL: String?,
        priorURL: String?,
        priorDocumentID: String? = nil,
        startsDocumentLoad: Bool = true
    ) throws -> ChromeDevToolsPageState {
        let interval = navigationPollInterval
        let attempts = max(0, Int(ceil(navigationTimeout / max(interval, 0.001))))
        var page = try client.state(botID: botID)
        let expected = expectedURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prior = priorURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        func settled(_ candidate: ChromeDevToolsPageState) -> Bool {
            guard candidate.isReady, !candidate.url.isEmpty else { return false }
            guard let expected, !expected.isEmpty else { return true }
            // A same-document navigation is already committed when Page.navigate replies.
            if !startsDocumentLoad { return true }
            // A committed new document is the navigation. URL equality is not used
            // here: a redirect can land on the URL that was already open, and the
            // old document still answers with that same URL until it is replaced.
            if let priorDocumentID, let documentID = candidate.documentID {
                let baseline = (prior?.isEmpty == false ? prior! : "about:blank")
                return documentID != priorDocumentID || candidate.url != baseline
            }
            if candidate.url == expected { return true }
            let baseline = (prior?.isEmpty == false ? prior! : "about:blank")
            return candidate.url != baseline
        }
        if settled(page) { return page }
        for _ in 0..<attempts {
            if interval > 0 { sleep(interval) }
            page = try client.state(botID: botID)
            if settled(page) { return page }
        }
        throw ChromeDevToolsHostClientError.timeout
    }

    private static func payload(page: ChromeDevToolsPageState, content: String) -> [String: Any] {
        ["url": page.url, "title": page.title, "content": content]
    }

    private static func snapshotContent(
        _ snapshot: ChromeDevToolsSnapshot,
        page: ChromeDevToolsPageState
    ) -> String {
        var lines = [
            "### Page",
            "- Page URL: \(page.url)",
            "- Page Title: \(page.title)",
            "### Snapshot",
        ]
        for element in snapshot.elements {
            var line = "- \(element.role) \"\(element.name)\" [ref=\(element.ref)]"
            if !element.value.isEmpty {
                line += " value=\"\(element.value)\""
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}

/// Blocks one waiter until entries inside a directory change, with a bounded
/// timeout so a missed event can never strand the caller.
///
/// Writers in this app replace their result files atomically, which gives the
/// file a new inode; watching the parent directory keeps working across those
/// replaces where a watch on the file itself would go dead. Callers keep a
/// bounded fallback wait so replacing the watcher with a poll is never required
/// for correctness, only for latency.
public protocol DirectoryChangeWatching: AnyObject {
    /// True when the directory changed, false when the timeout elapsed first.
    func wait(timeout: TimeInterval) -> Bool
    func cancel()
}

public final class DirectoryChangeWatcher: DirectoryChangeWatching, @unchecked Sendable {
    private var source: DispatchSourceFileSystemObject?
    private let semaphore = DispatchSemaphore(value: 0)

    /// Nil when the directory cannot be opened for watching; callers then use
    /// their bounded poll.
    public init?(directory: URL) {
        let descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .rename, .delete],
            queue: DispatchQueue(label: "io.remotecode.directory-change-watch", qos: .utility)
        )
        source.setEventHandler { [semaphore] in semaphore.signal() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        self.source = source
    }

    public func wait(timeout: TimeInterval) -> Bool {
        semaphore.wait(timeout: .now() + max(0, timeout)) == .success
    }

    public func cancel() {
        source?.cancel()
        source = nil
    }

    deinit {
        cancel()
    }
}

private final class FoundationManagedChromeHostProcess: ManagedChromeHostProcess, @unchecked Sendable {
    private let process: Process

    private init(process: Process) {
        self.process = process
    }

    var isRunning: Bool { process.isRunning }

    func terminate() {
        guard process.isRunning else { return }
        process.terminate()
    }

    static func launch(executable: URL, arguments: [String]) throws -> FoundationManagedChromeHostProcess {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return FoundationManagedChromeHostProcess(process: process)
    }
}
