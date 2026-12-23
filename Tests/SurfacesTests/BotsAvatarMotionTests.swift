import AppKit
import SwiftUI
import XCTest
import CoreModel
@testable import Surfaces

/// WHY: the user asked that a Bot's avatar keeps moving while it works and stays calm otherwise.
final class BotsAvatarMotionTests: XCTestCase {
    func test_workingBotUsesTheWorkingLoopAndIdleBotsOnlyMoveOnHover() {
        XCTAssertEqual(BotsAvatarView.motionMode(for: .working), .working)
        XCTAssertEqual(BotsAvatarView.motionMode(for: .none), .hover)
        XCTAssertEqual(BotsAvatarView.motionMode(for: .needsAttention), .hover)
    }

    func test_workingPoseComesFromTheWorkingLoop() {
        let pose = BotBlobatarView.pose(motion: .working, seed: "Piper", time: 0.3, expression: .happy)
        XCTAssertEqual(pose, BotBlobatarMotion.sampleWorking(name: "Piper", time: 0.3))
        XCTAssertEqual(BotBlobatarView.pose(motion: .frozen, seed: "Piper", time: 0.3, expression: .happy), .still)
    }

    @MainActor
    private func mount(_ avatar: some View, _ body: (NSHostingView<AnyView>) throws -> Void) rethrows {
        let host = NSHostingView(rootView: AnyView(avatar))
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 80, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        try body(host)
    }

    @MainActor
    private func workingView(in root: NSView) -> BotBlobatarWorkingView? {
        if let view = root as? BotBlobatarWorkingView { return view }
        return root.subviews.lazy.compactMap { self.workingView(in: $0) }.first
    }

    /// WHY: a Bot can work for hours, and its avatar sits in the sidebar, the Bot header and
    /// Activity all that time. Redrawing it through a SwiftUI timeline cost ~900 ms of CPU per
    /// second for one 20 pt avatar; the live app held 20-60% of a core with nobody using it.
    @MainActor
    func test_aWorkingAvatarDoesNotSpendAppCPUEveryFrame() {
        func cpuMs() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
        }
        mount(BotsAvatarView(name: "Piper", handle: "piper", symbol: "person.crop.circle", size: 20, attention: .working)) { _ in
            // The quietest of three windows: other work in the test process must not count.
            let spent = (0..<3).map { _ in
                let start = cpuMs()
                RunLoop.main.run(until: Date().addingTimeInterval(1))
                return cpuMs() - start
            }
            XCTAssertLessThan(spent.min() ?? .infinity, 200, "a working avatar must not redraw on the app's CPU every frame")
        }
    }

    /// WHY: the layers replace the Canvas drawing, so every frame of the loop must still look
    /// like the Canvas pose at that time: same outline, colors, hop, blink and glance.
    @MainActor
    func test_theWorkingLoopShowsTheSamePosesAsTheCanvas() throws {
        let shapes: [BotBlobatarShape] = [.organic, .cloud, .ghost]
        for shape in shapes {
            let spec = BotBlobatarSpec(shape: shape, hue: .named("cyan"), frozenSeed: "Piper")
            func image(of view: some View) throws -> CGImage {
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                return try XCTUnwrap(renderer.cgImage)
            }
            // Frame 0, top of a hop, landing squash and mid-blink of seed "Piper".
            let blink = try XCTUnwrap((0..<216).first { BotBlobatarMotion.sampleWorking(name: "Piper", time: Double($0) / 30).blink < 0.6 })
            for frame in [0, 9, 30, blink] {
                var canvas = BotBlobatarView(name: "Piper", spec: spec, size: 60, motion: .working)
                canvas.fixedTime = Double(frame) / 30
                let expected = try pixels(image(of: canvas))
                try mount(BotBlobatarView(name: "Piper", spec: spec, size: 60, motion: .working)) { host in
                    let view = try XCTUnwrap(workingView(in: host), "the working avatar mounts its layer view")
                    let actual = try pixels(freeze(view, frame: frame))
                    let difference = zip(expected, actual).map { abs(Int($0) - Int($1)) }.reduce(0, +)
                    let mean = Double(difference) / Double(expected.count)
                    XCTAssertLessThan(mean, 1.5, "\(shape) frame \(frame) differs from the Canvas pose")
                }
            }
        }
    }

    /// The layers held at one frame of their own loop, drawn into a 2x bitmap.
    @MainActor
    private func freeze(_ view: BotBlobatarWorkingView, frame: Int) throws -> CGImage {
        for layer in [view.head] + (view.head.sublayers ?? []) {
            let loop = try XCTUnwrap(layer.animation(forKey: BotBlobatarWorkingView.loopKey) as? CAKeyframeAnimation)
            layer.removeAnimation(forKey: BotBlobatarWorkingView.loopKey)
            layer.transform = try XCTUnwrap(loop.values?[frame] as? NSValue).caTransform3DValue
        }
        let side = Int(view.bounds.width * 2)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.translateBy(x: 0, y: CGFloat(side))
        context.scaleBy(x: 2, y: -2)
        view.head.superlayer?.render(in: context)
        return try XCTUnwrap(context.makeImage())
    }

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 120 * 120 * 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: 120, height: 120, bitsPerComponent: 8, bytesPerRow: 120 * 4,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 120, height: 120))
        if let directory = ProcessInfo.processInfo.environment["RC_AVATAR_ARTIFACT_DIR"] {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("\(UUID().uuidString).png")
            try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
        }
        return bytes
    }

    /// WHY: rows refresh all the time while a run streams, and the sidebar re-parents its rows.
    /// A refresh must not restart the hop, and a row that comes back must hop again.
    @MainActor
    func test_theLoopSurvivesRowRefreshesAndReattaching() throws {
        func avatar(_ attention: BotAttentionState) -> AnyView {
            AnyView(BotsAvatarView(name: "Piper", handle: "piper", symbol: "person.crop.circle", size: 20, attention: attention))
        }
        try mount(avatar(.working)) { host in
            let view = try XCTUnwrap(workingView(in: host))
            let loop = try XCTUnwrap(view.head.animation(forKey: BotBlobatarWorkingView.loopKey))
            host.rootView = avatar(.working)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertTrue(view.head.animation(forKey: BotBlobatarWorkingView.loopKey) === loop, "a refresh keeps the running loop")
            let window = try XCTUnwrap(host.window)
            window.contentView = nil
            window.contentView = host
            XCTAssertNotNil(view.head.animation(forKey: BotBlobatarWorkingView.loopKey), "a re-attached avatar hops again")
            host.rootView = avatar(.none)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertNil(workingView(in: host), "a Bot that stopped working goes back to the still drawing")
        }
    }
}
