import CoreModel
import Foundation
import ImageIO
import Persistence
import UniformTypeIdentifiers

/// `agent.attachment.get` (host capability `agent.attachment_get_v1`): the
/// bytes of one attachment on one message, for paired devices that only
/// receive path-free attachment references. See AgentAttachmentGetContracts.swift.
public enum AgentAttachmentGetWire {
    public static let notFoundCode = -32066
    public static let tooLargeCode = -32067
    public static let unavailableCode = -32068

    /// Ceiling for the returned bytes (before base64), and the default
    /// `max_bytes`. RPC replies go over HTTP POST /v1/rpc, which does not cap
    /// a response (nor the sum of an `rpc.batch` reply); this keeps each
    /// item small so a batch of thumbnails stays a bounded download on a phone.
    public static let maxBytesCeiling = 256 * 1_024
    public static let defaultThumbnailMaxPixels = 512
    public static let thumbnailMaxPixelsRange = 64...2_048
    static let thumbnailJPEGQuality = 0.7

    public struct Request: Equatable, Sendable {
        public let threadID: AgentThreadID
        public let messageID: AgentMessageID
        public let attachmentID: String
        /// nil: the original bytes; otherwise a JPEG whose long edge is at most this.
        public let thumbnailMaxPixels: Int?
        public let maxBytes: Int

        /// Identity for in-flight coalescing: identical params describe the
        /// same request and can share one load.
        var coalescingKey: String {
            [
                threadID.value.uuidString,
                messageID.value.uuidString,
                attachmentID.lowercased(),
                thumbnailMaxPixels.map(String.init) ?? "full",
                String(maxBytes),
            ].joined(separator: "\u{0}")
        }
    }

    /// Validates params before any lookup. Missing or mistyped fields are -32602.
    public static func request(from params: [String: JSONValue]) throws -> Request {
        guard let threadID = params["thread_id"]?.stringValue.flatMap(UUID.init).map(AgentThreadID.init),
              let messageID = params["message_id"]?.stringValue.flatMap(UUID.init).map(AgentMessageID.init),
              let attachmentID = params["attachment_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !attachmentID.isEmpty else {
            throw JSONRPCError.invalidParams
        }
        var thumbnail = false
        if let value = params["thumbnail"], value != .null {
            guard case .bool(let flag) = value else { throw JSONRPCError.invalidParams }
            thumbnail = flag
        }
        var maxPixels = defaultThumbnailMaxPixels
        if let value = params["thumbnail_max_pixels"], value != .null {
            guard let pixels = value.intValue else { throw JSONRPCError.invalidParams }
            maxPixels = min(max(pixels, thumbnailMaxPixelsRange.lowerBound), thumbnailMaxPixelsRange.upperBound)
        }
        var maxBytes = maxBytesCeiling
        if let value = params["max_bytes"], value != .null {
            guard let bytes = value.intValue, bytes > 0 else { throw JSONRPCError.invalidParams }
            maxBytes = min(bytes, maxBytesCeiling)
        }
        return Request(
            threadID: threadID,
            messageID: messageID,
            attachmentID: attachmentID,
            thumbnailMaxPixels: thumbnail ? maxPixels : nil,
            maxBytes: maxBytes
        )
    }

    /// Reads the attachment for `request` from `message` (nil when the message
    /// does not exist). Containment: the message must be on the requested
    /// thread, the attachment must be on that message, and its bytes must be
    /// a blob inside `store` that still matches its recorded digest and size.
    /// Blocking file and image work: call it off the main actor.
    public static func loadCoalesced(
        _ request: Request,
        message: AgentMessage?,
        store: AgentAttachmentStore
    ) async throws -> JSONValue {
        try await inFlightLoads.value(for: request.coalescingKey) {
            try await Task.detached(priority: .userInitiated) {
                try load(request, message: message, store: store)
            }.value
        }
    }

    public static func load(
        _ request: Request,
        message: AgentMessage?,
        store: AgentAttachmentStore
    ) throws -> JSONValue {
        guard let message, message.threadId == request.threadID else {
            throw notFound("message")
        }
        let wanted = request.attachmentID.lowercased()
        guard let attachment = message.attachments.first(where: { candidate in
            (candidate.id ?? candidate.sha256)?.lowercased() == wanted
        }), let reference = AgentAttachmentReference(attachment) else {
            throw notFound("attachment")
        }
        // A full-size read already known to be over the cap is refused before
        // the blob is read and hashed (up to 25 MiB under the store lock).
        if request.thumbnailMaxPixels == nil, reference.sizeBytes > request.maxBytes {
            throw tooLarge(dataSizeBytes: reference.sizeBytes, request: request)
        }
        let original: Data
        do {
            original = try store.containedData(for: attachment)
        } catch {
            throw unavailable("missing", reference: reference)
        }
        // The digest and size above are verified on every request. The cached
        // value is the immutable encoding of those same verified bytes for the
        // same response parameters, so a hit cannot describe different data.
        // The key includes the message identity because the reply echoes it; a
        // forked thread reuses the same attachment on a different message.
        let cacheKey = responseCacheKey(reference: reference, request: request)
        if let cached = responseCache.value(for: cacheKey) {
            return cached
        }

        let bytes: Data
        let mimeType: String?
        let dimensions: (width: Int, height: Int)?
        if let maxPixels = request.thumbnailMaxPixels {
            guard attachment.kind == .image,
                  let thumbnail = jpegThumbnail(original, maxPixels: maxPixels) else {
                throw unavailable("not_image", reference: reference)
            }
            bytes = thumbnail.data
            mimeType = "image/jpeg"
            dimensions = (thumbnail.width, thumbnail.height)
        } else {
            bytes = original
            mimeType = reference.mimeType
            dimensions = attachment.kind == .image ? pixelSize(original) : nil
        }
        guard bytes.count <= request.maxBytes else {
            throw tooLarge(dataSizeBytes: bytes.count, request: request)
        }
        var result: [String: JSONValue] = [
            "thread_id": .string(request.threadID.value.uuidString),
            "message_id": .string(request.messageID.value.uuidString),
            "attachment_id": .string(reference.id),
            "display_name": .string(reference.displayName),
            "kind": .string(reference.kind.rawValue),
            "mime_type": reference.mimeType.map(JSONValue.string) ?? .null,
            "sha256": .string(reference.sha256),
            "size_bytes": .number(Double(reference.sizeBytes)),
            "thumbnail": .bool(request.thumbnailMaxPixels != nil),
            "data_mime_type": mimeType.map(JSONValue.string) ?? .null,
            "data_size_bytes": .number(Double(bytes.count)),
            "data_base64": .string(bytes.base64EncodedString()),
        ]
        result["width"] = dimensions.map { .number(Double($0.width)) } ?? .null
        result["height"] = dimensions.map { .number(Double($0.height)) } ?? .null
        let value = JSONValue.object(result)
        responseCache.insert(
            value,
            cost: Self.encodedCost(bytes.count),
            for: cacheKey
        )
        return value
    }

    /// Params that change the response: the message the reply names, the
    /// verified blob identity, the attachment metadata the reply echoes, the
    /// thumbnail size and the cap.
    private static func responseCacheKey(
        reference: AgentAttachmentReference,
        request: Request
    ) -> String {
        [
            request.threadID.value.uuidString,
            request.messageID.value.uuidString,
            reference.sha256,
            String(reference.sizeBytes),
            reference.id,
            reference.displayName,
            reference.kind.rawValue,
            reference.mimeType ?? "",
            request.thumbnailMaxPixels.map(String.init) ?? "full",
            String(request.maxBytes),
        ].joined(separator: "\u{0}")
    }

    /// Approximation of the encoded JSON footprint (base64 is 4/3 of raw).
    static func encodedCost(_ rawBytes: Int) -> Int {
        rawBytes + rawBytes / 3 + 512
    }

    static let responseCache =
        AttachmentReadCache<JSONValue>(maximumEntries: 64, maximumCost: 32 * 1_024 * 1_024)

    static let inFlightLoads = AttachmentInFlightLoads()

    static func tooLarge(dataSizeBytes: Int, request: Request) -> JSONRPCError {
        JSONRPCError(
            code: tooLargeCode,
            message: "Attachment is larger than max_bytes.",
            data: .object([
                "domain": .string("attachment"),
                "kind": .string("too_large"),
                "data_size_bytes": .number(Double(dataSizeBytes)),
                "max_bytes": .number(Double(request.maxBytes)),
                "thumbnail": .bool(request.thumbnailMaxPixels != nil),
            ])
        )
    }

    static func notFound(_ what: String) -> JSONRPCError {
        JSONRPCError(
            code: notFoundCode,
            message: "Attachment not found on this thread's message.",
            data: .object([
                "domain": .string("attachment"),
                "kind": .string("not_found"),
                "missing": .string(what),
            ])
        )
    }

    static func unavailable(_ reason: String, reference: AgentAttachmentReference) -> JSONRPCError {
        JSONRPCError(
            code: unavailableCode,
            message: reason == "not_image"
                ? "A thumbnail needs a readable image attachment."
                : "The attachment's stored bytes are no longer available on the Mac.",
            data: .object([
                "domain": .string("attachment"),
                "kind": .string("unavailable"),
                "reason": .string(reason),
                "attachment_id": .string(reference.id),
            ])
        )
    }

    private static func jpegThumbnail(_ data: Data, maxPixels: Int) -> (data: Data, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels,
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: thumbnailJPEGQuality,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (output as Data, image.width, image.height)
    }

    private static func pixelSize(_ data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }
}

/// Small lock-guarded LRU for immutable attachment/image encodings. Bounded by
/// entry count and approximate encoded footprint so a paired device scrolling a
/// thread cannot grow host memory without bound.
final class AttachmentReadCache<Value>: @unchecked Sendable {
    private struct Entry {
        let value: Value
        let cost: Int
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var recency: [String] = []
    private var totalCost = 0
    private var hitCount = 0
    private let maximumEntries: Int
    private let maximumCost: Int

    init(maximumEntries: Int, maximumCost: Int) {
        self.maximumEntries = maximumEntries
        self.maximumCost = maximumCost
    }

    func value(for key: String) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        hitCount += 1
        if let index = recency.firstIndex(of: key) {
            recency.remove(at: index)
            recency.append(key)
        }
        return entry.value
    }

    func insert(_ value: Value, cost: Int, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        if let existing = entries[key] {
            totalCost -= existing.cost
            if let index = recency.firstIndex(of: key) {
                recency.remove(at: index)
            }
        }
        let cost = max(cost, 1)
        guard cost <= maximumCost else {
            entries[key] = nil
            return
        }
        entries[key] = Entry(value: value, cost: cost)
        recency.append(key)
        totalCost += cost
        while recency.count > maximumEntries || totalCost > maximumCost {
            guard let oldest = recency.first else { break }
            recency.removeFirst()
            if let removed = entries.removeValue(forKey: oldest) {
                totalCost -= removed.cost
            }
        }
    }

    var hits: Int {
        lock.lock()
        defer { lock.unlock() }
        return hitCount
    }

    func reset() {
        lock.lock()
        entries.removeAll()
        recency.removeAll()
        totalCost = 0
        hitCount = 0
        lock.unlock()
    }
}

/// Collapses concurrent identical loads into one running task, so a burst of
/// the same attachment/image request reads, hashes and encodes once. The entry
/// is removed when its task finishes; later requests start a fresh load.
final class AttachmentInFlightLoads: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [String: Task<JSONValue, Error>] = [:]

    func value(
        for key: String,
        _ operation: @escaping @Sendable () async throws -> JSONValue
    ) async throws -> JSONValue {
        lock.lock()
        if let existing = tasks[key] {
            lock.unlock()
            return try await existing.value
        }
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            defer { self?.remove(key) }
            return try await operation()
        }
        tasks[key] = task
        lock.unlock()
        return try await task.value
    }

    private func remove(_ key: String) {
        lock.lock()
        tasks[key] = nil
        lock.unlock()
    }
}
