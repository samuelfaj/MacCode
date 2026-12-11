import XCTest
@testable import AgentRuntime

/// The container reaper must stop exactly the containers an agent thread
/// labeled with this app scope, and never remove anything. WHY: stopping the
/// wrong container kills a user service; a missed one leaks forever.
final class AgentContainerReaperTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        var calls: [(executable: String, arguments: [String])] = []
        let handler: (String, [String]) -> AgentContainerReaper.CommandResult

        init(handler: @escaping (String, [String]) -> AgentContainerReaper.CommandResult) {
            self.handler = handler
        }

        var runner: AgentContainerReaper.Runner {
            { [self] executable, arguments, _ in
                calls.append((executable, arguments))
                return handler(executable, arguments)
            }
        }
    }

    private let docker = "/usr/local/bin/docker"
    private let scope = "/tmp/app support"

    private func result(_ stdout: String = "", status: Int32 = 0) -> AgentContainerReaper.CommandResult {
        .init(status: status, stdout: stdout)
    }

    private func daemonUp(ps: String = "", stopStatus: Int32 = 0) -> Recorder {
        Recorder { _, args in
            switch args.first {
            case "info": return self.result()
            case "ps": return self.result(ps)
            case "stop": return self.result(status: stopStatus)
            default: return self.result(status: 1)
            }
        }
    }

    func test_reapUsesThreadAndScopeFiltersAndStopsListedIDs() throws {
        let recorder = daemonUp(ps: "abc\ndef\n")
        let stopped = AgentContainerReaper.reap(
            threadIds: ["thread-1"],
            appScope: scope,
            keptContainerIDs: [],
            dockerPath: docker,
            runner: recorder.runner
        )

        XCTAssertEqual(stopped, ["abc", "def"])
        XCTAssertEqual(recorder.calls.map(\.arguments.first), ["info", "ps", "stop"])
        XCTAssertEqual(recorder.calls[1].arguments, [
            "ps", "-q",
            "--filter", "label=io.remotecode.thread=thread-1",
            "--filter", "label=io.remotecode.scope=\(scope)",
        ])
        XCTAssertEqual(recorder.calls[2].arguments, ["stop", "abc", "def"])
    }

    func test_reapSkipsKeptContainer() throws {
        let recorder = daemonUp(ps: "abc\ndef\n")
        let stopped = AgentContainerReaper.reap(
            threadIds: ["thread-1"],
            appScope: scope,
            keptContainerIDs: ["def"],
            dockerPath: docker,
            runner: recorder.runner
        )

        XCTAssertEqual(stopped, ["abc"])
        XCTAssertEqual(recorder.calls.last?.arguments, ["stop", "abc"])
    }

    func test_reapDaemonDownMakesNoStopCalls() throws {
        let recorder = Recorder { _, args in
            args.first == "info" ? self.result(status: 1) : self.result("abc\n")
        }
        let stopped = AgentContainerReaper.reap(
            threadIds: ["thread-1"],
            appScope: scope,
            keptContainerIDs: [],
            dockerPath: docker,
            runner: recorder.runner
        )

        XCTAssertEqual(stopped, [])
        XCTAssertEqual(recorder.calls.map(\.arguments.first), ["info"])
    }

    func test_reapWithoutDockerPathDoesNothing() throws {
        let recorder = daemonUp(ps: "abc\n")
        let stopped = AgentContainerReaper.reap(
            threadIds: ["thread-1"],
            appScope: scope,
            keptContainerIDs: [],
            dockerPath: nil,
            runner: recorder.runner
        )
        XCTAssertEqual(stopped, [])
        XCTAssertTrue(recorder.calls.isEmpty)
    }

    func test_reapScopeGroupsByThreadAndExcludesActiveAndUnlabeled() throws {
        // Docker format output: id, space, thread label (empty when unlabeled).
        let recorder = daemonUp(ps: "abc thread-a\ndef thread-b\nghi \n")
        let stopped = AgentContainerReaper.reapScope(
            appScope: scope,
            excludingThreads: ["thread-a"],
            keptContainerIDs: [],
            dockerPath: docker,
            runner: recorder.runner
        )

        XCTAssertEqual(stopped, ["def"])
        XCTAssertEqual(recorder.calls[1].arguments.first, "ps")
        XCTAssertEqual(recorder.calls[1].arguments[1], "--filter")
        XCTAssertEqual(recorder.calls[1].arguments[2], "label=io.remotecode.scope=\(scope)")
        XCTAssertEqual(recorder.calls.last?.arguments, ["stop", "def"])
    }

    func test_reapScopeSkipsKeptContainer() throws {
        let recorder = daemonUp(ps: "abc thread-a\ndef thread-b\n")
        let stopped = AgentContainerReaper.reapScope(
            appScope: scope,
            excludingThreads: [],
            keptContainerIDs: ["abc"],
            dockerPath: docker,
            runner: recorder.runner
        )
        XCTAssertEqual(stopped, ["def"])
    }

    func test_reapScopeDaemonDownMakesNoStopCalls() throws {
        let recorder = Recorder { _, _ in self.result(status: 1) }
        let stopped = AgentContainerReaper.reapScope(
            appScope: scope,
            excludingThreads: [],
            keptContainerIDs: [],
            dockerPath: docker,
            runner: recorder.runner
        )
        XCTAssertEqual(stopped, [])
        XCTAssertEqual(recorder.calls.map(\.arguments.first), ["info"])
    }
}
