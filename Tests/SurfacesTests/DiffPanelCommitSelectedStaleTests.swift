import XCTest
@testable import Surfaces
import CoreModel
import GitTestSupport

/// WHY: "Commit Selected" must never commit a file the user did not check.
/// A checked file that another process committed or reverted leaves the change
/// list; the stale selection must not widen the commit to the whole tree.
@MainActor
final class DiffPanelCommitSelectedStaleTests: XCTestCase {

    private func waitUntil(_ desc: String, timeout: TimeInterval = 5, _ cond: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(cond(), "timed out waiting for: \(desc)")
    }

    func test_commitSelected_withOnlyStaleSelection_commitsNothing() throws {
        let repo = try GitRepoFixture(prefix: "rc2-commit-selected-stale")
        defer { repo.cleanup() }
        try repo.commit(files: [("a.txt", "orig\n"), ("b.txt", "orig\n")])
        try repo.writeUnstaged(file: "a.txt", content: "changed\n")
            .writeUnstaged(file: "b.txt", content: "changed\n")

        let vm = DiffPanelViewModel(cwd: repo.path)
        vm.reloadAll()
        waitUntil("both files listed") { !vm.isLoading && vm.summary.files.count == 2 }

        vm.selectedFiles = ["a.txt"]
        // a.txt is committed outside the panel (agent, terminal) after it was checked.
        try repo.commit(file: "a.txt", content: "changed\n", message: "outside")
        vm.reloadAll()
        waitUntil("a.txt gone from list") { !vm.isLoading && vm.summary.files.map(\.path) == ["b.txt"] }

        let headBefore = repo.shell(["git", "-C", repo.path, "rev-parse", "HEAD"])
        vm.commitMessage = "unrelated change"
        vm.commitSelected()
        waitUntil("commit attempt settled") { !vm.isBusy }

        XCTAssertEqual(repo.shell(["git", "-C", repo.path, "rev-parse", "HEAD"]), headBefore,
                       "a stale selection must not commit b.txt, which the user never checked")
        XCTAssertTrue(repo.shell(["git", "-C", repo.path, "diff", "--name-only"]).contains("b.txt"),
                      "b.txt must stay uncommitted")
        XCTAssertEqual(vm.lastError, L("The selected files have no changes to commit."))
        XCTAssertEqual(vm.commitMessage, "unrelated change", "the message stays in the composer")
    }
}
