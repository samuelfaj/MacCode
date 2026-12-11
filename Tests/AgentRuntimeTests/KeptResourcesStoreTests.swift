import Darwin
import Foundation
import XCTest
@testable import AgentRuntime

/// The keep registry is a shared file: MacCode and Distill both write it.
/// WHY: dropping a field another product wrote loses a user's keep decision;
/// a corrupt file must never be clobbered silently; the write must be readable
/// by the reaper under the same pid + start-time identity.
final class KeptResourcesStoreTests: XCTestCase {
    private var directory: URL!
    private var path: String!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kept-resources-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        path = directory.appendingPathComponent("kept-resources.json").path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func store(
        startTime: Int64 = 1_700_000_000,
        command: String = "bun run dev",
        cwd: String? = "/work/demo"
    ) -> AgentResourceReaper.KeptResourcesStore {
        AgentResourceReaper.KeptResourcesStore(
            path: path,
            now: { Date(timeIntervalSince1970: 1_765_400_000) },
            processInfo: { pid in
                AgentResourceReaper.KeptProcessInfo(startTimeSec: startTime, command: command, cwd: cwd)
            }
        )
    }

    private func rawRoot() throws -> [String: Any] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func test_keepWritesContractFieldsAndReadsBack() throws {
        let item = try store().keep(pid: 4242, reason: "user asked to keep the dev server", ownerThreadId: "thread-1")

        XCTAssertEqual(item.kind, "process")
        XCTAssertEqual(item.pid, 4242)
        XCTAssertEqual(item.startTimeSec, 1_700_000_000)
        XCTAssertEqual(item.command, "bun run dev")
        XCTAssertEqual(item.cwd, "/work/demo")
        XCTAssertEqual(item.reason, "user asked to keep the dev server")
        XCTAssertEqual(item.ownerThreadId, "thread-1")
        XCTAssertEqual(item.keptAt, "2025-12-10T20:53:20Z")
        XCTAssertFalse(item.id.isEmpty)

        let listed = store().list()
        XCTAssertEqual(listed.map(\.id), [item.id])
        XCTAssertEqual(
            AgentResourceReaper.KeptResources.load(path: path).processes.map(\.pid),
            [4242]
        )
        XCTAssertEqual(try fileMode(), 0o600)
    }

    func test_rewritePreservesUnknownFieldsAndItems() throws {
        let seeded: [String: Any] = [
            "version": 1,
            "writerNote": "from distill",
            "items": [
                [
                    "id": "keep-distill",
                    "kind": "process",
                    "pid": 77,
                    "startTimeSec": 1,
                    "reason": "distill kept",
                    "ownerSessionId": "session-1",
                    "distillExtra": ["nested": true],
                ],
                [
                    "id": "box-1",
                    "kind": "container",
                    "containerId": "abc123",
                    "reason": "user container",
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: seeded)
        try data.write(to: URL(fileURLWithPath: path))

        let kept = try store().keep(pid: 4242, reason: "own dev server", ownerThreadId: "thread-1")
        XCTAssertNotNil(kept.id)

        let root = try rawRoot()
        XCTAssertEqual(root["writerNote"] as? String, "from distill")
        let items = try XCTUnwrap(root["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 3)
        let distill = try XCTUnwrap(items.first { $0["id"] as? String == "keep-distill" })
        XCTAssertEqual(distill["ownerSessionId"] as? String, "session-1")
        let extra = try XCTUnwrap(distill["distillExtra"] as? [String: Any])
        XCTAssertEqual(extra["nested"] as? Bool, true)
        XCTAssertEqual(items.filter { $0["kind"] as? String == "container" }.count, 1)
    }

    func test_loadResultSeparatesMissingFromUnreadable() throws {
        XCTAssertEqual(
            AgentResourceReaper.KeptResources.loadResult(path: path),
            .loaded(AgentResourceReaper.KeptResources(processes: [])),
            "a missing registry protects nothing but is not unknown"
        )
        try Data("not json {".utf8).write(to: URL(fileURLWithPath: path))
        XCTAssertEqual(
            AgentResourceReaper.KeptResources.loadResult(path: path),
            .unknown(path: path),
            "corrupt protection state must fail closed instead of reading as empty"
        )
    }

    func test_listIsReadOnlyAndWriterRefusesCorruptRegistry() throws {
        try Data("not json {".utf8).write(to: URL(fileURLWithPath: path))
        let filesBefore = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { !$0.hasSuffix(".lock") }.sorted()

        XCTAssertEqual(store().list().count, 0, "listing corrupt state returns no items")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { !$0.hasSuffix(".lock") }.sorted(),
            filesBefore,
            "list must not rename or rewrite the corrupt registry"
        )

        XCTAssertThrowsError(try store().keep(pid: 4242, reason: "reason", ownerThreadId: "thread-1")) { error in
            guard case AgentResourceReaper.KeptResourcesError.corrupt = error else {
                return XCTFail("expected .corrupt, got \(error)")
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: path),
            "recovery must not silently start a fresh registry"
        )
        let corrupt = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.contains(".corrupt-") }
        XCTAssertEqual(corrupt.count, 1)
    }

    func test_directoryPathIsUnknown() throws {
        let directoryPath = directory.appendingPathComponent("not-a-file", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: directoryPath, withIntermediateDirectories: true)
        XCTAssertEqual(
            AgentResourceReaper.KeptResources.loadResult(path: directoryPath),
            .unknown(path: directoryPath),
            "a directory is not an empty registry"
        )
        XCTAssertEqual(
            AgentResourceReaper.KeptResources.loadResult(path: directory.appendingPathComponent("missing.json").path),
            .loaded(AgentResourceReaper.KeptResources(processes: [])),
            "only ENOENT reads as empty"
        )
    }

    func test_releaseByIDAndByPID() throws {
        let first = try store().keep(pid: 11, reason: "one", ownerThreadId: "thread-1")
        let second = try store().keep(pid: 22, reason: "two", ownerThreadId: "thread-1")
        XCTAssertEqual(store().list().count, 2)

        XCTAssertEqual(try store().release(idOrPid: first.id).map(\.id), [first.id])
        XCTAssertEqual(store().list().map(\.id), [second.id])

        XCTAssertEqual(try store().release(idOrPid: "22").map(\.id), [second.id])
        XCTAssertEqual(store().list().count, 0)
    }

    func test_keepRefreshesSameProcessInsteadOfDuplicating() throws {
        let first = try store().keep(pid: 33, reason: "first", ownerThreadId: "a")
        let second = try store().keep(pid: 33, reason: "second", ownerThreadId: "b")
        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(store().list().count, 1)
        XCTAssertEqual(store().list().first?.reason, "second")
    }

    func test_keepWaitsForExclusiveRegistryLock() throws {
        let lockPath = path + ".lock"
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX), 0)

        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = try? self.store().keep(pid: 4242, reason: "r", ownerThreadId: nil)
            finished.signal()
        }

        XCTAssertEqual(
            finished.wait(timeout: .now() + 0.3),
            .timedOut,
            "keep must wait for the shared registry lock"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockPath))

        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(store().list().map(\.pid), [4242])
    }

    func test_rekeepPreservesFieldsAnotherWriterStored() throws {
        let seeded: [String: Any] = [
            "version": 1,
            "items": [[
                "id": "keep-distill",
                "kind": "process",
                "pid": 77,
                "startTimeSec": 1_700_000_000,
                "reason": "distill kept",
                "ownerSessionId": "session-1",
                "distillExtra": "keep-me",
            ]],
        ]
        try JSONSerialization.data(withJSONObject: seeded).write(to: URL(fileURLWithPath: path))

        XCTAssertEqual(try store().keep(pid: 77, reason: "maccode re-keep", ownerThreadId: nil).id, "keep-distill")
        let item = try XCTUnwrap(try rawRoot()["items"] as? [[String: Any]]).first
        XCTAssertEqual(item?["reason"] as? String, "maccode re-keep")
        XCTAssertEqual(item?["ownerSessionId"] as? String, "session-1", "omitted owner ids must not erase the other writer's field")
        XCTAssertEqual(item?["distillExtra"] as? String, "keep-me")
        XCTAssertEqual(item?["pid"] as? Int, 77)
    }

    func test_keepThrowsWhenProcessCannotBeRead() {
        let missing = AgentResourceReaper.KeptResourcesStore(
            path: path,
            now: Date.init,
            processInfo: { _ in nil }
        )
        XCTAssertThrowsError(try missing.keep(pid: 999_999, reason: "x", ownerThreadId: nil)) { error in
            XCTAssertEqual(error as? AgentResourceReaper.KeptResourcesError, .processNotFound(999_999))
        }
    }

    private func fileMode() throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }
}
