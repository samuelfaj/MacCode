import XCTest
@testable import AppShell
@testable import CoreModel

// Tests for SSHRemoteManagementCommand pure command builders.
// All classes are non-MainActor because SSHRemoteManagementCommand is a pure
// non-MainActor enum. No surface or router is needed.
//
// WHY these tests matter: the shell commands are sent verbatim to the remote
// host's POSIX sh. A missing quote, wrong flag order, or wrong operator
// (e.g. using rm without --) would silently corrupt or delete remote files.
// The tests pin the exact argv shape so regressions are caught before any
// live SSH session is needed.

final class SSHRemoteManagementShellQuoteTests: XCTestCase {

    // WHY: a plain ASCII path with no special characters must be wrapped in
    // single-quotes unchanged. If quoting alters a simple path the command
    // will fail to find the file.
    func testPlainPathIsWrappedInSingleQuotes() {
        let q = SSHRemoteManagementCommand.shellQuote("/srv/app/deploy")
        XCTAssertEqual(q, "'/srv/app/deploy'")
    }

    // WHY: paths with spaces are common (home directories on macOS remote hosts,
    // project names). Without quoting, the shell splits on whitespace and each
    // token is treated as a separate argument, breaking the command entirely.
    func testPathWithSpacesIsQuotedSafely() {
        let q = SSHRemoteManagementCommand.shellQuote("/home/user/my project/data")
        XCTAssertEqual(q, "'/home/user/my project/data'")
        // Verify no unquoted space reaches the shell
        XCTAssertFalse(q.contains("\" \""), "space must be inside single-quotes")
    }

    // WHY: a literal single-quote in a path (uncommon but valid on Linux) must
    // be escaped as '\'' (end-quote, literal-apostrophe, re-open-quote).
    // Without this, the shell misparses the command and may truncate or mangle
    // the path.
    func testSingleQuoteInPathIsEscaped() {
        let q = SSHRemoteManagementCommand.shellQuote("/tmp/it's here")
        XCTAssertEqual(q, "'/tmp/it'\\''s here'")
    }

    // WHY: dollar-sign, backtick, and exclamation can trigger variable
    // expansion, command substitution, or history expansion in some shells.
    // Single-quoting suppresses ALL of these, so the path reaches rm/mv/mkdir
    // verbatim. A regression to double-quoting would break this invariant.
    func testSpecialShellCharsAreNeutralizedBySingleQuoting() {
        let path = "/tmp/$HOME/`whoami`/!danger"
        let q = SSHRemoteManagementCommand.shellQuote(path)
        // Inside single quotes, no expansion occurs; the full original string
        // must appear literally between the outer quotes.
        XCTAssertTrue(q.hasPrefix("'"))
        XCTAssertTrue(q.hasSuffix("'"))
        // The content between outer quotes must contain the raw special chars
        let inner = String(q.dropFirst().dropLast())
        XCTAssertTrue(inner.contains("$HOME"))
        XCTAssertTrue(inner.contains("`whoami`"))
    }
}

final class SSHRemoteManagementMkdirTests: XCTestCase {

    private func profile(
        destination: String = "user@host.example",
        port: Int? = nil,
        identityFile: String? = nil,
        options: [String] = []
    ) -> SSHHostProfile {
        SSHHostProfile(label: "h", destination: destination, port: port,
                       identityFile: identityFile, options: options)
    }

    // WHY: mkdir -p must be the remote shell command so intermediate directories
    // are created atomically. A plain `mkdir` without -p fails if any ancestor
    // is missing, forcing the user to re-run for each level. Pinning "-p" catches
    // a flag regression.
    func testMkdirUsesRecursiveFlag() {
        let args = SSHRemoteManagementCommand.mkdirArguments(
            profile: profile(), path: "/srv/new/dir")
        // The last argv element is the shell command passed to "sh -c"; it must
        // include "mkdir -p".
        let cmd = args.last ?? ""
        XCTAssertTrue(cmd.contains("mkdir -p"), "recursive mkdir flag missing")
    }

    // WHY: the path passed to mkdir must be single-quoted so spaces and special
    // chars survive the remote shell. A bare path would be word-split on the
    // remote side.
    func testMkdirQuotesPathWithSpaces() {
        let args = SSHRemoteManagementCommand.mkdirArguments(
            profile: profile(), path: "/home/user/my folder")
        let cmd = args.last ?? ""
        XCTAssertTrue(cmd.contains("'/home/user/my folder'"),
                      "path with spaces must be single-quoted in remote command")
    }

    // WHY: ssh joins every element after the destination with spaces and the
    // remote shell re-parses the result. The remote command must be exactly one
    // quoted element; split elements make mkdir run without its path operand.
    func testMkdirArgvEndsWithOneQuotedShellCommand() {
        let args = SSHRemoteManagementCommand.mkdirArguments(
            profile: profile(), path: "/tmp/x")
        XCTAssertEqual(args.last, "sh -c 'mkdir -p '\\''/tmp/x'\\'''")
        XCTAssertEqual(args[args.count - 2], "user@host.example")
    }

    // WHY: port and identity options must be forwarded so management commands
    // work on non-default-port / key-authenticated hosts just like transfers do.
    func testMkdirForwardsPortAndIdentity() {
        let args = SSHRemoteManagementCommand.mkdirArguments(
            profile: profile(port: 2222, identityFile: "/home/k/.ssh/id_ed25519"),
            path: "/tmp/t")
        XCTAssertTrue(args.contains("-p"), "ssh port flag -p missing")
        let pIdx = args.firstIndex(of: "-p")!
        XCTAssertEqual(args[pIdx + 1], "2222")
        XCTAssertTrue(args.contains("-i"), "identity flag -i missing")
        let iIdx = args.firstIndex(of: "-i")!
        XCTAssertEqual(args[iIdx + 1], "/home/k/.ssh/id_ed25519")
    }
}

final class SSHRemoteManagementRenameTests: XCTestCase {

    private func profile(destination: String = "u@host") -> SSHHostProfile {
        SSHHostProfile(label: "h", destination: destination)
    }

    // WHY: rename must use `mv -- 'SRC' 'DST'`. The `--` sentinel ensures paths
    // starting with `-` are not treated as flags. Without it, a file named
    // `-rf` would be interpreted as flags by mv, causing data loss.
    func testRenameUsesMoveDashDash() {
        let args = SSHRemoteManagementCommand.renameArguments(
            profile: profile(), from: "/a/old.txt", to: "/a/new.txt")
        XCTAssertEqual(args.last,
                       "sh -c 'mv -- '\\''/a/old.txt'\\'' '\\''/a/new.txt'\\'''",
                       "rename script must be 'mv -- ' inside one quoted remote command")
    }

    // WHY: source must come before destination in the mv command; swapping them
    // would overwrite the source path with the destination (often absent), which
    // means silent data loss.
    func testRenameSourceBeforeDestination() {
        let args = SSHRemoteManagementCommand.renameArguments(
            profile: profile(), from: "/srv/a", to: "/srv/b")
        let cmd = args.last ?? ""
        let srcQuoted = SSHRemoteManagementCommand.shellQuote("/srv/a")
        let dstQuoted = SSHRemoteManagementCommand.shellQuote("/srv/b")
        let srcPos = cmd.range(of: srcQuoted)!.lowerBound
        let dstPos = cmd.range(of: dstQuoted)!.lowerBound
        XCTAssertLessThan(srcPos, dstPos,
                          "source path must appear before destination in mv command")
    }

    // WHY: both paths must be quoted; a space in either would split the argument
    // list and cause mv to receive wrong path counts.
    func testRenameQuotesBothPaths() {
        let args = SSHRemoteManagementCommand.renameArguments(
            profile: profile(), from: "/a/my file", to: "/b/new file")
        let cmd = args.last ?? ""
        XCTAssertTrue(cmd.contains("'/a/my file'"))
        XCTAssertTrue(cmd.contains("'/b/new file'"))
    }

    // WHY: argv must end with exactly one quoted remote command after the
    // destination, same contract as mkdir; extra elements are re-split by ssh.
    func testRenameArgvEndsWithOneQuotedShellCommand() {
        let args = SSHRemoteManagementCommand.renameArguments(
            profile: profile(), from: "/a", to: "/b")
        XCTAssertEqual(args.last, "sh -c 'mv -- '\\''/a'\\'' '\\''/b'\\'''")
        XCTAssertEqual(args[args.count - 2], "u@host")
    }
}

final class SSHRemoteManagementDeleteTests: XCTestCase {

    private func profile(destination: String = "u@host") -> SSHHostProfile {
        SSHHostProfile(label: "h", destination: destination)
    }

    // WHY: file deletion must use `rm -f -- 'PATH'`. The `-f` prevents rm from
    // prompting and returning non-zero on a missing target; `--` guards against
    // paths starting with `-`. Without `-f` the command fails silently on some
    // POSIX systems when the file is already gone.
    func testDeleteFileUsesRmForceDashDash() {
        let args = SSHRemoteManagementCommand.deleteArguments(
            profile: profile(), path: "/tmp/file.log", isDirectory: false)
        let cmd = args.last ?? ""
        XCTAssertEqual(cmd, "sh -c 'rm -f -- '\\''/tmp/file.log'\\'''",
                       "file delete must use 'rm -f -- ' (force, end-of-flags sentinel)")
        XCTAssertFalse(cmd.contains("-rf"), "file delete must NOT use -r")
    }

    // WHY: directory deletion needs `rm -rf -- 'PATH'` because rm without -r
    // fails on non-empty directories, leaving the user with a partial removal.
    // The `-f` suppresses errors on already-absent children. This test pins
    // the distinction so a copy-paste error (using file delete for a dir) is caught.
    func testDeleteDirectoryUsesRmRecursiveForceDashDash() {
        let args = SSHRemoteManagementCommand.deleteArguments(
            profile: profile(), path: "/srv/old_deploy", isDirectory: true)
        let cmd = args.last ?? ""
        XCTAssertEqual(cmd, "sh -c 'rm -rf -- '\\''/srv/old_deploy'\\'''",
                       "directory delete must use 'rm -rf -- '")
    }

    // WHY: the path must be quoted to survive spaces and special chars.
    func testDeleteQuotesPath() {
        let args = SSHRemoteManagementCommand.deleteArguments(
            profile: profile(), path: "/tmp/my logs/app.log", isDirectory: false)
        let cmd = args.last ?? ""
        XCTAssertTrue(cmd.contains("'/tmp/my logs/app.log'"),
                      "path with space must be single-quoted in delete command")
    }

    // WHY: argv must end with exactly one quoted remote command after the
    // destination, same contract as mkdir/rename; extra elements are re-split by ssh.
    func testDeleteArgvEndsWithOneQuotedShellCommand() {
        let args = SSHRemoteManagementCommand.deleteArguments(
            profile: profile(), path: "/x", isDirectory: false)
        XCTAssertEqual(args.last, "sh -c 'rm -f -- '\\''/x'\\'''")
        XCTAssertEqual(args[args.count - 2], "u@host")
    }

    // WHY: destination must be present in the command to ensure the right target
    // is addressed. Missing destination => rm runs locally on the router host.
    func testDeleteIncludesDestinationInArgv() {
        let args = SSHRemoteManagementCommand.deleteArguments(
            profile: profile(destination: "deploy@prod.example.com"),
            path: "/var/log/app.log",
            isDirectory: false)
        XCTAssertTrue(args.contains("deploy@prod.example.com"),
                      "remote destination must appear in ssh argv")
    }
}

// Runs the builders' argv the way ssh does: elements after the destination are
// joined with single spaces and the remote shell re-parses them. /bin/sh stands in
// for the remote shell, so these tests execute what the remote host would run.
final class SSHRemoteCommandExecutionTests: XCTestCase {
    private let destination = "u@host"

    private func profile() -> SSHHostProfile {
        SSHHostProfile(label: "h", destination: destination)
    }

    // WHY: resolvingSymlinksInPath makes `pwd` print the same path the test uses
    // (/var is a symlink to /private/var). The space in the name mirrors real
    // remote folder names and exercises quoting.
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ssh argv \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func runAsSshWould(_ argv: [String], destination: String, cwd: URL) throws -> (status: Int32, output: String) {
        let index = try XCTUnwrap(argv.firstIndex(of: destination))
        let remote = argv[(index + 1)...].joined(separator: " ")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", remote]
        process.currentDirectoryURL = cwd
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    // WHY: New Folder must create the folder. Before the fix the remote ran
    // `sh -c mkdir -p '...'`, so mkdir got no operand and created nothing. The
    // name has a space and an apostrophe to prove quoting survives the join.
    func testMkdirCreatesFolderWhoseNameHasSpaceAndApostrophe() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("it's a folder").path
        let argv = SSHRemoteManagementCommand.mkdirArguments(profile: profile(), path: target)
        let result = try runAsSshWould(argv, destination: destination, cwd: root)
        XCTAssertEqual(result.status, 0, result.output)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: target, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    // WHY: Rename must move the file. Before the fix `mv` got no operands, failed,
    // and the file kept its old name, so the user's rename did not happen.
    func testRenameMovesFileToNewName() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("old name.txt").path
        let new = root.appendingPathComponent("new's name.txt").path
        try "data".write(toFile: old, atomically: true, encoding: .utf8)
        let argv = SSHRemoteManagementCommand.renameArguments(profile: profile(), from: old, to: new)
        let result = try runAsSshWould(argv, destination: destination, cwd: root)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old))
        XCTAssertEqual(try String(contentsOfFile: new, encoding: .utf8), "data")
    }

    // WHY: Delete must remove the target. Before the fix `rm` got no path operand,
    // failed, and the entry stayed on the host. Covers both rm branches.
    func testDeleteRemovesDirectoryAndFile() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("old folder", isDirectory: true).path
        let file = root.appendingPathComponent("old file.log").path
        try FileManager.default.createDirectory(atPath: dir + "/nested", withIntermediateDirectories: true)
        try "x".write(toFile: file, atomically: true, encoding: .utf8)

        let dirArgv = SSHRemoteManagementCommand.deleteArguments(profile: profile(), path: dir, isDirectory: true)
        let dirResult = try runAsSshWould(dirArgv, destination: destination, cwd: root)
        XCTAssertEqual(dirResult.status, 0, dirResult.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir))

        let fileArgv = SSHRemoteManagementCommand.deleteArguments(profile: profile(), path: file, isDirectory: false)
        let fileResult = try runAsSshWould(fileArgv, destination: destination, cwd: root)
        XCTAssertEqual(fileResult.status, 0, fileResult.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
    }

    // WHY: Remote browsing must list the requested folder. Before the fix the
    // script's first line became the `-lc` argument and the rest ran with `p`
    // unset, so every listing fell back to the home directory.
    func testListingShowsRequestedFolderNotHome() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("listed folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "x".write(to: folder.appendingPathComponent("fixture file.txt"), atomically: true, encoding: .utf8)
        let argv = SSHRemoteManagementCommand.listingArguments(profile: profile(), path: folder.path)
        let result = try runAsSshWould(argv, destination: destination, cwd: root)
        XCTAssertEqual(result.status, 0, result.output)
        // A login shell may print profile output first; the parser skips lines not starting with "/".
        XCTAssertTrue(result.output.components(separatedBy: "\n").contains(folder.path), result.output)
        XCTAssertTrue(result.output.contains("fixture file.txt"))
        XCTAssertFalse(result.output.contains(NSHomeDirectory()))
    }

    // WHY: the user must see one ".." row to go up, and every hidden file once,
    // including names that start with two dots.
    func testListingShowsParentRowOnceAndKeepsHiddenFiles() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let bare = root.appendingPathComponent("bare", isDirectory: true)
        let folder = root.appendingPathComponent("hidden", isDirectory: true)
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = [".env", "..foo", "...", "plain.txt"]
        for name in files {
            try "x".write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        for (path, expected) in [(bare.path, [".."]), (folder.path, [".."] + files)] {
            let argv = SSHRemoteManagementCommand.listingArguments(profile: profile(), path: path)
            let result = try runAsSshWould(argv, destination: destination, cwd: root)
            XCTAssertEqual(result.status, 0, result.output)
            let names = result.output.components(separatedBy: "\n")
                .filter { $0.contains("\t") }
                .map { String($0.prefix { $0 != "\t" }) }
            XCTAssertEqual(names.sorted(), expected.sorted(), result.output)
        }
    }

    // WHY: ssh re-splits everything after the destination. Every builder must emit
    // exactly one remote element, or the remote command is cut at the first space.
    func testEveryBuilderSendsExactlyOneRemoteElement() throws {
        let p = profile()
        let argvs = [
            SSHRemoteManagementCommand.mkdirArguments(profile: p, path: "/a b"),
            SSHRemoteManagementCommand.renameArguments(profile: p, from: "/a b", to: "/c d"),
            SSHRemoteManagementCommand.deleteArguments(profile: p, path: "/a b", isDirectory: false),
            SSHRemoteManagementCommand.deleteArguments(profile: p, path: "/a b", isDirectory: true),
            SSHRemoteManagementCommand.listingArguments(profile: p, path: "/a b"),
        ]
        for argv in argvs {
            let index = try XCTUnwrap(argv.firstIndex(of: destination))
            XCTAssertEqual(argv.count - index - 1, 1, "\(argv)")
        }
    }
}
