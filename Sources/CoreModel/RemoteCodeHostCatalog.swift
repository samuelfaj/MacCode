import CryptoKit
import Foundation
import os

/// Named host catalog admitted through `remotecode-bot-self-config`.
///
/// `rc_host_call` is the one generic tool: the host admits it only for an
/// active run of Titio, the built-in RemoteCode assistant, so Titio can do
/// anything the RemoteCode UI can. Mutations require a provider-supplied
/// `operation_id` which the MCP child maps onto the durable command-receipt
/// `client_request_id`.
public enum RemoteCodeHostCatalog: Sendable {
    public static let workspaceCreate = "rc_workspace_create"
    public static let workspaceList = "rc_workspace_list"
    public static let threadCreate = "rc_thread_create"
    public static let threadList = "rc_thread_list"
    public static let botCreate = "rc_bot_create"
    public static let botList = "rc_bot_list"
    public static let botOpen = "rc_bot_open"
    public static let botSend = "rc_bot_send"
    public static let botThreadCreate = "rc_bot_thread_create"
    public static let botSkillCreate = "rc_bot_skill_create"
    public static let botSkillView = "rc_bot_skill_view"
    public static let activityList = "rc_activity_list"
    public static let hostHelp = "rc_host_help"
    public static let hostBatch = "rc_host_batch"
    public static let botDelegate = "rc_bot_delegate"
    public static let scheduledTaskRunNext = "rc_scheduled_task_run_next"
    public static let scheduleOnce = "rc_schedule_once"
    public static let browserScreenshot = "rc_browser_screenshot"
    public static let chatImage = "rc_chat_image"
    public static let resourceKeep = "rc_resource_keep"
    public static let resourceRelease = "rc_resource_release"
    public static let resourceList = "rc_resource_list"

    // Keep managed-provider calls on a private namespace. The owner-only socket
    // is also used by RC2CLI, whose legacy workspace/thread methods intentionally
    // do not carry provider-run credentials.
    public static let workspaceCreateRPC = "host.workspace.create"
    public static let workspaceListRPC = "host.workspace.list"
    public static let threadCreateRPC = "host.agent.thread.create"
    public static let threadListRPC = "host.agent.thread.list"
    public static let botCreateRPC = "host.bot.create"
    public static let botListRPC = "host.bot.list"
    public static let botOpenRPC = "host.bot.open"
    public static let botSendRPC = "host.bot.send"
    public static let botThreadCreateRPC = "host.bot.thread.create"
    public static let botSkillCreateRPC = "host.bot.skill.create"
    public static let botSkillViewRPC = "host.bot.skill.view"
    public static let activityListRPC = "host.activity.list"
    public static let hostHelpRPC = "host.help"
    public static let hostBatchRPC = "host.batch"
    public static let botDelegateRPC = "host.bot.delegate"
    public static let scheduledTaskRunNextRPC = "host.scheduled_task.run_next"
    public static let scheduleOnceRPC = "host.scheduled_task.schedule_once"
    /// Latest instant a one-time task may be scheduled ahead (366 days).
    public static let scheduleOnceMaxDelay: TimeInterval = 366 * 86_400
    public static let browserScreenshotRPC = "host.browser.screenshot"
    public static let chatImageRPC = "host.chat.image"
    public static let resourceKeepRPC = "host.resource.keep"
    public static let resourceReleaseRPC = "host.resource.release"
    public static let resourceListRPC = "host.resource.list"
    /// One call shows a small gallery; more is a sign of a loop.
    public static let chatImageMaxPaths = 10
    public static let hostCallRPC = "host.call"

    public static let operationIDKey = "operation_id"
    public static let genericHostCallTool = "rc_host_call"

    /// Bounded Unix-server deadline for every catalog RPC. Ordinary local IPC
    /// stays on the 5s default; catalog hops can wait on MainActor while Bot
    /// Desk paints self-sizing chat rows.
    public static let unixServerDeadline: TimeInterval = 120
    /// Slack so the MCP child does not declare timeout while the host is still
    /// inside `unixServerDeadline`.
    public static let unixClientDeadlineSlack: TimeInterval = 5
    public static var unixClientDeadline: TimeInterval {
        unixServerDeadline + unixClientDeadlineSlack
    }

    public static func usesUnixCatalogDeadline(_ method: String) -> Bool {
        rpcMethods.contains(method)
    }

    public static let providerDirective = """
    Parallel Bot tasks: when you are running as a Bot and have independent work, use rc_bot_send with your own bot_id and omit conversation_id to start each task in a fresh conversation. You can start several independent tasks without waiting; the host records a task link in this chat that opens the task alongside it. When the user explicitly asks for parallel work, subagents or several Bots, that request is the warrant: split the work into independent parts and start every ready part at once, then collect with the returned run and conversation ids. Use a focused text for each task. Never send the task back to the active conversation, recursively multiply tasks, or run simultaneous edits against the same files. Preserve current execution context, model, effort and permissions. The returned run_id and conversation_id identify the accepted task, not completion. Observe Activity or the task conversation before claiming success. Ordinary agents retain their existing behavior.

    Built-in RemoteCode intents (create or list workspaces, Agent App threads, Bots, Bot desk threads, and owned Bot skills) must call the named tools \(workspaceCreate), \(workspaceList), \(threadCreate), \(threadList), \(botCreate), \(botList), \(botOpen), \(botSend), \(botThreadCreate), \(botSkillCreate), and \(botSkillView). To answer what is happening in RemoteCode (running or idle threads, Bots, scheduled tasks, items that need the user) call \(activityList). To ask another Bot by name to do something call \(botDelegate). To do something once later at the user's request ("in 5 minutes email my boss about the deploy", "tomorrow at 9 remind me"), call \(scheduleOnce) with the full instruction and delay_seconds or run_at; it creates a one-time scheduled task that runs as you (this Bot, or this thread's workspace and model) and appears in Schedule Tasks. Do not sleep, poll or keep the turn open to wait. To fire a workspace's next scheduled task now call \(scheduledTaskRunNext); for a named routine first inspect scheduled_task.list and run its exact task/routine id. To show the user an image, screenshot or rendered file (PNG, JPEG, GIF, WebP, HEIC, SVG) in this chat, save it to a local file and call \(chatImage) with its absolute paths; never answer with only a file path. To capture the RemoteCode Mac browser into the calling Agent thread, call \(browserScreenshot); it accepts optional surface_id and reason, and requires operation_id. For any other browser (Playwright, Chrome), save its screenshot to a file and use \(chatImage). For a consulted Bot's skill files, use \(botSkillCreate) and \(botSkillView); `bot_write_home_file` is only for the calling Bot's own home. Titio alone may call \(genericHostCallTool) to run any RemoteCode JSON-RPC method the app UI uses. Discover interaction topics, methods and parameter guidance with \(hostHelp) before constructing unfamiliar calls; prefer a named tool when one fits. Other Bots must not call \(genericHostCallTool). Do not use Computer Use, macos-harness, Accessibility (AX), or clicking the RemoteCode UI as a fallback for these intents. Every mutation must supply a unique `operation_id`. If a mutation reply is lost, read back with the matching list/view tool instead of retrying with a new id.
    For Activity, pass section/outcome/workspace_id/search and follow cursor; include_context:true loads the full inventory and notification options. For "continue all interrupted conversations", filter section=needs_you and outcome=interrupted, collect pages, then Titio uses rc_host_batch with agent.run.continue for the exact thread ids. rc_host_batch accepts independent calls, each with its own operation_id; every result/error must be checked. Do not wait for one independent run to finish before starting the next.
    """

    public static var toolNames: [String] {
        [
            workspaceCreate, workspaceList,
            threadCreate, threadList,
            botCreate, botList, botOpen, botSend, botThreadCreate,
            botSkillCreate, botSkillView,
            activityList, hostHelp, hostBatch, botDelegate, scheduledTaskRunNext, scheduleOnce, browserScreenshot,
            chatImage, resourceKeep, resourceRelease, resourceList, genericHostCallTool,
        ]
    }

    public static let mutationToolNames: Set<String> = [
        workspaceCreate, threadCreate, botCreate, botOpen, botSend, botThreadCreate, botSkillCreate,
        botDelegate, scheduledTaskRunNext, scheduleOnce, browserScreenshot, chatImage,
        resourceKeep, resourceRelease, genericHostCallTool,
    ]

    public static let rpcMethods: Set<String> = [
        workspaceCreateRPC, workspaceListRPC,
        threadCreateRPC, threadListRPC,
        botCreateRPC, botListRPC, botOpenRPC, botSendRPC, botThreadCreateRPC,
        botSkillCreateRPC, botSkillViewRPC,
        activityListRPC, hostHelpRPC, hostBatchRPC, botDelegateRPC, scheduledTaskRunNextRPC, scheduleOnceRPC, browserScreenshotRPC,
        chatImageRPC, resourceKeepRPC, resourceReleaseRPC, resourceListRPC, hostCallRPC,
    ]

    public static let rpcMutationMethods: Set<String> = [
        workspaceCreateRPC, threadCreateRPC,
        botCreateRPC, botOpenRPC, botSendRPC, botThreadCreateRPC, botSkillCreateRPC,
        botDelegateRPC, scheduledTaskRunNextRPC, scheduleOnceRPC, browserScreenshotRPC, chatImageRPC,
        resourceKeepRPC, resourceReleaseRPC, hostCallRPC,
    ]

    public static func rpcMethod(for tool: String) -> String? {
        switch tool {
        case workspaceCreate: return workspaceCreateRPC
        case workspaceList: return workspaceListRPC
        case threadCreate: return threadCreateRPC
        case threadList: return threadListRPC
        case botCreate: return botCreateRPC
        case botList: return botListRPC
        case botOpen: return botOpenRPC
        case botSend: return botSendRPC
        case botThreadCreate: return botThreadCreateRPC
        case botSkillCreate: return botSkillCreateRPC
        case botSkillView: return botSkillViewRPC
        case activityList: return activityListRPC
        case hostHelp: return hostHelpRPC
        case hostBatch: return hostBatchRPC
        case botDelegate: return botDelegateRPC
        case scheduledTaskRunNext: return scheduledTaskRunNextRPC
        case scheduleOnce: return scheduleOnceRPC
        case browserScreenshot: return browserScreenshotRPC
        case chatImage: return chatImageRPC
        case resourceKeep: return resourceKeepRPC
        case resourceRelease: return resourceReleaseRPC
        case resourceList: return resourceListRPC
        case genericHostCallTool: return hostCallRPC
        default: return nil
        }
    }

    public static func isMutation(_ tool: String) -> Bool {
        mutationToolNames.contains(tool)
    }

    public static func toolCatalog() -> [[String: Any]] {
        toolNames.map { name in
            [
                "name": name,
                "description": description(for: name),
                "inputSchema": schema(for: name),
            ]
        }
    }

    public static func description(for name: String) -> String {
        switch name {
        case workspaceCreate:
            return "Create a RemoteCode workspace through the live host. Requires operation_id. Do not use Computer Use or macos-harness for this."
        case workspaceList:
            return "List RemoteCode workspaces through the live host."
        case threadCreate:
            return "Create an Agent App thread through the live host. Requires operation_id. Do not use Computer Use or macos-harness for this."
        case threadList:
            return "List Agent App threads through the live host."
        case botCreate:
            return "Create a RemoteCode Bot through the live host. The returned Bot id is granted only to this authenticated active run. Requires operation_id. Do not use Computer Use or macos-harness for this."
        case botList:
            return "List RemoteCode Bots through the live host."
        case botOpen:
            return "Open a RemoteCode Bot Desk through the live host. Requires operation_id."
        case botSend:
            return "Send a message to one RemoteCode Bot Desk through the live host. Returns after persist and enqueue. Requires operation_id."
        case botThreadCreate:
            return "Create a Desk thread for one RemoteCode Bot through the live host. Requires operation_id."
        case botSkillCreate:
            return "Create skills/<slug>/SKILL.md on a Bot this authenticated run created or consulted, or on the calling Bot. Requires operation_id. Returns body and digest."
        case botSkillView:
            return "Read skills/<slug>/SKILL.md for a Bot this authenticated run created or consulted, or the calling Bot. Returns body and digest so the exact contents can be proven."
        case activityList:
            return "Read canonical MacCode Activity with filters and pagination. For interrupted conversations use section=needs_you, outcome=interrupted. Returns activity items, counts and next_cursor. Each run item carries repo, branch, objective (thread title or first request) and editing_files (files the run is editing now, running runs only). Set same_repo=true to list only runs in the same repository (all its worktrees) as the calling run, including the caller itself; use it before editing shared files. Set include_context=true only when you also need workspaces, threads, Bots, schedules or exact notification options."
        case hostHelp:
            return "Discover MacCode controls without guessing. Use topic for a workflow, query to search methods/topics, or method for its host validation requirements and related workflows. No arguments lists all controls. Read-only; no operation_id."
        case hostBatch:
            return "Titio only. Execute 1–20 independent host calls in one tool round trip, for example continue several interrupted threads, stop runs, or update schedules. Each call requires its own unique operation_id and uses the same authorization and durable receipt as rc_host_call. Returns a result or error for EVERY call; failures do not cancel other calls. Never batch dependent steps or infer completion from acceptance. Reuse each operation_id when retrying that same call."
        case botDelegate:
            return "Ask another RemoteCode Bot, by id, exact name or handle, to do something. Ambiguous names are rejected. Sends the text to that Bot's conversation and returns after persist and enqueue, not after task completion. Requires operation_id."
        case scheduledTaskRunNext:
            return "Run a workspace's next scheduled task now through the in-app scheduler. The workspace is a name or id; task_id optionally picks a specific task in it. Requires operation_id."
        case scheduleOnce:
            return "Schedule a one-time task that runs once later, for requests like \"in 5 minutes email my boss about the deploy\". Pass the complete, self-contained instruction in prompt (the later run does not see this conversation) and exactly one of delay_seconds (60 to 366 days) or run_at (ISO 8601 with time zone). From a Bot run it becomes an active one-time routine of that Bot; from an Agent App thread it becomes a one-time Schedule Task in that thread's workspace with this thread's model, effort, permission and run-as user (pass workspace to choose another). Returns task_id and run_at. Requires operation_id. The task appears in Schedule Tasks, where the user can edit, pause or delete it."
        case browserScreenshot:
            return "Capture the RemoteCode Mac browser and add its screenshot to the authenticated calling Agent thread. Optional surface_id selects the browser surface; reason is a short explanation. Requires operation_id. For Playwright, Chrome or any other screenshot, save it to a file and use rc_chat_image."
        case chatImage:
            return "Show images in the calling chat so the user sees them on Mac and iPhone. Pass 1-10 absolute paths of local image files (screenshots, renders, diagrams); each becomes an image in one assistant message with the optional caption. Use this instead of replying with file paths. Requires operation_id."
        case resourceKeep:
            return "Keep one process the calling run started after its turn ends. Processes are stopped automatically a few minutes after the turn (immediately on thread delete or app quit), so call this ONLY when the user explicitly asks to keep one; reason must be the user's own words. The pid must carry this run's thread marker (or descend from a process that does) and belong to this MacCode instance. Refused for scheduled-task and delegated/peer runs. Requires operation_id."
        case resourceRelease:
            return "Stop keeping a resource by id or pid, so normal cleanup applies again. Requires operation_id."
        case resourceList:
            return "List the resources currently kept from automatic cleanup. Read-only; no operation_id."
        case genericHostCallTool:
            return "Titio only. Run a MacCode JSON-RPC method through the same host controls as the UI. Use rc_host_help for unfamiliar calls. host_id and client_request_id are filled in by the host. Requires operation_id for every call. Read-only calls work in supervised mode; mutations require Full Access. Use rc_host_batch for independent calls. Read back mutations; accepted/queued is not completion."
        default:
            return name
        }
    }

    public static func schema(for name: String) -> [String: Any] {
        let operationID: [String: Any] = [
            operationIDKey: [
                "type": "string",
                "description": "Caller-supplied idempotency key. Replaying the same id with the same arguments returns the prior result.",
            ]
        ]
        switch name {
        case workspaceCreate:
            return objectSchema(
                properties: operationID.merging([
                    "name": ["type": "string"],
                    "cwd": ["type": "string"],
                ]) { _, new in new },
                required: [operationIDKey]
            )
        case workspaceList:
            return objectSchema(properties: [:], required: [])
        case threadCreate:
            return objectSchema(
                properties: operationID.merging([
                    "title": ["type": "string"],
                    "workspace_id": ["type": "string"],
                    "provider": ["type": "string"],
                    "model": ["type": "string"],
                    "permission_mode": ["type": "string"],
                ]) { _, new in new },
                required: [operationIDKey]
            )
        case threadList:
            return objectSchema(
                properties: ["workspace_id": ["type": "string"]],
                required: []
            )
        case botCreate:
            return objectSchema(
                properties: operationID.merging([
                    "name": ["type": "string"],
                    "title": ["type": "string"],
                    "description": ["type": "string"],
                    "handle": ["type": "string"],
                    "soul": ["type": "string"],
                ]) { _, new in new },
                required: ["name", operationIDKey]
            )
        case botList:
            return objectSchema(properties: [:], required: [])
        case botOpen:
            return objectSchema(
                properties: operationID.merging([
                    "bot_id": ["type": "string"],
                ]) { _, new in new },
                required: ["bot_id", operationIDKey]
            )
        case botSend:
            return objectSchema(
                properties: operationID.merging([
                    "bot_id": ["type": "string"],
                    "text": ["type": "string"],
                    "conversation_id": ["type": "string"],
                ]) { _, new in new },
                required: ["bot_id", "text", operationIDKey]
            )
        case botThreadCreate:
            return objectSchema(
                properties: operationID.merging([
                    "bot_id": ["type": "string"],
                    "title": ["type": "string"],
                ]) { _, new in new },
                required: ["bot_id", operationIDKey]
            )
        case botSkillCreate:
            return objectSchema(
                properties: operationID.merging([
                    "bot_id": ["type": "string"],
                    "skill_id": ["type": "string", "description": "Catalog slug for skills/<slug>/SKILL.md."],
                    "body": ["type": "string", "description": "Full SKILL.md body. Omit to create the default owned skill template."],
                ]) { _, new in new },
                required: ["bot_id", "skill_id", operationIDKey]
            )
        case botSkillView:
            return objectSchema(
                properties: [
                    "bot_id": ["type": "string"],
                    "skill_id": ["type": "string", "description": "Catalog slug for skills/<slug>/SKILL.md."],
                ],
                required: ["bot_id", "skill_id"]
            )
        case activityList:
            return objectSchema(properties: [
                "section": ["type": "string", "enum": ["all", "running", "needs_you", "just_finished", "finished"]],
                "outcome": ["type": "string", "enum": ["completed", "failed", "interrupted", "stopped"]],
                "workspace_id": ["type": "string", "format": "uuid"],
                "search": ["type": "string"],
                "since": ["type": "string", "description": "ISO 8601 timestamp."],
                "cursor": ["type": "string"],
                "limit": ["type": "integer", "minimum": 1, "maximum": 500],
                "same_repo": ["type": "boolean", "default": false, "description": "True keeps only runs in the same git repository (every worktree) as the calling run."],
                "include_context": ["type": "boolean", "default": false],
            ], required: [])
        case hostHelp:
            return objectSchema(
                properties: [
                    "topic": ["type": "string", "enum": TitioCapabilities.topics.map(\.id)],
                    "query": ["type": "string"],
                    "method": ["type": "string"],
                ],
                required: []
            )
        case hostBatch:
            return objectSchema(properties: [
                "calls": [
                    "type": "array", "minItems": 1, "maxItems": 20,
                    "items": schema(for: genericHostCallTool),
                ],
            ], required: ["calls"])
        case botDelegate:
            return objectSchema(
                properties: operationID.merging([
                    "bot": ["type": "string", "description": "Bot id, exact name or handle, for example developer."],
                    "text": ["type": "string"],
                    "conversation_id": ["type": "string"],
                ]) { _, new in new },
                required: ["bot", "text", operationIDKey]
            )
        case scheduledTaskRunNext:
            return objectSchema(
                properties: operationID.merging([
                    "workspace": ["type": "string", "description": "Workspace name or id."],
                    "task_id": ["type": "string"],
                ]) { _, new in new },
                required: ["workspace", operationIDKey]
            )
        case scheduleOnce:
            return objectSchema(
                properties: operationID.merging([
                    "prompt": ["type": "string", "description": "Complete instruction for the later run, with every detail it needs."],
                    "title": ["type": "string", "description": "Short name shown in Schedule Tasks."],
                    "delay_seconds": ["type": "integer", "minimum": 60, "description": "Run this many seconds from now."],
                    "run_at": ["type": "string", "format": "date-time", "description": "Absolute ISO 8601 instant with time zone."],
                    "workspace": ["type": "string", "description": "Agent App runs only: workspace name or id; defaults to this thread's workspace."],
                ]) { _, new in new },
                required: ["prompt", operationIDKey]
            )
        case genericHostCallTool:
            return objectSchema(
                properties: operationID.merging([
                    "method": ["type": "string", "description": "RemoteCode JSON-RPC method, for example bot.save."],
                    "params": ["type": "object", "description": "The method's params.", "additionalProperties": true],
                ]) { _, new in new },
                required: ["method", operationIDKey]
            )
        case browserScreenshot:
            return objectSchema(
                properties: operationID.merging([
                    "surface_id": ["type": "string", "format": "uuid"],
                    "reason": ["type": "string", "maxLength": 500],
                ]) { _, new in new },
                required: [operationIDKey]
            )
        case chatImage:
            return objectSchema(
                properties: operationID.merging([
                    "paths": [
                        "type": "array", "minItems": 1, "maxItems": chatImageMaxPaths,
                        "items": ["type": "string", "description": "Absolute path of a local image file."],
                    ],
                    "caption": ["type": "string", "maxLength": 500],
                ]) { _, new in new },
                required: ["paths", operationIDKey]
            )
        case resourceKeep:
            return objectSchema(
                properties: operationID.merging([
                    "pid": ["type": "integer", "description": "Process id the calling run started."],
                    "reason": ["type": "string", "description": "The user's own words asking to keep this process."],
                ]) { _, new in new },
                required: ["pid", "reason", operationIDKey]
            )
        case resourceRelease:
            return objectSchema(
                properties: operationID.merging([
                    "id_or_pid": ["type": "string", "description": "Keep item id or process id."],
                ]) { _, new in new },
                required: ["id_or_pid", operationIDKey]
            )
        case resourceList:
            return objectSchema(properties: [:], required: [])
        default:
            return objectSchema(properties: [:], required: [])
        }
    }

    public static func bodyDigest(_ body: String) -> String {
        let digest = SHA256.hash(data: Data(body.utf8))
        var hex = [UInt8]()
        hex.reserveCapacity(64)
        let alphabet = Array("0123456789abcdef".utf8)
        for byte in digest {
            hex.append(alphabet[Int(byte >> 4)])
            hex.append(alphabet[Int(byte & 0x0f)])
        }
        return String(bytes: hex, encoding: .utf8) ?? ""
    }

    public static func allowedClaudeTools(serverName: String) -> [String] {
        toolNames.map { "mcp__\(serverName)__\($0)" }
    }

    private static func objectSchema(properties: [String: Any], required: [String]) -> [String: Any] {
        var schema: [String: Any] = [
            "type": "object",
            "properties": properties,
            "additionalProperties": false,
        ]
        if !required.isEmpty {
            schema["required"] = required
        }
        return schema
    }
}

public enum RemoteCodeHostCatalogDiagnostics {
    public static let log = Logger(subsystem: "io.remotecode.agent", category: "host-catalog")

    public static func authorization(
        decision: String,
        method: String,
        runID: String,
        threadID: String,
        receiptID: String? = nil,
        permission: String? = nil
    ) {
        log.info("host.auth method=\(method, privacy: .public) run=\(runID, privacy: .private(mask: .hash)) thread=\(threadID, privacy: .private(mask: .hash)) decision=\(decision, privacy: .public) receipt=\(receiptID ?? "-", privacy: .private(mask: .hash)) permission=\(permission ?? "-", privacy: .public)")
    }

    public static func timeout(method: String, budget: String, elapsedMilliseconds: Int) {
        log.info("host.rpc.timeout method=\(method, privacy: .public) budget=\(budget, privacy: .public) elapsed_ms=\(elapsedMilliseconds, privacy: .public)")
    }

    public static func receipt(decision: String, method: String, operationID: String) {
        log.info("host.receipt method=\(method, privacy: .public) operation=\(operationID, privacy: .private(mask: .hash)) decision=\(decision, privacy: .public)")
    }
}
