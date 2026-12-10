import Foundation
import XCTest
@testable import Surfaces

// WHY: parseParams runs for every CSI sequence the renderer parses on the main
// thread. Its output drives cursor and SGR state, so the Foundation-free parser
// must return exactly what the previous implementation returned for every input.
final class ANSIRendererCSIParamsTests: XCTestCase {

    /// Verbatim origin/main parseParams body, used as the equivalence oracle.
    private func referenceParseParams(_ csiParams: String) -> [Int] {
        let trimmed = csiParams.replacingOccurrences(of: "?", with: "").replacingOccurrences(of: ">", with: "")
        if trimmed.isEmpty { return [] }
        var values: [Int] = []
        for segment in trimmed.split(separator: ";", omittingEmptySubsequences: false) {
            if segment.contains(":") {
                for part in segment.split(separator: ":", omittingEmptySubsequences: false) where !part.isEmpty {
                    values.append(Int(part) ?? 0)
                }
            } else {
                values.append(Int(segment) ?? 0)
            }
        }
        return values
    }

    /// 64-bit LCG (Knuth MMIX constants); fixed seed keeps the corpus reproducible.
    private struct LCG {
        private var state: UInt64

        init(seed: UInt64) { self.state = seed }

        mutating func next(below bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    func test_parseParams_matchesOriginalImplementation() {
        // Literal values keep the contract even if the oracle below is edited.
        XCTAssertEqual(ANSIRenderer.parseParams("?25"), [25])
        XCTAssertEqual(ANSIRenderer.parseParams("38:2::10:20:30"), [38, 2, 10, 20, 30])
        XCTAssertEqual(ANSIRenderer.parseParams("1;;3"), [1, 0, 3])
        XCTAssertEqual(ANSIRenderer.parseParams(""), [])

        let fixed = [
            "", "?", "?25", ">0", "1;2", ";;", "38;2;10;20;30", "38:2::10:20:30",
            "4:3", "1;", ";1", "<5", "=1", "99999999999999999999", "?1049;1006",
        ]
        for input in fixed {
            XCTAssertEqual(ANSIRenderer.parseParams(input), referenceParseParams(input), "input=\(input)")
        }

        // Random CSI-like strings catch ordering and empty-segment mistakes the fixed list misses.
        let alphabet = Array("0123456789:;<=>?")
        var rng = LCG(seed: 0x5EED_C51)
        for _ in 0..<5_000 {
            var input = ""
            for _ in 0..<rng.next(below: 25) {
                input.append(alphabet[rng.next(below: alphabet.count)])
            }
            XCTAssertEqual(ANSIRenderer.parseParams(input), referenceParseParams(input), "input=\(input)")
        }
    }
}
