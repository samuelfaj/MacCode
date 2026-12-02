import Darwin
import XCTest
import CoreModel
@testable import SocketServer

/// WHY: the HTTP `/v1/rpc` seam and the socket readiness wait are on every
/// mobile request. These pin the request-path blocking this shard removed:
/// one process-wide JSON encode lock, a Data→Any→Data round trip per response,
/// a second full body parse for scheduler admission, and a fresh dispatch
/// source per readiness wait.
final class HTTPRequestPathPerfTests: XCTestCase {

    @MainActor
    private func makeServer() -> DirectHTTPServer {
        let router = FakeRouter()
        router.workspaces = (0..<400).map {
            Workspace.empty(name: "workspace-\($0)-\(String(repeating: "w", count: 120))", cwd: "/tmp")
        }
        return DirectHTTPServer(
            port: UInt16.random(in: 33_000...44_000),
            loopbackOnly: true,
            dispatcher: JSONRPCDispatcher(router: router),
            bootEpoch: 1
        )
    }

    // MARK: - Encode serialization

    /// WHY: one process-wide NSLock was held for the whole JSONEncoder call, so
    /// a multi-MB snapshot frame blocked every other connection's response
    /// encode. Two independent responses must now be encodable at the same
    /// time; the old lock made an in-flight depth above 1 impossible.
    @MainActor
    func test_encodeJSON_concurrentResponsesEncodeWithoutWaitingOnEachOther() throws {
        let server = makeServer()
        let probe = EncodeOverlapProbe()
        server.jsonEncodeInFlightObserverForTesting = { inFlight in probe.observe(inFlight) }

        // Dedicated OS threads, not the cooperative pool: the probe parks the
        // first encode until a second enters, which must not depend on pool
        // width (a one-worker executor would otherwise deadlock the test).
        let finished = DispatchGroup()
        for _ in 0..<2 {
            finished.enter()
            let thread = Thread {
                _ = try? server.encodeJSON(["method": "workspace.list"])
                finished.leave()
            }
            thread.start()
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 15), .success)
        XCTAssertGreaterThanOrEqual(
            probe.maxDepth,
            2,
            "concurrent response encodes must overlap; depth 1 means a shared encoder serialized them"
        )
    }

    /// WHY: the old seam encoded the response, parsed it back into a dictionary
    /// only to restore the wire id, then serialized it again (one extra encode
    /// plus a full parse per response). A successful response must now be the
    /// single encode, and the exact large-integer id must survive it.
    @MainActor
    func test_dispatchRPC_successResponseIsOneEncodePassWithExactWireID() async throws {
        let server = makeServer()
        let secondPasses = Counter()
        server.rpcJSONSerializationObserverForTesting = { secondPasses.increment() }
        let body = Data(#"{"jsonrpc":"2.0","id":9007199254740993,"method":"workspace.list","params":{}}"#.utf8)

        let data = await server.dispatchRPC(bodyData: body)
        XCTAssertEqual(secondPasses.value, 0, "a successful response must not be parsed back and re-serialized")
        XCTAssertTrue(
            String(decoding: data.prefix(6), as: UTF8.self) == #"{"id":"#,
            "the single encode must keep the canonical sorted-key bytes the old final pass produced"
        )
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((object["id"] as? NSNumber)?.stringValue, "9007199254740993")
        XCTAssertEqual(object["jsonrpc"] as? String, "2.0")
        XCTAssertNil(object["error"])
    }

    /// WHY: error envelopes must keep their exact wire id and code now that the
    /// single-call path no longer round-trips through a dictionary.
    @MainActor
    func test_dispatchRPC_errorResponseKeepsExactWireID() async throws {
        let server = makeServer()
        let body = Data(#"{"jsonrpc":"2.0","id":"err-1","method":"not.a.method","params":{}}"#.utf8)

        let data = await server.dispatchRPC(bodyData: body)
        XCTAssertTrue(
            String(decoding: data.prefix(9), as: UTF8.self) == #"{"error":"#,
            "error envelopes must stay canonical sorted-key bytes"
        )
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["id"] as? String, "err-1")
        XCTAssertNotNil(object["error"])
    }

    /// WHY: each batch item used to be encoded, parsed back to a dictionary and
    /// re-serialized before the array was assembled. Items must keep their
    /// request order and must not take that second pass.
    @MainActor
    func test_dispatchRPC_batchItemsKeepOrderAndSkipTheSecondSerialize() async throws {
        let server = makeServer()
        let secondPasses = Counter()
        server.rpcJSONSerializationObserverForTesting = { secondPasses.increment() }
        let body = Data(#"""
        [
          {"jsonrpc":"2.0","id":"first","method":"system.ping","params":{}},
          {"jsonrpc":"2.0","id":"second","method":"system.ping","params":{}}
        ]
        """#.utf8)

        let data = await server.dispatchRPC(bodyData: body)
        XCTAssertEqual(secondPasses.value, 0, "batch items must be written as encoded, not re-serialized")
        let items = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0]["id"] as? String, "first")
        XCTAssertEqual(items[1]["id"] as? String, "second")
        XCTAssertNil(items[0]["error"])
        XCTAssertNil(items[1]["error"])
    }

    // MARK: - Scheduler admission parse

    /// WHY: the body used to be fully parsed on the connection thread to pick a
    /// Task priority, then parsed again inside the RPC Task. A body that cannot
    /// literally name a bulk method has nothing to demote, so it must classify
    /// without the second full parse — the 25 MiB attachment path paid it twice.
    func test_classify_largeNonBulkBodySkipsFullParse() {
        let body = Data(#"""
        {"jsonrpc":"2.0","id":1,"method":"agent.message.send","params":{"text":"\#(String(repeating: "a", count: 1_000_000))"}}
        """#.utf8)

        var fullParses = 0
        let result = RPCDispatchSchedulerClass.classify(bodyData: body) { fullParses += 1 }
        XCTAssertEqual(result, .interactive)
        XCTAssertEqual(fullParses, 0, "a body with no bulk method name must not be fully parsed")
    }

    /// WHY: a body that names a bulk method, or only mentions one inside params,
    /// still needs the exact structural parse: snapshot-only batches keep their
    /// utility priority, and a param that merely contains the string must stay
    /// interactive.
    func test_classify_bulkLiteralStillTakesTheExactStructuralParse() {
        var snapshotParses = 0
        let snapshot = Data(#"{"jsonrpc":"2.0","id":1,"method":"sync.snapshot","params":{"supportedStateVersion":3}}"#.utf8)
        XCTAssertEqual(
            RPCDispatchSchedulerClass.classify(bodyData: snapshot) { snapshotParses += 1 },
            .bulk
        )
        XCTAssertEqual(snapshotParses, 1)

        var paramMentionParses = 0
        let paramMention = Data(#"{"jsonrpc":"2.0","id":1,"method":"agent.message.send","params":{"note":"sync.snapshot"}}"#.utf8)
        XCTAssertEqual(
            RPCDispatchSchedulerClass.classify(bodyData: paramMention) { paramMentionParses += 1 },
            .interactive,
            "a bulk method name inside params must not demote an interactive call"
        )
        XCTAssertEqual(paramMentionParses, 1)
    }

    // MARK: - Socket readiness wait

    /// WHY: every EAGAIN wait used to allocate a DispatchQueue and a
    /// DispatchSource. The wait is now one poll(2) with the remaining deadline;
    /// a signal must be retried, never reported as a timeout.
    func test_waitForSocketReady_retriesEINTRInsteadOfReportingTimeout() {
        var calls = 0
        let ready = DirectHTTPServer.waitForSocketReady(
            fd: 5,
            interest: .writable,
            timeout: 1,
            pollFn: { descriptor, count, milliseconds in
                calls += 1
                XCTAssertEqual(count, 1)
                XCTAssertGreaterThan(milliseconds, 0)
                if calls == 1 {
                    errno = EINTR
                    return -1
                }
                descriptor.pointee.revents = Int16(POLLOUT)
                return 1
            }
        )
        XCTAssertTrue(ready, "an interrupted poll must be retried, not treated as a timeout")
        XCTAssertEqual(calls, 2)
    }

    /// WHY: a timed-out wait must report not-ready and must not close or touch
    /// the descriptor (the caller decides), exactly as before.
    func test_waitForSocketReady_timeoutReturnsFalseAndLeavesDescriptorOpen() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }

        var calls = 0
        let ready = DirectHTTPServer.waitForSocketReady(
            fd: fds[0],
            interest: .readable,
            timeout: 0.05,
            pollFn: { _, _, _ in
                calls += 1
                return 0
            }
        )
        XCTAssertFalse(ready)
        XCTAssertEqual(calls, 1)
        XCTAssertGreaterThanOrEqual(fcntl(fds[0], F_GETFL), 0, "a timeout must not close the socket")
    }

    /// WHY: poll must receive the interest for the requested direction and a
    /// positive millisecond budget bounded by the caller's timeout.
    func test_waitForSocketReady_passesInterestAndRemainingBudgetToPoll() {
        var events: Int16 = 0
        var milliseconds: Int32 = 0
        let ready = DirectHTTPServer.waitForSocketReady(
            fd: 5,
            interest: .readable,
            timeout: 2,
            pollFn: { descriptor, _, budget in
                events = descriptor.pointee.events
                milliseconds = budget
                descriptor.pointee.revents = Int16(POLLIN)
                return 1
            }
        )
        XCTAssertTrue(ready)
        XCTAssertEqual(events, Int16(POLLIN))
        XCTAssertGreaterThan(milliseconds, 0)
        XCTAssertLessThanOrEqual(milliseconds, 2_000)
    }

    /// WHY: the replacement wait must resolve against a real kernel readiness
    /// notification, not only the injected poll double: an idle socketpair
    /// times out, and a byte written by the peer makes it readable.
    func test_waitForReadable_realSocketpairTimesOutThenResolvesAfterPeerWrite() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }

        XCTAssertFalse(
            DirectHTTPServer.waitForReadable(fd: fds[0], timeout: 0.02),
            "an idle socketpair must report not-ready at the deadline"
        )

        var byte: UInt8 = 0x41
        XCTAssertEqual(Darwin.write(fds[1], &byte, 1), 1)
        XCTAssertTrue(
            DirectHTTPServer.waitForReadable(fd: fds[0], timeout: 2),
            "a peer byte must make the descriptor readable"
        )
    }
}

/// Counts observer firings from any thread.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

/// Gates the first encode until a second one is in flight, so overlap is proven
/// rather than assumed from timing.
private final class EncodeOverlapProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var observedMax = 0
    private let secondEncodeArrived = DispatchSemaphore(value: 0)

    var maxDepth: Int {
        lock.lock(); defer { lock.unlock() }
        return observedMax
    }

    func observe(_ inFlight: Int) {
        lock.lock()
        observedMax = max(observedMax, inFlight)
        lock.unlock()
        if inFlight >= 2 {
            secondEncodeArrived.signal()
        } else if inFlight == 1 {
            // Bounded: a shared encoder never lets a second encode enter.
            _ = secondEncodeArrived.wait(timeout: .now() + 5)
        }
    }
}
