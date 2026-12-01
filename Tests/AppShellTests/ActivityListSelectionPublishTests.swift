import AppKit
import CoreModel
import OSLog
import SwiftUI
import XCTest
@testable import AppShell
import SocketServer

/// Clicking or arrowing to a row in Activity must open it without publishing the
/// view model from inside the List's selection write.
///
/// WHY: AppKit's List hands SwiftUI the new selection while SwiftUI is updating
/// views. Opening the row there (`selectedID`, `scrollID`, `detail`) is what SwiftUI
/// reports as "Publishing changes from within view updates", undefined behavior the
/// user's MacCode logged three times per Activity selection (375 faults in 1.5 days).
@MainActor
final class ActivityListSelectionPublishTests: XCTestCase {
    private func item(_ id: String, title: String) -> ActivityWireItem {
        ActivityWireItem(
            id: id, kind: "agent", run_id: "run-\(id)", request_id: nil, notification_id: nil,
            workspace_id: "workspace", thread_id: nil, surface_id: nil, state: "completed",
            title: title, workspace_name: "star", provider: "distill", summary: "done",
            occurred_at: "2026-10-13T12:00:00Z", started_at: "2026-10-13T08:00:00Z", finished_at: "2026-10-13T12:00:00Z",
            viewed_at: "2026-10-13T12:00:00Z", attention_acknowledged_at: nil, needs_action: false, blocking: false,
            final_message_id: nil, checkpoint_id: nil, checkpoint_turn_count: nil, changed_files: [], error: nil, origin_label: nil
        )
    }

    private func loadedModel(_ items: [ActivityWireItem]) async throws -> ActivityViewModel {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "activity-selection-\(UUID())"))
        defaults.set("finished", forKey: "activity.tab")
        let response = JSONValue.decode(from: try JSONEncoder().encode(ActivityWirePage(
            items: items, next_cursor: nil, counts: ActivityWireCounts(running: 0, needs_you: 0, finished: items.count),
            generated_at: "2026-10-13T12:00:00Z"
        )))!
        let model = ActivityViewModel(service: ActivityClient(
            list: { _ in response },
            setViewed: { params in .object(["updated_ids": params["item_ids"] ?? .array([])]) },
            acknowledge: { params in .object(["updated_ids": params["item_ids"] ?? .array([])]) }
        ), defaults: defaults)
        model.refreshAfterFrame()
        let deadline = Date().addingTimeInterval(2)
        while !(model.hasSuccessfulSnapshot && !model.loading), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.page.items.map(\.id), items.map(\.id))
        return model
    }

    private func tableView(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for subview in view.subviews { if let table = tableView(in: subview) { return table } }
        return nil
    }

    private func runtimeIssues(since start: Date) throws -> [String] {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        return try store.getEntries(at: store.position(date: start))
            .compactMap { $0 as? OSLogEntryLog }
            .filter { $0.subsystem == "com.apple.runtime-issues" && $0.composedMessage.contains("Publishing changes from within view updates") }
            .map(\.composedMessage)
    }

    func test_selectingARowOpensItWithoutPublishingInsideTheViewUpdate() async throws {
        let model = try await loadedModel([item("run:a", title: "First run"), item("run:b", title: "Second run")])
        let hosting = NSHostingView(rootView: ActivityRootView(model: model).frame(width: 1_200, height: 800))
        hosting.frame = NSRect(x: 0, y: 0, width: 1_200, height: 800)
        let window = NSWindow(contentRect: hosting.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        defer { window.contentView = nil }

        let table = try XCTUnwrap(tableView(in: hosting), "Activity's list is an AppKit table")
        let target = try XCTUnwrap(model.listSections.first?.items.last)
        let row = try XCTUnwrap((0..<table.numberOfRows).last, "the list must show rows")
        XCTAssertNil(model.selectedID)

        let start = Date()
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        XCTAssertEqual(table.selectedRow, row, "the click selects the row in the table")
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(model.selectedID, target.id, "the clicked row opens")
        XCTAssertEqual(model.detail?.id, target.id, "the detail shows the clicked row")
        XCTAssertEqual(try runtimeIssues(since: start), [], "opening the row must not publish inside SwiftUI's view update")
    }
}
