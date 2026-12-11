import XCTest
@testable import AgentRuntime

/// The managed `docker` shim is the only way a container started by an agent
/// can be attributed to its thread. WHY: a missed label leaks a container
/// forever; a wrong rewrite breaks every docker command the agent runs.
final class DockerShimTests: XCTestCase {
    private var root: URL!
    private var shimDir: URL!
    private var realDir: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("docker-shim-\(UUID().uuidString)", isDirectory: true)
        shimDir = root.appendingPathComponent("bin", isDirectory: true)
        realDir = root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: shimDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)

        let shim = shimDir.appendingPathComponent("docker")
        try Data(AgentSkillInstaller.dockerShimScript().utf8).write(to: shim)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.path)

        let fake = realDir.appendingPathComponent("docker")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$@\"\n".utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func runShim(_ arguments: [String], marker: String? = "thread-1", scope: String = "/tmp/app scope") throws -> [String] {
        let process = Process()
        process.executableURL = shimDir.appendingPathComponent("docker")
        process.arguments = arguments
        var environment = [
            "PATH": "\(shimDir.path):\(realDir.path):/usr/bin:/bin",
            "RC_REMOTE_CODE_APP_SUPPORT_DIRECTORY": scope,
        ]
        if let marker { environment["RC_REMOTE_CODE_SUBAGENT_THREAD_ID"] = marker }
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: { $0.isNewline })
            .map(String.init)
    }

    private let labels = [
        "--label", "io.remotecode.thread=thread-1",
        "--label", "io.remotecode.scope=/tmp/app scope",
    ]

    func test_runInsertsLabelsAfterSubcommand() throws {
        let output = try runShim(["run", "-d", "--name", "x", "img"])
        XCTAssertEqual(output, ["run"] + labels + ["-d", "--name", "x", "img"])
    }

    func test_uppercaseThreadMarkerIsWrittenLowercase() throws {
        let output = try runShim(["run", "img"], marker: "ABCDEF00-1111-2222-3333-444455556666")
        XCTAssertEqual(output, [
            "run",
            "--label", "io.remotecode.thread=abcdef00-1111-2222-3333-444455556666",
            "--label", "io.remotecode.scope=/tmp/app scope",
            "img",
        ])
    }

    func test_createInsertsLabels() throws {
        let output = try runShim(["create", "img"])
        XCTAssertEqual(output, ["create"] + labels + ["img"])
    }

    func test_containerRunInsertsLabelsAfterCreateVerb() throws {
        let output = try runShim(["container", "run", "-it", "img", "sh"])
        XCTAssertEqual(output, ["container", "run"] + labels + ["-it", "img", "sh"])
    }

    func test_globalOptionsBeforeSubcommandAreSkipped() throws {
        let output = try runShim([
            "--context", "ctx", "-H", "host", "--config", "/cfg", "--log-level", "debug",
            "-D", "--tls", "run", "--name", "y", "img",
        ])
        XCTAssertEqual(
            output,
            ["--context", "ctx", "-H", "host", "--config", "/cfg", "--log-level", "debug",
             "-D", "--tls", "run"] + labels + ["--name", "y", "img"]
        )
    }

    func test_noMarkerLeavesArgsUntouched() throws {
        let output = try runShim(["run", "-d", "img"], marker: nil)
        XCTAssertEqual(output, ["run", "-d", "img"])
    }

    func test_nonCreateSubcommandsAreUntouched() throws {
        XCTAssertEqual(try runShim(["ps", "-a"]), ["ps", "-a"])
        XCTAssertEqual(try runShim(["compose", "up"]), ["compose", "up"])
        XCTAssertEqual(try runShim(["container", "ps"]), ["container", "ps"])
    }

    func test_installWritesShimAndNeverClobbersUserFile() throws {
        let installer = AgentSkillInstaller(homeDirectory: root)
        let link = try XCTUnwrap(installer.installDockerShim())
        XCTAssertEqual(link.lastPathComponent, "docker")
        let installed = try String(contentsOf: link, encoding: .utf8)
        XCTAssertTrue(installed.contains(AgentSkillInstaller.dockerShimMarker))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: link.path)[.posixPermissions] as? Int, 0o755)
        // Idempotent: our own file is rewritten.
        XCTAssertNoThrow(try installer.installDockerShim())

        let userFile = root.appendingPathComponent(".remote-code/bin/docker-real")
        try FileManager.default.removeItem(at: link)
        try Data("#!/bin/sh\necho user\n".utf8).write(to: link)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: link.path)
        XCTAssertNil(try installer.installDockerShim())
        XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "#!/bin/sh\necho user\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: userFile.path))
    }
}
