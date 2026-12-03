import Foundation

/// Connection + catch-up hints merged into every host -> iOS push `data`
/// (alert, silent catch-up, and outbox replay).
enum PushConnectionHints {
    /// Returns `data` plus `rc2_wm` / `rc2_boot_epoch`, never overwriting existing values.
    static func merge(
        into data: [String: String],
        watermark: String?,
        bootEpoch: String?
    ) -> [String: String] {
        var out = data
        let catchUp = SilentCatchUpV1(watermark: watermark, bootEpoch: bootEpoch).asPushData()
        for key in [SilentCatchUpV1.watermarkKey, SilentCatchUpV1.bootEpochKey] where out[key] == nil {
            if let value = catchUp[key] { out[key] = value }
        }
        return out
    }

    /// Additional targeted reads, newest first: `thread_id=decimal_seq` separated by commas.
    /// The ordinary thread_id/seq pair stays the primary delta for older phones.
    static let threadSequencesKey = "rc2_thread_seqs"

    static func coalescing(_ previous: [String: String], into latest: [String: String]) -> [String: String] {
        var sequences: [String: Int64] = [:]
        func include(_ id: String?, _ seq: String?) {
            guard let id, !id.isEmpty, id.utf8.count <= 64,
                  id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || [45, 46, 58, 95].contains($0) }),
                  let seq, seq.utf8.count <= 20, seq.utf8.allSatisfy({ (48...57).contains($0) }),
                  let value = Int64(seq) else { return }
            let key = UUID(uuidString: id)?.uuidString.lowercased() ?? id
            sequences[key] = max(sequences[key] ?? 0, value)
        }
        for delta in [previous, latest] {
            include(delta["thread_id"], delta["seq"])
            if let hints = delta[threadSequencesKey], hints.utf8.count <= 512 {
                for hint in hints.split(separator: ",").prefix(8) {
                    let pair = hint.split(separator: "=", maxSplits: 1)
                    if pair.count == 2 { include(String(pair[0]), String(pair[1])) }
                }
            }
        }
        var result = latest
        let primary = latest["thread_id"].map { UUID(uuidString: $0)?.uuidString.lowercased() ?? $0 }
        if let primary { sequences.removeValue(forKey: primary) }
        var hints = ""
        for (id, seq) in sequences.sorted(by: { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value })
            .prefix(primary == nil ? 8 : 7) {
            let entry = (hints.isEmpty ? "" : ",") + "\(id)=\(seq)"
            guard hints.utf8.count + entry.utf8.count <= 512 else { break }
            hints += entry
        }
        result[threadSequencesKey] = hints.isEmpty ? nil : hints
        return result
    }

    /// Bounded RemoteCode delta for alert and silent pushes. Mirrors the backend
    /// bounds (ids 64 chars, seq decimal digits) so the backend never drops a field.
    /// Preview is cut to 160 UTF-16 units without leaving a lone high surrogate.
    static func delta(
        threadId: String?,
        workspaceId: String?,
        state: String?,
        kind: String?,
        preview: String?,
        seq: String?
    ) -> [String: String] {
        var out: [String: String] = [:]
        for (key, raw) in [("thread_id", threadId), ("workspace_id", workspaceId), ("state", state), ("kind", kind)] {
            let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !value.isEmpty, value.count <= 64 { out[key] = value }
        }
        let seqValue = seq?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !seqValue.isEmpty, seqValue.count <= 20, seqValue.allSatisfy(\.isASCII), seqValue.allSatisfy(\.isNumber) {
            out["seq"] = seqValue
        }
        let units = Array((preview ?? "").utf16.prefix(160))
        var cut = String(decoding: units, as: UTF16.self)
        if let last = units.last, (0xD800...0xDBFF).contains(last) {
            cut = String(decoding: units.dropLast(), as: UTF16.self)
        }
        if !cut.isEmpty { out["preview"] = cut }
        return out
    }
}
