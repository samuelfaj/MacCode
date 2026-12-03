import Foundation
import CoreModel
import Persistence
import SocketServer
import os

public struct PrivateAccountUser: Codable, Equatable, Sendable {
    // Backend spelling: the API ships a misspelled `daysRemaing` key alongside
    // the correct `daysRemaining`. Keep this property name exactly as-is — it
    // must match the wire format until the backend is renamed.
    public let daysRemaing: Int?
    public let daysRemaining: Int
    public let email: String
    public let id: String
    public let subscribed: Bool
}

public struct PrivateAccountSession: Codable, Equatable, Sendable {
    public let accessToken: String
    public let refreshToken: String
    public let user: PrivateAccountUser
}

public struct PrivateSubscriptionSnapshot: Codable, Equatable, Sendable {
    public let daysRemaing: Int?
    public let daysRemaining: Int
    public let email: String
    public let endsAt: String?
    public let portalUrl: String?
    public let renewsAt: String?
    public let status: String
    public let subscribed: Bool
    public let trialEndsAt: String?
}

public struct PrivateBillingOverview: Codable, Equatable, Sendable {
    public struct Plan: Codable, Equatable, Sendable {
        public let billingPeriod: String
        public let priceUsd: Double
        public let provider: String
        public let trialDays: Int
    }

    public let plan: Plan
    public let subscription: PrivateSubscriptionSnapshot
}

public struct PrivatePushDeliveryResult: Codable, Equatable, Sendable {
    public let delivered: Bool
    public let errorCode: String?
    public let shouldDropSubscription: Bool
    public let providerHTTPStatus: Int?
    public let providerRetryable: Bool?

    init(delivered: Bool, errorCode: String?, shouldDropSubscription: Bool,
         providerHTTPStatus: Int? = nil, providerRetryable: Bool? = nil) {
        self.delivered = delivered
        self.errorCode = errorCode
        self.shouldDropSubscription = shouldDropSubscription
        self.providerHTTPStatus = providerHTTPStatus
        self.providerRetryable = providerRetryable
    }

    var retryable: Bool {
        guard !delivered, !shouldDropSubscription else { return false }
        if let providerRetryable { return providerRetryable }
        if let providerHTTPStatus { return isRetryableHTTPStatus(providerHTTPStatus) }
        // A provider answer with no code is not proof of a permanent failure;
        // keep the wake instead of discarding it on an unknown shape.
        guard let errorCode else { return true }
        if errorCode.hasPrefix("push/provider-unavailable-") { return true }
        let reason = Self.normalizedReason(errorCode)
        if let status = Self.statusCode(in: reason) { return isRetryableHTTPStatus(status) }
        return Self.transientReasons.contains(reason)
    }

    /// Backend reasons arrive as `apns/TooManyRequests`, `apns/status-503`, or
    /// `fcm/messaging/server-unavailable`; compare the provider-qualified tail.
    private static func normalizedReason(_ errorCode: String) -> String {
        (errorCode.lowercased().split(separator: "/").last.map(String.init) ?? "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
    }

    /// The backend substitutes `status-NNN` when APNs returns no JSON `reason`.
    /// Those numbers must use the same HTTP retry rule as thrown responses.
    private static func statusCode(in reason: String) -> Int? {
        let digits: Substring
        if reason.hasPrefix("status"), reason.count > "status".count {
            digits = reason.dropFirst("status".count)
        } else if !reason.isEmpty, reason.allSatisfy(\.isNumber) {
            digits = reason[...]
        } else {
            return nil
        }
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber) else { return nil }
        return Int(digits)
    }

    private static let transientReasons: Set<String> = [
        "timeout", "requesttimeout", "requesttimedout", "requesterror", "requestfailed",
        "throttled", "toomanyrequests", "toomanyprovidertokenupdates",
        "internalservererror", "internalerror", "internalserviceerror",
        "serviceunavailable", "serverunavailable", "unavailable", "shutdown", "idletimeout",
        "quotaexceeded", "resourceexhausted", "nosenderconfigured", "429", "500", "502", "503", "504",
    ]
}

// MARK: - Live Activity push content-state contract (host <-> iOS)
//
// CONTRACT PIN: an APNs Live Activity push carries a `content-state` dictionary
// that the iOS ActivityKit runtime decodes DIRECTLY into the on-device
// `RemoteCodeActivityAttributes.ContentState` via that struct's synthesized
// `Codable`. The keys below MUST therefore match that struct's stored-property
// names exactly (title, statusLine, preview, phase, activeThreadCount,
// updatedAt, runStartDate?, workspaceId?, threadId?, petState?, petFrame?). `phase` is the raw
// ThreadLiveActivityPhase string ("running" / "completed" / "failed"). This is
// the single schema both platforms agree on; the older chatId/chatTitle/
// elapsedSeconds shape (T025) is retired in favour of this one.
public struct PrivateLiveActivityContentState: Codable, Equatable, Sendable {
    public let title: String
    public let statusLine: String
    public let preview: String
    /// "running" | "completed" | "failed" -- the ThreadLiveActivityPhase raw value.
    public let phase: String
    public let activeThreadCount: Int
    /// Seconds since 1970 (UNIX epoch) so JS/native backends and the iOS decode
    /// agree on a single absolute time base regardless of JSONEncoder defaults.
    public let updatedAt: Double
    /// Run start (seconds since 1970) when a single thread is active; nil otherwise.
    public let runStartDate: Double?
    public let workspaceId: String?
    public let threadId: String?
    public let petState: String?
    public let petFrame: Int?
    public let titioFocus: TitioLiveActivityFocus?

    public init(
        title: String,
        statusLine: String,
        preview: String,
        phase: String,
        activeThreadCount: Int,
        updatedAt: Double,
        runStartDate: Double? = nil,
        workspaceId: String? = nil,
        threadId: String? = nil,
        petState: String? = nil,
        petFrame: Int? = nil,
        titioFocus: TitioLiveActivityFocus? = nil
    ) {
        self.title = title
        self.statusLine = statusLine
        self.preview = preview
        self.phase = phase
        self.activeThreadCount = activeThreadCount
        self.updatedAt = updatedAt
        self.runStartDate = runStartDate
        self.workspaceId = workspaceId
        self.threadId = threadId
        self.petState = petState
        self.petFrame = petFrame
        self.titioFocus = titioFocus
    }
}

/// Host-side equivalent of the iOS `ThreadLiveActivitySnapshot`: the minimal,
/// pure input the host has at a run-lifecycle boundary, from which the
/// Live Activity push payload (`PrivateLiveActivityContentState`) is built.
public struct PrivateLiveActivitySnapshot: Equatable, Sendable {
    public let title: String
    public let statusLine: String
    public let preview: String
    public let phase: String
    public let activeThreadCount: Int
    public let updatedAt: Date
    public let runStartDate: Date?
    public let workspaceId: String?
    public let threadId: String?
    public let petState: String
    public let petFrame: Int

    public init(
        title: String,
        statusLine: String,
        preview: String,
        phase: String,
        activeThreadCount: Int,
        updatedAt: Date,
        runStartDate: Date? = nil,
        workspaceId: String? = nil,
        threadId: String? = nil,
        petState: String? = nil,
        petFrame: Int = 0
    ) {
        self.title = title
        self.statusLine = statusLine
        self.preview = preview
        self.phase = phase
        self.activeThreadCount = activeThreadCount
        self.updatedAt = updatedAt
        self.runStartDate = runStartDate
        self.workspaceId = workspaceId
        self.threadId = threadId
        self.petState = petState ?? Self.fallbackPetState(for: phase)
        self.petFrame = petFrame
    }

    /// Pure payload builder (the host-side seam unit-tested in isolation):
    /// projects this snapshot into the wire content-state both platforms decode.
    public func contentState() -> PrivateLiveActivityContentState {
        PrivateLiveActivityContentState(
            title: title,
            statusLine: statusLine,
            preview: preview,
            phase: phase,
            activeThreadCount: activeThreadCount,
            updatedAt: updatedAt.timeIntervalSince1970,
            runStartDate: runStartDate?.timeIntervalSince1970,
            workspaceId: workspaceId,
            threadId: threadId,
            petState: petState,
            petFrame: petFrame
        )
    }

    /// Builds a mid-run "running" snapshot for a Live Activity `.update` heartbeat.
    /// Extracted (like `terminal`) so the title fallback, preview selection and
    /// 140-char clamp are unit-testable without driving the coordinator.
    /// `lastUpdatePreview` (alias of historical `finalMessage`) is the latest
    /// assistant/tool progress line for the single-active description.
    public static func running(
        threadId: String,
        workspaceId: String?,
        title: String?,
        finalMessage: String?,
        runStartDate: Date?,
        now: Date = Date()
    ) -> PrivateLiveActivitySnapshot {
        running(
            threadId: threadId,
            workspaceId: workspaceId,
            title: title,
            lastUpdatePreview: finalMessage,
            runStartDate: runStartDate,
            now: now
        )
    }

    /// Single-active mid-run snapshot with explicit last-update preview text.
    public static func running(
        threadId: String,
        workspaceId: String?,
        title: String?,
        lastUpdatePreview: String?,
        runStartDate: Date?,
        now: Date = Date()
    ) -> PrivateLiveActivitySnapshot {
        let normalizedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = (normalizedTitle?.isEmpty == false) ? normalizedTitle! : L("Thread")
        let updateText = lastUpdatePreview?.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = (updateText?.isEmpty == false) ? String(updateText!.prefix(140)) : displayTitle
        return PrivateLiveActivitySnapshot(
            title: displayTitle,
            statusLine: L("Working…"),
            preview: preview,
            phase: "running",
            activeThreadCount: 1,
            updatedAt: now,
            runStartDate: runStartDate,
            workspaceId: workspaceId,
            threadId: threadId,
            petState: "coding"
        )
    }

    /// Maps a terminal `AgentRunStatus` to a running/terminal Live Activity
    /// snapshot, reusing the same English copy the alert path ships. Returns nil
    /// for non-terminal phases (pending/running) so only real lifecycle ends
    /// fire a terminal Live Activity push.
    public static func terminal(
        threadId: String,
        title: String?,
        phase: AgentRunStatus,
        now: Date = Date()
    ) -> PrivateLiveActivitySnapshot? {
        let displayTitle = L("Run")
        let mappedPhase: String
        let petState: String
        let statusLine: String
        let previewSuffix: String
        switch phase {
        case .completed:
            mappedPhase = "completed"
            petState = "success"
            statusLine = L("Finished")
            previewSuffix = L("response is ready.")
        case .cancelled:
            mappedPhase = "failed"
            petState = "interrupted"
            statusLine = L("Stopped")
            previewSuffix = L("was stopped.")
        case .interrupted:
            mappedPhase = "failed"
            petState = "interrupted"
            statusLine = L("Interrupted")
            previewSuffix = L("was interrupted.")
        case .failed:
            mappedPhase = "failed"
            petState = "failed"
            statusLine = L("Failed")
            previewSuffix = L("ended with an error.")
        case .pending, .running:
            return nil
        }
        return PrivateLiveActivitySnapshot(
            title: displayTitle,
            statusLine: statusLine,
            preview: "\(displayTitle) \(previewSuffix)",
            phase: mappedPhase,
            activeThreadCount: 0,
            updatedAt: now,
            workspaceId: nil,
            threadId: threadId,
            petState: petState
        )
    }

    private static func fallbackPetState(for phase: String) -> String {
        switch phase {
        case "completed": return "success"
        case "failed": return "failed"
        default: return "coding"
        }
    }
}

/// Idempotency-key namespace for Live Activity pushes, parallel to the
/// `thread.<id>.<outcome>` keys the alert path uses. Kept distinct so a Live
/// Activity update and an alert for the same run never collide on the backend.
public enum PrivateLiveActivityEvent: String, Codable, Equatable, Sendable {
    case start
    case update
    case end
}

struct PrivateLiveActivityDeliveryRequestBody<ContentState: Encodable>: Encodable {
    let contentState: ContentState
    let event: String
    let liveActivityToken: String
    let pushToken: String
    let pushTokenType: String
    let timestampSeconds: Int64
}

public enum PrivateLiveActivityV2TokenKind: String, Codable, Equatable, Sendable {
    case pushToStart
    case update
}

public struct PrivateLiveActivityV2TokenRegistration: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let activityKey: String
    public let deviceId: String
    public let environment: PrivatePushEnvironment
    public let token: String
    public let tokenKind: PrivateLiveActivityV2TokenKind
    public let hostId: String?
    public let bootEpoch: UInt64?
    public let activityGeneration: UInt64?
    public let activitySessionId: String?
    public let activityId: String?

    public init(
        protocolVersion: Int = 2,
        activityKey: String = "active-threads",
        deviceId: String,
        environment: PrivatePushEnvironment,
        token: String,
        tokenKind: PrivateLiveActivityV2TokenKind,
        hostId: String? = nil,
        bootEpoch: UInt64? = nil,
        activityGeneration: UInt64? = nil,
        activitySessionId: String? = nil,
        activityId: String? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.activityKey = activityKey
        self.deviceId = deviceId
        self.environment = environment
        self.token = token
        self.tokenKind = tokenKind
        self.hostId = hostId
        self.bootEpoch = bootEpoch
        self.activityGeneration = activityGeneration
        self.activitySessionId = activitySessionId
        self.activityId = activityId
    }
}

public struct LiveActivityTokenOwnership: Codable, Equatable, Hashable, Sendable {
    public let activityId: String
    public let hostId: String
    public let bootEpoch: UInt64
    public let activityGeneration: UInt64
    public let activitySessionId: String

    public init(activityId: String, hostId: String, bootEpoch: UInt64, activityGeneration: UInt64, activitySessionId: String) {
        self.activityId = activityId
        self.hostId = hostId
        self.bootEpoch = bootEpoch
        self.activityGeneration = activityGeneration
        self.activitySessionId = activitySessionId
    }
}

public struct PrivateLiveActivityV2TokenRegistrationAck: Codable, Equatable, Sendable {
    public struct Token: Codable, Equatable, Sendable {
        public let activityKey: String
        public let deviceId: String
        public let environment: PrivatePushEnvironment
        public let tokenKind: PrivateLiveActivityV2TokenKind
        public let hostId: String?
        public let bootEpoch: UInt64?
        public let activityGeneration: UInt64?
        public let activitySessionId: String?
        public let activityId: String?

        public var ownership: LiveActivityTokenOwnership? {
            guard let activityId, let hostId, let bootEpoch, let activityGeneration, let activitySessionId else { return nil }
            return LiveActivityTokenOwnership(
                activityId: activityId, hostId: hostId, bootEpoch: bootEpoch,
                activityGeneration: activityGeneration, activitySessionId: activitySessionId
            )
        }
    }

    public let token: Token
}

/// Flat backend v2 request. This is the single adapter between the internal
/// host projection and `/live-activities/deliver`; ActivityKit content-state
/// nesting remains a backend responsibility.
public struct PrivateLiveActivityV2DeliveryRequest: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public let activityKey: String
    public let activitySessionId: String
    public let hostId: String
    public let bootEpoch: UInt64
    public let activityGeneration: UInt64
    public let revision: Int64
    public let urgency: String?
    public let reconcilesPriorSessions: Bool?
    public let event: PrivateLiveActivityEvent
    public let deviceId: String
    public let environment: PrivatePushEnvironment
    public let phase: PrivateLiveActivityProjectionPhase
    public let activeThreadCount: Int
    public let title: String
    public let statusLine: String
    public let preview: String
    public let updatedAtEpochSeconds: Int64
    public let runStartEpochSeconds: Int64?
    public let workspaceId: String?
    public let threadId: String?
    public let petState: String?
    public let titioFocus: TitioLiveActivityFocus?

    public init(delivery: LiveActivitySyncDelivery, target: PrivatePushTargetRecord) {
        protocolVersion = 2
        activityKey = "active-threads"
        activitySessionId = delivery.projection.sessionId
        hostId = delivery.projection.hostId
        bootEpoch = UInt64(delivery.projection.epoch) ?? 0
        activityGeneration = delivery.activityGeneration
        revision = delivery.projection.revision
        urgency = delivery.urgency
        reconcilesPriorSessions = delivery.reconcilesPriorSessions
        event = delivery.event
        deviceId = target.deviceId
        environment = target.environment
        phase = delivery.projection.phase
        activeThreadCount = delivery.projection.activeThreadCount
        title = delivery.projection.title
        statusLine = delivery.projection.statusLine
        preview = delivery.projection.preview
        updatedAtEpochSeconds = Int64(delivery.projection.updatedAt)
        runStartEpochSeconds = delivery.projection.runStartDate.map(Int64.init)
        workspaceId = delivery.projection.workspaceId
        threadId = delivery.projection.threadId
        petState = delivery.projection.petState
        titioFocus = delivery.projection.titioFocus
    }
}

public protocol PrivateAccountAPI: Sendable {
    func login(email: String, password: String) async throws -> PrivateAccountSession
    func register(email: String, password: String) async throws -> PrivateAccountSession
    func currentUser(accessToken: String) async throws -> PrivateAccountUser
    func refresh(refreshToken: String) async throws -> PrivateAccountSession
    func logout(refreshToken: String) async throws
    func billingOverview(accessToken: String) async throws -> PrivateBillingOverview
    func createPortal(accessToken: String) async throws -> URL
    func deliverAlert(accessToken: String, title: String, body: String, data: [String: String], pushToken: String, pushTokenType: String, idempotencyKey: String, silent: Bool) async throws -> PrivatePushDeliveryResult
    func deliverLiveActivity(accessToken: String, event: String, contentState: PrivateLiveActivityContentState, timestampSeconds: Int64, liveActivityToken: String, pushToken: String, pushTokenType: String, idempotencyKey: String) async throws -> PrivatePushDeliveryResult
    func registerLiveActivityTokenV2(accessToken: String, registration: PrivateLiveActivityV2TokenRegistration) async throws -> PrivateLiveActivityV2TokenRegistrationAck
    func deliverLiveActivityV2(accessToken: String, request: PrivateLiveActivityV2DeliveryRequest, idempotencyKey: String) async throws -> PrivateLiveActivityV2DeliveryAck
}

public extension PrivateAccountAPI {
    func register(email: String, password: String) async throws -> PrivateAccountSession {
        throw PrivateAccountAPIError.invalidResponse
    }

    func registerLiveActivityTokenV2(
        accessToken: String,
        registration: PrivateLiveActivityV2TokenRegistration
    ) async throws -> PrivateLiveActivityV2TokenRegistrationAck {
        throw PrivateAccountAPIError.invalidResponse
    }

    func deliverLiveActivityV2(
        accessToken: String,
        request: PrivateLiveActivityV2DeliveryRequest,
        idempotencyKey: String
    ) async throws -> PrivateLiveActivityV2DeliveryAck {
        throw PrivateAccountAPIError.invalidResponse
    }
}

public enum PrivateAccountAPIError: Error, Equatable {
    case invalidResponse
    case http(Int)
    /// A 404 whose body names the backend's machine-readable `code`. The status
    /// alone cannot tell a device row that is not created yet
    /// (`push_device_not_found`) from a token the route will never accept again.
    case httpCoded(Int, code: String?)
    /// 409 with the backend's machine-readable `code`, so callers never guess why it conflicted.
    case conflict(code: String?)
}

public final class URLSessionPrivateAccountAPI: PrivateAccountAPI, @unchecked Sendable {
    static let liveActivityV2DeliveryPath = "/v1/private/push-notification/live-activities/deliver"
    static let liveActivityV2TokensPath = "/v1/private/push-notification/live-activities/tokens"

    private let baseURL: URL
    private let session: URLSession
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    public init(baseURL: URL = URL(string: "https://private.remotecode.io")!, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public func login(email: String, password: String) async throws -> PrivateAccountSession {
        struct Body: Encodable { let email: String; let password: String }
        return try await request(path: "/v1/private/auth/login", method: "POST", body: Body(email: email, password: password))
    }

    public func register(email: String, password: String) async throws -> PrivateAccountSession {
        struct Body: Encodable { let email: String; let password: String }
        return try await request(path: "/v1/private/auth/register", method: "POST", body: Body(email: email, password: password))
    }

    public func currentUser(accessToken: String) async throws -> PrivateAccountUser {
        struct Response: Decodable { let user: PrivateAccountUser }
        let response: Response = try await request(path: "/v1/private/me", method: "GET", accessToken: accessToken)
        return response.user
    }

    public func refresh(refreshToken: String) async throws -> PrivateAccountSession {
        struct Body: Encodable { let refreshToken: String }
        return try await request(path: "/v1/private/auth/refresh", method: "POST", body: Body(refreshToken: refreshToken))
    }

    public func logout(refreshToken: String) async throws {
        struct Body: Encodable { let refreshToken: String }
        try await requestEmpty(path: "/v1/private/auth/logout", method: "POST", body: Body(refreshToken: refreshToken))
    }

    public func billingOverview(accessToken: String) async throws -> PrivateBillingOverview {
        struct Response: Decodable { let billing: PrivateBillingOverview }
        let response: Response = try await request(path: "/v1/private/billing", method: "GET", accessToken: accessToken)
        return response.billing
    }

    public func createPortal(accessToken: String) async throws -> URL {
        struct Response: Decodable { let portalUrl: URL }
        let response: Response = try await request(path: "/v1/private/billing/portal", method: "POST", accessToken: accessToken)
        return response.portalUrl
    }

    public func deliverAlert(accessToken: String, title: String, body: String, data: [String: String], pushToken: String, pushTokenType: String, idempotencyKey: String, silent: Bool = false) async throws -> PrivatePushDeliveryResult {
        struct Body: Encodable {
            let body: String
            let data: [String: String]?
            let pushToken: String
            let pushTokenType: String
            let silent: Bool?
            let title: String
        }
        // One HTTP attempt here. Callers own retries so they can revalidate the
        // account, pairing and push token before replaying the same key.
        return try await request(
            path: "/v1/private/push-notification/alert",
            method: "POST",
            accessToken: accessToken,
            body: Body(
                body: body,
                data: data.isEmpty ? nil : data,
                pushToken: pushToken,
                pushTokenType: pushTokenType,
                silent: silent ? true : nil,
                title: title
            ),
            idempotencyKey: idempotencyKey,
            timeout: silent ? SilentWakeDeliveryPolicy.requestTimeoutSeconds : nil
        )
    }

    public func deliverLiveActivity(
        accessToken: String,
        event: String,
        contentState: PrivateLiveActivityContentState,
        timestampSeconds: Int64,
        liveActivityToken: String,
        pushToken: String,
        pushTokenType: String,
        idempotencyKey: String
    ) async throws -> PrivatePushDeliveryResult {
        return try await request(
            path: "/v1/private/push-notification/deliver",
            method: "POST",
            accessToken: accessToken,
            body: PrivateLiveActivityDeliveryRequestBody(
                contentState: contentState,
                event: event,
                liveActivityToken: liveActivityToken,
                pushToken: pushToken,
                pushTokenType: pushTokenType,
                timestampSeconds: timestampSeconds
            ),
            idempotencyKey: idempotencyKey,
            timeout: LiveActivityDeliveryPolicy.requestTimeoutSeconds
        )
    }

    public func deliverLiveActivityV2(
        accessToken: String,
        request deliveryRequest: PrivateLiveActivityV2DeliveryRequest,
        idempotencyKey: String
    ) async throws -> PrivateLiveActivityV2DeliveryAck {
        try await request(
            path: Self.liveActivityV2DeliveryPath,
            method: "POST",
            accessToken: accessToken,
            body: deliveryRequest,
            idempotencyKey: idempotencyKey,
            timeout: LiveActivityDeliveryPolicy.requestTimeoutSeconds
        )
    }

    public func registerLiveActivityTokenV2(
        accessToken: String,
        registration: PrivateLiveActivityV2TokenRegistration
    ) async throws -> PrivateLiveActivityV2TokenRegistrationAck {
        try await request(
            path: Self.liveActivityV2TokensPath,
            method: "POST",
            accessToken: accessToken,
            body: registration,
            timeout: LiveActivityDeliveryPolicy.requestTimeoutSeconds
        )
    }

    private func request<Response: Decodable>(
        path: String,
        method: String,
        accessToken: String? = nil,
        body: (any Encodable)? = nil,
        idempotencyKey: String? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> Response {
        let normalizedPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        var request = URLRequest(url: baseURL.appendingPathComponent(normalizedPath))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let accessToken {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }
        if let idempotencyKey {
            request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try encoder.encode(AnyEncodable(body))
        }
        if let timeout {
            // Explicit 10–12s band so a hung Live Activity HTTPS call cannot
            // pin a device lane indefinitely.
            request.timeoutInterval = timeout
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PrivateAccountAPIError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw Self.failure(status: http.statusCode, body: data) }
        do { return try decoder.decode(Response.self, from: data) }
        catch is DecodingError { throw PrivateAccountAPIError.invalidResponse }
    }

    private func requestEmpty(
        path: String,
        method: String,
        accessToken: String? = nil,
        body: (any Encodable)? = nil
    ) async throws {
        let normalizedPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        var request = URLRequest(url: baseURL.appendingPathComponent(normalizedPath))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let accessToken {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try encoder.encode(AnyEncodable(body))
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PrivateAccountAPIError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw Self.failure(status: http.statusCode, body: data) }
    }

    static func failure(status: Int, body: Data) -> PrivateAccountAPIError {
        // A 409 always carries its code. A 404 keeps the code too, because the
        // backend answers `push_device_not_found` before it creates the device
        // row; any other status stays a bare code so existing callers keep
        // matching `.http`.
        guard status == 409 || status == 404 else { return .http(status) }
        struct ErrorBody: Decodable { let code: String? }
        let code = (try? JSONDecoder().decode(ErrorBody.self, from: body))?.code
        guard status != 409 else { return .conflict(code: code) }
        guard let code, !code.isEmpty else { return .http(status) }
        return .httpCoded(status, code: code)
    }
}

public final class PrivateAccountSessionStore: @unchecked Sendable {
    private static let log = Logger(subsystem: "io.remotecode.app", category: "private-account")
    private let repo: SettingsRepository
    private let key = "private.account.session"
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    /// Shared settings store for durable silent-wake outbox persistence.
    public var settingsRepository: SettingsRepository { repo }

    public init(repo: SettingsRepository) {
        self.repo = repo
    }

    public func load() -> PrivateAccountSession? {
        session(fromJSON: loadRawJSON())
    }

    func loadForDelivery() throws -> PrivateAccountSession? {
        guard let json = try repo.get(key), !json.isEmpty else { return nil }
        return try decoder.decode(PrivateAccountSession.self, from: Data(json.utf8))
    }

    /// Raw settings blob so callers can skip JSONDecoder when the session is unchanged.
    public func loadRawJSON() -> String? {
        try? repo.get(key)
    }

    public func session(fromJSON json: String?) -> PrivateAccountSession? {
        guard let json, !json.isEmpty, let data = json.data(using: .utf8) else { return nil }
        return try? decoder.decode(PrivateAccountSession.self, from: data)
    }

    /// Returns whether the session reached settings. Every reader (`load()`)
    /// goes through settings, so `false` means the sign-in is not durable —
    /// callers with a user surface must say so instead of reporting success.
    @discardableResult
    public func save(_ session: PrivateAccountSession) -> Bool {
        write(session, onlyIfRefreshToken: nil)
    }

    /// Saves `session` only while the stored one still holds `refreshToken`,
    /// atomically against every other writer of this settings key.
    @discardableResult
    func save(_ session: PrivateAccountSession, ifStoredRefreshToken refreshToken: String) -> Bool {
        write(session, onlyIfRefreshToken: refreshToken)
    }

    /// Writers in this process use separate store instances over one settings
    /// key; one lock keeps a conditional save from interleaving with them.
    private static let writeLock = NSLock()

    private func write(_ session: PrivateAccountSession, onlyIfRefreshToken expected: String?) -> Bool {
        guard let data = try? encoder.encode(session),
              let json = String(data: data, encoding: .utf8) else {
            Self.log.error("private account session encode failed")
            return false
        }
        do {
            let written = try Self.writeLock.withLock { () -> Bool in
                if let expected, load()?.refreshToken != expected { return false }
                try repo.set(key, json)
                return true
            }
            if written { publishAccountChanged() }
            return written
        } catch {
            Self.log.error("private account session save failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Returns whether the stored session was removed. `false` leaves the old
    /// session readable, so a caller must not paint a signed-out state.
    @discardableResult
    public func clear() -> Bool { clear(ifAccessToken: nil) }

    @discardableResult
    func clear(ifAccessToken expected: String?) -> Bool {
        do {
            let cleared = try Self.writeLock.withLock {
                if let expected, load()?.accessToken != expected { return false }
                try repo.set(key, "")
                return true
            }
            guard cleared else { return false }
            publishAccountChanged()
            return true
        } catch {
            Self.log.error("private account session clear failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    private func publishAccountChanged() {
        let publish = {
            NotificationCenter.default.post(name: .rc2PrivateAccountChanged, object: nil)
        }
        if Thread.isMainThread {
            publish()
        } else {
            DispatchQueue.main.async(execute: publish)
        }
    }
}

public struct PrivatePushTarget: Codable, Equatable, Sendable {
    public let deviceId: String?
    public let liveActivityToken: String?
    public let pushToken: String
    public let pushTokenType: String
    public let updatedAt: Date
    public var accountID: String? = nil
    public var serverID: String? = nil
    public var environment: PrivatePushEnvironment? = nil
    public var pairingOwner: String? = nil

    fileprivate var alertLane: String {
        [accountID ?? "", serverID ?? "", deviceId ?? pushToken].map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
    }

    func hasSameAlertRoute(as other: Self) -> Bool {
        deviceId == other.deviceId && accountID == other.accountID && serverID == other.serverID
            && environment == other.environment && pairingOwner == other.pairingOwner
            && pushToken == other.pushToken && pushTokenType == other.pushTokenType
    }

    var recipient: SilentWakeRecipient? {
        guard let accountID, !accountID.isEmpty, let serverID, !serverID.isEmpty,
              let deviceId, !deviceId.isEmpty, let environment else { return nil }
        return SilentWakeRecipient(accountID: accountID, hostID: serverID, deviceID: deviceId, environment: environment, pairingOwner: pairingOwner)
    }
}

public enum PrivatePushTokenPurpose: String, Codable, Equatable, Sendable {
    case alert
    case pushToStart = "push_to_start"
    case activityUpdate = "activity_update"
}

public enum PrivatePushEnvironment: String, Codable, Hashable, Sendable {
    case sandbox
    case production
}

public struct PrivatePushTargetRecord: Codable, Equatable, Sendable {
    public let deviceId: String
    public let serverId: String
    public let purpose: PrivatePushTokenPurpose
    public let environment: PrivatePushEnvironment
    public let token: String
    public let activityGeneration: UInt64?
    public let activityId: String?
    public let bootEpoch: UInt64?
    public let activitySessionId: String?
    public let contractVersion: Int
    public let capabilities: [String]?
    public let accountID: String?
    public let pushTokenType: String?
    public let pairingOwner: String?
    public let updatedAt: Date

    public init(
        deviceId: String,
        serverId: String,
        purpose: PrivatePushTokenPurpose,
        environment: PrivatePushEnvironment,
        token: String,
        activityGeneration: UInt64? = nil,
        activityId: String? = nil,
        bootEpoch: UInt64? = nil,
        activitySessionId: String? = nil,
        contractVersion: Int = 1,
        capabilities: [String]? = nil,
        accountID: String? = nil,
        pushTokenType: String? = nil,
        pairingOwner: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.deviceId = deviceId
        self.serverId = serverId
        self.purpose = purpose
        self.environment = environment
        self.token = token
        self.activityGeneration = activityGeneration
        self.activityId = activityId
        self.bootEpoch = bootEpoch
        self.activitySessionId = activitySessionId
        self.contractVersion = contractVersion
        self.capabilities = capabilities
        self.accountID = accountID
        self.pushTokenType = pushTokenType
        self.pairingOwner = pairingOwner
        self.updatedAt = updatedAt
    }

    public var supportsLiveActivityV2: Bool {
        contractVersion >= 2 && (capabilities ?? []).contains("live_activity_v2")
    }

    public var ownership: LiveActivityTokenOwnership? {
        guard purpose == .activityUpdate,
              let activityId,
              let bootEpoch,
              let activityGeneration,
              let activitySessionId else { return nil }
        return LiveActivityTokenOwnership(
            activityId: activityId,
            hostId: serverId,
            bootEpoch: bootEpoch,
            activityGeneration: activityGeneration,
            activitySessionId: activitySessionId
        )
    }

    public func bound(to ownership: LiveActivityTokenOwnership) -> PrivatePushTargetRecord {
        PrivatePushTargetRecord(
            deviceId: deviceId,
            serverId: ownership.hostId,
            purpose: purpose,
            environment: environment,
            token: token,
            activityGeneration: ownership.activityGeneration,
            activityId: ownership.activityId,
            bootEpoch: ownership.bootEpoch,
            activitySessionId: ownership.activitySessionId,
            contractVersion: contractVersion,
            capabilities: capabilities,
            accountID: accountID,
            pushTokenType: pushTokenType, pairingOwner: pairingOwner,
            updatedAt: updatedAt
        )
    }
}

public final class PrivatePushTargetStore: @unchecked Sendable {
    private let repo: SettingsRepository
    private let key = "private.push.target"
    /// Per-device legacy targets. `key` stays the most recently registered one
    /// for older readers; this list lets two legacy devices keep receiving.
    private let legacyTargetsKey = "private.push.targets.legacy.v2"
    private let recordsKey = "private.push.targets.v2"
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()
    private static let lock = NSLock()

    public init(repo: SettingsRepository) {
        self.repo = repo
    }

    public func load() -> PrivatePushTarget? { try? loadLegacy() }

    private func loadLegacy() throws -> PrivatePushTarget? {
        guard let json = try repo.get(key), !json.isEmpty else { return nil }
        return try decoder.decode(PrivatePushTarget.self, from: Data(json.utf8))
    }

    /// Current pairing-owner fingerprints; an explicit owner absent here is revoked.
    func eligiblePairingOwners() throws -> Set<String> {
        try Self.lock.withLock { try eligiblePairingOwnersUnlocked() }
    }

    /// Legacy Live Activity targets that can receive this host's acceptance
    /// push. A revoked pairing owner fails closed, as it already does for alerts.
    func liveActivityLegacyTargets(hostID: String?) throws -> [PrivatePushTarget] {
        try Self.lock.withLock {
            let owners = try eligiblePairingOwnersUnlocked()
            return try legacyTargetsUnlocked().filter { target in
                guard let token = target.liveActivityToken,
                      !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
                guard target.serverID == nil || target.serverID == hostID else { return false }
                guard let owner = target.pairingOwner else { return true }
                return owners.contains(owner)
            }
        }
    }

    private func legacyTargetsUnlocked() throws -> [PrivatePushTarget] {
        var merged = try loadLegacyTargetsUnlocked()
        if let current = try loadLegacy(), !merged.contains(where: { $0 == current }) {
            merged.append(current)
        }
        var byDevice: [String: PrivatePushTarget] = [:]
        for target in merged {
            byDevice[target.deviceId ?? "token:\(target.pushToken)"] = target
        }
        return byDevice.values.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt < $1.updatedAt }
            return ($0.deviceId ?? "") < ($1.deviceId ?? "")
        }
    }

    private func eligiblePairingOwnersUnlocked() throws -> Set<String> {
        Set(try eligiblePairingOwnersByDeviceUnlocked().values)
    }

    private func eligiblePairingOwnersByDeviceUnlocked() throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try repo.pairedDevices().filter {
            $0.revokedAt == nil && JSONRPCDispatcher.isAuthorized(method: "private.push_token.update", grantedCapabilities: $0.capabilities)
                && JSONRPCDispatcher.isAuthorized(method: "agent.thread.list", grantedCapabilities: $0.capabilities)
        }.map { ($0.id, LocalAuthAdapter.opaqueAuthorizedOwnerFingerprint(stableIdentity: "token:\($0.tokenHash)")) })
    }

    private func loadLegacyTargetsUnlocked() throws -> [PrivatePushTarget] {
        guard let json = try repo.get(legacyTargetsKey), !json.isEmpty else { return [] }
        return try decoder.decode([PrivatePushTarget].self, from: Data(json.utf8))
    }

    private func saveLegacyTargetsUnlocked(_ targets: [PrivatePushTarget]) throws {
        let data = try encoder.encode(targets)
        try repo.set(legacyTargetsKey, String(decoding: data, as: UTF8.self))
    }

    /// The same phone re-registering replaces its own legacy row; a second
    /// device keeps its row instead of taking over the single slot.
    private static func sameLegacyTarget(_ lhs: PrivatePushTarget, _ rhs: PrivatePushTarget) -> Bool {
        if let left = lhs.deviceId, !left.isEmpty, let right = rhs.deviceId, !right.isEmpty {
            return left == right
        }
        return lhs.pushToken == rhs.pushToken
    }

    /// Persists the legacy single-device push target used by alert + Live Activity
    /// delivery. **Never clobbers a stored Live Activity token with nil/empty** —
    /// iOS often re-registers APNs alert tokens without re-sending the push-to-
    /// start token (especially after a Mac app update when the phone stays idle).
    /// Throws when the settings store cannot be read or written: swallowing the
    /// failure let `privatePushTokenUpdate` answer `{"ok": true}` to iOS while no
    /// push target was persisted.
    public func save(pushToken: String, pushTokenType: String, liveActivityToken: String?, deviceId: String?) throws {
        try save(pushToken: pushToken, pushTokenType: pushTokenType, liveActivityToken: liveActivityToken, deviceId: deviceId,
                 serverID: nil, pairingOwner: nil, accountID: PrivateAccountSessionStore(repo: repo).loadForDelivery()?.user.id)
    }

    func save(pushToken: String, pushTokenType: String, liveActivityToken: String?, deviceId: String?, serverID: String?, pairingOwner: String?, accountID: String?) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        // A swallowed read failure would drop `previous` and clear the stored
        // Live Activity token with nil — the case the contract above forbids.
        let device = deviceId.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        func sameOwner(_ row: PrivatePushTarget) -> Bool {
            row.accountID == accountID && row.serverID == serverID && row.pairingOwner == pairingOwner
                && (device.map { id in id == row.deviceId } ?? (row.pushToken == pushToken))
        }
        var legacyTargets: [PrivatePushTarget]
        do {
            legacyTargets = try legacyTargetsUnlocked()
        } catch let error as DecodingError {
            // Repair only a malformed compatibility mirror backed by the same durable route.
            legacyTargets = try loadLegacyTargetsUnlocked()
            guard legacyTargets.contains(where: { sameOwner($0) && $0.pushToken == pushToken && $0.pushTokenType == pushTokenType }) else { throw error }
        }
        let previous = legacyTargets.last(where: sameOwner)
        let resolvedLiveActivityToken = liveActivityToken.flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        } ?? previous?.liveActivityToken
        let resolvedDeviceId = device ?? previous?.deviceId
        let target = PrivatePushTarget(
            deviceId: resolvedDeviceId,
            liveActivityToken: resolvedLiveActivityToken,
            pushToken: pushToken,
            pushTokenType: pushTokenType,
            updatedAt: Date(),
            accountID: accountID, serverID: serverID, pairingOwner: pairingOwner
        )
        let data = try encoder.encode(target)
        try repo.set(key, String(decoding: data, as: UTF8.self))
        legacyTargets.removeAll { Self.sameLegacyTarget($0, target) }
        legacyTargets.append(target)
        try saveLegacyTargetsUnlocked(legacyTargets)
    }

    public func clear() {
        Self.lock.withLock {
            try? repo.set(key, "")
            try? repo.set(legacyTargetsKey, "")
        }
    }

    func clearLegacy(ifCurrent target: PrivatePushTarget) throws {
        try Self.lock.withLock {
            var legacyTargets = try loadLegacyTargetsUnlocked()
            let removed = legacyTargets.contains(target)
            legacyTargets.removeAll { $0 == target }
            if removed { try saveLegacyTargetsUnlocked(legacyTargets) }
            if try loadLegacy() == target { try repo.set(key, "") }
        }
    }

    /// True when `save` with these arguments would rewrite only `updatedAt`.
    public func legacyTargetMatches(
        pushToken: String,
        pushTokenType: String,
        liveActivityToken: String?,
        deviceId: String?, serverID: String? = nil, pairingOwner: String? = nil
    ) -> Bool {
        guard let targets = try? Self.lock.withLock({ try legacyTargetsUnlocked() }),
              let stored = targets.last(where: { $0.pushToken == pushToken && (deviceId == nil || $0.deviceId == deviceId) }),
              stored.serverID == serverID, stored.pairingOwner == pairingOwner,
              stored.accountID == PrivateAccountSessionStore(repo: repo).load()?.user.id,
              stored.pushTokenType == pushTokenType else { return false }
        if let liveActivityToken,
           !liveActivityToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           stored.liveActivityToken != liveActivityToken {
            return false
        }
        return true
    }

    /// True when `upsert(record)` would rewrite only `updatedAt`.
    public func containsCurrentRecord(_ record: PrivatePushTargetRecord) -> Bool {
        guard let values = try? records() else { return false }
        return values.contains {
            Self.sameIdentity($0, record) &&
            $0.token == record.token &&
            $0.accountID == record.accountID && $0.pushTokenType == record.pushTokenType && $0.pairingOwner == record.pairingOwner &&
            $0.activityGeneration == record.activityGeneration &&
            $0.activityId == record.activityId &&
            $0.bootEpoch == record.bootEpoch &&
            $0.activitySessionId == record.activitySessionId &&
            $0.contractVersion == record.contractVersion &&
            $0.capabilities == record.capabilities
        }
    }

    /// After a Mac relaunch/update, rebind durable alert + push-to-start records
    /// to the current host `serverId` so Live Activity start pushes still find a
    /// target without requiring the user to open iOS first. Activity-update
    /// tokens stay untouched (they are scoped to a specific activity generation).
    @discardableResult
    public func rebindDurableTokens(toHostServerId serverId: String) throws -> [PrivatePushTargetRecord] {
        try Self.lock.withLock {
            let previous = try loadRecordsUnlocked()
            var rebound: [PrivatePushTargetRecord] = []
            var next: [PrivatePushTargetRecord] = []
            for record in previous {
                switch record.purpose {
                case .alert, .pushToStart:
                    let updated = PrivatePushTargetRecord(
                        deviceId: record.deviceId,
                        serverId: record.purpose == .alert && record.accountID != nil ? record.serverId : serverId,
                        purpose: record.purpose,
                        environment: record.environment,
                        token: record.token,
                        activityGeneration: record.activityGeneration,
                        activityId: record.activityId,
                        bootEpoch: nil,
                        activitySessionId: nil,
                        contractVersion: record.contractVersion,
                        capabilities: record.capabilities,
                        accountID: record.accountID,
                        pushTokenType: record.pushTokenType, pairingOwner: record.pairingOwner,
                        updatedAt: record.updatedAt
                    )
                    next.append(updated)
                    if record.purpose == .pushToStart, updated.supportsLiveActivityV2 {
                        rebound.append(updated)
                    }
                case .activityUpdate:
                    next.append(record)
                }
            }
            try saveRecordsUnlocked(next)
            return rebound
        }
    }

    func alertTargets(accountID: String, hostID: String?, requireDeviceOwnership: Bool = false) throws -> [PrivatePushTarget] {
        try Self.lock.withLock {
            let rows = try loadRecordsUnlocked().filter { $0.purpose == .alert }
            let ownersByDevice = requireDeviceOwnership ? try eligiblePairingOwnersByDeviceUnlocked() : nil
            var currentOwners = ownersByDevice.map { Set($0.values) }
            func eligible(_ owner: String?) throws -> Bool {
                guard let owner else { return true }
                if currentOwners == nil {
                    currentOwners = try eligiblePairingOwnersUnlocked()
                }
                return currentOwners?.contains(owner) == true
            }
            var devices = [String: PrivatePushTarget]()
            for row in rows where row.accountID == accountID && row.serverId == hostID {
                guard try eligible(row.pairingOwner), !row.deviceId.isEmpty, !row.token.isEmpty, let type = row.pushTokenType,
                      !type.isEmpty, devices[row.deviceId].map({ $0.updatedAt > row.updatedAt }) != true else { continue }
                devices[row.deviceId] = PrivatePushTarget(deviceId: row.deviceId, liveActivityToken: nil,
                    pushToken: row.token, pushTokenType: type, updatedAt: row.updatedAt,
                    accountID: accountID, serverID: hostID, environment: row.environment, pairingOwner: row.pairingOwner)
            }
            var targets = devices.values.sorted { ($0.deviceId ?? "") < ($1.deviceId ?? "") }
            var tokens = Set(targets.map(\.pushToken))
            for legacy in try legacyTargetsUnlocked() {
                guard legacy.deviceId.flatMap({ devices[$0] }) == nil,
                      legacy.accountID == nil || legacy.accountID == accountID,
                      legacy.serverID == nil || legacy.serverID == hostID,
                      try eligible(legacy.pairingOwner), !legacy.pushToken.isEmpty,
                      !rows.contains(where: { $0.token == legacy.pushToken && ($0.accountID != nil || (hostID != nil && $0.serverId != hostID)) }),
                      tokens.insert(legacy.pushToken).inserted else { continue }
                targets.append(legacy)
            }
            // A compatibility route may still deliver, but cannot take over a phone's local alert.
            if let ownersByDevice {
                return targets.filter { target in
                    guard target.accountID == accountID, target.serverID == hostID,
                          let id = target.deviceId, let owner = target.pairingOwner else { return false }
                    return ownersByDevice[id] == owner
                }
            }
            return targets
        }
    }

    func retireAlert(_ target: PrivatePushTarget) throws {
        try Self.lock.withLock {
            if let owner = target.recipient {
                var records = try loadRecordsUnlocked()
                records.removeAll { $0.purpose == .alert && $0.accountID == owner.accountID && $0.serverId == owner.hostID
                    && $0.pairingOwner == owner.pairingOwner && $0.environment == owner.environment && $0.deviceId == owner.deviceID && $0.token == target.pushToken && $0.pushTokenType == target.pushTokenType }
                try saveRecordsUnlocked(records)
            }
            func matchesLegacy(_ legacy: PrivatePushTarget) -> Bool {
                legacy.pushToken == target.pushToken && legacy.pushTokenType == target.pushTokenType
                    && legacy.accountID == target.accountID && legacy.deviceId == target.deviceId
                    && legacy.serverID == target.serverID && legacy.pairingOwner == target.pairingOwner
            }
            var legacyTargets = try loadLegacyTargetsUnlocked()
            if legacyTargets.contains(where: matchesLegacy) {
                legacyTargets.removeAll(where: matchesLegacy)
                try saveLegacyTargetsUnlocked(legacyTargets)
            }
            if let current = try loadLegacy(), matchesLegacy(current) { try repo.set(key, "") }
        }
    }

    public func records() throws -> [PrivatePushTargetRecord] {
        try Self.lock.withLock { try loadRecordsUnlocked() }
    }

    /// Persist the winning intent before either compatibility store or the token worker can act.
    func admitRegistration(_ record: PrivatePushTargetRecord, revision: Int?, hostBoot: UInt64, legacyActivityToken: String?) throws {
        func digest(_ parts: [String]) -> String {
            AgentMessageTransport.bodySHA256Hex(parts.map { "\($0.utf8.count):\($0)" }.joined())
        }
        let lane = digest([record.accountID ?? "", record.pairingOwner ?? "", record.serverId, record.deviceId,
                           record.environment.rawValue, record.purpose.rawValue, record.activityId ?? ""])
        let key = "private.push.registration.intent." + lane
        try Self.lock.withLock {
            let existing = try repo.get(key)
            guard revision != nil || existing != nil else { return }
            let signature = digest([record.token, record.pushTokenType ?? "", legacyActivityToken ?? "",
                                    record.bootEpoch.map(String.init) ?? "", record.activityGeneration.map(String.init) ?? "",
                                    record.activitySessionId ?? "", String(record.contractVersion)] + (record.capabilities ?? []).sorted())
            if let existing {
                let parts = existing.split(separator: ":")
                guard parts.count == 3, let epoch = UInt64(parts[0]), let previous = Int(parts[1]), hostBoot >= epoch else {
                    throw JSONRPCError.invalidParams
                }
                if epoch == hostBoot {
                    guard let revision, revision >= previous else { throw JSONRPCError.invalidParams }
                    if revision == previous {
                        guard signature == parts[2] else { throw JSONRPCError.invalidParams }
                        return
                    }
                }
            }
            if let revision {
                guard revision >= 0 else { throw JSONRPCError.invalidParams }
                try repo.set(key, "\(hostBoot):\(revision):\(signature)")
            }
        }
    }

    public func upsert(_ record: PrivatePushTargetRecord) throws {
        try Self.lock.withLock {
            var values = try loadRecordsUnlocked()
            values.removeAll { Self.sameIdentity($0, record) }
            values.append(record)
            try saveRecordsUnlocked(values)
        }
    }

    public func invalidate(
        deviceId: String,
        serverId: String,
        purpose: PrivatePushTokenPurpose,
        environment: PrivatePushEnvironment,
        activityGeneration: UInt64? = nil,
        activityId: String? = nil,
        bootEpoch: UInt64? = nil,
        activitySessionId: String? = nil,
        token: String? = nil
    ) throws {
        try Self.lock.withLock {
            var values = try loadRecordsUnlocked()
            values.removeAll {
                $0.deviceId == deviceId &&
                $0.serverId == serverId &&
                $0.purpose == purpose &&
                $0.environment == environment &&
                $0.activityGeneration == activityGeneration &&
                $0.activityId == activityId &&
                (bootEpoch == nil || $0.bootEpoch == bootEpoch) &&
                (activitySessionId == nil || $0.activitySessionId == activitySessionId) &&
                (token == nil || $0.token == token)
            }
            try saveRecordsUnlocked(values)
        }
    }

    /// Remove exactly one dead `.activityUpdate` courier. Scope is owner/server,
    /// device, APNs environment, Activity ID, boot epoch, generation, session,
    /// and rejected token identity. A delayed rejection for historical token A
    /// never removes rotated current token B, other devices, or other
    /// environments.
    public func invalidateActivityUpdateTarget(_ target: PrivatePushTargetRecord) throws {
        guard target.purpose == .activityUpdate else { return }
        try Self.lock.withLock {
            var values = try loadRecordsUnlocked()
            // Only the still-authoritative row for this exact ownership may
            // retire. If the stored token already rotated, leave B alone.
            values.removeAll {
                $0.purpose == .activityUpdate &&
                $0.deviceId == target.deviceId &&
                $0.accountID == target.accountID && $0.pairingOwner == target.pairingOwner &&
                $0.serverId == target.serverId &&
                $0.environment == target.environment &&
                $0.activityId == target.activityId &&
                $0.bootEpoch == target.bootEpoch &&
                $0.activityGeneration == target.activityGeneration &&
                $0.activitySessionId == target.activitySessionId &&
                $0.token == target.token
            }
            try saveRecordsUnlocked(values)
        }
    }

    /// Age/count prune for stale `.activityUpdate` rows while protecting the
    /// current authoritative token per device + server + APNs environment
    /// (newest `updatedAt`). Alert and push-to-start rows are never candidates.
    @discardableResult
    public func pruneStaleActivityUpdateTargets(
        now: Date = Date(),
        maxAge: TimeInterval = PrivatePushTargetStore.activityUpdateRetention,
        maxCount: Int = PrivatePushTargetStore.activityUpdateCap
    ) throws -> Int {
        try Self.lock.withLock {
            var values = try loadRecordsUnlocked()
            let before = values.count
            let updates = values.filter { $0.purpose == .activityUpdate }
            guard !updates.isEmpty else { return 0 }

            // Newest courier per device/server/environment is the current authority.
            var newestByDeviceEnv: [String: PrivatePushTargetRecord] = [:]
            for record in updates {
                let slot = Self.activityUpdateDeviceEnvironmentIdentity(record)
                if let existing = newestByDeviceEnv[slot] {
                    if record.updatedAt >= existing.updatedAt {
                        newestByDeviceEnv[slot] = record
                    }
                } else {
                    newestByDeviceEnv[slot] = record
                }
            }
            let protectedKeys = Set(newestByDeviceEnv.values.map(Self.activityUpdateExactKey))
            let cutoff = now.addingTimeInterval(-max(0, maxAge))
            let effectiveMaxCount = max(0, maxCount)

            // Age-prune only non-authoritative rows.
            values.removeAll { record in
                guard record.purpose == .activityUpdate else { return false }
                if protectedKeys.contains(Self.activityUpdateExactKey(record)) {
                    return false
                }
                return record.updatedAt < cutoff
            }

            var remainingUpdates = values.filter { $0.purpose == .activityUpdate }
            if remainingUpdates.count > effectiveMaxCount {
                remainingUpdates.sort { $0.updatedAt < $1.updatedAt }
                var dropKeys = Set<String>()
                var liveCount = remainingUpdates.count
                // Prefer dropping non-authoritative first.
                for record in remainingUpdates {
                    guard liveCount > effectiveMaxCount else { break }
                    let key = Self.activityUpdateExactKey(record)
                    if protectedKeys.contains(key) { continue }
                    dropKeys.insert(key)
                    liveCount -= 1
                }
                values.removeAll {
                    $0.purpose == .activityUpdate &&
                    dropKeys.contains(Self.activityUpdateExactKey($0))
                }
            }

            let removed = before - values.count
            if removed > 0 {
                try saveRecordsUnlocked(values)
            }
            return removed
        }
    }

    /// One rollover window plus a small margin for delayed terminal delivery.
    public static let activityUpdateRetention: TimeInterval = 8 * 60 * 60
    /// Historical-row cap after age prune. Current per-device authorities stay
    /// protected even if their device count alone exceeds this soft cap.
    public static let activityUpdateCap = 64

    private static func activityUpdateDeviceEnvironmentIdentity(
        _ record: PrivatePushTargetRecord
    ) -> String {
        [
            record.serverId,
            record.deviceId,
            record.environment.rawValue,
        ].map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
    }

    private static func activityUpdateExactKey(_ record: PrivatePushTargetRecord) -> String {
        [
            record.serverId,
            record.deviceId,
            record.environment.rawValue,
            record.activityId ?? "",
            record.bootEpoch.map(String.init) ?? "",
            record.activityGeneration.map(String.init) ?? "",
            record.activitySessionId ?? "",
            record.token,
        ].map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
    }

    private func loadRecordsUnlocked() throws -> [PrivatePushTargetRecord] {
        guard let json = try repo.get(recordsKey),
              let data = json.data(using: .utf8),
              !data.isEmpty else { return [] }
        return try decoder.decode([PrivatePushTargetRecord].self, from: data)
    }

    private func saveRecordsUnlocked(_ records: [PrivatePushTargetRecord]) throws {
        let data = try encoder.encode(records)
        guard let json = String(data: data, encoding: .utf8) else { return }
        try repo.set(recordsKey, json)
    }

    /// Durable identity for upsert. Deliberately excludes `bootEpoch`,
    /// `activityGeneration`, and `activitySessionId` so a Mac relaunch/update
    /// (which advances boot epoch) **replaces** the stored token instead of
    /// stacking orphaned rows that break `acceptanceTargets` filters.
    private static func sameIdentity(_ lhs: PrivatePushTargetRecord, _ rhs: PrivatePushTargetRecord) -> Bool {
        lhs.deviceId == rhs.deviceId &&
        lhs.serverId == rhs.serverId &&
        lhs.purpose == rhs.purpose &&
        lhs.environment == rhs.environment &&
        (lhs.purpose != .activityUpdate || lhs.activityId == rhs.activityId)
    }
}

private actor PrivatePushSessionRefresher {
    private let accountStore: PrivateAccountSessionStore
    private let api: PrivateAccountAPI
    private var refreshTask: Task<PrivateAccountSession, Error>?

    init(accountStore: PrivateAccountSessionStore, api: PrivateAccountAPI) {
        self.accountStore = accountStore
        self.api = api
    }

    func perform<Response: Sendable>(
        session fallbackSession: PrivateAccountSession,
        operation: @escaping @Sendable (String) async throws -> Response
    ) async throws -> Response {
        guard let session = try accountStore.loadForDelivery(), session.user.id == fallbackSession.user.id,
              session.user.subscribed else { throw CancellationError() }
        do {
            try Task.checkCancellation()
            return try await operation(session.accessToken)
        } catch let error as PrivateAccountAPIError where error == .http(401) {
            let refreshed = try await refreshedSession(replacing: session)
            guard refreshed.user.id == fallbackSession.user.id, refreshed.user.subscribed,
                  accountStore.load()?.accessToken == refreshed.accessToken else { throw CancellationError() }
            do {
                try Task.checkCancellation()
                return try await operation(refreshed.accessToken)
            } catch let retryError as PrivateAccountAPIError where retryError == .http(401) {
                accountStore.clear(ifAccessToken: refreshed.accessToken)
                throw retryError
            }
        }
    }

    /// Renews the stored session when its access token is `rejected`. A newer
    /// stored token wins; only the backend's 401 on refresh clears the session.
    func refreshRejectedAccessToken(_ rejected: String) async throws {
        guard let session = accountStore.load(), session.accessToken == rejected else { return }
        _ = try await refreshedSession(replacing: session)
    }

    private func refreshedSession(
        replacing staleSession: PrivateAccountSession
    ) async throws -> PrivateAccountSession {
        if let current = accountStore.load(), current.accessToken != staleSession.accessToken {
            return current
        }
        if let refreshTask {
            return try await refreshTask.value
        }

        let api = self.api
        let accountStore = self.accountStore
        let refreshToken = staleSession.refreshToken
        let staleAccessToken = staleSession.accessToken
        // The store is settled inside the shared task so every awaiter resumes
        // after it: a joined caller must not see the stale session and retry.
        let task = Task {
            do {
                let session = try await api.refresh(refreshToken: refreshToken)
                // A logout or another account stored while this refresh was in
                // flight wins; the late result must not sign the old one back in.
                // The catch below adopts a newer session and never clears here.
                guard session.user.id == staleSession.user.id, accountStore.save(session, ifStoredRefreshToken: refreshToken) else {
                    throw CancellationError()
                }
                return session
            } catch {
                // Another refresher (Settings) may have stored a newer session
                // while this refresh was in flight: use it.
                let current = accountStore.load()
                if let current, current.accessToken != staleAccessToken {
                    return current
                }
                // Only the backend's auth rejection ends the session. Offline,
                // timeout, 5xx, 429 and decode errors keep it for the next try.
                if let apiError = error as? PrivateAccountAPIError, apiError == .http(401),
                   current?.refreshToken == refreshToken {
                    accountStore.clear(ifAccessToken: staleAccessToken)
                }
                throw error
            }
        }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }
}

/// Admit one whole occurrence in order; a slow device occupies only its own lane.
private actor PrivatePushFanout<Result: Sendable> {
    private struct Work {
        let batch: UUID
        let lane: String
        let send: @Sendable () async -> Result
        let finish: (Result?) -> Void
    }
    private var pending: [Work] = []
    private var active: [String: (batch: UUID, task: Task<Void, Never>)] = [:]

    func deliver(_ targets: [PrivatePushTarget], send: @escaping @Sendable (PrivatePushTarget) async -> Result) async -> [Result] {
        let batch = UUID()
        return await withTaskCancellationHandler {
            guard !targets.isEmpty, !Task.isCancelled else { return [] }
            return await withCheckedContinuation { continuation in
                var results = [Result]()
                var remaining = targets.count
                for target in targets {
                    pending.append(Work(batch: batch, lane: target.alertLane, send: { await send(target) }, finish: { result in
                        if let result { results.append(result) }
                        remaining -= 1
                        if remaining == 0 { continuation.resume(returning: results) }
                    }))
                }
                pump()
            }
        } onCancel: { Task { await self.cancel(batch) } }
    }

    private func cancel(_ batch: UUID) {
        for work in pending where work.batch == batch { work.finish(nil) }
        pending.removeAll { $0.batch == batch }
        for run in active.values where run.batch == batch { run.task.cancel() }
    }

    private func pump() {
        while active.count < SilentWakeDeliveryPolicy.maximumConcurrentLanes,
              let index = pending.firstIndex(where: { active[$0.lane] == nil }) {
            let work = pending.remove(at: index)
            let task = Task {
                let result = Task.isCancelled ? nil : await work.send()
                active.removeValue(forKey: work.lane)
                work.finish(result)
                pump()
            }
            active[work.lane] = (work.batch, task)
        }
    }
}

public final class PrivateNotificationBridge: @unchecked Sendable {
    private static let log = Logger(subsystem: "io.remotecode.app", category: "private-push")
    /// `userInfo` key set by a builder that can prove the originating EventBus
    /// sequence. Delivery never substitutes the current watermark: grouping and
    /// retries can deliver an older outcome after a newer event.
    static let eventSeqUserInfoKey = "eventSeq"
    /// The visible retry budget. The same idempotency key is reused per target.
    private static let alertRetryDelays: [TimeInterval] = [1, 3]
    private let accountStore: PrivateAccountSessionStore
    private let pushTargetStore: PrivatePushTargetStore
    private let api: PrivateAccountAPI
    private let alertFanout = PrivatePushFanout<Bool>()
    private let directWakeFanout = PrivatePushFanout<Void>()
    private let sessionRefresher: PrivatePushSessionRefresher
    /// Durable retry outbox for failed silent catch-up sends. Gated by
    /// `ConnectionFeatureFlags.wakeOutboxEnabled` at enqueue and drain time.
    private let silentWakeOutbox: SilentWakeOutbox
    /// Indirection so the outbox send closure can bind after `self` exists.
    private let silentWakeSendBox: SilentWakeOutboxSendBox
    private struct ConnectionHintSources {
        var hostId: (@Sendable () -> String?)?
        var watermark: (@Sendable () -> String?)?
        var bootEpoch: (@Sendable () -> String?)?
    }
    private let connectionHintLock = NSLock()
    private var connectionHintSources = ConnectionHintSources()
    /// The resolved settings store. Besides the outbox it holds the hourly
    /// silent-wake budget. Not `UserDefaults.standard`: that store is process-wide.
    private let settings: SettingsRepository
    private static let silentWakeBudgetKey = "private.silentWake.budget.v1"
    private let silentWakeBudgetLock = NSLock()
    /// Silent sends between budget admission and the backend's answer, by device.
    private var silentWakesInFlight: [String: Int] = [:]
    /// Stored budget value, retaining every push-target device's delivered wakes.
    private struct SilentWakeBudgetState: Codable {
        var devices: [String: [TimeInterval]]
        var eventReceipts: [String: TimeInterval] = [:]

        private enum CodingKeys: String, CodingKey { case devices, device, sent, eventReceipts }

        init(devices: [String: [TimeInterval]]) {
            self.devices = devices
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            eventReceipts = try container.decodeIfPresent([String: TimeInterval].self, forKey: .eventReceipts) ?? [:]
            if let devices = try container.decodeIfPresent([String: [TimeInterval]].self, forKey: .devices) {
                self.devices = devices
            } else {
                let device = try container.decode(String.self, forKey: .device)
                let sent = try container.decode([TimeInterval].self, forKey: .sent)
                self.devices = [device: sent]
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(devices, forKey: .devices)
            if !eventReceipts.isEmpty { try container.encode(eventReceipts, forKey: .eventReceipts) }
        }
    }

    /// Holds the outbox → bridge send handler without a process-wide singleton.
    private final class SilentWakeOutboxSendBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable (SilentWakeOutboxRecord) async throws -> Void)?

        func bind(_ handler: @escaping @Sendable (SilentWakeOutboxRecord) async throws -> Void) {
            lock.withLock { self.handler = handler }
        }

        func send(_ record: SilentWakeOutboxRecord) async throws {
            let handler = lock.withLock { self.handler }
            guard let handler else { throw SilentWakeOutboxError.bridgeUnavailable }
            try await handler(record)
        }
    }

    /// The relay rejected `rejected`: renew the Private session through the
    /// shared single-flight refresher so the relay retries with a valid token.
    public func refreshRejectedAccessToken(_ rejected: String) async {
        do {
            try await sessionRefresher.refreshRejectedAccessToken(rejected)
        } catch {
            Self.log.error("relay token refresh failed: \(String(describing: error), privacy: .public)")
        }
    }

    public init(
        accountStore: PrivateAccountSessionStore,
        pushTargetStore: PrivatePushTargetStore,
        api: PrivateAccountAPI = URLSessionPrivateAccountAPI(),
        settings: SettingsRepository? = nil,
        silentWakeOutbox: SilentWakeOutbox? = nil
    ) {
        self.accountStore = accountStore
        self.pushTargetStore = pushTargetStore
        self.api = api
        self.sessionRefresher = PrivatePushSessionRefresher(accountStore: accountStore, api: api)
        let resolvedSettings = settings ?? accountStore.settingsRepository
        self.settings = resolvedSettings
        let sendBox = SilentWakeOutboxSendBox()
        self.silentWakeSendBox = sendBox
        if let silentWakeOutbox {
            self.silentWakeOutbox = silentWakeOutbox
        } else {
            let store = SilentWakeOutboxStore(
                settings: resolvedSettings
            )
            self.silentWakeOutbox = SilentWakeOutbox(store: store, onError: { error, _ in
                Self.log.info("Silent wake outbox: \(String(describing: error), privacy: .public)")
            }) { record in
                try await sendBox.send(record)
            }
        }
        sendBox.bind { [weak self] record in
            guard let self else { throw SilentWakeOutboxError.bridgeUnavailable }
            try await self.performSilentCatchUpDelivery(record)
        }
    }

    /// Late-bound sources for `PushConnectionHints`. Unset sources contribute nothing.
    func setConnectionHintSources(
        hostId: (@Sendable () -> String?)? = nil,
        watermark: (@Sendable () -> String?)? = nil,
        bootEpoch: (@Sendable () -> String?)? = nil
    ) {
        connectionHintLock.withLock {
            if let hostId { connectionHintSources.hostId = hostId }
            if let watermark { connectionHintSources.watermark = watermark }
            if let bootEpoch { connectionHintSources.bootEpoch = bootEpoch }
        }
        if hostId != nil { silentWakeOutbox.resumePending() }
    }

    /// Every host -> iOS push goes through this so alert, silent, and outbox
    /// replay carry the same connection and catch-up hints.
    private func withConnectionHints(_ data: [String: String]) -> [String: String] {
        let sources = connectionHintLock.withLock { connectionHintSources }
        var hints = PushConnectionHints.merge(
            into: data,
            watermark: sources.watermark?(),
            bootEpoch: sources.bootEpoch?()
        )
        if let hostId = sources.hostId?() { hints["host_id"] = hostId }
        return hints
    }

    /// Test seam: observe the durable silent-wake outbox.
    public var silentWakeOutboxForTests: SilentWakeOutbox { silentWakeOutbox }

    /// Whether the paired device has an activity_update courier (active LA
    /// update channel). Pure policy lives on `AgentAppPushPolicy`.
    public func isLiveActivityUpdateChannelArmed() -> Bool {
        let updateTokens = ((try? pushTargetStore.records()) ?? [])
            .filter { $0.purpose == .activityUpdate }
            .map(\.token)
        return RemoteCodeNotificationContent.AgentAppPushPolicy
            .isLiveActivityUpdateChannelArmed(activityUpdateTokens: updateTokens)
    }

    /// Terminal main-agent finish remote path: suppress the visible APNs banner
    /// when a Live Activity update channel is already armed (Lock Screen covers
    /// completed/failed). Cancelled still alerts. Always forces silent catch-up
    /// when suppressed so iOS mirrors host state. Attention uses `deliver(_:)`.
    public func deliverThreadOutcomeRemote(
        _ content: RemoteCodeNotificationContent,
        phase: AgentRunStatus
    ) async {
        guard RemoteCodeNotificationContent.AgentAppPushPolicy.shouldNotifyThreadOutcome(phase: phase, isNestedWorker: false) else { return }
        // ponytail: Keep alerts until a durable receipt proves same-occurrence Live Activity coverage.
        await deliver(content)
    }

    /// True when `deliver(_:)` can send a visible alert at all: a subscribed
    /// account and a registered phone push target. Without one, a paired
    /// phone's only alert is its own local notification.
    public var hasAlertPushTarget: Bool {
        do {
            guard let session = try accountStore.loadForDelivery(), session.user.subscribed else { return false }
            return try !alertTargets(session).isEmpty
        } catch {
            // A failed target read cannot deliver a push either. Suppressing the
            // phone's own local alert on an unproven target would leave the
            // user with no alert at all.
            return false
        }
    }

    /// IDs eligible for the stream's per-device local-alert suppression hint.
    public var alertPushTargetDeviceIDs: [String] {
        guard let session = try? accountStore.loadForDelivery(), session.user.subscribed, !session.user.id.isEmpty,
              let host = connectionHintLock.withLock({ connectionHintSources }).hostId?(), !host.isEmpty,
              let targets = try? pushTargetStore.alertTargets(accountID: session.user.id, hostID: host, requireDeviceOwnership: true) else { return [] }
        return targets.compactMap(\.deviceId).sorted()
    }

    private func alertTargets(_ session: PrivateAccountSession) throws -> [PrivatePushTarget] {
        try pushTargetStore.alertTargets(accountID: session.user.id, hostID: connectionHintLock.withLock { connectionHintSources }.hostId?())
    }

    @discardableResult
    public func deliver(_ content: RemoteCodeNotificationContent) async -> Bool {
        guard let session = accountStore.load() else {
            recordWakeNotSent(reason: "no_session")
            return false
        }
        guard session.user.subscribed else {
            recordWakeNotSent(reason: "unsubscribed")
            return false
        }
        let targets: [PrivatePushTarget]
        do { targets = try alertTargets(session) } catch {
            recordWakeNotSent(reason: "target_read_failed")
            return false
        }
        guard !targets.isEmpty else { recordWakeNotSent(reason: "no_push_target"); return false }
        var alertData = content.userInfo
        alertData["categoryIdentifier"] = content.categoryIdentifier
        alertData["threadIdentifier"] = content.threadIdentifier
        alertData["soundEnabled"] = content.soundEnabled ? "true" : "false"
        alertData["idempotencyKey"] = content.identifier
        let delta = PushConnectionHints.delta(
            threadId: content.userInfo["threadId"],
            workspaceId: content.userInfo["workspaceId"],
            state: content.userInfo["outcome"],
            kind: "thread_update",
            preview: content.body,
            seq: content.userInfo[Self.eventSeqUserInfoKey]
        )
        let deliveryData = withConnectionHints(alertData.merging(delta) { current, _ in current })
        let wakeClass: MaterialWakeCoalesceClass = delta["seq"] != nil && delta["state"] == "attention" ? .attention : .other
        let wakePayload = SilentCatchUpV1(sinceSeq: delta["seq"], bootEpoch: deliveryData[SilentCatchUpV1.bootEpochKey], reason: "catch_up")
        let receipts = await alertFanout.deliver(targets) { [self] target in
            let targetData = alertDataForTarget(deliveryData, target: target)
            let scope = target.recipient?.lanePrefix ?? target.alertLane
            let key = "alert." + AgentMessageTransport.bodySHA256Hex(scope + "|" + content.identifier)
            var delivered = false
            do {
                let result = try await deliverAlertRevalidating(
                    session: session, target: target, title: content.title, body: content.body,
                    data: targetData, candidateData: deliveryData, idempotencyKey: key
                )
                delivered = result.delivered
            } catch {
                Self.log.error("Private push delivery failed: \(String(describing: error), privacy: .public)")
            }
            guard !Task.isCancelled else { return delivered }
            await fanoutSilentCatchUp([target], session: session, hostHint: content.userInfo["workspaceId"] ?? content.identifier,
                force: !delivered, payload: wakePayload, coalesceClass: wakeClass, delta: delta)
            return delivered
        }
        if targets.contains(where: { $0.recipient != nil }), ConnectionFeatureFlags.wakeOutboxEnabled { await silentWakeOutbox.flush() }
        return receipts.count == targets.count && receipts.allSatisfy { $0 }
    }

    /// Replays a visible alert only while the account, pairing and push token
    /// still resolve to `target` and the provider answer is transient. Every
    /// attempt reuses `idempotencyKey`, so one banner can be produced.
    private func alertDataForTarget(_ candidate: [String: String], target: PrivatePushTarget) -> [String: String] {
        let question = candidate["categoryIdentifier"] == RemoteCodeNotificationContent.titioQuestionCategoryIdentifier
        let titio = question || candidate["categoryIdentifier"] == RemoteCodeNotificationContent.titioNoticeCategoryIdentifier
        guard titio || candidate["profileId"] != nil else { return candidate }
        let host = candidate["hostId"]
        var data = candidate
        if let host, host == (target.serverID ?? candidate["host_id"]), let device = target.deviceId,
           let binding = BotAttentionPushBindingStore(repo: settings).binding(hostID: host, deviceID: device),
           candidate["profileId"].map({ $0 == binding.profileID }) ?? titio {
            data["profileId"] = binding.profileID
        } else {
            data.removeValue(forKey: "profileId")
            data.removeValue(forKey: "botId")
            if question {
                data["category"] = RemoteCodeNotificationContent.titioNoticeCategoryIdentifier
                data["categoryIdentifier"] = data["category"]
            }
        }
        return data
    }

    private func deliverAlertRevalidating(
        session: PrivateAccountSession,
        target: PrivatePushTarget,
        title: String,
        body: String,
        data: [String: String],
        candidateData: [String: String],
        idempotencyKey: String
    ) async throws -> PrivatePushDeliveryResult {
        for attempt in 0...Self.alertRetryDelays.count {
            if Task.isCancelled { throw CancellationError() }
            if attempt > 0 {
                let delay = Self.alertRetryDelays[attempt - 1]
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            do {
                let result = try await sessionRefresher.perform(session: session) { accessToken in
                    guard try self.alertTargets(session).contains(where: { $0.hasSameAlertRoute(as: target) }),
                          self.alertDataForTarget(candidateData, target: target) == data else { throw SilentWakeOutboxError.discarded }
                    return try await self.api.deliverAlert(accessToken: accessToken, title: title, body: body,
                        data: data, pushToken: target.pushToken, pushTokenType: target.pushTokenType,
                        idempotencyKey: idempotencyKey, silent: false)
                }
                if result.shouldDropSubscription { try pushTargetStore.retireAlert(target) }
                guard !result.delivered, result.retryable, attempt < Self.alertRetryDelays.count else { return result }
            } catch {
                guard isRetryableAlertDeliveryError(error), attempt < Self.alertRetryDelays.count else { throw error }
            }
        }
        throw CancellationError()
    }

    private func isRetryableAlertDeliveryError(_ error: Error) -> Bool {
        if case PrivateAccountAPIError.http(let code) = error {
            return isRetryableHTTPStatus(code) || code == 408
        }
        if let apiError = error as? PrivateAccountAPIError, apiError == .invalidResponse { return true }
        return isTransientNetworkError(error)
    }

    /// Last admitted 30-second bucket per recipient and class.
    private static let silentCatchUpBucketsKey = "private.silentCatchUp.lastBuckets"
    private static let silentCatchUpLock = NSLock()
    private static let silentCatchUpBucketSeconds: TimeInterval = 30

    /// A wake the 30 s bucket refused. It is sent when the bucket turns, so the
    /// coalesced burst still reaches the phone with its newest seq.
    private struct TrailingSilentWake {
        let session: PrivateAccountSession
        let target: PrivatePushTarget
        let hostID: String?
        let hostHint: String
        var payload: SilentCatchUpV1
        var delta: [String: String]
        let idempotencyKey: String

        func coalescing(_ prior: Self?) -> Self {
            guard let prior, let hostID, hostID == prior.hostID, session.user.id == prior.session.user.id,
                  target.hasSameAlertRoute(as: prior.target), let boot = payload.bootEpoch.flatMap(UInt64.init),
                  let previousBoot = prior.payload.bootEpoch.flatMap(UInt64.init) else { return self }
            if boot != previousBoot { return boot > previousBoot ? self : prior }
            let previous = (prior.delta["seq"] ?? prior.payload.sinceSeq).flatMap(UInt64.init) ?? 0
            let incoming = (delta["seq"] ?? payload.sinceSeq).flatMap(UInt64.init) ?? 0
            var newest = incoming >= previous ? self : prior
            newest.delta = PushConnectionHints.coalescing(incoming >= previous ? prior.delta : delta, into: newest.delta)
            newest.payload.watermark = [payload.watermark, prior.payload.watermark].compactMap { $0.flatMap(UInt64.init) }.max().map(String.init)
            return newest
        }
    }
    private let trailingWakeLock = NSLock()
    /// Newest refused wake per class; one pending timer per entry.
    private var trailingWakes: [String: (UUID, TrailingSilentWake)] = [:]
    private var trailingWakeDelayOverride: TimeInterval?
    /// Test seam: seconds before a refused wake is sent again (default: until
    /// the next 30 s bucket).
    var trailingWakeDelayForTests: TimeInterval? {
        get { trailingWakeLock.withLock { trailingWakeDelayOverride } }
        set { trailingWakeLock.withLock { trailingWakeDelayOverride = newValue } }
    }

    /// Keeps `wake` as the newest refused wake of its class and, for the first
    /// one, schedules the send for when the bucket turns.
    private func deferToNextBucket(_ wake: TrailingSilentWake, coalesceClass: MaterialWakeCoalesceClass, lane: String, now: Date) {
        let timer = UUID()
        let (needsTimer, delayOverride) = trailingWakeLock.withLock { () -> (Bool, TimeInterval?) in
            let existing = trailingWakes[lane]?.0
            trailingWakes[lane] = (existing ?? timer, wake.coalescing(trailingWakes[lane]?.1))
            return (existing == nil, trailingWakeDelayOverride)
        }
        guard needsTimer else { return }
        let seconds = now.timeIntervalSince1970
        let bucketEnd = (floor(seconds / Self.silentCatchUpBucketSeconds) + 1) * Self.silentCatchUpBucketSeconds
        let delay = delayOverride ?? (bucketEnd - seconds + 0.05)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            guard let self,
                  let wake = self.trailingWakeLock.withLock({ () -> TrailingSilentWake? in
                      guard self.trailingWakes[lane]?.0 == timer else { return nil }
                      return self.trailingWakes.removeValue(forKey: lane)?.1
                  }) else { return }
            let hints = self.connectionHintLock.withLock { self.connectionHintSources }
            guard hints.hostId?() == wake.hostID, hints.bootEpoch?().map({ $0 == wake.payload.bootEpoch }) ?? true else { return }
            await self.fanoutSilentCatchUp([wake.target],
                session: wake.session, hostHint: wake.hostHint,
                force: false,
                payload: wake.payload,
                coalesceClass: coalesceClass,
                delta: wake.delta
            )
        }
    }

    /// Pure coalesce decision: per-class 30s buckets so attention is never
    /// swallowed by a prior run-progress wake in the same wall-clock window.
    /// Force always admits. Returns updated bucket map when send is allowed.
    public static func shouldAdmitSilentCatchUp(
        force: Bool,
        coalesceClass: MaterialWakeCoalesceClass,
        now: Date = Date(),
        lastBuckets: [String: Int],
        recipientScope: String? = nil
    ) -> (shouldSend: Bool, updatedBuckets: [String: Int]) {
        let bucket = Int(now.timeIntervalSince1970 / silentCatchUpBucketSeconds)
        var updated = lastBuckets
        let classKey = (recipientScope.map { $0 + "|" } ?? "") + coalesceClass.rawValue
        if !force, updated[classKey] == bucket {
            return (false, lastBuckets)
        }
        updated[classKey] = bucket
        return (true, updated)
    }

    /// UserDefaults returns NSNumber for ints; a raw `[String: Int]` cast fails.
    static func loadBucketMap(from defaults: UserDefaults) -> [String: Int] {
        guard let raw = defaults.dictionary(forKey: silentCatchUpBucketsKey) else { return [:] }
        var out: [String: Int] = [:]
        out.reserveCapacity(raw.count)
        for (key, value) in raw {
            if let i = value as? Int {
                out[key] = i
            } else if let n = value as? NSNumber {
                out[key] = n.intValue
            }
        }
        return out
    }

    private func recordWakeNotSent(reason: String) {
        HostWakeMetrics.shared.increment(.wakeNotSent)
        Self.log.info("wake_not_sent reason=\(reason, privacy: .public)")
    }

    private static func silentWakeBudgetDevice(_ target: PrivatePushTarget) -> String {
        guard let deviceId = target.deviceId, !deviceId.isEmpty else { return "legacy" }
        return deviceId
    }

    private var unwrittenEventReceipts: [String: TimeInterval] = [:]

    private func alreadyDelivered(_ eventKey: String) throws -> Bool {
        try silentWakeBudgetLock.withLock {
            let stamp = try unwrittenEventReceipts[eventKey] ?? storedSilentWakeBudget().eventReceipts[eventKey]
            return stamp.map { Date().timeIntervalSince1970 - $0 < SilentWakeDeliveryPolicy.pendingRecordRetention } ?? false
        }
    }

    private var unwrittenWakeTimes: [String: [TimeInterval]] = [:]

    /// Call with silentWakeBudgetLock held. An unreadable history never grants extra slots.
    private func storedSilentWakeBudget() throws -> SilentWakeBudgetState {
        guard let json = try settings.get(Self.silentWakeBudgetKey), !json.isEmpty else { return SilentWakeBudgetState(devices: [:]) }
        return try JSONDecoder().decode(SilentWakeBudgetState.self, from: Data(json.utf8))
    }

    /// Reserve one slot or return its next eligible deadline.
    /// An admitted send must end in exactly one `settleSilentWake`.
    private func reserveSilentWake(_ coalesceClass: MaterialWakeCoalesceClass, device: String) throws -> Date? {
        try silentWakeBudgetLock.withLock {
            let now = Date()
            let history = try storedSilentWakeBudget().devices[device] ?? []
            let sent = MaterialWakeBudget.sentInWindow(history + (unwrittenWakeTimes[device] ?? []), now: now).sorted()
            let used = sent.count + (silentWakesInFlight[device] ?? 0)
            guard MaterialWakeBudget.admits(coalesceClass, used: used) else {
                HostWakeMetrics.shared.increment(.budgetDropped)
                let index = sent.count - MaterialWakeBudget.limit(for: coalesceClass)
                if index >= 0 { return Date(timeIntervalSince1970: sent[index] + MaterialWakeBudget.windowSeconds) }
                return now.addingTimeInterval(SilentWakeDeliveryPolicy.sendTimeoutSeconds)
            }
            silentWakesInFlight[device, default: 0] += 1
            return nil
        }
    }

    /// F5: one exit of an admitted silent send. Only a delivered one costs a slot.
    private func settleSilentWake(delivered: Bool, device: String, eventKey: String?) {
        silentWakeBudgetLock.withLock {
            let remaining = max(0, (silentWakesInFlight[device] ?? 0) - 1)
            if remaining == 0 { silentWakesInFlight.removeValue(forKey: device) }
            else { silentWakesInFlight[device] = remaining }
            guard delivered else { return }
            let deliveredAt = Date()
            unwrittenWakeTimes[device, default: []].append(deliveredAt.timeIntervalSince1970)
            if let eventKey { unwrittenEventReceipts[eventKey] = deliveredAt.timeIntervalSince1970 }
            do {
                var state = try storedSilentWakeBudget()
                var devices = state.devices
                for (id, times) in unwrittenWakeTimes { devices[id, default: []].append(contentsOf: times) }
                devices = devices.mapValues { MaterialWakeBudget.sentInWindow($0, now: deliveredAt) }.filter { !$0.value.isEmpty }
                state.devices = devices
                state.eventReceipts.merge(unwrittenEventReceipts) { _, recent in recent }
                let cutoff = deliveredAt.timeIntervalSince1970 - SilentWakeDeliveryPolicy.pendingRecordRetention
                state.eventReceipts = state.eventReceipts.filter { $0.value > cutoff }
                let data = try JSONEncoder().encode(state)
                try settings.set(Self.silentWakeBudgetKey, String(decoding: data, as: UTF8.self))
                unwrittenWakeTimes.removeAll()
                unwrittenEventReceipts.removeAll()
            } catch {
                Self.log.error("silent_wake budget_write_failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Silent APNs background wake: iOS `didReceiveRemoteNotification` runs
    /// `BackgroundSyncCoordinator` catch-up. Coalesced per reason-class 30s
    /// bucket so an attention wake cannot be suppressed by run-progress traffic.
    /// Carries the bounded thread delta when the producer supplies one.
    /// F5: every silent wake is also inside the hourly budget (`MaterialWakeBudget`); a forced wake bypasses only the 30 s bucket.
    public func deliverSilentCatchUp(
        hostHint: String = "host",
        force: Bool = false,
        payload: SilentCatchUpV1 = SilentCatchUpV1(reason: "catch_up"),
        coalesceClass: MaterialWakeCoalesceClass = .other,
        delta: [String: String] = [:]
    ) async {
        guard let session = accountStore.load() else {
            recordWakeNotSent(reason: "no_session")
            return
        }
        guard session.user.subscribed else {
            recordWakeNotSent(reason: "unsubscribed")
            return
        }
        do {
            let targets = try alertTargets(session)
            guard !targets.isEmpty else { recordWakeNotSent(reason: "no_push_target"); return }
            await fanoutSilentCatchUp(targets, session: session, hostHint: hostHint, force: force,
                payload: payload, coalesceClass: coalesceClass, delta: delta)
            if targets.contains(where: { $0.recipient != nil }), ConnectionFeatureFlags.wakeOutboxEnabled { await silentWakeOutbox.flush() }
        } catch { recordWakeNotSent(reason: "target_read_failed") }
    }

    private func fanoutSilentCatchUp(_ targets: [PrivatePushTarget], session: PrivateAccountSession,
                                     hostHint: String, force: Bool, payload: SilentCatchUpV1,
                                     coalesceClass: MaterialWakeCoalesceClass, delta: [String: String]) async {
        let durable = ConnectionFeatureFlags.wakeOutboxEnabled
        let scoped = targets.filter { durable && $0.recipient != nil }
        for target in scoped {
            await deliverSilentCatchUp(session: session, target: target, hostHint: hostHint, force: force,
                payload: payload, coalesceClass: coalesceClass, delta: delta)
        }
        let direct = targets.filter { !durable || $0.recipient == nil }
        if !direct.isEmpty {
            _ = await directWakeFanout.deliver(direct) { [self] target in
                await deliverSilentCatchUp(session: session, target: target, hostHint: hostHint, force: force,
                    payload: payload, coalesceClass: coalesceClass, delta: delta)
            }
        }
    }

    private func deliverSilentCatchUp(session: PrivateAccountSession, target: PrivatePushTarget, hostHint: String,
                                      force: Bool, payload: SilentCatchUpV1, coalesceClass: MaterialWakeCoalesceClass,
                                      delta: [String: String]) async {
        guard !Task.isCancelled else { return }
        let now = Date()
        let recipient = target.recipient
        let sources = connectionHintLock.withLock { connectionHintSources }
        let host = sources.hostId?()
        let scope = recipient?.lanePrefix ?? [session.user.id, host ?? "", target.deviceId ?? "legacy"]
            .map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
        let lane = scope + "|" + coalesceClass.rawValue
        let contract = SilentCatchUpV1(watermark: payload.watermark ?? sources.watermark?(), sinceSeq: payload.sinceSeq,
            bootEpoch: payload.bootEpoch ?? sources.bootEpoch?(), reason: payload.reason)
        // Only an originating sequence identifies an occurrence; the watermark can describe unrelated work.
        let eventKey: String?
        if let seq = contract.sinceSeq.flatMap(UInt64.init), let epoch = contract.bootEpoch.flatMap(UInt64.init), let host {
            let route = recipient?.lanePrefix ?? [session.user.id, host, target.alertLane, target.pairingOwner ?? "", target.pushTokenType]
                .map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
            eventKey = "catchup.\(coalesceClass.rawValue).event." + AgentMessageTransport.bodySHA256Hex("\(route)|\(epoch)|\(seq)")
        } else { eventKey = nil }
        if let eventKey, (try? alreadyDelivered(eventKey)) == true { return }
        let bucket = Int(now.timeIntervalSince1970 / Self.silentCatchUpBucketSeconds)
        let deferred: Date? = Self.silentCatchUpLock.withLock {
            let defaults = UserDefaults.standard
            let buckets = Self.loadBucketMap(from: defaults).filter { $0.value == bucket }
            let decision = Self.shouldAdmitSilentCatchUp(force: force, coalesceClass: coalesceClass, now: now, lastBuckets: buckets, recipientScope: scope)
            if !decision.shouldSend {
                HostWakeMetrics.shared.increment(.outboxCoalesced)
                return Date(timeIntervalSince1970: Double(bucket + 1) * Self.silentCatchUpBucketSeconds + 0.05)
            }
            defaults.set(decision.updatedBuckets, forKey: Self.silentCatchUpBucketsKey)
            return nil
        }
        let wake = TrailingSilentWake(session: session, target: target, hostID: host, hostHint: hostHint, payload: contract,
            delta: delta, idempotencyKey: eventKey ?? "catchup.\(coalesceClass.rawValue).\(UUID().uuidString)")
        func record(_ wake: TrailingSilentWake) -> SilentWakeOutboxRecord {
            SilentWakeOutboxRecord(coalesceClass: coalesceClass, hostHint: wake.hostHint, force: force, payload: wake.payload,
                idempotencyKey: wake.idempotencyKey, nextAttemptAt: deferred, delta: wake.delta, recipient: recipient)
        }
        if recipient != nil, ConnectionFeatureFlags.wakeOutboxEnabled {
            do {
                try silentWakeOutbox.accept(record(wake))
            } catch { Self.log.error("Silent wake persistence failed: \(String(describing: error), privacy: .public)") }
            return
        }
        if deferred != nil {
            deferToNextBucket(wake,
                coalesceClass: coalesceClass, lane: lane, now: now)
            return
        }
        let admitted = trailingWakeLock.withLock { wake.coalescing(trailingWakes.removeValue(forKey: lane)?.1) }
        do {
            guard try alertTargets(session).contains(where: { $0.hasSameAlertRoute(as: target) }) else { recordWakeNotSent(reason: "target_changed"); return }
            try await sendSilentWake(record(admitted), session: session, target: target)
        } catch { Self.log.info("Silent catch-up not delivered: \(String(describing: error), privacy: .public)") }
    }

    func performSilentCatchUpDelivery(_ record: SilentWakeOutboxRecord) async throws {
        guard let owner = record.recipient, Date().timeIntervalSince(record.enqueuedAt) < SilentWakeDeliveryPolicy.pendingRecordRetention else { throw SilentWakeOutboxError.discarded }
        guard let host = connectionHintLock.withLock({ connectionHintSources }).hostId?() else {
            throw SilentWakeOutboxError.bridgeUnavailable
        }
        guard host == owner.hostID, let session = try accountStore.loadForDelivery(), session.user.subscribed,
              session.user.id == owner.accountID,
              let target = try alertTargets(session).first(where: { $0.recipient == owner }) else {
            throw SilentWakeOutboxError.discarded
        }
        try await sendSilentWake(record, session: session, target: target)
    }

    private func sendSilentWake(_ record: SilentWakeOutboxRecord, session: PrivateAccountSession, target: PrivatePushTarget) async throws {
        let eventKey = record.idempotencyKey.hasPrefix("catchup.\(record.coalesceClass).event.") ? record.idempotencyKey : nil
        if let eventKey, try alreadyDelivered(eventKey) { return }
        let device = Self.silentWakeBudgetDevice(target)
        if let date = try reserveSilentWake(record.coalesceClassValue, device: device) { throw SilentWakeOutboxError.budgetDeferred(date) }
        let data = withConnectionHints(record.payload.asPushData().merging(record.delta ?? [:]) { current, _ in current })
        HostWakeMetrics.shared.increment(.silentAttempt)
        var delivered = false
        defer { settleSilentWake(delivered: delivered, device: device, eventKey: eventKey) }
        let result: PrivatePushDeliveryResult
        do {
            result = try await sessionRefresher.perform(session: session) { accessToken in
                guard try self.alertTargets(session).contains(where: { $0.hasSameAlertRoute(as: target) }) else { throw SilentWakeOutboxError.missingSessionOrTarget }
                return try await self.api.deliverAlert(accessToken: accessToken, title: "", body: "", data: data,
                    pushToken: target.pushToken, pushTokenType: target.pushTokenType,
                    idempotencyKey: record.idempotencyKey, silent: true)
            }
        } catch {
            HostWakeMetrics.shared.increment(.silentFailed)
            if isRetryableAlertDeliveryError(error) || error as? SilentWakeOutboxError == .missingSessionOrTarget { throw error }
            throw SilentWakeOutboxError.discarded
        }
        delivered = result.delivered
        if result.shouldDropSubscription { try pushTargetStore.retireAlert(target) }
        if delivered { HostWakeMetrics.shared.increment(.silentSent); return }
        HostWakeMetrics.shared.increment(result.errorCode == "apns/throttled" ? .silent429 : .silentFailed)
        guard result.retryable else { throw SilentWakeOutboxError.discarded }
        throw SilentWakeOutboxError.notDelivered(result.errorCode)
    }

    /// Delivers a Live Activity content-state push for a run-lifecycle boundary,
    /// mirroring `deliver(_:)`. Requires the paired iOS device to have registered
    /// a `liveActivityToken` (start-token) via `privatePushTokenUpdate`; without
    /// one there is no activity to address, so the push is skipped. The
    /// `idempotencyKey` namespaces the event (start/update/end) so a Live Activity
    /// push never collides with the alert for the same run.
    public func deliverLiveActivity(
        snapshot: PrivateLiveActivitySnapshot,
        event: PrivateLiveActivityEvent,
        idempotencyKey: String
    ) async {
        guard let session = accountStore.load(), session.user.subscribed,
              let target = pushTargetStore.load(),
              let liveActivityToken = target.liveActivityToken,
              !liveActivityToken.isEmpty else { return }
        do {
            let result = try await sessionRefresher.perform(session: session) { accessToken in
                try self.requireOwnership(of: .legacy(target), by: session)
                return try await self.api.deliverLiveActivity(
                    accessToken: accessToken,
                    event: event.rawValue,
                    contentState: snapshot.contentState(),
                    timestampSeconds: Int64(snapshot.updatedAt.timeIntervalSince1970),
                    liveActivityToken: liveActivityToken,
                    pushToken: target.pushToken,
                    pushTokenType: target.pushTokenType,
                    idempotencyKey: idempotencyKey
                )
            }
            if result.shouldDropSubscription {
                try pushTargetStore.clearLegacy(ifCurrent: target)
            }
        } catch {
            Self.log.error("Private live-activity delivery failed: \(String(describing: error), privacy: .public)")
            return
        }
    }

    public func registerLiveActivityTokenV2(_ target: PrivatePushTargetRecord) async throws {
        // An alert token is not a Live Activity token. The phone registers it
        // with the backend itself, so the Live Activity registry has no entry for it.
        if target.purpose == .alert { return }
        guard target.supportsLiveActivityV2,
              let session = accountStore.load(),
              session.user.subscribed else { throw PrivateAccountAPIError.invalidResponse }
        let tokenKind: PrivateLiveActivityV2TokenKind
        switch target.purpose {
        case .pushToStart:
            tokenKind = .pushToStart
        case .activityUpdate:
            guard target.ownership != nil else { throw LiveActivityTokenBindingError.unknownAuthoritativeScope }
            tokenKind = .update
        case .alert:
            return
        }

        let ack = try await sessionRefresher.perform(session: session) { accessToken in
            try self.requireOwnership(of: .v2(target), by: session)
            guard self.pushTargetStore.containsCurrentRecord(target) else { throw LiveActivityAcceptanceOutboxError.targetNotOwned }
            return try await self.api.registerLiveActivityTokenV2(
                accessToken: accessToken,
                registration: PrivateLiveActivityV2TokenRegistration(
                    deviceId: target.deviceId,
                    environment: target.environment,
                    token: target.token,
                    tokenKind: tokenKind,
                    hostId: target.ownership?.hostId,
                    bootEpoch: target.ownership?.bootEpoch,
                    activityGeneration: target.ownership?.activityGeneration,
                    activitySessionId: target.ownership?.activitySessionId,
                    activityId: target.ownership?.activityId
                )
            )
        }
        if tokenKind == .update, ack.token.ownership != target.ownership {
            throw PrivateAccountAPIError.invalidResponse
        }
    }

    /// Compatibility wrapper for callers outside the durable acceptance outbox.
    public func deliverLiveActivity(_ delivery: LiveActivitySyncDelivery) async {
        do {
            for target in try acceptanceTargets(for: delivery) {
                let record = LiveActivityAcceptanceRecord(delivery: delivery, target: target)
                _ = try await sendLiveActivityAcceptance(record)
            }
        } catch {
            Self.log.error("Private live-activity acceptance failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// The v2 backend resolves the APNs token by device, environment and lifecycle scope.
    /// A phone may send its update token straight to the backend while the Mac only knows its start token.
    public func acceptanceTargets(
        for delivery: LiveActivitySyncDelivery
    ) throws -> [LiveActivityAcceptanceTarget] {
        // A record carries the account and pairing owner that registered it.
        // Selecting or replaying it under another account (A -> B on the same
        // deviceId) or after its pairing was revoked would deliver a card the
        // signed-in user does not own. A record written before the account was
        // persisted carries nil and stays deliverable until the phone
        // republishes it with one.
        let sessionAccountID = try accountStore.loadForDelivery()?.user.id
        let owners = try pushTargetStore.eligiblePairingOwners()
        let eligible = try pushTargetStore.records().filter {
            ($0.accountID == nil || $0.accountID == sessionAccountID)
                && $0.supportsLiveActivityV2 && $0.serverId == delivery.projection.hostId && $0.purpose != .alert
                && ($0.pairingOwner.map { owners.contains($0) } ?? true)
        }
        let lanes = Dictionary(grouping: eligible) { LiveActivityAcceptanceTarget.v2($0).laneIdentity }
        var targets: [LiveActivityAcceptanceTarget] = lanes.keys.sorted().compactMap { key in
            guard let records = lanes[key] else { return nil }
            let exact = records.last { token in
                guard let scope = token.ownership else { return false }
                return scope.bootEpoch == UInt64(delivery.projection.epoch)
                    && scope.activityGeneration == delivery.activityGeneration
                    && scope.activitySessionId == delivery.projection.sessionId
            }
            let start = records.last { $0.purpose == .pushToStart }
            let target = (delivery.event == .start ? start : exact) ?? start ?? records.last
            return target.map(LiveActivityAcceptanceTarget.v2)
        }
        // Protocol choice is per device: a v2 courier on one phone must not
        // suppress the legacy route of another. A device already served by v2
        // is skipped, so migrating a phone never emits two notices.
        let v2Devices = Set(targets.compactMap { target -> String? in
            guard case .v2(let record) = target else { return nil }
            return record.deviceId
        })
        for legacy in try pushTargetStore.liveActivityLegacyTargets(hostID: delivery.projection.hostId) {
            guard legacy.accountID == nil || legacy.accountID == sessionAccountID else { continue }
            if let deviceId = legacy.deviceId, v2Devices.contains(deviceId) { continue }
            targets.append(.legacy(legacy))
        }
        guard !targets.isEmpty else { throw PrivateAccountAPIError.invalidResponse }
        return targets
    }

    public func sendLiveActivityAcceptance(
        _ record: LiveActivityAcceptanceRecord
    ) async throws -> PrivateLiveActivityV2DeliveryAck {
        let delivery = record.delivery
        guard let session = accountStore.load(), session.user.subscribed else {
            throw PrivateAccountAPIError.http(401)
        }
        switch record.target {
        case .legacy(let target):
            let legacyState = delivery.projection.legacyContentState
            guard let liveActivityToken = target.liveActivityToken, !liveActivityToken.isEmpty else {
                throw PrivateAccountAPIError.invalidResponse
            }
            let result = try await sessionRefresher.perform(session: session) { accessToken in
                try self.requireOwnership(of: record.target, by: session)
                return try await self.api.deliverLiveActivity(
                    accessToken: accessToken,
                    event: delivery.event.rawValue,
                    contentState: legacyState,
                    timestampSeconds: Int64(legacyState.updatedAt),
                    liveActivityToken: liveActivityToken,
                    pushToken: target.pushToken,
                    pushTokenType: target.pushTokenType,
                    idempotencyKey: delivery.idempotencyKey
                )
            }
            if result.shouldDropSubscription {
                guard !result.delivered else { throw PrivateAccountAPIError.invalidResponse }
                try pushTargetStore.clearLegacy(ifCurrent: target)
                return PrivateLiveActivityV2DeliveryAck(id: delivery.idempotencyKey, status: "permanent",
                    attempts: 1, nextAttemptAt: nil, accepted: false)
            }
            guard result.delivered else {
                throw LiveActivityAcceptanceOutboxError.backendDidNotAccept(
                    result.errorCode ?? "legacy_rejected"
                )
            }
            return PrivateLiveActivityV2DeliveryAck(
                id: delivery.idempotencyKey,
                status: "delivered",
                attempts: 1,
                nextAttemptAt: nil
            )
        case .v2(let target):
            let request = PrivateLiveActivityV2DeliveryRequest(delivery: delivery, target: target)
            let ack = try await sessionRefresher.perform(session: session) { accessToken in
                try self.requireOwnership(of: record.target, by: session)
                return try await self.api.deliverLiveActivityV2(accessToken: accessToken, request: request,
                                                       idempotencyKey: delivery.idempotencyKey)
            }
            guard ack.isSettled else { throw LiveActivityAcceptanceOutboxError.backendDidNotAccept(ack.status) }
            // Prune while the current courier is still protected. Doing this
            // before terminal invalidation prevents a stale historical row from
            // becoming the newly "current" protected fallback.
            do {
                _ = try pushTargetStore.pruneStaleActivityUpdateTargets()
            } catch {
                Self.log.error(
                    "Live Activity token prune failed: \(String(describing: error), privacy: .public)"
                )
            }
            // A queued, superseded or failed job says nothing about the validity of this local token.
            if delivery.event == .end, ack.status == "delivered", let scope = target.ownership,
               scope.activitySessionId == delivery.projection.sessionId,
               scope.activityGeneration == delivery.activityGeneration, scope.bootEpoch == UInt64(delivery.projection.epoch) {
                try pushTargetStore.invalidateActivityUpdateTarget(target)
            }
            return ack
        }
    }

    /// Every dispatch (enqueue selection and outbox replay) re-checks that the
    /// unit still belongs to the signed-in account and to a paired, unrevoked
    /// owner. A mismatch is a permanent rejection, never a retried delivery.
    private func requireOwnership(
        of target: LiveActivityAcceptanceTarget,
        by session: PrivateAccountSession
    ) throws {
        try Task.checkCancellation()
        let accountID: String?
        let owner: String?
        switch target {
        case .v2(let record):
            accountID = record.accountID
            owner = record.pairingOwner
        case .legacy(let legacy):
            accountID = legacy.accountID
            owner = legacy.pairingOwner
        }
        let owners = try pushTargetStore.eligiblePairingOwners()
        guard accountID == nil || accountID == session.user.id,
              owner.map({ owners.contains($0) }) ?? true else {
            throw LiveActivityAcceptanceOutboxError.targetNotOwned
        }
    }
}

private struct AnyEncodable: Encodable {
    private let encodeBody: (Encoder) throws -> Void

    init(_ value: any Encodable) {
        self.encodeBody = value.encode
    }

    func encode(to encoder: Encoder) throws {
        try encodeBody(encoder)
    }
}
