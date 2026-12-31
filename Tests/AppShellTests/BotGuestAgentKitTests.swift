import XCTest
import CryptoKit
import CoreModel
@testable import AppShell

/// The agent kit is what the Mac relies on to start, find and stop an in-guest
/// agent run. Most tests pin what the Mac side controls: what lands in
/// guest-tools, with which modes, how it is replaced, and that malformed input
/// is refused. The run-time behaviour (tagging, session/descendant kill, lease
/// reaper) needs Linux /proc: `test_live_*` proves it in a throwaway container
/// when RC_LIVE_DOCKER=1.
final class BotGuestAgentKitTests: XCTestCase {
    private var support: URL!

    override func setUpWithError() throws {
        support = FileManager.default.temporaryDirectory
            .appendingPathComponent("rc-agent-kit-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: support)
    }

    private var tools: URL { BotComputerGuestSpec.guestToolsURL(appSupport: support) }

    private func kitSource() throws -> URL {
        try XCTUnwrap(AppShellResourceBundle.guestAgentKitURL(), "GuestAgentKit resource must resolve")
    }

    private func mode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    private func inode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int)
    }

    func test_materialize_copiesEveryKitFileWithGuestModes_andKeepsTheDistillCache() throws {
        // The distill cache shares guest-tools; materializing must not wipe a 220 MB download.
        let cached = tools.appendingPathComponent("distill/2.0.31/distill-linux-aarch64")
        try FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("binary".utf8).write(to: cached)

        try BotGuestAgentKit.materialize(appSupport: support)

        let source = try kitSource()
        for file in BotGuestAgentKit.files {
            let target = tools.appendingPathComponent(file.path)
            XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: source.appendingPathComponent(file.path)), file.path)
            // The read-only bind keeps host modes: the guest can only exec what is 0755 here.
            XCTAssertEqual(try mode(target), file.mode, file.path)
        }
        XCTAssertEqual(try Data(contentsOf: cached), Data("binary".utf8))
    }

    func test_materialize_leavesCurrentFilesAlone_andReplacesStaleOnesByRename() throws {
        try BotGuestAgentKit.materialize(appSupport: support)
        let killAgent = tools.appendingPathComponent("bin/kill-agent")
        let unchanged = try inode(killAgent)
        try BotGuestAgentKit.materialize(appSupport: support)
        XCTAssertEqual(try inode(killAgent), unchanged, "a current file is not rewritten on every provision")

        // A kit from an older app version, or a mode someone changed.
        try Data("#!/bin/bash\necho old\n".utf8).write(to: killAgent)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: killAgent.path)
        let stale = try inode(killAgent)
        try BotGuestAgentKit.materialize(appSupport: support)

        XCTAssertEqual(try Data(contentsOf: killAgent), try Data(contentsOf: try kitSource().appendingPathComponent("bin/kill-agent")))
        XCTAssertEqual(try mode(killAgent), 0o755)
        // bash reads a script while it runs (the lease reaper loops in kill-agent);
        // rewriting it in place would corrupt a live reaper, a rename does not.
        XCTAssertNotEqual(try inode(killAgent), stale, "replaced by rename, never rewritten in place")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: killAgent.deletingLastPathComponent().path)
        XCTAssertEqual(Set(leftovers), ["clean-work-copies", "kill-agent", "run-agent"], "no temporary files left behind")
    }

    func test_materialize_failsLoudWhenTheKitIsMissing() {
        XCTAssertThrowsError(try BotGuestAgentKit.materialize(appSupport: support, source: nil)) { error in
            XCTAssertEqual(error as? BotGuestAgentKit.Failure, .missingKit)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: tools.appendingPathComponent("bin").path))
    }

    func test_bundledKit_holdsExactlyTheMaterializedFiles() throws {
        // A file added to the resource but not to `files` would never reach the guest;
        // the linux-use Chrome extension must not ship in the guest kit at all.
        let source = try kitSource()
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey]))
        var found = Set<String>()
        for case let url as URL in enumerator where (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
            found.insert(String(url.standardizedFileURL.path.dropFirst(source.standardizedFileURL.path.count + 1)))
        }
        XCTAssertEqual(found, Set(BotGuestAgentKit.files.map(\.path)))
    }

    func test_vendoredLinuxUse_isTheRecordedUpstreamCommitWithOnlyTheRecordedPatch() throws {
        // Any edit to the vendored server must be recorded in UPSTREAM, so a
        // later re-vendor knows what to carry over.
        let source = try kitSource()
        let upstream = try String(contentsOf: source.appendingPathComponent("linux-use/UPSTREAM"), encoding: .utf8)
        XCTAssertTrue(upstream.contains("release v1.4.0, commit dba0828af6ae6edc0cc19168079a581895757a47"))
        XCTAssertTrue(upstream.contains("upstream server.py sha256 00298bbe19ef18d1f1273391aa6500a2f29ddb3d2990ea35d0f794b289ee196a"))
        // server.py imports its sibling modules from its own folder; a sibling from another
        // release would break it in the guest, so each one is pinned to the recorded bytes.
        for name in ["server.py", "cua_native.py", "atspi_tree.py", "subtask.py"] {
            let file = try Data(contentsOf: source.appendingPathComponent("linux-use/\(name)"))
            let digest = SHA256.hash(data: file).map { String(format: "%02x", $0) }.joined()
            XCTAssertTrue(upstream.contains("\n\(name) sha256 \(digest)\n"), "\(name) changed without updating UPSTREAM")
            XCTAssertTrue(BotGuestAgentKit.files.contains { $0.path == "linux-use/\(name)" }, "\(name) is not copied into the guest")
        }
    }

    func test_vendoredLinuxUse_offersTheGuestAgentOnlyToolsThatCanWork() throws {
        // The guest has no Chrome extension and no decision-model key: an agent
        // offered browser_*, page, jev_decide or run_subtask spends turns on tools
        // that can only fail. Browsing goes through the guest's Playwright MCP instead.
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else {
            throw XCTSkip("\(python) is not available to run the vendored linux-use server")
        }
        let requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"browser_open","arguments":{"url":"https://example.com"}}}"#,
            #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"jev_decide","arguments":{"goal":"x"}}}"#,
            #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"run_subtask","arguments":{"goal":"x"}}}"#,
        ]
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        // Not -I: isolated mode drops the script's folder from sys.path, and server.py imports
        // cua_native, atspi_tree and subtask from there, as the guest's `python3 server.py` does.
        process.arguments = [try kitSource().appendingPathComponent("linux-use/server.py").path]
        // No __pycache__ in the app's resource folder: the kit copies exactly `files`.
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": support.path, "PYTHONDONTWRITEBYTECODE": "1"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        input.fileHandleForWriting.write(Data((requests.joined(separator: "\n") + "\n").utf8))
        try input.fileHandleForWriting.close()
        let lines = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n")
        process.waitUntilExit()
        guard lines.count == requests.count else {
            throw XCTSkip("\(python) did not run the server (exit \(process.terminationStatus)); a Command Line Tools stub?")
        }
        var replies: [Int: [String: Any]] = [:]
        for line in lines {
            let reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            replies[try XCTUnwrap(reply["id"] as? Int)] = reply
        }

        let tools = try XCTUnwrap((replies[2]?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertTrue(names.isSuperset(of: ["screenshot", "list_windows", "click", "type_text", "press_key", "doctor",
                                            "get_ui_tree", "click_element", "set_value", "run_steps"]), "\(names)")
        XCTAssertTrue(names.filter { $0.hasPrefix("browser_") || ["page", "jev_decide", "run_subtask"].contains($0) }.isEmpty, "\(names)")
        for (id, tool) in [(3, "browser_open"), (4, "jev_decide"), (5, "run_subtask")] {
            let error = replies[id]?["error"] as? [String: Any]
            XCTAssertEqual(error?["message"] as? String, "unknown tool: \(tool)")
        }
        let instructions = try XCTUnwrap((replies[1]?["result"] as? [String: Any])?["instructions"] as? String)
        for absent in ["Chrome", "Jev", "browser_", "SKILL.md"] {
            XCTAssertFalse(instructions.contains(absent), "initialize instructions still mention \(absent)")
        }
    }

    func test_scripts_useTheSpecPathsTheMacWrites() throws {
        // The Mac renews leases where the reaper reads them; a mismatch reaps every run within 90 s.
        let source = try kitSource()
        let killAgent = try String(contentsOf: source.appendingPathComponent("bin/kill-agent"), encoding: .utf8)
        XCTAssertTrue(killAgent.contains("lease_dir=\(BotComputerGuestSpec.agentLeaseDirectory)\n"))
        // One look reads every process of the guest: every 5 s it kept an idle guest's CPU awake.
        XCTAssertTrue(killAgent.contains("reap_interval=${RC_AGENT_REAP_INTERVAL:-30}\n"))
        XCTAssertTrue(killAgent.contains("lease_max_age=${RC_AGENT_LEASE_MAX_AGE:-45}\n"))
        XCTAssertTrue(BotComputerGuestSpec.runAgentPath.hasPrefix(BotComputerGuestSpec.agentKitMountPoint + "/"))
        XCTAssertEqual(BotComputerGuestSpec.runAgentPath, "/opt/remotecode-agent/bin/run-agent")
        XCTAssertEqual(BotComputerGuestSpec.killAgentPath, "/opt/remotecode-agent/bin/kill-agent")
        XCTAssertEqual(BotComputerGuestSpec.linuxUseServerPath, "/opt/remotecode-agent/linux-use/server.py")
    }

    // MARK: - clean-work-copies (runs the real script on a home made for the test)

    func test_cleanWorkCopies_deletesOnlyWhatAnInstallPutsBack_andOnlyWhereNothingNeedsIt() throws {
        // WHY: 218 GB of a real Bot's home was node_modules of finished work. An install puts them back, but one that a
        // running agent, another copy or a tool still uses must stay, and nothing else may ever go.
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else { throw XCTSkip("\(python) is not available") }
        try FileManager.default.createDirectory(at: support.appendingPathComponent("home"), withIntermediateDirectories: true)
        // As a process names it: /private/var, where /var is a link.
        let home = URL(fileURLWithPath: String(cString: try XCTUnwrap(realpath(support.appendingPathComponent("home").path, nil))))
        func write(_ path: String, _ text: String = "x") throws {
            let file = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: false, encoding: .utf8)
        }
        func link(_ path: String, to target: String) throws {
            try write(path + ".parent")
            try FileManager.default.createSymbolicLink(
                atPath: home.appendingPathComponent(path).path, withDestinationPath: target)
        }
        func touch(_ paths: [String], _ arguments: [String]) throws {
            let touch = try Process.run(URL(fileURLWithPath: "/usr/bin/touch"), arguments: arguments + paths)
            touch.waitUntilExit()
            XCTAssertEqual(touch.terminationStatus, 0)
        }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: home.appendingPathComponent(path).path) }

        let copies = ["old", "changed", "committed", "with-submodule", "with-hook", "running", "linked", "middle",
                      "outer", "outer/worktrees/new", "old-and-next", "old-user", "used-by-old", "a-tool",
                      "next/worktrees/inner", "alias", "behind-alias", "behind-bridge",
                      "group/of-a-tool", "for-the-mac", "around", "around/worktrees/done", "unreadable",
                      "with-hooks-for-others", "around-hidden"]
        for copy in copies {
            try write("work/\(copy)/package.json")
            try write("work/\(copy)/src/deep/file.ts")
            try write("work/\(copy)/node_modules/@scope/package/index.js")
        }
        for copy in copies where !copy.contains("/worktrees/") { try write("work/\(copy)/.git/index") }
        // Node.js finds packages for "new" in "outer" too.
        try write("work/outer/worktrees/new/.git", "gitdir: \(home.path)/work/outer/.git/worktrees/new\n")
        // A worktree that is done, inside of a copy in use that has one of its packages there.
        try write("work/next/.git/index")
        try write("work/next/worktrees/inner/.git", "gitdir: \(home.path)/work/next/.git/worktrees/inner\n")
        try link("work/next/node_modules/shared", to: "../worktrees/inner/packages/shared")
        try write("work/with-submodule/vendor/part/.git", "gitdir: ../../.git/modules/part\n")
        try write("work/with-submodule/.git/modules/part/index")
        // A submodule of a worktree that lies inside of a clone: using it is using all three.
        try write("work/around/worktrees/done/.git", "gitdir: \(home.path)/work/around/.git/worktrees/done\n")
        try write("work/around/worktrees/done/vendor/part/.git",
                  "gitdir: \(home.path)/work/around/.git/worktrees/done/modules/part\n")
        try write("work/around/.git/worktrees/done/modules/part/index")
        // Nobody can tell if something changed in there.
        let unreadable = home.appendingPathComponent("work/unreadable/src/private").path
        try FileManager.default.createDirectory(atPath: unreadable, withIntermediateDirectories: true)
        defer { chmod(unreadable, 0o755) }
        try write("work/old/packages/next/package.json")
        try write("work/old/packages/part/package.json")
        try write("work/old/packages/part/node_modules/other/index.js")
        // "changed" uses the packages of "linked", which has one of its packages in "middle".
        try link("work/changed/app/node_modules", to: "../../linked/node_modules")
        try link("work/linked/node_modules/@scope/shared", to: "../../../middle/packages/shared")
        // It also uses a package of "alias", which is a link itself.
        try link("work/changed/lib", to: "../alias/node_modules/package/lib")
        try link("work/alias/node_modules/package", to: "../../behind-alias/packages/package")
        // And one through a link deep inside of its own packages, which nobody lists.
        try link("work/changed/shared", to: "node_modules/@scope/package/bridge")
        try link("work/changed/node_modules/@scope/package/bridge", to: "\(home.path)/work/behind-bridge/node_modules/@scope")
        // Nothing uses "old-user" any more, and nothing else needs "used-by-old". The tool is outside of all copies.
        try link("work/old-user/app/node_modules", to: "../../used-by-old/node_modules")
        try link("bin/tool", to: "../work/a-tool/node_modules/@scope/package/index.js")
        try link("bin/projects", to: "../work/group")
        // Its worktrees commit with this hook.
        try link("work/with-hook/.git/hooks/pre-commit", to: "../../node_modules/@scope/package/index.js")
        try link("work/old/.git/hooks", to: "../../with-hooks-for-others/node_modules/@scope/package")
        // Links that go in circles lead nowhere.
        try link("bin/circle", to: "around-it")
        try link("bin/around-it", to: "circle")
        // Git used a worktree today where nobody looks for one.
        try write("work/around-hidden/src/hidden/.git", "gitdir: \(home.path)/work/next/.git/worktrees/hidden\n")
        try write("work/next/.git/worktrees/hidden/index")
        // Nobody looks for a package in the source folder of another one, so it stays.
        try write("work/old/src/embedded/package.json")
        try write("work/old/src/embedded/node_modules/kept/index.js")
        // Links to and out of a copy that goes.
        try link("work/old/node_modules/elsewhere", to: "../../../downloads")
        try write("downloads/package.json")
        try write("downloads/node_modules/kept/index.js")
        // A Node.js inside a clone keeps its own npm.
        try write(".nvm/.git/HEAD")
        try write(".nvm/versions/node/v24/lib/node_modules/npm/package.json")
        // What a run that ended early left.
        try write(".remotecode-deleted/0/index.js")
        // One process works in "running", one in "next", and one in a folder whose name only starts like "old".
        let processes = support.appendingPathComponent("proc")
        for (pid, folder) in [("7", "work/running/src"), ("8", "work/old-and-next/src"), ("9", "work/next/src")] {
            let process = processes.appendingPathComponent(pid)
            try FileManager.default.createDirectory(at: process, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                atPath: process.appendingPathComponent("cwd").path,
                withDestinationPath: "\(home.path)/\(folder)")
        }
        // A folder of the Mac is mounted under its own path, and a copy there uses packages of the home.
        let workspace = home.deletingLastPathComponent().appendingPathComponent("a workspace")
        try FileManager.default.createDirectory(at: workspace.appendingPathComponent("app"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: workspace.appendingPathComponent("app/node_modules").path,
            withDestinationPath: "\(home.path)/work/for-the-mac/node_modules")
        try FileManager.default.createDirectory(at: processes.appendingPathComponent("self"), withIntermediateDirectories: true)
        let mounts = ["/", "/proc", home.path, workspace.path].map {
            "77 56 0:23 / \($0.replacingOccurrences(of: " ", with: "\\040")) rw,noatime - virtiofs share rw\n"
        }
        try mounts.joined().write(to: processes.appendingPathComponent("self/mountinfo"), atomically: true, encoding: .utf8)
        let everything = try FileManager.default.subpathsOfDirectory(atPath: home.path)
        try touch(everything.map { home.appendingPathComponent($0).path }, ["-h", "-t", "202001010000"])
        try touch([
            "work/changed/src/deep/file.ts", "work/committed/.git/index", "work/with-submodule/.git/modules/part/index",
            "work/outer/worktrees/new/src/deep/file.ts", "work/around/.git/worktrees/done/modules/part/index",
            "work/next/.git/worktrees/hidden/index",
        ].map { home.appendingPathComponent($0).path }, [])

        chmod(unreadable, 0)

        let script = try kitSource().appendingPathComponent("bin/clean-work-copies").path
        func clean(_ arguments: [String]) throws -> [String] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = arguments.first == "-c" ? arguments : [script] + arguments
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": home.path, "RC_PROC": processes.path,
                                   "PYTHONDONTWRITEBYTECODE": "1"]
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return text.split(separator: "\n").map(String.init)
        }

        XCTAssertEqual(try clean(["--dry-run"]).last, "27 work copies, 4 node_modules folders to delete")
        XCTAssertTrue(exists("work/old/node_modules") && exists("work/old/packages/part/node_modules"), "a dry run deletes nothing")

        XCTAssertEqual(try clean([]).last, "27 work copies, 4 node_modules folders deleted")
        let finished = ["old", "old-user", "used-by-old"]
        for copy in finished { XCTAssertFalse(exists("work/\(copy)/node_modules"), copy) }
        XCTAssertFalse(exists("work/old/packages/part/node_modules"))
        for kept in copies where !finished.contains(kept) {
            XCTAssertTrue(exists("work/\(kept)/node_modules/@scope/package/index.js"), kept)
        }
        XCTAssertTrue(exists("downloads/node_modules/kept/index.js"), "the target of a link in a deleted folder")
        XCTAssertTrue(exists("work/old/src/embedded/node_modules/kept/index.js"))
        XCTAssertTrue(exists(".nvm/versions/node/v24/lib/node_modules/npm/package.json"))
        XCTAssertFalse(exists(".remotecode-deleted"))
        chmod(unreadable, 0o755)
        let left = Set(try FileManager.default.subpathsOfDirectory(atPath: home.path))
        XCTAssertEqual(Set(everything).subtracting(left).filter { !$0.contains("node_modules") && !$0.contains("remotecode-deleted") }, [])

        // Deleting them was no change by the owner: the next run finds the copies as old as before. This time, after the
        // search, one folder of "old" and one node_modules of it become links. What they lead to and the links must stay.
        // Somebody goes on in "old-user" once its folder or the one it needs is gone, so the other one must stay.
        let again = ["work/old", "work/old/packages/part", "work/old/packages/next", "work/old-user", "work/used-by-old"]
        for folder in again { try write("\(folder)/node_modules/again/index.js") }
        try touch((again + again.map { $0 + "/node_modules" }).map { home.appendingPathComponent($0).path }, ["-t", "202001010000"])
        let swapped = try clean(["-c", """
            import importlib.machinery, importlib.util, os
            loader = importlib.machinery.SourceFileLoader("cleaner", "\(script)")
            cleaner = importlib.util.module_from_spec(importlib.util.spec_from_loader("cleaner", loader))
            loader.exec_module(cleaner)
            search, delete, packages = cleaner.changed, cleaner.delete, cleaner.HOME + "/work/old/packages/"
            def changed(copy):
                result = search(copy)
                if copy.root.endswith("/work/old"):
                    for folder, target in [("part", "/downloads"), ("next/node_modules", "/downloads/node_modules")]:
                        os.rename(packages + folder, packages + folder + ".moved")
                        os.symlink(cleaner.HOME + target, packages + folder)
                return result
            def delete_and_edit(folder, number):
                delete(folder, number)
                if "old-user" in folder or "used-by-old" in folder:
                    os.utime(cleaner.HOME + "/work/old-user/src/deep/file.ts")
            cleaner.changed, cleaner.delete, cleaner.sys.argv = changed, delete_and_edit, ["clean-work-copies"]
            cleaner.main()
            """])
        XCTAssertEqual(swapped.last, "27 work copies, 3 node_modules folders deleted")
        XCTAssertFalse(exists("work/unreadable/node_modules"), "it can be read by now, and nothing changed")
        XCTAssertNotEqual(exists("work/old-user/node_modules"), exists("work/used-by-old/node_modules"))
        XCTAssertTrue(exists("downloads/node_modules/kept/index.js"))
        XCTAssertTrue(exists("work/old/packages/next/node_modules/kept/index.js"), "the link itself")
        XCTAssertFalse(exists("work/old/node_modules"))
    }

    // MARK: - Input validation (runs the real scripts; refused before any Linux-only step)

    private func run(
        _ script: String,
        _ arguments: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval = 10
    ) throws -> (status: Int32, stderr: String) {
        let process = Process()
        // Each script's own shebang interpreter (sh for run-agent, bash for kill-agent).
        process.executableURL = URL(fileURLWithPath: script == "run-agent" ? "/bin/sh" : "/bin/bash")
        process.arguments = [try kitSource().appendingPathComponent("bin/\(script)").path] + arguments
        if let environment { process.environment = environment }
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            XCTFail("\(script) \(arguments) still running after \(timeout) s")
            exited.wait()
        }
        let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (process.terminationStatus, message)
    }

    func test_runAgent_failsInsteadOfReexecingForeverWhenItCannotLeadASession() throws {
        // run-agent re-execs under setsid when it does not lead a session. An
        // image without ps (procps), or a setsid that cannot help, used to make
        // every level re-exec again: thousands of processes in the shared VM
        // and the agent never ran. It must re-exec at most once, then fail.
        // macOS has no /proc, so run-agent never sees itself as a leader here.
        let bin = support.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let runID = AgentRunID().description

        // No ps and no setsid on PATH: the re-exec itself fails.
        let missing = try run("run-agent", [runID, "--", "/bin/echo", "AGENT-RAN"], environment: ["PATH": bin.path], timeout: 5)
        XCTAssertNotEqual(missing.status, 0)

        // A setsid that runs the command without a new session (the old loop).
        let fakeSetsid = bin.appendingPathComponent("setsid")
        try Data("#!/bin/sh\nshift\nexec \"$@\"\n".utf8).write(to: fakeSetsid)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSetsid.path)
        let looped = try run("run-agent", [runID, "--", "/bin/echo", "AGENT-RAN"], environment: ["PATH": bin.path], timeout: 5)
        XCTAssertEqual(looped.status, 71)
        XCTAssertTrue(looped.stderr.contains("cannot make the run a session leader"), looped.stderr)
    }

    func test_runAgent_refusesMalformedRunIDsAndArguments() throws {
        // The run id names the pid file and the lease path: it must never be a path.
        let valid = AgentRunID().description
        let refused: [[String]] = [
            [],
            ["", "--", "true"],
            ["../../../../etc/passwd-0000000000000", "--", "true"],
            [String(valid.dropLast()), "--", "true"],
            [String(valid.dropLast()) + "/", "--", "true"],
            [valid, "true"],
            [valid, "--"],
        ]
        for arguments in refused {
            let result = try run("run-agent", arguments)
            XCTAssertEqual(result.status, 64, "\(arguments)")
            XCTAssertTrue(result.stderr.contains("usage: run-agent"), "\(arguments)")
        }
    }

    func test_killAgent_refusesMalformedArguments() throws {
        let valid = AgentRunID().description
        let refused: [[String]] = [
            [],
            ["../../tmp/x-00000000000000000000000000000"],
            [valid, valid],
            ["--all", valid],
            ["--reap"],
            ["--reap", "not-a-run"],
        ]
        for arguments in refused {
            let result = try run("kill-agent", arguments)
            XCTAssertEqual(result.status, 64, "\(arguments)")
            XCTAssertTrue(result.stderr.contains("usage: kill-agent"), "\(arguments)")
        }
    }

    // MARK: - Live guest behaviour (RC_LIVE_DOCKER=1; throwaway rc-plana-spike-* container)

    private struct Docker {
        let executable: String
        let container: String

        @discardableResult
        func callAsFunction(_ arguments: [String]) throws -> (status: Int32, stdout: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            try process.run()
            let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return (process.terminationStatus, output)
        }

        /// `docker exec` as the guest user every run and kill-agent runs as.
        @discardableResult
        func guest(_ command: [String], env: [String: String] = [:], detached: Bool = false) throws -> (status: Int32, stdout: String) {
            var arguments = ["exec"] + (detached ? ["-d"] : []) + ["-u", BotComputerGuestSpec.agentUser]
            for (key, value) in env.sorted(by: { $0.key < $1.key }) { arguments += ["-e", "\(key)=\(value)"] }
            return try self(arguments + [container] + command)
        }

        /// Whether any process still carries the run's tag. Every tagged process
        /// belongs to the guest user, so this read is never permission-blind.
        func runIsAlive(_ run: String) throws -> Bool {
            let found = try guest(["sh", "-c", "grep -lsa 'RC_GUEST_RUN_ID=\(run)' /proc/[0-9]*/environ"]).stdout
            return !found.isEmpty
        }
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () throws -> Bool) rethrows -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try condition() { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return try condition()
    }

    /// Docker with the current desktop image, for one throwaway container.
    private func liveDocker(image: String) throws -> Docker {
        guard ProcessInfo.processInfo.environment["RC_LIVE_DOCKER"] == "1" else {
            throw XCTSkip("set RC_LIVE_DOCKER=1 to run the agent kit in a throwaway guest container")
        }
        let executable: String
        do {
            executable = try BotComputerDockerResolver.shared.resolveHealthyExecutable()
        } catch {
            throw XCTSkip("docker unavailable: \(error)")
        }
        let docker = Docker(executable: executable, container: "rc-plana-spike-kit-\(UUID().uuidString.prefix(8).lowercased())")
        guard try docker(["image", "inspect", image]).status == 0 else {
            throw XCTSkip("\(image) is not built on this Docker host")
        }
        return docker
    }

    func test_live_browserStartsAtItsFirstUse_andAnOpenTerminalIsNotUse() throws {
        // WHY: Chromium cost every running guest hundreds of MB, used or not.
        // The first browser tool must not notice that it was not running.
        let image = BotComputerGuestSpec.imageTag
        let docker = try liveDocker(image: image)
        let started = try docker([
            "run", "-d", "--rm", "--init", "--name", docker.container, "--shm-size", "1g",
            "--tmpfs", "\(BotComputerGuestSpec.guestUserHome):uid=1000,gid=1000,mode=0755,exec",
            "-e", "REMOTECODE_VIEWER_TOKEN=\(String(repeating: "a", count: 32))", image,
        ])
        defer { _ = try? docker(["rm", "-f", docker.container]) }
        guard started.status == 0 else { return XCTFail("could not start \(docker.container) from \(image)") }
        func browserProcesses() throws -> Int? {
            Int(try docker.guest(["pgrep", "-c", "chromium"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        XCTAssertTrue(try waitUntil(30) {
            try docker.guest(["sh", "-c", "grep -q ':2406 .* 0A ' /proc/net/tcp"]).status == 0 // 9222, listening
        }, "nothing waits for the first use of the browser")
        Thread.sleep(forTimeInterval: 5)
        XCTAssertEqual(try browserProcesses(), 0, "an unused guest runs no browser")

        XCTAssertEqual(try docker(["exec", "-d", docker.container] + BotComputerGuestSpec.terminalCommand()).status, 0)
        XCTAssertTrue(try waitUntil(5) { try docker.guest(["pgrep", "xterm"]).status == 0 })
        func execSessions() throws -> Int? {
            let output = try docker(["exec", docker.container] + BotComputerGuestService.GuestActivity.probeCommand).stdout
            return BotComputerGuestService.GuestActivity(probeOutput: Data(output.utf8))?.execSessions
        }
        XCTAssertEqual(try execSessions(), 0, "an open terminal window is not use")
        try docker.guest(["sleep", "300"], detached: true)
        XCTAssertEqual(try execSessions(), 1)

        let version = try docker.guest(["curl", "-fsS", "-m", "60", "http://127.0.0.1:9222/json/version"])
        XCTAssertEqual(version.status, 0, "the first connection must wait for the browser")
        XCTAssertTrue(version.stdout.contains("ws://127.0.0.1:9222/devtools/browser/"), version.stdout)
        XCTAssertGreaterThan(try XCTUnwrap(browserProcesses()), 0)
        XCTAssertEqual(try docker.guest(["curl", "-fsS", "-m", "5", "http://127.0.0.1:9222/json/version"]).status, 0,
                       "later connections reach the browser itself")
    }

    func test_live_killAgentAndLeaseReaper_endExactlyTheRunAndNothingElse() throws {
        // WHY: Stop, quit and a crashed Mac all rely on these scripts to end an
        // agent that outlives its `docker exec` client. A missed process keeps
        // spending the user's account inside the VM; a wrong one kills the
        // bot's desktop.
        let image = BotComputerGuestSpec.imageTag
        let docker = try liveDocker(image: image)
        try BotGuestAgentKit.materialize(appSupport: support)
        let started = try docker([
            // --init like every bot container: it reaps the orphaned reapers.
            "run", "-d", "--rm", "--init", "--name", docker.container, "--entrypoint", "sleep",
            "-v", "\(tools.path):\(BotComputerGuestSpec.agentKitMountPoint):ro", image, "infinity",
        ])
        defer { _ = try? docker(["rm", "-f", docker.container]) }
        guard started.status == 0 else { return XCTFail("could not start \(docker.container) from \(image)") }

        let leases = BotComputerGuestSpec.agentLeaseDirectory
        let runAgent = BotComputerGuestSpec.runAgentPath
        let killAgent = BotComputerGuestSpec.killAgentPath
        let fast = ["RC_AGENT_LEASE_MAX_AGE": "2", "RC_AGENT_REAP_INTERVAL": "1"]
        // The test bypasses the image entrypoint that normally prepares the home.
        // Fail setup explicitly rather than silently running the renewer in a root-owned directory.
        let setup = try docker(["exec", "-u", "0", docker.container, "sh", "-c",
            "mkdir -p \(leases) && chown remotecode:remotecode \(leases)"])
        XCTAssertEqual(setup.status, 0, "the guest must be able to renew its lease")

        // 1. Lease reaper. The Mac never renews `stale`. The `renewed`
        //    counter advances even when the bind mount's mtime stays fixed in 1970:
        //    the renewal itself must count, not cached filesystem metadata
        //    or its age against the guest clock.
        let stale = AgentRunID().description
        let renewed = AgentRunID().description
        let blocked = AgentRunID().description
        try docker.guest(["mkfifo", "\(leases)/\(blocked).lease"])
        try docker.guest(["sh", "-c", "i=0; while :; do i=$((i+1)); printf '%s\\n' $i > \(leases)/\(renewed).tmp; touch -d @1 \(leases)/\(renewed).tmp; mv \(leases)/\(renewed).tmp \(leases)/\(renewed).lease; sleep 0.3; done"], detached: true)
        try docker.guest([runAgent, stale, "--", "sleep", "300"], env: fast, detached: true)
        try docker.guest([runAgent, renewed, "--", "sleep", "300"], env: fast, detached: true)
        try docker.guest([runAgent, blocked, "--", "sleep", "300"], env: fast, detached: true)
        XCTAssertTrue(try waitUntil(5) {
            try docker.runIsAlive(stale) && docker.runIsAlive(renewed) && docker.runIsAlive(blocked)
        }, "runs never started")
        XCTAssertTrue(try waitUntil(15) { try !docker.runIsAlive(stale) }, "a run whose lease is never renewed must be reaped")
        XCTAssertTrue(try waitUntil(15) { try !docker.runIsAlive(blocked) }, "a FIFO must not prevent orphan cleanup")
        Thread.sleep(forTimeInterval: 3)
        XCTAssertTrue(try docker.runIsAlive(renewed), "a run whose lease keeps changing must survive")

        // 2. Stop is idempotent: the second kill finds nothing and still succeeds.
        XCTAssertEqual(try docker.guest([killAgent, renewed]).status, 0)
        XCTAssertFalse(try docker.runIsAlive(renewed))
        XCTAssertEqual(try docker.guest([killAgent, renewed]).status, 0)

        // 3. A run that ignores TERM is ended by KILL.
        let stubborn = AgentRunID().description
        try docker.guest([runAgent, stubborn, "--", "bash", "-c", "trap '' TERM; while :; do sleep 1; done"], detached: true)
        XCTAssertTrue(try waitUntil(5) { try docker.runIsAlive(stubborn) })
        let killStarted = Date()
        XCTAssertEqual(try docker.guest([killAgent, stubborn]).status, 0)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(killStarted), 1, "TERM is given 1 s before KILL")
        XCTAssertFalse(try docker.runIsAlive(stubborn))

        // 4. The launch sweep ends every run but not the desktop's untagged processes.
        let swept = AgentRunID().description
        try docker.guest(["sleep", "301"], detached: true)
        try docker.guest([runAgent, swept, "--", "sleep", "302"], detached: true)
        XCTAssertTrue(try waitUntil(5) { try docker.runIsAlive(swept) })
        XCTAssertEqual(try docker.guest([killAgent, "--all"]).status, 0)
        XCTAssertFalse(try docker.runIsAlive(swept))
        // The bracket keeps this probe's own command line from matching.
        let desktop = try docker.guest(["sh", "-c", "for f in /proc/[0-9]*/cmdline; do tr '\\0' ' ' < $f; echo; done | grep -c '^sleep 30[1] '"]).stdout
        XCTAssertEqual(desktop.trimmingCharacters(in: .whitespacesAndNewlines), "1", "an untagged process must survive kill-agent --all")
    }
}
