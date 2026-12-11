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

    func test_reapListsScopeOnceAndMatchesThreadLabelsCaseInsensitively() throws {
        let recorder = daemonUp(ps: "abc THREAD-1\ndef thread-2\n")
        let stopped = AgentContainerReaper.reap(
            threadIds: ["thread-1"],
            appScope: scope,
            keptContainerIDs: [],
            dockerPath: docker,
            runner: recorder.runner
        )

        XCTAssertEqual(stopped, ["abc"], "an uppercase label written before the shim normalized case must still match")
        XCTAssertEqual(recorder.calls.map(\.arguments.first), ["info", "ps", "stop"])
        XCTAssertEqual(recorder.calls[1].arguments, [
            "ps", "--no-trunc",
            "--filter", "label=io.remotecode.scope=\(scope)",
            "--format", "{{.ID}} {{.Label \"io.remotecode.thread\"}}",
        ])
        XCTAssertEqual(recorder.calls[2].arguments, ["stop", "abc"])
    }

    func test_reapSkipsKeptContainerByPrefix() throws {
        let full = "0123456789ab" + String(repeating: "c", count: 52)
        let recorder = daemonUp(ps: "0123456789ab thread-1\ndef thread-1\n")
        let stopped = AgentContainerReaper.reap(
            threadIds: ["thread-1"],
            appScope: scope,
            keptContainerIDs: [full],
            dockerPath: docker,
            runner: recorder.runner
        )

        XCTAssertEqual(stopped, ["def"], "a kept full id protects Docker's short id")
        XCTAssertEqual(recorder.calls.last?.arguments, ["stop", "def"])
    }

    func test_reapRechecksThreadActivityBeforeEachStop() throws {
        let recorder = daemonUp(ps: "abc thread-a\ndef thread-b\n")
        let stopped = AgentContainerReaper.reap(
            threadIds: ["thread-a", "thread-b"],
            appScope: scope,
            keptContainerIDs: [],
            dockerPath: docker,
            isThreadActive: { $0 == "thread-b" },
            runner: recorder.runner
        )
        XCTAssertEqual(stopped, ["abc"], "a thread that resumed during process cleanup keeps its container")
        XCTAssertEqual(recorder.calls.filter { $0.arguments.first == "stop" }.map(\.arguments), [["stop", "abc"]])
    }

    func test_runProcessDrainsLargeOutputAndKeepsStderr() throws {
        let result = AgentContainerReaper.runProcess(
            executable: "/bin/sh",
            arguments: ["-c", "head -c 300000 /dev/zero | tr '\\0' x; echo oops >&2"],
            timeout: 10
        )
        XCTAssertFalse(result.timedOut, "a finite command that fills the pipe must not be classified as a timeout")
        XCTAssertEqual(result.stdout.count, 300_000)
        XCTAssertTrue(result.stderrTail.contains("oops"))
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
        XCTAssertEqual(recorder.calls[1].arguments.prefix(3), ["ps", "--no-trunc", "--filter"])
        XCTAssertEqual(recorder.calls[1].arguments[3], "label=io.remotecode.scope=\(scope)")
        XCTAssertEqual(recorder.calls.last?.arguments, ["stop", "def"])
    }

    func test_reapScopeSkipsKeptContainer() throws {
        let recorder = daemonUp(ps: "abcdef123456 thread-a\ndefabc123456 thread-b\n")
        let stopped = AgentContainerReaper.reapScope(
            appScope: scope,
            excludingThreads: [],
            keptContainerIDs: ["abcdef123456"],
            dockerPath: docker,
            runner: recorder.runner
        )
        XCTAssertEqual(stopped, ["defabc123456"])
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
