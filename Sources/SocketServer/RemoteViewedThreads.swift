import CoreModel
import Foundation
import os

/// The conversations that connected paired devices have on screen. A device names them on its event socket
/// (`x-rc2-ws-interest-threads`, then `rc2.interest`), and they are forgotten with that socket.
public final class RemoteViewedThreads: Sendable {
    public static let shared = RemoteViewedThreads()
    private let shownByConnection = OSAllocatedUnfairLock(initialState: [String: Set<String>]())

    func set(_ threadIDs: Set<String>, connectionId: String) {
        let shown = Set(threadIDs.map { $0.lowercased() })
        shownByConnection.withLock { $0[connectionId] = shown }
    }

    func remove(connectionId: String) {
        shownByConnection.withLock { $0[connectionId] = nil }
    }

    /// A device has its event socket open, with or without a conversation on screen.
    public var isAnyDeviceConnected: Bool { shownByConnection.withLock { !$0.isEmpty } }

    public func contains(_ id: AgentThreadID) -> Bool {
        let raw = id.value.uuidString.lowercased()
        return shownByConnection.withLock { $0.values.contains { $0.contains(raw) } }
    }
}
