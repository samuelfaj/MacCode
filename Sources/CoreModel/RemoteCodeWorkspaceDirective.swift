import Foundation

/// Text the host appends to every provider turn so an agent knows the user's
/// RemoteCode workspaces and where they live on disk.
public enum RemoteCodeWorkspaceDirective {
    public static func render(workspaces: [Workspace], limit: Int = 40) -> String? {
        var seen = Set<String>()
        let listed = workspaces
            .filter { !$0.cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { (lhs: Workspace, rhs: Workspace) in
                let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                return order == .orderedSame ? lhs.cwd < rhs.cwd : order == .orderedAscending
            }
            .filter { seen.insert($0.cwd).inserted }
        guard !listed.isEmpty else { return nil }
        let cap = max(0, limit)
        var lines = [
            "<remote_code_workspaces>",
            "RemoteCode workspaces on this Mac (name — local path):",
        ]
        for workspace in listed.prefix(cap) {
            lines.append("- \(line(workspace.name)) — \(line(workspace.cwd))")
        }
        if listed.count > cap {
            lines.append("(+\(listed.count - cap) more; call rc_workspace_list)")
        }
        lines.append("For other RemoteCode information (threads, Bots, activity, schedules) call rc_workspace_list, rc_thread_list, rc_bot_list or rc_activity_list before searching the disk.")
        lines.append("</remote_code_workspaces>")
        return lines.joined(separator: "\n")
    }

    private static func line(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
