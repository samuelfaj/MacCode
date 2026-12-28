import XCTest
import Foundation
import CoreModel
import SocketServer
import AppKit
import SwiftUI
@testable import AppShell

/// Drives the shipped `FilesViewModel` against the real file-edit session store and
/// workspace file service on a temporary directory. Unlike the routing-stub suites,
/// these tests assert what actually lands on disk, so a regression that only writes
/// the local draft (or renames only the tab) fails here.
@MainActor
final class FilesEditorPersistenceTests: XCTestCase {
    private var root: URL!
    private let service = WorkspaceFileService()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("files-persistence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        FileEditSessionStore.shared.resetForTests()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// `FilesViewModel.router` is weak, so the test must keep the router alive.
    private var router: DiskRouter?
    private var hostRevision = 4_242

    private func makeModel() -> FilesViewModel {
        let router = DiskRouter(root: root, service: service)
        self.router = router
        return FilesViewModel(
            surfaceID: SurfaceID(),
            workspaceID: WorkspaceID(),
            root: root.path,
            router: router
        )
    }

    func test_editingAndSavingWritesTheNewContentToDisk() async throws {
        let file = root.appendingPathComponent("main.swift")
        try "let value = 1\n".write(to: file, atomically: true, encoding: .utf8)

        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let entry = try XCTUnwrap(model.entries.first { $0.relativePath == "main.swift" })
        model.select(entry)
        XCTAssertEqual(model.draftText, "let value = 1\n")

        model.editorChanged("let value = 42\n")
        XCTAssertEqual(model.draftText, "let value = 42\n", "the binding must match typed text before a caret update redraws the editor")
        XCTAssertTrue(model.isDirty, "Save must be enabled on the first keystroke")

        await model.save()

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "let value = 42\n",
            "Save must persist the editor draft through the real edit session, not just clear the dirty flag")
        XCTAssertFalse(model.isDirty)
    }

    func test_aDeletedFileWithUnsavedTextCanBeSavedAgainOrClosed() async throws {
        // WHY: a branch switch can delete the file of a tab with unsaved text. Save and Don't Save both read the
        // file first and failed then, so the tab could only be closed together with the whole Files tab.
        let folder = root.appendingPathComponent("notes", isDirectory: true), file = folder.appendingPathComponent("plan.md")
        let model = makeModel()
        defer { model.close() }
        func openAndType() async throws -> FileEntry {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "base".write(to: file, atomically: true, encoding: .utf8)
            model.loadDirectory("notes")
            let entry = try XCTUnwrap(model.entries.first { $0.name == "plan.md" })
            model.select(entry)
            model.editorChanged("typed")
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(FileEditSessionStore.shared.unsavedFiles(surfaceID: model.surfaceID), ["notes/plan.md"])
            return entry
        }

        let saved = try await openAndType()
        try FileManager.default.removeItem(at: file)
        await model.saveThenClose(saved)
        XCTAssertEqual(try? String(contentsOf: file, encoding: .utf8), "typed", "Save writes the file again")
        XCTAssertTrue(model.openTabs.isEmpty, model.saveError ?? "")
        for tab in model.openTabs { model.closeTab(tab) }

        let dropped = try await openAndType()
        try FileManager.default.removeItem(at: folder)
        model.conflictActive = true // it was changed before it was deleted
        model.closeWithoutSaving(dropped)
        XCTAssertTrue(model.openTabs.isEmpty, "Don't Save closes the tab: there is no saved text to go back to")
        XCTAssertNil(model.errorText)
        XCTAssertFalse(model.isDirty || model.conflictActive)
        XCTAssertEqual(FileEditSessionStore.shared.unsavedFiles(surfaceID: model.surfaceID), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func test_newFileLandsOnDiskAndOpensAnEditableTab() async throws {
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")

        await model.createFile(named: "Notes.txt")

        let onDisk = root.appendingPathComponent("Notes.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: onDisk.path),
            "the explorer New File action must create the file in the workspace")
        XCTAssertEqual(model.selectedPath, "Notes.txt")
        XCTAssertEqual(model.openTabs.map(\.relativePath), ["Notes.txt"],
            "the created file must open in an editor tab")
    }

    func test_failedPatchPreservesDraftAndSaveRetriesBeforeWriting() async throws {
        let file = root.appendingPathComponent("a.swift")
        try "original".write(to: file, atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        model.select(try XCTUnwrap(model.entries.first))
        router?.rejectPatches = true
        model.editorChanged("edited")
        await model.save()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(model.draftText, "edited")
        XCTAssertTrue(model.isDirty)
        XCTAssertNotNil(model.saveError)
        XCTAssertNil(model.errorText, "a patch error must leave the editor visible")
        XCTAssertEqual(router?.saveCount, 0, "Save must not write the old host text after a patch failure")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
        router?.rejectPatches = false
        await model.save()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "edited")
        XCTAssertNil(model.saveError)
        XCTAssertFalse(model.isDirty)
    }

    func test_switchingFilesImmediatelyKeepsBufferedTypingInItsOwnFile() async throws {
        try "first".write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        try "second".write(to: root.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let a = try XCTUnwrap(model.entries.first { $0.relativePath == "a.swift" })
        let b = try XCTUnwrap(model.entries.first { $0.relativePath == "b.swift" })
        model.select(a)
        model.editorChanged("first edited")
        model.select(b)
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        XCTAssertEqual(model.draftText, "second", "a pending patch must never enter the next file")
        model.select(a)
        XCTAssertEqual(model.draftText, "first edited")
        await model.save()
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.swift"), encoding: .utf8), "first edited")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("b.swift"), encoding: .utf8), "second")
    }

    func test_discardAndTypingBackToOriginalCancelBufferedEdits() throws {
        try "original".write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        model.select(try XCTUnwrap(model.entries.first))
        model.editorChanged("discard me")
        model.discard()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        XCTAssertEqual(model.draftText, "original")
        XCTAssertFalse(model.isDirty)
        model.editorChanged("temporary")
        model.editorChanged("original")
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        XCTAssertEqual(model.draftText, "original")
        XCTAssertFalse(model.isDirty)
    }

    func test_hostedEditorPreservesContinuousTypingAcrossSwiftUIUpdatesAndSaveReopen() async throws {
        let file = root.appendingPathComponent("main.swift")
        try "let café = \"🧑🏽‍💻\"\n".write(to: file, atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let entry = try XCTUnwrap(model.entries.first { $0.relativePath == "main.swift" })
        model.select(entry)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: HostedFileEditor(model: model))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func findEditor(_ view: NSView) -> CodeEditorTextView? {
            if let editor = view as? CodeEditorTextView { return editor }
            return view.subviews.lazy.compactMap(findEditor).first
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let editor = try XCTUnwrap(findEditor(host))
        window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        let initial = editor.string
        var typed = ""
        for character in "// edição 日本語" {
            let value = String(character)
            typed += value
            editor.insertText(value, replacementRange: NSRange(location: NSNotFound, length: 0))
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            XCTAssertEqual(editor.string, initial + typed, "rendering the latest caret must never replay an older model draft")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: editor.string.utf16.count, length: 0))
            XCTAssertEqual(model.draftText, editor.string)
        }
        await model.save()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), initial + typed)
        model.loadFile(entry)
        XCTAssertEqual(model.draftText, initial + typed, "reopening must read the text persisted by the hosted editor")
        try "other".write(to: root.appendingPathComponent("other.swift"), atomically: true, encoding: .utf8)
        model.loadDirectory("")
        model.select(try XCTUnwrap(model.entries.first { $0.relativePath == "other.swift" }))
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(editor.string, "other")
        let line = (editor.string as NSString).substring(to: editor.selectedRange().location)
            .components(separatedBy: "\n").count
        // The caret is published on a later main-queue turn; yield so that turn runs.
        let caretDeadline = Date().addingTimeInterval(2)
        while model.caretLine != line, Date() < caretDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(model.caretLine, line, "status bar caret must describe the newly shown file, not the previous one")
        XCTAssertFalse(editor.undoManager?.canUndo ?? false, "a reused editor must never apply the previous file's undo history to this file")

        // VS Code keeps each open model's undo stack: an unsaved edit survives a round trip.
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        XCTAssertTrue(editor.undoManager?.canUndo ?? false)
        model.select(entry)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(editor.string, initial + typed)
        model.select(try XCTUnwrap(model.entries.first { $0.relativePath == "other.swift" }))
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(editor.string, "other!")
        XCTAssertTrue(editor.undoManager?.canUndo ?? false, "returning to a dirty file must restore its undo stack")
        editor.undo(nil)  // Cmd+Z responder action
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(editor.string, "other", "returning to a dirty file must keep its own undo history")
        XCTAssertEqual(model.draftText, "other")
    }

    func test_discardWithinTypingDebounceDoesNotReapplyDiscardedText() throws {
        let file = root.appendingPathComponent("main.swift")
        try "original".write(to: file, atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        model.select(try XCTUnwrap(model.entries.first { $0.relativePath == "main.swift" }))
        model.editorChanged("discard me")
        model.discard()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(model.draftText, "original", "discard must cancel buffered typing as well as the host draft")
        XCTAssertFalse(model.isDirty)
    }

    func test_typingPublishesDraftBeforeAnyCaretDrivenViewUpdate() throws {
        let file = root.appendingPathComponent("main.swift")
        try "let value = 1\n".write(to: file, atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        model.select(try XCTUnwrap(model.entries.first { $0.relativePath == "main.swift" }))

        model.editorChanged("let value = 12\n")

        XCTAssertEqual(model.draftText, "let value = 12\n",
            "the real editor callback must update the text read by SwiftUI without waiting for the patch debounce")
        XCTAssertTrue(model.isDirty, "Save and tab-close must see unsaved typing immediately")
    }

    func test_saveImmediatelyAfterTypingPersistsFinalKeystroke() async throws {
        let file = root.appendingPathComponent("main.swift")
        try "old".write(to: file, atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        model.select(try XCTUnwrap(model.entries.first { $0.relativePath == "main.swift" }))

        model.editorChanged("new 🧑🏽‍💻")
        await model.save()

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "new 🧑🏽‍💻",
            "Cmd+S must flush the final local edit, not save the pre-debounce session")
        XCTAssertEqual(model.draftText, "new 🧑🏽‍💻")
        XCTAssertFalse(model.isDirty)
    }

    func test_remotePatchOnCleanEditorAppliesWithoutConflict() throws {
        // WHY: another device's patch arrives with dirty=true because the host draft differs from disk.
        // A Mac editor with no unsynced local edits must take the remote text silently. Reading the
        // host dirty flag as local dirtiness raised the conflict banner and kept the stale text.
        try "base".write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        let router = DiskRouter(root: root, service: service)
        self.router = router
        let model = FilesViewModel(surfaceID: SurfaceID(), workspaceID: WorkspaceID(), root: root.path, router: router)
        defer { model.close() }
        model.loadDirectory("")
        model.select(try XCTUnwrap(model.entries.first { $0.relativePath == "a.swift" }))
        XCTAssertEqual(model.draftText, "base")

        model.applyEditPayload([
            "draft_revision": .number(2),
            "dirty": .bool(true),
            "path": .string("a.swift"),
            "content": .string("NEW base"),
        ], remote: true)

        XCTAssertFalse(model.remoteEditConflict, "a remote dirty flag on a clean editor must not raise the conflict banner")
        XCTAssertEqual(model.draftText, "NEW base", "the remote text must replace the clean editor")
    }

    func test_remotePatchOnGenuinelyDirtyEditorStillRaisesConflict() throws {
        // WHY: the data-loss guard. The clean-editor fix must not let a remote version overwrite
        // typing the user has not synced yet; that text must stay and the remote copy must be parked.
        try "base".write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        let router = DiskRouter(root: root, service: service)
        self.router = router
        let model = FilesViewModel(surfaceID: SurfaceID(), workspaceID: WorkspaceID(), root: root.path, router: router)
        defer { model.close() }
        model.loadDirectory("")
        model.select(try XCTUnwrap(model.entries.first { $0.relativePath == "a.swift" }))
        model.editorChanged("local typed")

        model.applyEditPayload([
            "draft_revision": .number(2),
            "dirty": .bool(true),
            "path": .string("a.swift"),
            "content": .string("remote version"),
        ], remote: true)

        XCTAssertTrue(model.remoteEditConflict, "unsynced local typing must keep the conflict banner")
        XCTAssertEqual(model.draftText, "local typed", "unsynced local typing must not be replaced by the remote text")
    }

    /// WHY: a paired iPhone can edit the file the Mac user is typing in. The typing debounce used to
    /// measure the local edit against the old text and send it with the iPhone's revision: "base!" became
    /// "NEW !base", the banner that promises the local edits are preserved vanished, and Save wrote that
    /// text to disk. Neither side may change until the user picks one, and "Keep Editing" picks this Mac.
    func test_remoteConflict_keepsDraftAndBannerUntilTheUserKeepsEditing() async throws {
        let (model, session) = try openFileSharedWithPhone()
        defer { model.close() }
        model.editorChanged("base!")
        try patchFromPhone(session, revision: 1, inserting: "NEW ")
        await waitUntil("the conflict banner") { model.remoteEditConflict }
        await waitPastTypingDebounce()

        XCTAssertEqual(model.draftText, "base!", "the local draft must stay exactly as typed")
        XCTAssertTrue(model.remoteEditConflict, "the banner must stay until the user decides")
        XCTAssertEqual(hostDraft(session), "NEW base", "the iPhone's text must not be patched with offsets of the old text")

        model.editorChanged("base!!")
        await model.save()
        XCTAssertEqual(model.draftText, "base!!")
        XCTAssertTrue(model.remoteEditConflict)
        XCTAssertEqual(model.saveError, L("Remote changes held -- local edits preserved"), "a Save that waits for the user's decision must say so")
        XCTAssertEqual(try textOnDisk("a.swift"), "base", "Save must not write a text the user has not chosen")

        model.dismissRemoteEditConflict()
        XCTAssertEqual(hostDraft(session), "base!!", "Keep Editing sends the whole local draft, not a garbled merge")
        XCTAssertNil(model.saveError, "the decision answers the Save that waited for it")
        await model.save()
        XCTAssertEqual(try textOnDisk("a.swift"), "base!!")
        XCTAssertFalse(model.isDirty)
    }

    /// WHY: the iPhone saves and reopens the file while the Mac user is still deciding. Those events name
    /// no device, so they looked like this Mac's own echo and cleared the banner without a decision.
    /// "Load Remote" then has to drop the held typing, or the next Save puts it over the loaded text.
    func test_remoteConflict_staysOpenWhenThePhoneSaves_andLoadRemoteDropsTheDraft() async throws {
        let (model, session) = try openFileSharedWithPhone()
        defer { model.close() }
        model.editorChanged("base!")
        try patchFromPhone(session, revision: 1, inserting: "NEW ")
        await waitUntil("the conflict banner") { model.remoteEditConflict }

        let received = model.eventReceiveCountForTests
        _ = try await FileEditSessionStore.shared.save(sessionID: session)
        _ = try openOnHost(model)
        await waitUntil("the iPhone's save and reopen events") { model.eventReceiveCountForTests >= received + 2 }

        XCTAssertEqual(model.draftText, "base!")
        XCTAssertTrue(model.remoteEditConflict, "only the user may close the conflict")
        XCTAssertTrue(model.isDirty, "the local draft is still unsaved")
        XCTAssertTrue(model.hasUnsavedTab, "closing the pane must still ask")
        await model.save()
        XCTAssertEqual(model.saveError, L("Remote changes held -- local edits preserved"))

        model.loadRemoteEdit()
        XCTAssertEqual(model.draftText, "NEW base")
        XCTAssertNil(model.saveError, "the decision answers the Save that waited for it")
        XCTAssertFalse(model.isDirty, "the iPhone already saved the loaded version")
        await model.save()
        XCTAssertEqual(try textOnDisk("a.swift"), "NEW base", "the dropped typing must not come back")
    }

    /// WHY: the user saves, types on, and the iPhone edits before the reply to that save arrives. The reply
    /// is older than the iPhone's edit: taking it closed the banner and put the old revision back.
    func test_remoteConflict_staysOpenWhenAnEarlierSaveReplies() async throws {
        let (model, session) = try openFileSharedWithPhone()
        defer { model.close() }
        let router = try XCTUnwrap(router)
        router.holdsSaveReplies = true
        model.editorChanged("base!")
        let saving = Task { await model.save() }
        await waitForHeldSave(router)
        model.editorChanged("base!!")
        try patchFromPhone(session, revision: 2, inserting: "NEW ")
        await waitUntil("the conflict banner") { model.remoteEditConflict }
        router.releaseHeldSave()
        await saving.value

        XCTAssertTrue(model.remoteEditConflict, "only the user may close the conflict")
        XCTAssertEqual(model.draftText, "base!!")
        router.holdsSaveReplies = false
        model.dismissRemoteEditConflict()
        await model.save()
        XCTAssertEqual(try textOnDisk("a.swift"), "base!!", "the kept draft must still reach the disk")
    }

    /// WHY: opening another file on the iPhone also switches the Mac's tab. An unresolved conflict must
    /// not show over the other file, and must be there again, with the iPhone's latest text, on return.
    func test_remoteConflict_staysWithItsFileAcrossATabSwitch() async throws {
        let (model, session) = try openFileSharedWithPhone()
        defer { model.close() }
        let shared = try XCTUnwrap(model.selectedEntry)
        let photo = try XCTUnwrap(model.entries.first { $0.relativePath == "photo.png" })
        model.editorChanged("base!")
        try patchFromPhone(session, revision: 1, inserting: "NEW ")
        await waitUntil("the conflict banner") { model.remoteEditConflict }
        await model.save()
        XCTAssertNotNil(model.saveError)

        model.select(photo)
        XCTAssertFalse(model.remoteEditConflict, "the picture has no conflict")
        XCTAssertNil(model.saveError, "Retry would save the other file")
        XCTAssertEqual(hostDraft(session), "NEW base", "leaving the file must not send the undecided draft")
        try patchFromPhone(session, revision: 2, inserting: "EVEN ")

        // The iPhone saved, so the host lists the file as clean while more tabs than the limit open.
        model.dirtyPaths = []
        for number in 1...23 {
            try "text".write(to: root.appendingPathComponent("\(number).txt"), atomically: true, encoding: .utf8)
            model.select(try XCTUnwrap(FileEntry.placeholder(relativePath: "\(number).txt", root: root.path)))
        }
        XCTAssertTrue(model.hasUnsavedTab, "closing the pane must still ask")

        model.select(shared)
        XCTAssertEqual(model.draftText, "base!")
        XCTAssertTrue(model.remoteEditConflict, "the undecided conflict must come back with its file")
        model.loadRemoteEdit()
        XCTAssertEqual(model.draftText, "EVEN NEW base", "Load Remote must load the iPhone's latest text")
    }

    /// WHY: when the next file did not open, the shared file stayed active without its held typing. The
    /// iPhone's next save then marked it clean, and going back showed the iPhone's text without a question.
    func test_remoteConflict_comesBackAfterAFileThatDoesNotOpen() async throws {
        let (model, session) = try openFileSharedWithPhone()
        defer { model.close() }
        let shared = try XCTUnwrap(model.selectedEntry)
        model.editorChanged("base!")
        try patchFromPhone(session, revision: 1, inserting: "NEW ")
        await waitUntil("the conflict banner") { model.remoteEditConflict }
        await model.save()

        model.select(try XCTUnwrap(FileEntry.placeholder(relativePath: "gone.swift", root: root.path)))
        XCTAssertNotNil(model.errorText, "a tab whose file was deleted does not open")
        XCTAssertFalse(model.remoteEditConflict, "the deleted file has no conflict")
        XCTAssertNil(model.saveError, "Retry would save the shared file from under the deleted one")
        let received = model.eventReceiveCountForTests
        _ = try await FileEditSessionStore.shared.save(sessionID: session)
        await waitUntil("the iPhone's save event") { model.eventReceiveCountForTests > received }

        model.select(shared)
        XCTAssertEqual(model.draftText, "base!")
        XCTAssertTrue(model.remoteEditConflict, "the undecided conflict must come back with its file")
        XCTAssertTrue(model.hasUnsavedTab)
    }

    /// WHY: a breadcrumb selects the folder while the shared file stays open. After the iPhone's save the host lists
    /// nothing as unsaved; the held typing must still count, or going back to the file drops it.
    func test_remoteConflict_staysWhileAFolderIsSelected() async throws {
        let (model, session) = try openFileSharedWithPhone()
        defer { model.close() }
        let shared = try XCTUnwrap(model.selectedEntry)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        model.loadDirectory("")
        model.editorChanged("base!")
        try patchFromPhone(session, revision: 1, inserting: "NEW ")
        await waitUntil("the conflict banner") { model.remoteEditConflict }

        model.reveal(relativePath: "sub")
        XCTAssertEqual(model.selectedPath, "sub")
        _ = try await FileEditSessionStore.shared.save(sessionID: session)
        await receiveHostState(model, dirtyPaths: [])
        model.select(shared)

        XCTAssertEqual(model.draftText, "base!")
        XCTAssertTrue(model.remoteEditConflict, "only the user may close the conflict")
        XCTAssertTrue(model.hasUnsavedTab)
    }

    /// WHY: once the iPhone's text equals what the Mac user typed there is nothing to decide. A draft still
    /// held after that would raise the banner on the iPhone's next keystroke, over no local edit at all.
    func test_remoteConflict_endsWhenBothSidesHaveTheSameText() async throws {
        let (model, session) = try openFileSharedWithPhone()
        defer { model.close() }
        model.editorChanged("AB base")
        try patchFromPhone(session, revision: 1, inserting: "B ")
        await waitUntil("the conflict banner") { model.remoteEditConflict }
        await waitPastTypingDebounce()
        await model.save()
        XCTAssertNotNil(model.saveError)

        try patchFromPhone(session, revision: 2, inserting: "A")
        await waitUntil("the banner to close") { !model.remoteEditConflict }
        XCTAssertNil(model.saveError, "nothing is held any more")
        try patchFromPhone(session, revision: 3, inserting: "Z")
        await waitUntil("the iPhone's next edit") { model.draftText == "ZAB base" }
        XCTAssertFalse(model.remoteEditConflict, "there is no local edit to protect")
    }

    /// WHY: Discard answers the conflict as well. The message of the Save that waited for it stayed on
    /// screen, with a Retry for text that is gone.
    func test_remoteConflict_endsWithDiscard() async throws {
        let (model, session) = try openFileSharedWithPhone()
        defer { model.close() }
        model.editorChanged("base!")
        try patchFromPhone(session, revision: 1, inserting: "NEW ")
        await waitUntil("the conflict banner") { model.remoteEditConflict }
        await model.save()
        XCTAssertNotNil(model.saveError)

        model.discard()
        XCTAssertFalse(model.remoteEditConflict)
        XCTAssertNil(model.saveError)
        XCTAssertEqual(model.draftText, "base", "Discard goes back to the saved file")
        XCTAssertEqual(hostDraft(session), "base")
        XCTAssertFalse(model.hasUnsavedTab)
    }

    /// Opens a.swift ("base") on the Mac and returns the host session a paired iPhone shares with it.
    private func openFileSharedWithPhone() throws -> (model: FilesViewModel, session: String) {
        try "base".write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: root.appendingPathComponent("photo.png"))
        let model = makeModel()
        model.loadDirectory("")
        model.select(try XCTUnwrap(model.entries.first { $0.relativePath == "a.swift" }))
        return (model, try openOnHost(model))
    }

    private func openOnHost(_ model: FilesViewModel) throws -> String {
        let opened = try FileEditSessionStore.shared.open(
            surfaceID: model.surfaceID, workspaceID: try XCTUnwrap(router).workspaceID, root: root.path, path: "a.swift")
        return try XCTUnwrap(opened.objectValue?["session_id"]?.stringValue)
    }

    private func patchFromPhone(_ session: String, revision: Int, inserting text: String) throws {
        _ = try FileEditSessionStore.shared.applyPatch(
            sessionID: session, baseDraftRevision: revision, rangeLocation: 0, rangeLength: 0,
            replacement: text, deviceID: "ios-local")
    }

    private func hostDraft(_ session: String) -> String? {
        FileEditSessionStore.shared.session(sessionID: session)?.objectValue?["content"]?.stringValue
    }

    private func textOnDisk(_ name: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
    }

    /// Run-loop timers fire in due order, so the typing debounce (0.15 s) has fired once this one has.
    private func waitPastTypingDebounce() async {
        let fired = expectation(description: "a timer due after the typing debounce")
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { _ in fired.fulfill() }
        await fulfillment(of: [fired], timeout: 5)
    }

    func test_switchingFilesWithinTypingDebounceKeepsEachDraftInItsOwnSession() async throws {
        try "first".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "second".write(to: root.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let first = try XCTUnwrap(model.entries.first { $0.relativePath == "a.txt" })
        let second = try XCTUnwrap(model.entries.first { $0.relativePath == "b.txt" })
        model.select(first)
        model.editorChanged("edited first")
        model.select(second)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(model.draftText, "second", "a timer for the old file must never patch the newly selected file")
        model.select(first)
        XCTAssertEqual(model.draftText, "edited first")
        await model.save()
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "edited first")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("b.txt"), encoding: .utf8), "second")
    }

    /// A save can stay suspended (per-root mutation gate, slow volume) while the user
    /// opens another file. When it finishes it must not put the saved file's session
    /// and text into the editor that now shows the other file: the user would see the
    /// wrong text under the other file's name, and the next Save would write that
    /// file's edits into the saved one.
    func test_saveFinishingAfterAnotherFileOpensKeepsEachFileInItsOwnSession() async throws {
        try "first".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "second".write(to: root.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let first = try XCTUnwrap(model.entries.first { $0.relativePath == "a.txt" })
        let second = try XCTUnwrap(model.entries.first { $0.relativePath == "b.txt" })
        model.select(first)
        model.editorChanged("edited first")

        let router = try XCTUnwrap(router)
        router.holdsSaves = true
        let saving = Task { await model.save() }
        await waitForHeldSave(router)
        model.select(second)
        XCTAssertEqual(model.draftText, "second")
        router.releaseHeldSave()
        await saving.value

        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "edited first")
        XCTAssertEqual(model.draftText, "second", "the open file keeps its own text")
        XCTAssertFalse(model.isTabDirty(first), "the saved file's tab is clean")
        try "changed on disk".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        model.select(first)
        XCTAssertEqual(model.draftText, "changed on disk", "reopening the saved file reads the disk, not the save-time session")
        model.select(second)

        router.holdsSaves = false
        model.editorChanged("edited second")
        await model.save()
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("b.txt"), encoding: .utf8), "edited second",
            "edits to the open file are saved into that file")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "changed on disk",
            "the earlier saved file is not overwritten by the other file's edits")
    }

    /// Typing that reaches the saved file's session after the disk write but before
    /// the reply arrives must stay as that file's unsaved draft, not be dropped
    /// with the saved file's cache entry and session.
    func test_editsAfterTheWriteStayUnsavedWhenTheReplyArrivesForAFileNoLongerOpen() async throws {
        try "first".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "second".write(to: root.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let first = try XCTUnwrap(model.entries.first { $0.relativePath == "a.txt" })
        let second = try XCTUnwrap(model.entries.first { $0.relativePath == "b.txt" })
        model.select(first)
        model.editorChanged("edited first")

        let router = try XCTUnwrap(router)
        router.holdsSaveReplies = true
        let saving = Task { await model.save() }
        await waitForHeldSave(router)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "edited first")
        model.editorChanged("edited first, more")
        model.select(second)
        router.releaseHeldSave()
        await saving.value

        XCTAssertEqual(model.draftText, "second")
        XCTAssertTrue(model.isTabDirty(first), "the newer text is still unsaved")
        router.holdsSaveReplies = false
        model.select(first)
        XCTAssertEqual(model.draftText, "edited first, more", "the newer text was not dropped")
        await model.save()
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "edited first, more")
    }

    /// "Save Changes Before Closing?" closes the tab only when that file saved. A
    /// failed save must keep the tab and its unsaved draft even if another, clean
    /// file became active while the save ran.
    func test_saveThenCloseKeepsTheTabWhenItsSaveFailsAfterAnotherCleanFileOpens() async throws {
        try "first".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "second".write(to: root.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let first = try XCTUnwrap(model.entries.first { $0.relativePath == "a.txt" })
        let second = try XCTUnwrap(model.entries.first { $0.relativePath == "b.txt" })
        model.select(first)
        model.editorChanged("edited first")

        let router = try XCTUnwrap(router)
        router.holdsSaves = true
        router.failsSaves = true
        let closing = Task { await model.saveThenClose(first) }
        await waitForHeldSave(router)
        model.select(second)
        router.releaseHeldSave()
        await closing.value

        XCTAssertFalse(model.isDirty, "precondition: the open file is clean")
        XCTAssertNil(model.saveError, "a save that fails late says nothing over the file opened meanwhile")
        XCTAssertTrue(model.openTabs.contains { $0.id == first.id }, "the tab whose save failed stays open")
        XCTAssertTrue(model.isTabDirty(first), "its unsaved draft is kept")

        router.failsSaves = false
        router.holdsSaves = true
        model.activateTab(first)
        XCTAssertEqual(model.draftText, "edited first")
        let closingAgain = Task { await model.saveThenClose(first) }
        await waitForHeldSave(router)
        model.activateTab(second)
        router.releaseHeldSave()
        await closingAgain.value
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "edited first")
        XCTAssertFalse(model.openTabs.contains { $0.id == first.id }, "a successful save closes the tab it was asked to close")
        XCTAssertEqual(model.draftText, "second")
    }

    func test_closeQuestionActsOnItsOwnFileAfterAnotherOneOpens() async throws {
        // WHY: a paired iPhone can open another file while "Save Changes Before Closing?" is up. The answer
        // belongs to the file the question names, never to the unsaved text of the file that came to the front.
        for name in ["a.txt", "b.txt", "c.txt"] {
            try name.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        func typeInAskedThenOpenB(_ name: String) throws -> FileEntry {
            let asked = try XCTUnwrap(model.entries.first { $0.relativePath == name })
            model.select(asked)
            model.editorChanged("edited \(name)")
            model.reveal(relativePath: "b.txt")
            return asked
        }
        func assertBKeepsItsDraft(_ answer: String) throws {
            let b = try XCTUnwrap(model.openTabs.first { $0.relativePath == "b.txt" }, answer)
            model.activateTab(b)
            XCTAssertEqual(model.draftText, "edited b", "\(answer): the other file keeps its draft")
            XCTAssertTrue(model.isDirty, "\(answer): the other file stays unsaved")
            XCTAssertEqual(try textOnDisk("b.txt"), "b.txt", "\(answer): the other file is not written")
        }
        model.select(try XCTUnwrap(model.entries.first { $0.relativePath == "b.txt" }))
        model.editorChanged("edited b")

        let dropped = try typeInAskedThenOpenB("a.txt")
        model.closeWithoutSaving(dropped)
        XCTAssertEqual(model.openTabs.map(\.relativePath), ["b.txt"], "Don't Save closes the file it asked about")
        XCTAssertEqual(FileEditSessionStore.shared.unsavedFiles(surfaceID: model.surfaceID), ["b.txt"],
                       "Don't Save drops the asked file's text in the host, and only that")
        XCTAssertEqual(try textOnDisk("a.txt"), "a.txt")
        try assertBKeepsItsDraft("Don't Save")

        let saved = try typeInAskedThenOpenB("c.txt")
        await model.saveThenClose(saved)
        XCTAssertEqual(try textOnDisk("c.txt"), "edited c.txt", "Save writes the file it asked about")
        XCTAssertEqual(model.openTabs.map(\.relativePath), ["b.txt"], "and closes it")
        try assertBKeepsItsDraft("Save")
    }

    func test_aFailedSaveMessageDoesNotFollowTheUserToAnotherFile() async throws {
        // WHY: the banner's Retry saves the file on screen. Over another file it would write that one, not the failed one.
        for name in ["a.txt", "b.txt"] {
            try name.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let first = try row("a.txt", in: model)
        model.select(first)
        model.editorChanged("edited")
        router?.failsSaves = true
        await model.save()
        XCTAssertNotNil(model.saveError)

        model.select(try row("sub", in: model))
        model.select(first)
        XCTAssertNotNil(model.saveError, "opening the same file again keeps its message")

        model.select(try row("b.txt", in: model))
        XCTAssertNil(model.saveError, "the message of a.txt is gone over b.txt")
        XCTAssertTrue(model.isTabDirty(first), "a.txt stays marked as unsaved")

        model.activateTab(first)
        router?.holdsSaves = true
        let pending = Task { await model.save() }
        await waitForHeldSave(try XCTUnwrap(router))
        for tab in model.openTabs { model.closeTab(tab) }
        router?.releaseHeldSave()
        await pending.value
        XCTAssertNil(model.saveError, "no file is open, so a late failure has nothing to say")
    }

    func test_closingATabThatDoesNotOpenTakesItsErrorAlong() throws {
        // WHY: the error replaces the editor, so one left behind hides the next file, or an empty Files tab.
        try "kept".write(to: root.appendingPathComponent("kept.txt"), atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        func openMissingAndClose() throws {
            model.mergeOpenTabs(["gone.txt"])
            let gone = try XCTUnwrap(model.openTabs.first { $0.relativePath == "gone.txt" })
            model.activateTab(gone)
            XCTAssertNotNil(model.errorText, "a tab whose file is missing does not open")
            model.closeTab(gone)
        }

        try openMissingAndClose()
        XCTAssertNil(model.errorText, "no file is open, so there is no file error")

        model.select(try row("kept.txt", in: model))
        try openMissingAndClose()
        XCTAssertEqual(model.draftText, "kept")
        XCTAssertNil(model.errorText, "the next tab is shown, not the closed one's error")
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    private func waitForHeldSave(_ router: DiskRouter) async {
        for _ in 0..<10_000 where router.heldSave == nil { await Task.yield() }
        XCTAssertNotNil(router.heldSave, "the save never reached the router")
    }

    func test_renameMovesTheFileOnDiskAndTheTabFollows() async throws {
        let file = root.appendingPathComponent("old.swift")
        try "let a = 1".write(to: file, atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let entry = try XCTUnwrap(model.entries.first { $0.relativePath == "old.swift" })
        model.select(entry)

        await model.rename(entry, to: "new.swift")

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
            "rename must move the original file")
        let renamed = root.appendingPathComponent("new.swift")
        XCTAssertEqual(try String(contentsOf: renamed, encoding: .utf8), "let a = 1",
            "rename must preserve file contents")
        XCTAssertEqual(model.openTabs.map(\.relativePath), ["new.swift"])
        XCTAssertEqual(model.selectedPath, "new.swift")
    }

    /// WHY: closing the host edit session drops its draft, so a rename or move must never
    /// run while the open file has unsaved edits. Save must still persist those edits.
    func test_renameOfDirtySelectedFileIsRefusedAndKeepsItsDraft() async throws {
        let file = root.appendingPathComponent("old.swift")
        try "let a = 1".write(to: file, atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let entry = try XCTUnwrap(model.entries.first { $0.relativePath == "old.swift" })
        model.select(entry)
        model.editorChanged("let a = 2")

        await model.rename(entry, to: "new.swift")

        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path),
            "rename must not move a file that has unsaved edits")
        XCTAssertEqual(model.errorText, L("Save or discard your changes to %1$@ before renaming or moving it.", "old.swift"))
        XCTAssertEqual(model.draftText, "let a = 2", "the refused rename must keep the draft")
        await model.save()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "let a = 2",
            "the edit session must stay open so Save persists the draft")
    }

    /// WHY: rename and move looked only at the file on screen. A file with unsaved text in another tab, or a
    /// folder around it, was renamed under its editor; the tab then showed the old text from disk.
    func test_renameAndMoveAreRefusedForUnsavedTextThatIsNotOnScreen() async throws {
        let model = try makeModelWithFoldersAndFiles()
        defer { model.close() }
        let inner = try XCTUnwrap(model.childEntries(for: try row("sub", in: model)).first)
        model.select(inner)
        model.editorChanged("typed")
        model.select(try row("b.swift", in: model))

        await model.rename(inner, to: "new.swift")
        XCTAssertEqual(model.errorText, L("Save or discard your changes to %1$@ before renaming or moving it.", "inner.swift"))
        await model.moveEntry(inner, intoDirWithPath: "")
        await model.rename(try row("sub", in: model), to: "renamed")
        XCTAssertEqual(model.errorText, L("Save or discard your changes to %1$@ before renaming or moving it.", "sub"))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("sub/inner.swift"), encoding: .utf8), "inner",
            "the file must stay where its unsaved text belongs")

        await model.rename(try row("b.swift", in: model), to: "c.swift")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("c.swift").path),
            "a file without unsaved text can still be renamed")

        model.select(inner)
        XCTAssertEqual(model.draftText, "typed")
        await model.save()
        await model.rename(inner, to: "new.swift")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("sub/new.swift"), encoding: .utf8), "typed")
    }

    /// WHY: a folder shown from the breadcrumbs, or a file that cannot be opened, takes the selection while the
    /// file before it keeps its editor session. The next state event read the selected row, found it saved, and
    /// opening another file then closed the session with the typed text in it. Nothing asked.
    func test_unsavedTextSurvivesASelectionThatIsNotAnOpenFile() async throws {
        let model = try makeModelWithFoldersAndFiles()
        defer { model.close() }
        let a = try row("a.swift", in: model)
        let b = try row("b.swift", in: model)
        let gone = try row("gone.swift", in: model)
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone.swift"))

        for (typed, selection) in [("typed once", "sub"), ("typed twice", "gone.swift")] {
            model.select(a)
            await type(typed, in: model)
            selection == "sub" ? model.reveal(relativePath: "sub") : model.select(gone)
            XCTAssertEqual(model.selectedPath, selection)
            await receiveHostState(model)
            XCTAssertTrue(model.isTabDirty(a), "the tab must keep its unsaved mark")
            XCTAssertFalse(model.isTabDirty(gone), "a file that did not open has nothing to save")

            model.select(b)
            XCTAssertEqual(model.draftText, "other")
            model.select(a)
            XCTAssertEqual(model.draftText, typed, "after \(selection) was selected")
        }
    }

    /// WHY: moving or renaming a folder that is selected treated it as the open file. The move emptied the
    /// editor and closed the session with the typed text; the rename opened the folder as a file, and the
    /// editor ignored everything typed afterwards.
    func test_movingOrRenamingASelectedFolderLeavesTheOpenFileAlone() async throws {
        let model = try makeModelWithFoldersAndFiles()
        defer { model.close() }
        let a = try row("a.swift", in: model)
        model.select(a)
        await type("typed", in: model)

        model.reveal(relativePath: "sub")
        await receiveHostState(model)
        await model.rename(try row("sub", in: model), to: "renamed")
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.selectedPath, "renamed", "New File must not target the old folder name")
        await type("typed on", in: model)
        await receiveHostState(model)
        await model.moveEntry(try row("renamed", in: model), intoDirWithPath: "target")
        XCTAssertNil(model.selectedPath, "New File must not target the folder's old place")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("target/renamed/inner.swift").path))
        model.reveal(relativePath: "target")
        let target = try row("target", in: model)
        try FileManager.default.removeItem(at: root.appendingPathComponent("target"))  // leaves nothing for the user's Trash
        model.delete([target])
        XCTAssertNil(model.selectedPath, "New File must not target a deleted folder")

        XCTAssertEqual(model.draftText, "typed on")
        model.select(try row("b.swift", in: model))
        model.select(a)
        XCTAssertEqual(model.draftText, "typed on")
        await model.save()
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.swift"), encoding: .utf8), "typed on")
    }

    /// WHY: a breadcrumb leaves the folder selected while its file stays open. The editor has to follow a
    /// rename or move of that file, or Save fails and the typing stays behind on a name that is gone.
    func test_renamingOrMovingTheOpenFileFollowsItWhileAFolderIsSelected() async throws {
        let model = try makeModelWithFoldersAndFiles()
        defer { model.close() }
        model.select(try row("a.swift", in: model))
        model.reveal(relativePath: "sub")
        await model.rename(try row("a.swift", in: model), to: "c.swift")
        XCTAssertEqual(model.selectedPath, "c.swift")
        await type("typed", in: model)
        await model.save()
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("c.swift"), encoding: .utf8), "typed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("a.swift").path))

        model.reveal(relativePath: "sub")
        await model.moveEntry(try row("c.swift", in: model), intoDirWithPath: "target")
        XCTAssertEqual(model.draftText, "", "the editor must let go of the old place")
        model.editorChanged("typed on")
        await model.save()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("c.swift").path))
    }

    /// a.swift, b.swift ("other"), gone.swift, sub/inner.swift ("inner") and the empty folder target.
    private func makeModelWithFoldersAndFiles() throws -> FilesViewModel {
        for folder in ["sub", "target"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for (name, text) in [("a.swift", "base"), ("b.swift", "other"), ("gone.swift", "gone"), ("sub/inner.swift", "inner")] {
            try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let model = makeModel()
        model.loadDirectory("")
        return model
    }

    private func row(_ path: String, in model: FilesViewModel) throws -> FileEntry {
        try XCTUnwrap(model.entries.first { $0.relativePath == path })
    }

    /// Types and waits until the host has the text.
    private func type(_ text: String, in model: FilesViewModel) async {
        model.editorChanged(text)
        let revision = model.syncDetail
        await waitUntil("the host to have the typed text") { model.syncDetail != revision }
    }

    /// The host sends its state after every change of the explorer or of an edit session.
    private func receiveHostState(_ model: FilesViewModel, dirtyPaths: [String] = ["a.swift"]) async {
        hostRevision += 1
        let revision = hostRevision
        EventBus.shared.publish(kind: .filesStateUpdated, payload: .object([
            "surface_id": .string(model.surfaceID.value.uuidString),
            "updated_by_device": .string("mac-local"),
            "state": .object([
                "open_tabs": .array(model.openTabs.map { .string($0.relativePath) }),
                "dirty_paths": .array(dirtyPaths.map { .string($0) }),
                "revision": .number(Double(revision)),
            ]),
        ]))
        await waitUntil("the host's state") { model.syncDetail == L("Revision %1$@", revision) }
    }

    func test_moveOfDirtySelectedFileIsRefusedAndKeepsItsDraft() async throws {
        let file = root.appendingPathComponent("old.swift")
        try "let a = 1".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let entry = try XCTUnwrap(model.entries.first { $0.relativePath == "old.swift" })
        model.select(entry)
        model.editorChanged("let a = 2")

        await model.moveEntry(entry, intoDirWithPath: "sub")

        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path),
            "move must not relocate a file that has unsaved edits")
        XCTAssertEqual(model.draftText, "let a = 2", "the refused move must keep the draft")
        await model.save()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "let a = 2",
            "the edit session must stay open so Save persists the draft")
    }

    /// WHY: a rename the host refuses must leave the open file editable and savable.
    func test_failedRenameOfCleanSelectedFileKeepsItsEditSession() async throws {
        let file = root.appendingPathComponent("old.swift")
        try "let a = 1".write(to: file, atomically: true, encoding: .utf8)
        try "taken".write(to: root.appendingPathComponent("taken.swift"), atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let entry = try XCTUnwrap(model.entries.first { $0.relativePath == "old.swift" })
        model.select(entry)

        await model.rename(entry, to: "taken.swift")

        XCTAssertNotNil(model.errorText, "the host refusal must be shown")
        model.editorChanged("let a = 2")
        XCTAssertEqual(model.draftText, "let a = 2", "edits after a failed rename must still be accepted")
        await model.save()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "let a = 2",
            "Save after a failed rename must write the draft to the open file")
    }

    /// WHY: same as a failed rename: the open file must keep its session when the move is refused.
    func test_failedMoveOfCleanSelectedFileKeepsItsEditSession() async throws {
        let file = root.appendingPathComponent("old.swift")
        try "let a = 1".write(to: file, atomically: true, encoding: .utf8)
        let sub = root.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try "taken".write(to: sub.appendingPathComponent("old.swift"), atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let entry = try XCTUnwrap(model.entries.first { $0.relativePath == "old.swift" })
        model.select(entry)

        await model.moveEntry(entry, intoDirWithPath: "sub")

        XCTAssertNotNil(model.errorText, "the host refusal must be shown")
        model.editorChanged("let a = 2")
        await model.save()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "let a = 2",
            "Save after a failed move must write the draft to the open file")
    }

    func test_deleteRemovesTheFileFromDiskAndClosesTheTab() throws {
        let file = root.appendingPathComponent("gone.swift")
        try "let gone = true".write(to: file, atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadDirectory("")
        let entry = try XCTUnwrap(model.entries.first { $0.relativePath == "gone.swift" })
        model.select(entry)

        model.delete([entry])
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
            "Delete must remove the file from the workspace")
        XCTAssertTrue(model.openTabs.isEmpty, "the deleted file's tab must close")
        XCTAssertNil(model.selectedEntry)
    }
}

private struct HostedFileEditor: View {
    @ObservedObject var model: FilesViewModel

    var body: some View {
        CodeTextEditor(text: $model.draftText, language: "swift", filePath: model.selectedPath ?? "",
                       absolutePath: model.selectedEntry?.path, rootPath: "",
                       openPaths: Set(model.openTabs.map(\.path)), inlineCompletionProvider: nil,
                       onCaretChange: { model.caretLine = $0; model.caretColumn = $1 },
                       onChange: model.editorChanged)
    }
}

/// Router that delegates every file operation to the real stores on a temp root.
private final class DiskRouter: FilesSurfaceRouting {
    var rejectPatches = false
    var saveCount = 0
    /// Suspends each save before it reaches the store until `releaseHeldSave()`.
    var holdsSaves = false
    /// Suspends each save reply after the store wrote the file until `releaseHeldSave()`.
    var holdsSaveReplies = false
    var failsSaves = false
    private(set) var heldSave: CheckedContinuation<Void, Never>?

    func releaseHeldSave() {
        heldSave?.resume()
        heldSave = nil
    }
    let root: URL
    let service: WorkspaceFileService
    /// Stable like the app's, so reopening a path reuses its open host session.
    let workspaceID = WorkspaceID()
    private var state: [String: JSONValue] = ["current_directory": .string(""), "reader_mode": .string("source")]

    init(root: URL, service: WorkspaceFileService) {
        self.root = root
        self.service = service
    }

    func filesEditSession(sessionID: String) throws -> JSONValue {
        try XCTUnwrap(FileEditSessionStore.shared.session(sessionID: sessionID))
    }

    func filesEditClose(sessionID: String) throws -> JSONValue {
        try FileEditSessionStore.shared.close(sessionID: sessionID)
    }

    func filesStateGet(surface: SurfaceID) throws -> JSONValue { .object(state) }

    func filesStateUpdate(surface: SurfaceID, patch: [String: JSONValue], baseRevision: Int?, deviceID: String?) throws -> JSONValue {
        for (key, value) in patch { state[key] = value }
        return .object(state)
    }

    func fsWorkspaceList(workspace: WorkspaceID, path: String?) throws -> JSONValue {
        try service.list(root: root.path, path: path)
    }

    func filesEditOpen(surface: SurfaceID, path: String) throws -> JSONValue {
        try FileEditSessionStore.shared.open(surfaceID: surface, workspaceID: workspaceID, root: root.path, path: path)
    }

    func fsWorkspaceRead(workspace: WorkspaceID, path: String, maxBytes: Int?) throws -> JSONValue {
        try service.read(root: root.path, path: path, maxBytes: maxBytes)
    }

    func filesEditSave(sessionID: String) async throws -> JSONValue {
        saveCount += 1
        if holdsSaves {
            await withCheckedContinuation { heldSave = $0 }
        }
        if failsSaves { throw NSError(domain: "SaveUnavailable", code: 1) }
        let reply = try await FileEditSessionStore.shared.save(sessionID: sessionID)
        if holdsSaveReplies {
            await withCheckedContinuation { heldSave = $0 }
        }
        return reply
    }

    func filesEditDiscard(sessionID: String) throws -> JSONValue {
        try FileEditSessionStore.shared.discard(sessionID: sessionID)
    }

    func filesEditApplyPatch(sessionID: String, baseDraftRevision: Int, rangeLocation: Int, rangeLength: Int, replacement: String, deviceID: String?) throws -> JSONValue {
        if rejectPatches { throw NSError(domain: "PatchUnavailable", code: 1) }
        return try FileEditSessionStore.shared.applyPatch(
            sessionID: sessionID,
            baseDraftRevision: baseDraftRevision,
            rangeLocation: rangeLocation,
            rangeLength: rangeLength,
            replacement: replacement,
            deviceID: deviceID
        )
    }

    func fsWorkspaceCreateFile(workspace: WorkspaceID, path: String, content: String) async throws -> JSONValue {
        try service.createFile(root: root.path, path: path, content: content)
    }

    func fsWorkspaceCreateDirectory(workspace: WorkspaceID, path: String) async throws -> JSONValue {
        try service.createDirectory(root: root.path, path: path)
    }

    func fsWorkspaceMoveItem(workspace: WorkspaceID, sourcePath: String, destinationDirectoryPath: String) async throws -> JSONValue {
        try service.moveItem(root: root.path, sourcePath: sourcePath, destinationDirectoryPath: destinationDirectoryPath)
    }

    func fsWorkspaceRename(workspace: WorkspaceID, path: String, newName: String) async throws -> JSONValue {
        try service.rename(root: root.path, path: path, newName: newName)
    }

    func filesOpenTab(workspace: WorkspaceID, sourceSurface: SurfaceID?, paneID: PaneID?, path: String) throws -> SurfaceDescriptor {
        SurfaceDescriptor(type: .files, title: path)
    }

    func filesSplitTab(workspace: WorkspaceID, sourceSurface: SurfaceID?, paneID: PaneID?, direction: SplitDirection, path: String) throws -> SurfaceDescriptor {
        SurfaceDescriptor(type: .files, title: path)
    }
}
