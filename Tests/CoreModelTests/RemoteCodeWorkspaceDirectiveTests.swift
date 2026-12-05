import XCTest
@testable import CoreModel

final class RemoteCodeWorkspaceDirectiveTests: XCTestCase {
    private func workspace(_ name: String, _ cwd: String) -> Workspace {
        Workspace.empty(name: name, cwd: cwd)
    }

    func test_listsEachWorkspaceNameAndLocalPath() throws {
        let text = try XCTUnwrap(RemoteCodeWorkspaceDirective.render(workspaces: [
            workspace("jev-build", "/Users/me/dev/jev-build"),
            workspace("remote-code", "/Users/me/dev/remote-code"),
        ]))
        XCTAssertTrue(text.hasPrefix("<remote_code_workspaces>") && text.hasSuffix("</remote_code_workspaces>"), text)
        XCTAssertTrue(text.contains("- jev-build — /Users/me/dev/jev-build"), text)
        XCTAssertTrue(text.contains("- remote-code — /Users/me/dev/remote-code"), text)
        XCTAssertTrue(text.contains("call rc_workspace_list, rc_thread_list, rc_bot_list or rc_activity_list before searching the disk"), text)
    }

    func test_sortsByNameCaseInsensitivelyAndDedupesByPath() throws {
        let text = try XCTUnwrap(RemoteCodeWorkspaceDirective.render(workspaces: [
            workspace("beta", "/b"),
            workspace("Aardvark", "/a"),
            workspace("beta again", "/b"),
        ]))
        let entries = text.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }
        XCTAssertEqual(entries, ["- Aardvark — /a", "- beta — /b"], text)
    }

    func test_emptyOrPathlessWorkspacesRenderNothing() {
        XCTAssertNil(RemoteCodeWorkspaceDirective.render(workspaces: []))
        XCTAssertNil(RemoteCodeWorkspaceDirective.render(workspaces: [workspace("x", "  ")]))
    }

    func test_capsTheListAndCountsTheRest() throws {
        let workspaces = (0..<5).map { workspace("w\($0)", "/w\($0)") }
        let text = try XCTUnwrap(RemoteCodeWorkspaceDirective.render(workspaces: workspaces, limit: 3))
        XCTAssertTrue(text.contains("- w0 — /w0"), text)
        XCTAssertTrue(text.contains("- w2 — /w2"), text)
        XCTAssertFalse(text.contains("- w3 —"), text)
        XCTAssertTrue(text.contains("(+2 more; call rc_workspace_list)"), text)
    }
}
