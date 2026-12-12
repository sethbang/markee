import XCTest
import WebKit
import Network
@testable import MarkeeKit

/// Counts TCP connections on a loopback port, then drops each one, so a load
/// that reached it fails (and finishes) only after it was counted.
private final class LoopbackHitCounter: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "markee.test.loopback")
    private let lock = NSLock()
    private var count = 0

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] connection in
            self?.lock.withLock { self?.count += 1 }
            connection.cancel()
        }
    }

    var hits: Int { lock.withLock { count } }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            var resumed = false
            listener.stateUpdateHandler = { [listener] state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    resumed = true
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }
}

@MainActor
final class QuickLookRemoteBlockTests: XCTestCase {
    private func poll(timeout: Double = 20, _ condition: @MainActor () async throws -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try await condition()
    }

    /// The template CSP allows https images and media (the app shows them), so
    /// in Quick Look the content rule list is all that keeps a previewed file
    /// from firing tracking pixels. Loopback stands in for a remote host; the
    /// control load proves WebKit does reach it when nothing blocks.
    func test_quickLookRendererMakesNoRemoteRequests() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")

        let control = try LoopbackHitCounter()
        defer { control.stop() }
        let controlPort = try await control.start()
        let plain = WKWebView(frame: .zero)
        plain.loadHTMLString("<img src=\"https://127.0.0.1:\(controlPort)/control.png\">", baseURL: nil)
        let reached = try await poll { control.hits > 0 }
        XCTAssertTrue(reached, "control: an unblocked WKWebView should reach the loopback listener")

        let server = try LoopbackHitCounter()
        defer { server.stop() }
        let port = try await server.start()
        let base = "127.0.0.1:\(port)"
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        let source = """
            # Pixels

            ![md](https://\(base)/md.png)

            <img src="https://\(base)/raw.png">
            <video src="https://\(base)/clip.mp4" preload="auto"></video>
            <audio src="https://\(base)/clip.mp3" preload="auto"></audio>
            """
        try await renderer.render(source: source, fileName: "p.md", readOnly: true)

        // An image counts as settled once it has failed; media once it errored
        // or gave up on its source. A load that got through would be counted
        // by the listener before it could fail.
        let settledScript = """
            (() => {
                const c = document.getElementById('content');
                const imgs = Array.from(c.querySelectorAll('img'));
                const media = Array.from(c.querySelectorAll('video, audio'));
                return imgs.length === 2 && media.length === 2
                    && imgs.every(i => i.complete && i.naturalWidth === 0)
                    && media.every(m => m.error !== null
                        || m.networkState === HTMLMediaElement.NETWORK_NO_SOURCE);
            })()
            """
        let settled = try await poll {
            try await renderer.webView.evaluateJavaScript(settledScript) as? Bool ?? false
        }
        XCTAssertTrue(settled, "remote images and media should fail without loading")
        XCTAssertEqual(server.hits, 0, "Quick Look made a remote request")
    }
}
