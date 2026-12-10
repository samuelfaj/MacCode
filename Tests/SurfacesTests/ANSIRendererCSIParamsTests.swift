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

    /// WHY: the renderer parses every terminal byte on the main thread; a CSI-heavy
    /// TUI redraw must not cost seconds of main-thread time per replay.
    func test_csiHeavyFeed_timing() {
        let unit = "\u{1B}[?25l\u{1B}[12;40H\u{1B}[38;2;100;150;200mab\u{1B}[0m\u{1B}[?25h"
        let payload = Data(String(repeating: unit, count: 20_000).utf8)

        var samples: [Double] = []
        for _ in 0..<7 {
            let renderer = ANSIRenderer(rows: 40, cols: 120)
            let elapsed = ContinuousClock().measure { renderer.feed(payload) }
            let parts = elapsed.components
            samples.append(Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        }
        let kept = samples.dropFirst(2).sorted()
        let median = kept[kept.count / 2]
        print("ANSI_CSI_BENCH samples=\(samples.map { String(format: "%.4f", $0) }) median=\(String(format: "%.4f", median))")
    }
}
