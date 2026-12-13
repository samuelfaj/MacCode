import XCTest
import Darwin
@testable import AppShell

@MainActor
final class KeybindingsFileWatcherDescriptorTests: XCTestCase {
    private func openDescriptorCount() -> Int {
        (0..<4096).filter { fcntl(Int32($0), F_GETFD) != -1 }.count
    }

    func test_restartingWatcherDoesNotLeakDescriptors_becauseCancelMustCloseItsOwnFD() throws {
        // WHY: the cancel handler closed `self.fd`, which already pointed at the next
        // watcher's descriptor, so every reopen of Settings leaked one fd and closed the live one.
        let path = NSTemporaryDirectory() + "rc2-keybindings-" + UUID().uuidString + ".json"
        try "{}".write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let before = openDescriptorCount()
        let watcher = KeybindingsFileWatcher()
        for _ in 0..<40 {
            watcher.start(path: path, onChange: {})
        }
        watcher.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(openDescriptorCount(), before, "every cancelled watcher must close exactly its own descriptor")
    }

    func test_atomicReplaceKeepsWatcherArmedForLaterSaves() throws {
        // WHY: editors that save atomically (write temp, rename over the path) replace the inode.
        // Without re-arming, live keybinding reload stops after the first save while the pane stays open.
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/keybindings.json"
        try "{}".write(toFile: path, atomically: true, encoding: .utf8)
        var changes = 0
        let watcher = KeybindingsFileWatcher()
        watcher.start(path: path, onChange: { changes += 1 })
        defer { watcher.stop(); RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        try atomicReplace(path, with: "{\"a\":1}")
        waitUntil { changes >= 1 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let before = changes
        XCTAssertGreaterThanOrEqual(before, 1, "first atomic save must reload")
        try atomicReplace(path, with: "{\"a\":2}")
        waitUntil { changes > before }
        XCTAssertGreaterThan(changes, before, "second atomic save must reload; watcher must re-arm on the replaced inode")
    }

    func test_watcherStartedBeforeFileExistsFiresWhenFileIsCreated() throws {
        // WHY: the pane can open before keybindings.json exists; without watching the parent
        // directory, the first creation while the pane is open never reloads.
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/keybindings.json"
        var changes = 0
        let watcher = KeybindingsFileWatcher()
        watcher.start(path: path, onChange: { changes += 1 })
        defer { watcher.stop(); RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        try "{}".write(toFile: path, atomically: false, encoding: .utf8)
        waitUntil { changes >= 1 }
        XCTAssertGreaterThanOrEqual(changes, 1, "creating the file while the pane is open must reload")
    }

    private func makeTempDir() throws -> String {
        let dir = NSTemporaryDirectory() + "rc2-keybindings-dir-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func atomicReplace(_ path: String, with text: String) throws {
        let tmp = path + ".tmp"
        try text.write(toFile: tmp, atomically: false, encoding: .utf8)
        guard rename(tmp, path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }
}
