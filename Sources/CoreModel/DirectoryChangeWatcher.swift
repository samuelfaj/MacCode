import Foundation

/// Blocks one waiter until entries inside a directory change, with a bounded
/// timeout so a missed event can never strand the caller.
///
/// Writers in this app replace their result files atomically, which gives the
/// file a new inode; watching the parent directory keeps working across those
/// replaces where a watch on the file itself would go dead. Callers keep a
/// bounded fallback wait so replacing the watcher with a poll is never required
/// for correctness, only for latency.
public final class DirectoryChangeWatcher: @unchecked Sendable {
    private var source: DispatchSourceFileSystemObject?
    private let semaphore = DispatchSemaphore(value: 0)

    /// Nil when the directory cannot be opened for watching; callers then use
    /// their bounded poll.
    public init?(directory: URL) {
        let descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .rename, .delete],
            queue: DispatchQueue(label: "io.remotecode.directory-change-watch", qos: .utility)
        )
        source.setEventHandler { [semaphore] in semaphore.signal() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        self.source = source
    }

    /// True when the directory changed, false when the timeout elapsed first.
    public func wait(timeout: TimeInterval) -> Bool {
        semaphore.wait(timeout: .now() + max(0, timeout)) == .success
    }

    public func cancel() {
        source?.cancel()
        source = nil
    }

    deinit {
        cancel()
    }
}
