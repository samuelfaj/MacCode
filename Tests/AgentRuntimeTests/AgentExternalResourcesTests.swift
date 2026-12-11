import XCTest
@testable import AgentRuntime

final class AgentExternalResourcesTests: XCTestCase {
    private var scope: String!

    override func setUpWithError() throws {
        scope = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-\(UUID().uuidString)", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: scope, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: scope)
    }

    private func append(_ file: String, _ line: String) throws {
        let path = (scope as NSString).appendingPathComponent(file)
        let data = Data((line + "\n").utf8)
        if FileManager.default.fileExists(atPath: path) {
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            handle.seekToEndOfFile()
            handle.write(data)
            try handle.close()
        } else {
            try data.write(to: URL(fileURLWithPath: path))
        }
    }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [[String]] = []
        func add(_ args: [String]) { lock.withLock { storage.append(args) } }
        var values: [[String]] { lock.withLock { storage } }
    }

    func test_reapComposeProjectsStopsOnlyRecordedThreadsAndSkipsActive() throws {
        try append("agent-compose-projects.jsonl", #"{"thread":"aaa","scope":"\#(scope!)","project":"demo","cwd":"/tmp"}"#)
        try append("agent-compose-projects.jsonl", #"{"thread":"bbb","scope":"\#(scope!)","project":"other","cwd":"/tmp"}"#)
        let calls = Calls()
        let runner: AgentContainerReaper.Runner = { _, args, _ in
            calls.add(args)
            if args.first == "ps" { return .init(status: 0, stdout: "abcdef123456\n") }
            return .init(status: 0, stdout: "")
        }
        let complete = AgentExternalResources.reapComposeProjects(
            appScope: scope, threadIds: ["aaa", "bbb"], keptContainerIDs: [],
            isThreadActive: { $0 == "bbb" }, dockerPath: "/usr/bin/docker", runner: runner
        )
        XCTAssertTrue(complete)
        XCTAssertEqual(calls.values.filter { $0.first == "stop" }.map { $0 }, [["stop", "abcdef123456"]])
        XCTAssertEqual(calls.values.first { $0.first == "ps" }?.last, "label=com.docker.compose.project=demo")
    }

    func test_reapSimulatorsShutsDownOnlyBootedRecordedUDIDs() throws {
        try append("agent-simulators.jsonl", #"{"thread":"aaa","scope":"\#(scope!)","udid":"ABC-123"}"#)
        let calls = Calls()
        let booted = #"{"devices":{"runtime":[{"udid":"abc-123","state":"Booted"},{"udid":"zzz","state":"Booted"}]}}"#
        let runner: AgentContainerReaper.Runner = { _, args, _ in
            calls.add(args)
            return args.first == "simctl" && args.dropFirst().first == "list"
                ? .init(status: 0, stdout: booted)
                : .init(status: 0, stdout: "")
        }
        let complete = AgentExternalResources.reapSimulators(
            appScope: scope, threadIds: ["aaa"], kept: [], isThreadActive: { _ in false }, runner: runner
        )
        XCTAssertTrue(complete)
        XCTAssertEqual(calls.values.filter { $0.first == "simctl" && $0.dropFirst().first == "shutdown" }, [["simctl", "shutdown", "abc-123"]])
    }

    func test_containerKeepWritesKindFieldsAndMerge() throws {
        let store = AgentResourceReaper.KeptResourcesStore(
            path: (scope as NSString).appendingPathComponent("kept-resources.json")
        )
        let first = try store.keepContainer(containerID: "ABCDEF123456", name: "demo", reason: "user asked", ownerThreadId: "t1")
        XCTAssertEqual(first.kind, "container")
        XCTAssertEqual(first.containerId, "abcdef123456")
        let second = try store.keepContainer(containerID: "abcdef123456", name: "demo2", reason: "again", ownerThreadId: nil)
        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(store.list().count, 1)
        XCTAssertEqual(
            AgentResourceReaper.KeptResources.load(path: store.path).containers,
            ["abcdef123456"]
        )
        XCTAssertTrue(try store.release(idOrPid: "ABCDEF123456").count == 1)
    }

    func test_containerOwnershipRequiresThreadAndScopeLabels() {
        let labels = #"{"io.remotecode.thread":"aaa","io.remotecode.scope":"\#(scope!)"}"#
        let runner: AgentContainerReaper.Runner = { _, _, _ in .init(status: 0, stdout: labels) }
        XCTAssertTrue(AgentContainerReaper.containerOwned(
            byThread: "AAA", appScope: scope, containerID: "c1", dockerPath: "/usr/bin/docker", runner: runner
        ))
        XCTAssertFalse(AgentContainerReaper.containerOwned(
            byThread: "bbb", appScope: scope, containerID: "c1", dockerPath: "/usr/bin/docker", runner: runner
        ))
    }
    func test_unknownOwnersExcludeSystemBundlesAndNonOrphans() {
        func row(_ pid: Int32, ppid: Int32 = 1, command: String, age: Int64 = 7200) -> AgentResourceReaper.AgentProcessRow {
            .init(pid: pid, ppid: ppid, pgid: pid, startTimeSec: Int64(Date().timeIntervalSince1970) - age, command: command, env: [:])
        }
        let rows = [
            row(101, command: "/tmp/orphan-server"),
            row(102, ppid: 42, command: "/tmp/child-server"),
            row(103, command: "/System/Library/daemon"),
            row(104, command: "/usr/libexec/helper"),
            row(105, command: "/Applications/Foo.app/Contents/MacOS/Foo"),
            row(106, command: "/tmp/RemoteCodeDistillService reaper-watchdog"),
            row(107, command: "/tmp/new-short", age: 60),
        ]
        let unknown = AgentExternalResources.unknownOwners(
            rows: rows,
            ownPID: 999,
            now: Date(),
            runner: { _, _, _ in AgentContainerReaper.CommandResult(status: 1, stdout: "") }
        )
        XCTAssertEqual(unknown.map(\.pid), [101], "only orphaned, non-system, non-helper processes qualify")
    }

    func test_unknownOwnerPathsAreRejected() {
        XCTAssertTrue(AgentExternalResources.isSystemOrBundled("/System/Library/x"))
        XCTAssertTrue(AgentExternalResources.isSystemOrBundled("/usr/sbin/x"))
        XCTAssertTrue(AgentExternalResources.isSystemOrBundled("/sbin/x"))
        XCTAssertTrue(AgentExternalResources.isSystemOrBundled("/Library/Apple/x"))
        XCTAssertTrue(AgentExternalResources.isSystemOrBundled("/Applications/A.app/Contents/MacOS/A"))
        XCTAssertTrue(AgentExternalResources.isSystemOrBundled("/Applications/Visual Studio Code.app/Contents/Frameworks/Electron Framework.framework/Electron Framework"))
        XCTAssertTrue(AgentExternalResources.isSystemOrBundled("/usr/bin/ssh-agent -l"))
        XCTAssertTrue(AgentExternalResources.isSystemOrBundled("cloudphotod"))
        XCTAssertTrue(AgentExternalResources.isSystemOrBundled("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Resources/Simulator"))
        XCTAssertTrue(AgentExternalResources.isSystemOrBundled("/Applications/Xcode-16.app/Contents/Developer/usr/bin/xcodebuild"))
        XCTAssertTrue(AgentExternalResources.isSystemOrBundled("/Library/Application Support/com.apple.TCC/TCCd"))
        XCTAssertFalse(AgentExternalResources.isSystemOrBundled("/tmp/dev-server"))
        XCTAssertTrue(AgentExternalResources.isOwnHelper("/x/RemoteCodeDistillService reaper-watchdog"))
    }
}
