import Foundation
import Darwin

/// Reads the one-line JSON-RPC reply for the rc2 CLI.
///
/// WHY: when the server refuses an oversize line it closes while rc2 may still
/// be writing. rc2 then fails the write, but the refusal is already queued on
/// the socket. Reading it turns an ambiguous "write failed" into the server's
/// definite error.
public enum RC2CLIReply {

    /// Reads up to the newline and parses it. Local failures use code -1.
    public static func read(fd: Int32, receiveTimeoutMS: Int?) -> [String: Any] {
        var buf = Data()
        var tmp = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n == 0 {
                return ["error": [
                    "code": -1,
                    "message": RC2CLIDiagnostics.responseClosedBeforeReply(),
                    "_mutation_delivery": "ambiguous"
                ]]
            }
            if n < 0 {
                if (errno == EAGAIN || errno == EWOULDBLOCK), let receiveTimeoutMS {
                    return ["error": [
                        "code": -1,
                        "message": RC2CLIDiagnostics.responseTimedOut(afterMilliseconds: receiveTimeoutMS),
                        "_mutation_delivery": "ambiguous"
                    ]]
                }
                return ["error": [
                    "code": -1,
                    "message": "read failed: \(String(cString: strerror(errno)))",
                    "_mutation_delivery": "ambiguous"
                ]]
            }
            buf.append(tmp, count: n)
            if buf.last == 0x0A { break }
        }
        guard let any = try? JSONSerialization.jsonObject(with: buf) as? [String: Any] else {
            return ["error": [
                "code": -1,
                "message": "decode failed: \(String(data: buf, encoding: .utf8) ?? "")",
                "_mutation_delivery": "ambiguous"
            ]]
        }
        return any
    }

    /// Reads the reply after a failed write. Returns it only when it is a
    /// JSON-RPC error with a code other than -1, the server's definite refusal.
    /// Any other outcome returns nil so the caller keeps its write-failed error.
    public static func refusal(fd: Int32, receiveTimeoutMS: Int?) -> [String: Any]? {
        let reply = read(fd: fd, receiveTimeoutMS: receiveTimeoutMS)
        guard let error = reply["error"] as? [String: Any],
              let code = (error["code"] as? NSNumber)?.intValue,
              code != -1 else { return nil }
        return reply
    }
}
