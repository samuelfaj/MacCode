import SwiftUI
import CoreModel
import DesignSystemKit

private struct DistillBackgroundTasksKey: EnvironmentKey {
    static let defaultValue: [DistillLiveStatus.BackgroundTask] = []
}

extension EnvironmentValues {
    /// Distill background tasks of the open thread, so a wait row can name what it waits on.
    var distillBackgroundTasks: [DistillLiveStatus.BackgroundTask] {
        get { self[DistillBackgroundTasksKey.self] }
        set { self[DistillBackgroundTasksKey.self] = newValue }
    }
}

/// What a background task's output files show right now.
struct BackgroundTaskOutputSnapshot: Equatable, Sendable {
    var lastWriteAt: Date
    var lastLine: String?
    var path: String
}

enum BackgroundTaskOutputProbe {
    /// Absolute files a command writes into (`> /tmp/run.log`, `2>> ~/x.log`, `| tee /tmp/y.log`).
    private static let redirectRegex = try! NSRegularExpression(
        pattern: #"(?:&>>?|[0-9]?>>?|\btee(?:\s+-a)?)\s*(["']?)(~?/[^\s;&|'"<>()]+)\1"#)
    private static let ansiRegex = try! NSRegularExpression(pattern: #"\x1B\[[0-9;?]*[ -/]*[@-~]"#)

    /// Distill's own capture plus the files the command redirects into: a command that
    /// redirects leaves Distill's capture empty until it ends.
    static func watchedPaths(command: String?, outputFile: String?) -> [String] {
        var paths: [String] = []
        if let outputFile, !outputFile.isEmpty { paths.append(outputFile) }
        if let command {
            let range = NSRange(command.startIndex..., in: command)
            for match in redirectRegex.matches(in: command, range: range) {
                guard let r = Range(match.range(at: 2), in: command) else { continue }
                let path = (String(command[r]) as NSString).expandingTildeInPath
                if path != "/dev/null", !paths.contains(path) { paths.append(path) }
            }
        }
        return paths
    }

    /// Newest-written watched file and its last line; nil when none exists on this Mac
    /// (the task runs on another host) or none was written since the task started.
    static func read(paths: [String], since start: Date?) -> BackgroundTaskOutputSnapshot? {
        var newest: (path: String, date: Date, size: UInt64)?
        for path in paths {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let date = attributes[.modificationDate] as? Date,
                  let size = (attributes[.size] as? NSNumber)?.uint64Value, size > 0 else { continue }
            // A file left from an earlier run is not this task's output.
            if let start, date < start.addingTimeInterval(-2) { continue }
            if newest.map({ date > $0.date }) ?? true { newest = (path, date, size) }
        }
        guard let newest else { return nil }
        var line: String?
        if let handle = FileHandle(forReadingAtPath: newest.path) {
            defer { try? handle.close() }
            let tail: UInt64 = 4_096
            try? handle.seek(toOffset: newest.size > tail ? newest.size - tail : 0)
            line = (try? handle.readToEnd()).flatMap(lastLine(of:))
        }
        return BackgroundTaskOutputSnapshot(lastWriteAt: newest.date, lastLine: line, path: newest.path)
    }

    /// Last non-empty line, with color codes and `\r` progress redraws removed.
    static func lastLine(of data: Data) -> String? {
        let text = String(decoding: data, as: UTF8.self)
        let clean = ansiRegex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        for raw in clean.split(whereSeparator: \.isNewline).reversed() {
            let redraw = raw.split(separator: "\r").last.map(String.init) ?? ""
            let line = redraw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { return String(line.prefix(300)) }
        }
        return nil
    }
}

enum BackgroundWaitPresentation {
    /// Output silence after which a running task's line turns to the warning color.
    static let quietWarningSeconds = 600

    /// Tasks a streaming wait row (`task_ids` / `task_id`) is waiting on, in the order asked.
    static func tasks(for item: AssistantItem, in all: [DistillLiveStatus.BackgroundTask]) -> [DistillLiveStatus.BackgroundTask] {
        guard item.state == .streaming, AgentTimelineItemPresentation.isTaskWaitTool(for: item),
              let input = AgentTimelineItemPresentation.toolInputObject(for: item), !all.isEmpty else { return [] }
        let ids = (input["task_ids"] as? [Any])?.compactMap { $0 as? String }
            ?? [input["task_id"] as? String].compactMap { $0 }
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }.compactMap { id in all.first { $0.id == id } }
    }

    static func title(_ task: DistillLiveStatus.BackgroundTask) -> String {
        if let description = task.description?.trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty {
            return description
        }
        if let command = task.command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return AgentTimelineItemPresentation.summarizeShellishCommand(command)
        }
        return L("Background task %1$@", String(task.id.prefix(8)))
    }

    /// "Running 1h 24m · last output 12s ago"; `quiet` when output stopped for a while.
    static func status(
        _ task: DistillLiveStatus.BackgroundTask,
        output: BackgroundTaskOutputSnapshot?,
        outputReadable: Bool,
        now: Date
    ) -> (text: String, quiet: Bool) {
        guard task.isRunning else {
            let state: String
            switch task.status {
            case "completed": state = L("Finished")
            case "failed": state = L("Failed")
            default: state = L("Stopped")
            }
            return ([state, task.exitCode.map { L("exit %1$@", $0) }].compactMap { $0 }.joined(separator: " · "), false)
        }
        let running = task.startedAt.map { L("Running %1$@", DistillLoopPresentation.compactDuration(Int(now.timeIntervalSince($0)))) }
            ?? L("Running")
        guard outputReadable else { return (running, false) }
        guard let output else {
            let silent = task.startedAt.map { Int(now.timeIntervalSince($0)) } ?? 0
            return silent >= quietWarningSeconds
                ? (L("%1$@ · no output since it started", running), true)
                : (L("%1$@ · no output yet", running), false)
        }
        let quiet = max(0, Int(now.timeIntervalSince(output.lastWriteAt)))
        let age = DistillLoopPresentation.compactDuration(quiet)
        return quiet >= quietWarningSeconds
            ? (L("%1$@ · no new output for %2$@", running, age), true)
            : (L("%1$@ · last output %2$@ ago", running, age), false)
    }
}

/// Liveness strip under a tool row. A wait on Distill background tasks names each
/// task and shows how long it has run, when its output last changed and its last
/// line, so a long wait reads as working or silent instead of frozen.
struct AgentToolActivityStrip: View {
    let item: AssistantItem
    /// Generic copy for rows that are not a resolvable background wait.
    let hint: String?
    @Environment(\.distillBackgroundTasks) private var allTasks

    var body: some View {
        let tasks = BackgroundWaitPresentation.tasks(for: item, in: allTasks)
        if !tasks.isEmpty {
            BackgroundWaitTasksView(tasks: Array(tasks.prefix(3)), hidden: Array(tasks.dropFirst(3)))
                .accessibilityIdentifier("agent.tool.activityHint.\(item.id)")
        } else if let hint {
            HStack(alignment: .center, spacing: DS.Space.sm) {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityHidden(true)
                Text(hint)
                    .font(DS.Font.caption)
                    .foregroundColor(DS.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .modifier(ActivityStripChrome())
            .accessibilityElement(children: .combine)
            .accessibilityLabel(hint)
            .accessibilityIdentifier("agent.tool.activityHint.\(item.id)")
        }
    }
}

private struct ActivityStripChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, DS.Space.sm)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.Palette.accent.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
    }
}

private struct BackgroundWaitTasksView: View {
    let tasks: [DistillLiveStatus.BackgroundTask]
    /// Waited tasks past the shown ones, named in the "+N more" tooltip.
    let hidden: [DistillLiveStatus.BackgroundTask]
    @State private var outputs: [String: BackgroundTaskOutputSnapshot] = [:]
    /// Tasks whose files exist on this Mac; a task on another host shows no output age.
    @State private var readable: Set<String> = []
    @State private var now = Date()

    private struct Probe: Sendable {
        var id: String
        var paths: [String]
        var start: Date?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            ForEach(tasks) { task in
                taskView(task)
            }
            if !hidden.isEmpty {
                Text(L("+%1$@ more", hidden.count))
                    .font(DS.Font.caption2)
                    .foregroundColor(DS.Palette.textSecondary)
                    .help(hidden.map(BackgroundWaitPresentation.title).joined(separator: "\n"))
            }
        }
        .modifier(ActivityStripChrome())
        .task(id: tasks.map { "\($0.id):\($0.status)" }) {
            // Finished tasks are read once, so they keep their last line.
            let probes = tasks.map {
                Probe(id: $0.id, paths: BackgroundTaskOutputProbe.watchedPaths(command: $0.command, outputFile: $0.outputFile),
                      start: $0.startedAt)
            }
            while !Task.isCancelled {
                let result = await Task.detached(priority: .utility) { () -> ([String: BackgroundTaskOutputSnapshot], Set<String>) in
                    var found: [String: BackgroundTaskOutputSnapshot] = [:]
                    var local = Set<String>()
                    for probe in probes {
                        if probe.paths.contains(where: { FileManager.default.fileExists(atPath: $0) }) { local.insert(probe.id) }
                        found[probe.id] = BackgroundTaskOutputProbe.read(paths: probe.paths, since: probe.start)
                    }
                    return (found, local)
                }.value
                if result.0 != outputs { outputs = result.0 }
                if result.1 != readable { readable = result.1 }
                now = Date()
                guard tasks.contains(where: \.isRunning) else { return }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    @ViewBuilder
    private func taskView(_ task: DistillLiveStatus.BackgroundTask) -> some View {
        let output = outputs[task.id]
        let status = BackgroundWaitPresentation.status(
            task, output: output, outputReadable: readable.contains(task.id), now: now)
        let title = BackgroundWaitPresentation.title(task)
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
            Group {
                if task.isRunning {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: task.status == "completed" ? "checkmark.circle" : "exclamationmark.circle")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(task.status == "completed" ? DS.Palette.success : DS.Palette.danger)
                }
            }
            .frame(width: 12)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(DS.Font.caption)
                    .foregroundColor(DS.Palette.text)
                    .lineLimit(2)
                    .truncationMode(.tail)
                Text(status.text)
                    .font(DS.Font.caption2.monospacedDigit())
                    .foregroundColor(status.quiet ? DS.Palette.warning : DS.Palette.textSecondary)
                    .lineLimit(1)
                if let line = output?.lastLine {
                    Text(line)
                        .font(DS.Font.monoSmall)
                        .foregroundColor(DS.Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .help([String(title.prefix(500)), status.text, output?.lastLine, task.command,
               output.map { L("Watching %1$@", $0.path) }].compactMap { $0 }.joined(separator: "\n\n"))
        .accessibilityElement(children: .combine)
        .accessibilityLabel([String(title.prefix(200)), status.text, output?.lastLine.map { String($0.prefix(160)) }]
            .compactMap { $0 }.joined(separator: ", "))
    }
}
