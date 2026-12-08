import XCTest
@testable import AppShell
import AgentRuntime
import CoreModel
import Persistence

@MainActor
final class PeerIsolatedCwdTests: XCTestCase {
    /// WHY: a delegated peer that edits in its own worktree must never run inside a
    /// plain folder at that path. The folder may hold the user's files, so the peer
    /// has to fall back to the caller's checkout instead of using it.
    func test_isolatedPeerCwd_refusesForeignDirectoryAtRunPath() async throws {
        let repo = NSTemporaryDirectory() + "rc2-peer-repo-" + UUID().uuidString
        let support = NSTemporaryDirectory() + "rc2-peer-support-" + UUID().uuidString
        defer {
            try? FileManager.default.removeItem(atPath: repo)
            try? FileManager.default.removeItem(atPath: support)
        }
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        git(["init", "-q", "-b", "main", repo])
        git(["-C", repo, "-c", "user.email=t@t.t", "-c", "user.name=test", "commit", "-q", "--allow-empty", "-m", "init"])
        let identity = try XCTUnwrap(GitDiff.repoIdentity(in: repo))
        let root = URL(fileURLWithPath: identity.repoRoot)
        let path = root.deletingLastPathComponent()
            .appendingPathComponent("\(root.lastPathComponent)-agent-worktrees")
            .appendingPathComponent("abcd1234").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try "user notes\n".write(toFile: path + "/notes.txt", atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }

        let ctx = try AppContext(channel: .debug, appSupportOverride: support)
        let router = AppCommandRouter(context: ctx)
        ctx.router = router
        var settings = SettingsStore(db: ctx.db).load()
        settings.localRunConflictPolicy = .autoWorktree
        SettingsStore(db: ctx.db).save(settings)

        let cwd = await router.isolatedPeerCwd(repo, runID: AgentRunID(UUID(uuidString: "ABCD1234-0000-4000-8000-000000000000")!))

        XCTAssertEqual(cwd, repo, "a foreign folder at the run path must not become the peer's cwd")
        XCTAssertEqual(try String(contentsOfFile: path + "/notes.txt", encoding: .utf8), "user notes\n")
    }

    private func git(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git"] + args
        try? p.run()
        p.waitUntilExit()
    }
}
