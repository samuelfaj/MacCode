import XCTest
@testable import AppShell
@testable import CoreModel
@testable import SocketServer
@testable import Surfaces
import Persistence

@MainActor
final class ConnectionSnapshotRouterPhase3Tests: XCTestCase {
    private var temporaryDirectories: [String] = []

    override func tearDown() {
        let surfaces = SurfaceRegistry.shared.all()
        surfaces.forEach { $0.close() }
        surfaces.forEach { SurfaceRegistry.shared.unregister($0.descriptor.id) }
        for directory in temporaryDirectories {
            try? FileManager.default.removeItem(atPath: directory)
        }
        temporaryDirectories.removeAll()
        super.tearDown()
    }

    func testSameURLReloadPublishesSameRevisionToStreamAndReconnectSnapshot() async throws {
        let (context, router) = try make()
        defer { withExtendedLifetime(context) {} }
        let url = context.appSupportDirectory.appendingPathComponent("preview.html")
        try Data("<title>Preview</title><p>Local fixture</p>".utf8).write(to: url)
        let workspace = try router.createWorkspace(name: "Browser", cwd: context.appSupportDirectory.path)
        let pane = try XCTUnwrap(workspace.focusedPaneID.flatMap { workspace.layout.find(paneID: $0) })
        let source = try XCTUnwrap(pane.selectedSurfaceID)
        router.openURLInAdjacentSplit(workspace: workspace.id, sourceSurface: source, url: url)
        let surface = try XCTUnwrap(SurfaceRegistry.shared.all().compactMap { $0 as? BrowserSurface }.first)
        let first = expectation(description: "Initial local page finished")
        surface.onBusyStateChanged = { if !$0 { first.fulfill() } }
        await fulfillment(of: [first], timeout: 10)
        let previous = surface.documentRevision
        let since = EventBus.shared.currentSeq
        let reload = expectation(description: "Local page reloaded")
        surface.onBusyStateChanged = { if !$0 { reload.fulfill() } }
        try router.browserReload(surface: surface.descriptor.id)
        await fulfillment(of: [reload], timeout: 10)
        let id = surface.descriptor.id.value.uuidString
        let events = EventBus.shared.recentEvents(since: since, maxBytes: nil).events
        let commit = try XCTUnwrap(events.last { $0.kind == "surface.browser" && $0.payload.objectValue?["surface_id"]?.stringValue == id })
        XCTAssertEqual(commit.payload.objectValue?["url"]?.stringValue, url.absoluteString)
        XCTAssertEqual(commit.payload.objectValue?["document_revision"]?.intValue, previous + 1)
        XCTAssertFalse(events.contains { $0.kind == "browser.screenshot.created" })
        let baseline = try await router.readConnectionSnapshotState()
        let row = try XCTUnwrap(baseline.browserStates.first { $0.surfaceId == id && $0.workspaceId == workspace.id.value.uuidString })
        XCTAssertEqual(row.state.objectValue?["browser_document_revision"]?.stringValue, String(previous + 1))
        XCTAssertEqual(row.state.objectValue?["url"]?.stringValue, url.absoluteString)
    }

    // WHY: iOS mirrors a hidden browser tab from both the pushed surface.browser
    // event and its pull paths (mirror_url.get, reconnect snapshot). A pull that
    // still reports the resident page would flip the mirror back to the old URL
    // after the push announced the target.
    func testHiddenBrowserPullPathsReportPendingNavigationTarget() async throws {
        let (context, router) = try make()
        defer { withExtendedLifetime(context) {} }
        let directory = context.appSupportDirectory
        let resident = directory.appendingPathComponent("resident.html")
        let target = directory.appendingPathComponent("target.html")
        try Data("<title>Resident</title><p>resident</p>".utf8).write(to: resident)
        try Data("<title>Target</title><p>target</p>".utf8).write(to: target)
        let workspace = try router.createWorkspace(name: "Hidden browser", cwd: directory.path)
        let pane = try XCTUnwrap(workspace.focusedPaneID.flatMap { workspace.layout.find(paneID: $0) })
        let source = try XCTUnwrap(pane.selectedSurfaceID)
        router.openURLInAdjacentSplit(workspace: workspace.id, sourceSurface: source, url: resident)
        let surface = try XCTUnwrap(SurfaceRegistry.shared.all().compactMap { $0 as? BrowserSurface }.first)
        let id = surface.descriptor.id
        let loaded = expectation(description: "Resident page finished")
        surface.onBusyStateChanged = { if !$0 { loaded.fulfill() } }
        await fulfillment(of: [loaded], timeout: 10)

        surface.didBecomeHidden()
        _ = try router.browserNavigate(surface: id, url: target.absoluteString)

        XCTAssertEqual(try router.browserMirrorURL(surface: id)["url"]?.stringValue, target.absoluteString,
                       "mirror_url.get must report the hidden tab's accepted target, matching the surface.browser push")
        let snapshot = try await router.readConnectionSnapshotState()
        let row = try XCTUnwrap(snapshot.browserStates.first { $0.surfaceId == id.value.uuidString })
        XCTAssertEqual(row.state.objectValue?["url"]?.stringValue, target.absoluteString,
                       "reconnect snapshot must report the hidden tab's accepted target")
        XCTAssertEqual(try router.browserURL(surface: id), target.absoluteString,
                       "browser.url.get must report the hidden tab's accepted target, matching the push and mirror")
    }

    func test_realRouterSnapshot_groupsAllDomainsAndIsDeterministic() async throws {
        let (context, router) = try make()
        let workspaceOne = try router.createWorkspace(name: "One", cwd: NSTemporaryDirectory())
        let browser = try router.createSurface(
            workspace: workspaceOne.id,
            type: .browser,
            paneID: nil,
            title: "Browser"
        )
        let persistedFiles = SurfaceDescriptor(type: .files, title: "Persisted Files")
        try context.apply(.addSurface(
            workspaceOne.id,
            paneID: nil,
            descriptor: persistedFiles
        ))
        let fallbackFiles = SurfaceDescriptor(type: .files, title: "Fallback Files")
        try context.apply(.addSurface(
            workspaceOne.id,
            paneID: nil,
            descriptor: fallbackFiles
        ))
        let thread = try router.createAgentThread(
            workspace: workspaceOne.id,
            title: "Snapshot Thread",
            provider: .codex,
            model: "gpt-5",
            permissionMode: .supervised,
            reasoningEffort: .medium
        )
        let workspaceTwo = try router.createWorkspace(name: "Two", cwd: NSTemporaryDirectory())

        let persistedUpdate = try router.filesStateUpdate(
            surface: persistedFiles.id,
            patch: ["selected_path": .string("notes.md")],
            baseRevision: nil,
            deviceID: "phase3-test-device"
        )

        let first = try await router.readConnectionSnapshotState()
        let second = try await router.readConnectionSnapshotState()
        XCTAssertEqual(first, second, "unchanged host state must serialize deterministically")
        XCTAssertNoThrow(try ConnectionTransportFrame.snapshot(ConnectionSnapshotFrame(
            protocolVersion: 3,
            type: "snapshot",
            connectionId: "real-router-connection",
            hostId: "real-router-host",
            bootEpoch: 1,
            sequence: 1,
            snapshotId: "real-router-snapshot",
            generatedAtEpochMs: 1,
            stateVersion: 3,
            state: first.jsonValue(domainRevisions: ConnectionDomainRevisions(
                shell: 1,
                surfaces: 1,
                agentThreads: 1,
                browser: 1,
                files: 1
            ))
        )).encoded(), "real AppCommandRouter output must satisfy the strict wire contract")
        XCTAssertEqual(first.selectedWorkspaceId, workspaceTwo.id.value.uuidString)
        XCTAssertEqual(workspaceIDs(first.workspaces), [
            workspaceOne.id.value.uuidString,
            workspaceTwo.id.value.uuidString,
        ])

        let workspaceOneSurfaces = try XCTUnwrap(
            first.surfaces.first { $0.workspaceId == workspaceOne.id.value.uuidString }
        )
        let surfaceObjects = workspaceOneSurfaces.items.compactMap(\.objectValue)
        XCTAssertTrue(surfaceObjects.contains {
            $0["id"]?.stringValue == browser.id.value.uuidString
                && $0["type"]?.stringValue == "browser"
        })
        XCTAssertTrue(surfaceObjects.contains {
            $0["id"]?.stringValue == persistedFiles.id.value.uuidString
                && $0["type"]?.stringValue == "files"
        })
        XCTAssertTrue(surfaceObjects.contains {
            $0["id"]?.stringValue == fallbackFiles.id.value.uuidString
                && $0["type"]?.stringValue == "files"
        })

        let workspaceOneThreads = try XCTUnwrap(
            first.agentThreads.first { $0.workspaceId == workspaceOne.id.value.uuidString }
        )
        XCTAssertTrue(workspaceOneThreads.items.contains {
            $0.objectValue?["id"]?.stringValue == thread.id.value.uuidString
        })

        let browserState = try XCTUnwrap(
            first.browserStates.first { $0.surfaceId == browser.id.value.uuidString }
        )
        XCTAssertEqual(browserState.workspaceId, workspaceOne.id.value.uuidString)
        XCTAssertEqual(
            browserState.state.objectValue?["url"]?.stringValue,
            try router.browserURL(surface: browser.id),
            "snapshot must read the live BrowserSurface URL"
        )

        let persistedState = try XCTUnwrap(
            first.filesStates.first { $0.surfaceId == persistedFiles.id.value.uuidString }
        )
        XCTAssertEqual(persistedState.state.objectValue?["selected_path"]?.stringValue, "notes.md")
        XCTAssertEqual(persistedState.state, persistedUpdate)
        XCTAssertEqual(
            persistedState.state.objectValue?["updated_by_device"]?.stringValue,
            "phase3-test-device"
        )

        let fallbackState = try XCTUnwrap(
            first.filesStates.first { $0.surfaceId == fallbackFiles.id.value.uuidString }
        )
        XCTAssertEqual(fallbackState.workspaceId, workspaceOne.id.value.uuidString)
        XCTAssertEqual(
            fallbackState.state.objectValue?["surface_id"]?.stringValue,
            fallbackFiles.id.value.uuidString
        )
        XCTAssertEqual(fallbackState.state.objectValue?["revision"]?.intValue, 0)
        XCTAssertEqual(fallbackState.state.objectValue?["selected_path"], .null)
        XCTAssertEqual(first.browserStates.count, 1)
        XCTAssertEqual(first.filesStates.count, 2)
        _ = context
    }

    func test_httpWorkspaceListAwaitsOffMainAuthoritativeReadAndProjectsBusy() async throws {
        let (context, router) = try make()
        let workspace = try router.createWorkspace(name: "HTTP list", cwd: "/tmp/http-list")
        var thread = AgentThread(
            workspaceId: workspace.id,
            title: "Running HTTP thread",
            provider: .codex,
            model: "gpt-5"
        )
        thread.status = .running
        try context.threadRepo.upsert(thread)

        AgentThreadListGateway.resetExecutionProbesForTesting()
        WorkspaceListGateway.resetExecutionProbesForTesting()
        defer {
            AgentThreadListGateway.resetExecutionProbesForTesting()
            WorkspaceListGateway.resetExecutionProbesForTesting()
        }

        let response = await JSONRPCDispatcher(router: router).dispatchHTTP(
            JSONRPCRequest(jsonrpc: "2.0", id: .string("workspace-list"), method: "workspace.list", params: [:]),
            mutationContext: nil
        )
        XCTAssertNil(response.error, "workspace.list must not fail: \(response.error?.message ?? "unknown error")")

        guard case .array(let values)? = response.result,
              let listed = values.compactMap(\.objectValue).first(where: {
                  $0["id"]?.objectValue?["value"]?.stringValue == workspace.id.value.uuidString
              }) else {
            return XCTFail("workspace.list must return the authoritative workspace array")
        }
        XCTAssertEqual(listed["id"]?.objectValue?["value"]?.stringValue, workspace.id.value.uuidString)
        XCTAssertEqual(listed["metadata"]?.objectValue?["busy"], .string("true"),
                       "HTTP workspace.list must preserve the running-thread busy projection")
        XCTAssertEqual(AgentThreadListGateway.queryOnMainActorCountForTesting, 0,
                       "workspace.list SQLite must execute through the off-MainActor thread gateway")
        XCTAssertEqual(AgentThreadListGateway.queryOffMainActorCountForTesting, 1)
        XCTAssertEqual(WorkspaceListGateway.projectionOnMainActorCountForTesting, 0,
                       "workspace.list busy projection must not resume into MainActor work")
        XCTAssertEqual(WorkspaceListGateway.projectionOffMainActorCountForTesting, 1)
    }

    func test_realRouterSnapshot_returnsEmptyStateAfterContextDeallocation() async throws {
        var context: AppContext? = try makeContext()
        let router = AppCommandRouter(context: try XCTUnwrap(context))
        context?.router = router
        context = nil

        let state = try await router.readConnectionSnapshotState()
        XCTAssertEqual(
            state,
            ConnectionSnapshotReadState(
                selectedWorkspaceId: nil,
                workspaces: [],
                surfaces: [],
                agentThreads: [],
                browserStates: [],
                filesStates: []
            )
        )
    }

    func testMacDispatchSnapshotReadsOnlyCapturedWorkspaceThreadsAndRuntimes() async throws {
        let (context, router) = try make()
        let workspace = try router.createWorkspace(name: "Included", cwd: NSTemporaryDirectory())
        let included = AgentThread(workspaceId: workspace.id, title: "Included", provider: .distill, model: "m")
        let orphan = AgentThread(workspaceId: nil, title: "Outside layout", provider: .distill, model: "m")
        for thread in [included, orphan] {
            try context.threadRepo.upsert(thread)
            _ = try context.threadRepo.setGuestRuntime(id: thread.id, "test-runtime")
        }
        let rows = try await context.agentThreadListGateway.list(snapshotWorkspaces: [workspace.id])
        let runtimes = try await context.agentThreadListGateway.guestRuntimesByThread(snapshotWorkspaces: [workspace.id])
        XCTAssertTrue(rows.contains { $0.id == included.id })
        XCTAssertTrue(rows.allSatisfy { $0.workspaceId == workspace.id })
        XCTAssertEqual(runtimes, [included.id: "test-runtime"])
        let full = try await context.agentThreadListGateway.list()
        XCTAssertTrue(full.contains { $0.id == orphan.id })
    }

    func test_realRouterSnapshot_propagatesRepositoryReadFailure() async throws {
        let (context, router) = try make()
        _ = try router.createWorkspace(name: "Broken", cwd: NSTemporaryDirectory())
        try context.db.execute("DROP TABLE agent_threads;")

        do {
            _ = try await router.readConnectionSnapshotState()
            XCTFail("expected repository read failure to propagate")
        } catch {
            // Gateway surface SQLite errors; do not swallow into empty snapshot.
        }
    }

    func test_realRouterSnapshot_threadListRunsOffMainActorAndKeepsMainResponsive() async throws {
        // WHY: Dispatcher/AppCommandRouter are @MainActor; the connection-snapshot
        // AgentThread SQLite list/decode must hop to AgentThreadListGateway so a
        // slow list cannot monopolize the main run loop / HTTP acceptance.
        let (context, router) = try make()
        _ = try router.createWorkspace(name: "Gateway", cwd: NSTemporaryDirectory())
        _ = try router.createAgentThread(
            workspace: try XCTUnwrap(context.state.window.selectedWorkspaceID),
            title: "Off-main thread",
            provider: .codex,
            model: "gpt-5",
            permissionMode: .supervised,
            reasoningEffort: .medium
        )

        AgentThreadListGateway.resetExecutionProbesForTesting()
        AgentThreadListGateway.queryDelayNanosecondsForTesting = 40_000_000
        defer { AgentThreadListGateway.resetExecutionProbesForTesting() }

        var heartbeats = 0
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                heartbeats += 1
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }

        let state = try await router.readConnectionSnapshotState()
        heartbeat.cancel()
        _ = await heartbeat.result

        XCTAssertFalse(state.agentThreads.isEmpty)
        XCTAssertEqual(AgentThreadListGateway.queryCallCountForTesting, 1)
        XCTAssertEqual(AgentThreadListGateway.queryOnMainActorCountForTesting, 0)
        XCTAssertEqual(AgentThreadListGateway.queryOffMainActorCountForTesting, 1)
        XCTAssertGreaterThan(
            heartbeats,
            3,
            "MainActor run loop must keep pumping while snapshot thread list is delayed"
        )
    }

    /// WHY: the iPhone showed "Can't reach" while Mac UI reads (Activity, Pet) held
    /// the shared read connection for seconds. The snapshot must not wait on them.
    func test_realRouterSnapshot_completesWhileUIReadConnectionIsBusy() async throws {
        let (context, router) = try make()
        _ = try router.createWorkspace(name: "Busy", cwd: NSTemporaryDirectory())
        _ = try router.createAgentThread(
            workspace: try XCTUnwrap(context.state.window.selectedWorkspaceID),
            title: "Snapshot thread",
            provider: .codex,
            model: "gpt-5",
            permissionMode: .supervised,
            reasoningEffort: .medium
        )
        let release = DispatchSemaphore(value: 0)
        let held = DispatchSemaphore(value: 0)
        let readDB = context.readDB
        DispatchQueue.global().async {
            readDB.performSync { _ in
                held.signal()
                _ = release.wait(timeout: .now() + 10)
            }
        }
        await Task.detached { held.wait() }.value
        defer { release.signal() }

        let started = Date()
        let state = try await router.readConnectionSnapshotState()

        XCTAssertEqual(state.agentThreads.flatMap(\.items).count, 1)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "snapshot waited on the UI read connection")
    }

    func test_agentRefreshReadRPCsStayOffMainAndPreservePayloads() async throws {
        let (context, router) = try make()
        let workspace = try router.createWorkspace(name: "Agent reads", cwd: NSTemporaryDirectory())
        let thread = try router.createAgentThread(
            workspace: workspace.id,
            title: "Persisted thread",
            provider: .codex,
            model: "gpt-5",
            permissionMode: .supervised,
            reasoningEffort: .medium
        )
        try context.messageRepo.append(AgentMessage(
            threadId: thread.id,
            role: .assistant,
            content: "persisted response"
        ))
        _ = try context.queuedMessageRepo.enqueue(
            threadId: thread.id,
            text: "queued prompt",
            attachments: [],
            interactionMode: .default
        )
        try context.providerPendingCallbackRepo.record(
            threadId: thread.id,
            request: AssistantPendingRequest(
                id: "approval-1",
                turnId: "turn-1",
                kind: .commandExecution,
                title: "Run command",
                detail: "swift test",
                createdAtMs: 1_000
            )
        )

        AgentAppReadGateway.resetExecutionProbesForTesting()
        AgentAppReadGateway.readDelayNanosecondsForTesting = 20_000_000
        defer { AgentAppReadGateway.resetExecutionProbesForTesting() }

        var heartbeats = 0
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                heartbeats += 1
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }

        let dispatcher = JSONRPCDispatcher(router: router)
        let threadResponse = await dispatcher.dispatch(JSONRPCRequest(
            jsonrpc: "2.0",
            id: .number(1),
            method: "agent.thread.list",
            params: ["workspace_id": .string(workspace.id.value.uuidString)]
        ))
        let messageResponse = await dispatcher.dispatch(JSONRPCRequest(
            jsonrpc: "2.0",
            id: .number(2),
            method: "agent.message.list",
            params: ["thread_id": .string(thread.id.value.uuidString)]
        ))
        let queueResponse = await dispatcher.dispatch(JSONRPCRequest(
            jsonrpc: "2.0",
            id: .number(3),
            method: "agent.message.queue.list",
            params: ["thread_id": .string(thread.id.value.uuidString)]
        ))
        let pendingResponse = await dispatcher.dispatch(JSONRPCRequest(
            jsonrpc: "2.0",
            id: .number(4),
            method: "agent.pending_callbacks.list",
            params: ["thread_id": .string(thread.id.value.uuidString)]
        ))

        heartbeat.cancel()
        _ = await heartbeat.result

        guard case .array(let threads)? = threadResponse.result,
              case .object(let threadPayload)? = threads.first,
              case .array(let messages)? = messageResponse.result,
              case .object(let messagePayload)? = messages.first,
              case .array(let queued)? = queueResponse.result,
              case .object(let queuedPayload)? = queued.first,
              case .object(let pending)? = pendingResponse.result,
              case .array(let requests)? = pending["requests"],
              case .object(let requestPayload)? = requests.first else {
            return XCTFail("Agent App refresh RPCs must retain their existing response shapes")
        }
        XCTAssertNil(threadResponse.error)
        XCTAssertNil(messageResponse.error)
        XCTAssertNil(queueResponse.error)
        XCTAssertNil(pendingResponse.error)
        XCTAssertEqual(threadPayload["title"], .string("Persisted thread"))
        XCTAssertEqual(messagePayload["content"], .string("persisted response"))
        XCTAssertEqual(queuedPayload["text"], .string("queued prompt"))
        XCTAssertEqual(requestPayload["id"], .string("approval-1"))
        XCTAssertEqual(AgentAppReadGateway.readCallCountForTesting, 6,
                       "thread.list performs one thread read, one locked-thread batch read and one guest-runtime read")
        XCTAssertEqual(AgentAppReadGateway.readOnMainActorCountForTesting, 0)
        XCTAssertEqual(AgentAppReadGateway.readOffMainActorCountForTesting, 6)
        XCTAssertGreaterThan(heartbeats, 20,
                             "MainActor must keep pumping while all four RPC reads are delayed")
    }

    func test_realRouterSnapshot_threadListCancellationDoesNotLeaveContinuationHanging() async throws {
        // WHY: a timed-out HTTP snapshot must release its caller immediately;
        // the queued SQLite read may finish later, but it must not resume a
        // cancelled continuation or strand the dispatcher single-flight.
        let (context, router) = try make()
        _ = try router.createWorkspace(name: "Cancelled gateway", cwd: NSTemporaryDirectory())
        AgentThreadListGateway.resetExecutionProbesForTesting()
        AgentThreadListGateway.queryDelayNanosecondsForTesting = 500_000_000
        defer { AgentThreadListGateway.resetExecutionProbesForTesting() }

        let task = Task {
            try await context.agentThreadListGateway.list()
        }
        try await Task.sleep(nanoseconds: 10_000_000)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("cancelled gateway read must not return a successful list")
        } catch is CancellationError {
            // Expected: cancellation resumes the continuation immediately.
        }
    }

    private func make() throws -> (AppContext, AppCommandRouter) {
        let context = try makeContext()
        let router = AppCommandRouter(context: context)
        context.router = router
        return (context, router)
    }

    private func makeContext() throws -> AppContext {
        let directory = NSTemporaryDirectory()
            + "RC2ConnectionSnapshotPhase3-"
            + UUID().uuidString
        temporaryDirectories.append(directory)
        return try AppContext(channel: .debug, appSupportOverride: directory)
    }

    private func workspaceIDs(_ workspaces: [JSONValue]) -> [String] {
        workspaces.compactMap { $0.objectValue?["id"]?.stringValue }
    }
}
