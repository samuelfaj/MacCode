import AppKit
import CoreModel
import XCTest

@testable import Surfaces

/// Read-only transcript snapshots (`surface.read_text`, iOS mirrors, text
/// export) must not build the attributed string: one attribute dictionary per
/// cell over the grid and scrollback, on the MainActor, per mirror poll.
/// `plainSnapshot()` must reproduce `snapshot().string` byte for byte, and the
/// viewport-matched ANSI body must stay identical to the old
/// split-and-strip derivation.
final class ANSIReadSnapshotCheapPathTests: XCTestCase {
    private func feed(
        _ text: String,
        rows: Int = 4,
        cols: Int = 24,
        scrollback: Int = 6
    ) -> ANSIRenderer {
        let renderer = ANSIRenderer(rows: rows, cols: cols, scrollbackLimit: scrollback)
        renderer.feed(Data(text.utf8))
        return renderer
    }

    private let styledTranscript = "line one\r\n"
        + "\u{1B}[31mred row\u{1B}[0m\r\n"
        + "plain\r\n"
        + "\u{1B}[1;34mbold blue\u{1B}[0m\r\n"
        + "spaced   \r\n"
        + "\r\n"
        + "tail \u{1B}[38;2;10;20;30mtruecolor\u{1B}[0m end\r\n"

    func test_plainSnapshotMatchesAttributedSnapshotCharacters() {
        XCTAssertEqual(
            feed(styledTranscript).plainSnapshot(),
            feed(styledTranscript).snapshot().string
        )
    }

    func test_plainSnapshotMatchesAttributedSnapshotWithCursorInGrid() {
        let renderer = feed(styledTranscript)
        renderer.feed(Data("\u{1B}[2;3H".utf8))
        XCTAssertEqual(renderer.plainSnapshot(), renderer.snapshot().string)
    }

    func test_plainSnapshotMatchesAttributedSnapshotWhenScrollbackRingWraps() {
        let renderer = ANSIRenderer(rows: 3, cols: 8, scrollbackLimit: 4)
        renderer.feed(Data((0..<12).map { "row\($0)\r\n" }.joined().utf8))
        XCTAssertGreaterThan(renderer.scrollbackCount, 0)
        XCTAssertEqual(renderer.plainSnapshot(), renderer.snapshot().string)
    }

    func test_plainSnapshotMatchesAttributedSnapshotForAlternateScreenAndHiddenCursor() {
        let renderer = feed("shell prompt\r\n")
        renderer.showCursor = false
        XCTAssertEqual(renderer.plainSnapshot(), renderer.snapshot().string)

        renderer.feed(Data("\u{1B}[?1049htui frame\r\n".utf8))
        XCTAssertTrue(renderer.usesAlternateScreen)
        XCTAssertEqual(renderer.plainSnapshot(), renderer.snapshot().string)
    }

    func test_plainSnapshotDoesNotBuildTheAttributedSnapshot() {
        let renderer = feed(styledTranscript)
        _ = renderer.plainSnapshot()
        XCTAssertEqual(
            renderer.attributedSnapshotBuildCount,
            0,
            "a read-only transcript must not allocate per-cell attributes"
        )
        _ = renderer.snapshot()
        XCTAssertEqual(renderer.attributedSnapshotBuildCount, 1)
    }

    func test_matchingVisibleTextKeepsLegacyWireBytes() {
        let renderer = feed(styledTranscript, rows: 6, cols: 24, scrollback: 8)
        let visibleTexts = [
            "red row\nplain\nbold blue\n",
            "spaced\nunknown viewport line\ntail truecolor end",
            "red row\r\n",
            "",
        ]
        for visible in visibleTexts {
            XCTAssertEqual(
                renderer.ansiSnapshot(matchingVisibleText: visible),
                legacyMatchingVisibleText(renderer, visibleText: visible),
                "mirror body for \(visible.debugDescription) must stay byte-identical"
            )
        }
    }

    /// The derivation this release replaces: re-split the full ANSI transcript
    /// and strip control sequences per line.
    private func legacyMatchingVisibleText(_ renderer: ANSIRenderer, visibleText: String) -> String {
        let full = renderer.ansiSnapshot(includeScrollback: true)
        let ansiLines = full.components(separatedBy: "\n")
        let plainLines = ansiLines.map(Self.strippingANSIControls)
        var latestStyledLineByText: [String: String] = [:]
        for (plain, ansi) in zip(plainLines, ansiLines) {
            let key = Self.normalizeLegacyLine(plain)
            guard !key.isEmpty else { continue }
            latestStyledLineByText[key] = ansi
        }
        let matched = visibleText
            .components(separatedBy: "\n")
            .map { line -> String in
                let key = Self.normalizeLegacyLine(line)
                guard !key.isEmpty else { return "" }
                return latestStyledLineByText[key] ?? "\u{1B}[0;38;2;242;242;242m" + line
            }
            .joined(separator: "\n")
        return matched.contains("\u{1B}") ? matched + "\u{1B}[0m" : matched
    }

    private static func normalizeLegacyLine(_ line: String) -> String {
        var normalized = line
        while normalized.last == " " {
            normalized.removeLast()
        }
        return normalized
    }

    private static func strippingANSIControls(_ line: String) -> String {
        var output = ""
        var index = line.startIndex
        while index < line.endIndex {
            if line[index] == "\u{1B}" {
                let next = line.index(after: index)
                guard next < line.endIndex, line[next] == "[" else {
                    index = next
                    continue
                }
                var scan = line.index(after: next)
                while scan < line.endIndex {
                    let scalar = line[scan].unicodeScalars.first?.value ?? 0
                    let after = line.index(after: scan)
                    if scalar >= 0x40 && scalar <= 0x7E {
                        index = after
                        break
                    }
                    scan = after
                    if scan == line.endIndex {
                        index = scan
                    }
                }
            } else {
                output.append(line[index])
                index = line.index(after: index)
            }
        }
        return output
    }
}

@MainActor
final class TerminalReadTextPlainSnapshotTests: XCTestCase {
    func testReadTextSnapshotNeverBuildsTheAttributedSnapshot() throws {
        let surface = try TerminalSurface(
            workspaceID: WorkspaceID(),
            title: "terminal",
            launch: .sshPlaceholder(cwd: NSTemporaryDirectory())
        )
        defer { surface.close() }
        let marker = "RC2_PLAIN_READ_\(UUID().uuidString)"
        surface.appendSystemText("first row\r\n\(marker)\r\n")

        let snapshot = surface.readTextSnapshot()

        XCTAssertTrue(snapshot.text.contains(marker))
        XCTAssertEqual(
            surface.attributedSnapshotBuildCountForTesting,
            0,
            "surface.read_text must read the plain mirror instead of allocating per-cell attributes on the MainActor"
        )
    }
}
