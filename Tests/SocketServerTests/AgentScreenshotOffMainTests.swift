import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import SocketServer
import CoreModel

/// WHY: `browser.screenshot` response_version=1 decodes a 32 MiB PNG and runs
/// up to 32 JPEG encode passes. That used to run inline on the MainActor
/// dispatcher and froze every other RPC and the Mac UI. The encode now runs on
/// a detached task; capture (the router call) stays on MainActor.
@MainActor
final class AgentScreenshotOffMainTests: XCTestCase {
    private final class PathRouter: FakeRouter {
        var screenshotPath = ""
        override func browserScreenshot(surface: SurfaceID, savePath: String?) throws -> String {
            screenshotPath
        }
    }

    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private var sawMain = false
        func record() {
            lock.lock()
            calls += 1
            sawMain = sawMain || Thread.isMainThread
            lock.unlock()
        }
        var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
        var ranOnMain: Bool { lock.lock(); defer { lock.unlock() }; return sawMain }
    }

    func test_inlineScreenshotEncodesOffMainActor() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RC2ScreenshotOffMain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let png = directory.appendingPathComponent("shot.png")
        try makePNG(width: 320, height: 240).write(to: png)

        let router = PathRouter()
        router.screenshotPath = png.path
        let dispatcher = JSONRPCDispatcher(router: router)
        let probe = Probe()
        BrowserScreenshotInlineV1.makeResponseProbeForTesting = { probe.record() }
        defer { BrowserScreenshotInlineV1.makeResponseProbeForTesting = nil }

        let response = await dispatcher.dispatch(JSONRPCRequest(
            jsonrpc: "2.0",
            id: .number(1),
            method: "browser.screenshot",
            params: [
                "id": .string(UUID().uuidString),
                "response_version": .number(1),
                "max_bytes": .number(Double(BrowserScreenshotInlineV1.maximumResponseBytes)),
                "max_pixel_dimension": .number(Double(BrowserScreenshotInlineV1.maximumPixelDimension)),
            ]
        ))

        XCTAssertNil(response.error)
        let payload = try XCTUnwrap(response.result?.objectValue)
        XCTAssertEqual(payload["version"]?.intValue, 1)
        XCTAssertEqual(payload["mime_type"]?.stringValue, "image/jpeg")
        XCTAssertFalse(payload["data_base64"]?.stringValue?.isEmpty ?? true)
        XCTAssertEqual(probe.count, 1)
        XCTAssertFalse(probe.ranOnMain, "screenshot decode/encode/hash must run off MainActor")
    }

    private func makePNG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(colorSpace: colorSpace, components: [0.2, 0.4, 0.8, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, "public.png" as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
