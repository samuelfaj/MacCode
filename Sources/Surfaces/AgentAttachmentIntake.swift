import Foundation
import CoreModel
import Persistence

/// Shared attachment staging pipeline for Agent App threads and Bot Desk chats.
/// Keeps provider capability validation, durable staging, and deduplication
/// identical across both composers.
public enum AgentAttachmentIntake {
    public struct Outcome {
        public let attachments: [AgentAttachment]
        public let error: String?

        public init(attachments: [AgentAttachment], error: String?) {
            self.attachments = attachments
            self.error = error
        }
    }

    public static func stage(
        paths: [String],
        existing: [AgentAttachment],
        snapshot: AgentProviderSnapshot?,
        permissionMode: AgentPermissionMode,
        interactionMode: AgentInteractionMode,
        store: AgentAttachmentStore?
    ) -> Outcome {
        do {
            try AgentProviderRunPreflight.validate(
                snapshot: snapshot,
                interactionMode: interactionMode,
                permissionMode: permissionMode,
                attachments: []
            )
            guard paths.isEmpty || snapshot?.effectiveCapabilities.supportsAttachments == true else {
                throw AgentProviderRunPreflightError.attachmentsUnsupported(
                    snapshot?.displayName ?? "Provider"
                )
            }
            let staged = try store?.stage(paths: paths) ?? AgentAttachmentResolver.resolve(paths: paths)
            try AgentProviderRunPreflight.validate(
                snapshot: snapshot,
                interactionMode: interactionMode,
                permissionMode: permissionMode,
                attachments: existing + staged
            )
            let deduplicationKey: (AgentAttachment) -> String = { attachment in
                if let digest = attachment.sha256, !digest.isEmpty { return "sha256:\(digest)" }
                return attachment.id ?? attachment.path
            }
            var merged = existing
            var known = Set(existing.map(deduplicationKey))
            for attachment in staged where known.insert(deduplicationKey(attachment)).inserted {
                merged.append(attachment)
            }
            return Outcome(attachments: merged, error: nil)
        } catch {
            return Outcome(attachments: existing, error: String(describing: error))
        }
    }
}
