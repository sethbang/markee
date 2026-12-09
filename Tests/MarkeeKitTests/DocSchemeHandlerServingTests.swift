import XCTest
import WebKit
@testable import MarkeeKit

/// Records what a scheme handler sends; `finished` fires on didFinish / didFail.
private final class FakeSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var response: HTTPURLResponse?
    var body = Data()
    var failed: Error?
    var stopped = false
    var callsAfterStop = 0
    let finished: XCTestExpectation

    init(_ request: URLRequest, finished: XCTestExpectation) {
        self.request = request
        self.finished = finished
    }

    func didReceive(_ response: URLResponse) {
        if stopped { callsAfterStop += 1 }
        self.response = response as? HTTPURLResponse
    }
    func didReceive(_ data: Data) {
        if stopped { callsAfterStop += 1 }
        body.append(data)
    }
    func didFinish() {
        if stopped { callsAfterStop += 1 }
        finished.fulfill()
    }
    func didFailWithError(_ error: Error) {
        if stopped { callsAfterStop += 1 }
        failed = error
        finished.fulfill()
    }
}

@MainActor
final class DocSchemeHandlerServingTests: XCTestCase {
    private var root: URL!
    private let webView = WKWebView()

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkeeDocServing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func request(_ path: String, range: String? = nil) -> URLRequest {
        var r = URLRequest(url: URL(string: "markee-doc://doc/\(path)")!)
        if let range { r.setValue(range, forHTTPHeaderField: "Range") }
        return r
    }

    private func serve(_ handler: DocSchemeHandler, _ req: URLRequest) async -> FakeSchemeTask {
        let task = FakeSchemeTask(req, finished: expectation(description: "finished"))
        handler.webView(webView, start: task)
        await fulfillment(of: [task.finished], timeout: 5)
        return task
    }

    private func write(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(name))
    }

    func test_fifoIsRefusedWithoutBlocking() async throws {
        let fifo = root.appendingPathComponent("p")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        // Bounds the old blocking open(2): a writer shows up after 1s. It
        // opens non-blocking so it can never hang once no reader is waiting.
        let path = fifo.path
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 1)
            let fd = open(path, O_WRONLY | O_NONBLOCK)
            if fd >= 0 { close(fd) }
        }
        let handler = DocSchemeHandler(docRoot: root)
        let task = FakeSchemeTask(request("p"), finished: expectation(description: "finished"))
        let began = Date()
        handler.webView(webView, start: task)
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.5, "start() blocked on the FIFO")
        await fulfillment(of: [task.finished], timeout: 5)
        XCTAssertEqual(task.response?.statusCode, 403)
    }

    func test_directoryIsRefused() async throws {
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let task = await serve(DocSchemeHandler(docRoot: root), request("sub"))
        XCTAssertEqual(task.response?.statusCode, 403)
    }

    func test_missingFileIs404() async {
        let task = await serve(DocSchemeHandler(docRoot: root), request("nope.png"))
        XCTAssertEqual(task.response?.statusCode, 404)
    }

    func test_oversizeFullResponseIsRefused() async throws {
        try write("big.bin", String(repeating: "x", count: 20))
        let handler = DocSchemeHandler(docRoot: root)
        handler.maxResponseBytes = 10
        let task = await serve(handler, request("big.bin"))
        XCTAssertEqual(task.response?.statusCode, 413)
        XCTAssertLessThanOrEqual(task.body.count, 10)
    }

    func test_fileOfExactlyTheCapIsServedWhole() async throws {
        try write("ten.bin", String(repeating: "x", count: 10))
        let handler = DocSchemeHandler(docRoot: root)
        handler.maxResponseBytes = 10
        let task = await serve(handler, request("ten.bin"))
        XCTAssertEqual(task.response?.statusCode, 200)
        XCTAssertEqual(task.body.count, 10)
    }

    /// What WebKit sends first for media: an open-ended range must come back
    /// as one bounded chunk, not the whole file.
    func test_openEndedRangeIsClampedToTheRangeCap() async throws {
        try write("big.mp4", "0123456789abcdefghij")
        let handler = DocSchemeHandler(docRoot: root)
        handler.maxRangeBytes = 10
        let cases: [String: (body: String, contentRange: String)] = [
            "bytes=0-": ("0123456789", "bytes 0-9/20"),
            "bytes=5-": ("56789abcde", "bytes 5-14/20"),
            "bytes=0-19": ("0123456789", "bytes 0-9/20"),
        ]
        for (range, (body, contentRange)) in cases {
            let task = await serve(handler, request("big.mp4", range: range))
            XCTAssertEqual(task.response?.statusCode, 206, range)
            XCTAssertEqual(String(bytes: task.body, encoding: .utf8), body, range)
            XCTAssertEqual(task.response?.value(forHTTPHeaderField: "Content-Range"), contentRange, range)
            XCTAssertEqual(task.response?.value(forHTTPHeaderField: "Content-Length"), "10", range)
        }
    }

    func test_smallRangeOfOversizeFileIsServed() async throws {
        try write("big.mp4", String(repeating: "x", count: 20))
        let handler = DocSchemeHandler(docRoot: root)
        handler.maxResponseBytes = 10
        let task = await serve(handler, request("big.mp4", range: "bytes=0-1"))
        XCTAssertEqual(task.response?.statusCode, 206)
        XCTAssertEqual(task.body, Data("xx".utf8))
    }

    func test_fullResponseCarriesTypeLengthAndAcceptRanges() async throws {
        try write("a.txt", "hello")
        let task = await serve(DocSchemeHandler(docRoot: root), request("a.txt"))
        XCTAssertEqual(task.response?.statusCode, 200)
        XCTAssertEqual(task.body, Data("hello".utf8))
        XCTAssertEqual(task.response?.value(forHTTPHeaderField: "Content-Length"), "5")
        XCTAssertEqual(task.response?.value(forHTTPHeaderField: "Accept-Ranges"), "bytes")
        XCTAssertEqual(task.response?.value(forHTTPHeaderField: "Content-Type"), "text/plain; charset=utf-8")
    }

    func test_rangeRequestsGet206() async throws {
        try write("v.mp4", "0123456789")
        let handler = DocSchemeHandler(docRoot: root)
        let cases: [String: (body: String, contentRange: String)] = [
            "bytes=2-5": ("2345", "bytes 2-5/10"),
            "bytes=7-": ("789", "bytes 7-9/10"),
            "bytes=-3": ("789", "bytes 7-9/10"),
            "bytes=8-100": ("89", "bytes 8-9/10"),
        ]
        for (range, (body, contentRange)) in cases {
            let task = await serve(handler, request("v.mp4", range: range))
            XCTAssertEqual(task.response?.statusCode, 206, range)
            XCTAssertEqual(String(bytes: task.body, encoding: .utf8), body, range)
            XCTAssertEqual(task.response?.value(forHTTPHeaderField: "Content-Range"), contentRange, range)
            XCTAssertEqual(task.response?.value(forHTTPHeaderField: "Content-Length"), String(body.count), range)
            XCTAssertEqual(task.response?.value(forHTTPHeaderField: "Accept-Ranges"), "bytes", range)
            XCTAssertEqual(task.response?.value(forHTTPHeaderField: "Content-Type"), "video/mp4", range)
        }
    }

    func test_unsatisfiableRangeIs416() async throws {
        try write("v.mp4", "0123456789")
        let task = await serve(DocSchemeHandler(docRoot: root), request("v.mp4", range: "bytes=20-"))
        XCTAssertEqual(task.response?.statusCode, 416)
        XCTAssertEqual(task.response?.value(forHTTPHeaderField: "Content-Range"), "bytes */10")
    }

    func test_multiRangeFallsBackToFullBody() async throws {
        try write("v.mp4", "0123456789")
        let task = await serve(DocSchemeHandler(docRoot: root), request("v.mp4", range: "bytes=0-1,4-5"))
        XCTAssertEqual(task.response?.statusCode, 200)
        XCTAssertEqual(task.body.count, 10)
    }

    /// The export fetches local images from the markee-app: origin to inline
    /// them; only images may be readable cross-origin, never document text.
    func test_corsHeaderOnlyOnImages() async throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEklEQVR42mP8z8DwnwEJMCIAAD8gBP1g0Q8VAAAAAElFTkSuQmCC")!
        try png.write(to: root.appendingPathComponent("pic.png"))
        try write("pic.svg", "<svg xmlns='http://www.w3.org/2000/svg'/>")
        try write("notes.md", "# secret")
        try write("notes.txt", "secret")
        try write("data.json", "{}")
        let handler = DocSchemeHandler(docRoot: root)
        for name in ["pic.png", "pic.svg"] {
            let task = await serve(handler, request(name))
            XCTAssertEqual(task.response?.value(forHTTPHeaderField: "Access-Control-Allow-Origin"),
                           "\(BundleSchemeHandler.scheme)://app", name)
        }
        // The resolved target's type decides, not the requested name.
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("leak.png"), withDestinationURL: root.appendingPathComponent("notes.md"))
        for name in ["notes.md", "notes.txt", "data.json", "leak.png"] {
            let task = await serve(handler, request(name))
            XCTAssertEqual(task.response?.statusCode, 200, name)
            XCTAssertNil(task.response?.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), name)
        }
    }

    func test_mediaMimeTypes() {
        XCTAssertEqual(mimeType(for: "mp4"), "video/mp4")
        XCTAssertEqual(mimeType(for: "m4v"), "video/x-m4v")
        XCTAssertEqual(mimeType(for: "mov"), "video/quicktime")
        XCTAssertEqual(mimeType(for: "webm"), "video/webm")
        XCTAssertEqual(mimeType(for: "mp3"), "audio/mpeg")
        XCTAssertEqual(mimeType(for: "m4a"), "audio/mp4")
        XCTAssertEqual(mimeType(for: "wav"), "audio/wav")
        XCTAssertEqual(mimeType(for: "ogg"), "audio/ogg")
        XCTAssertEqual(mimeType(for: "avif"), "image/avif")
        XCTAssertEqual(mimeType(for: "PNG"), "image/png")
        XCTAssertEqual(mimeType(for: "js"), "application/javascript; charset=utf-8")
        XCTAssertEqual(mimeType(for: "bmp"), "image/bmp")
        XCTAssertEqual(mimeType(for: "zzz-unknown"), "application/octet-stream")
    }

    /// Calling into a stopped WKURLSchemeTask raises; nothing may arrive after stop.
    func test_nothingIsDeliveredAfterStop() async throws {
        try Data(count: 1 << 20).write(to: root.appendingPathComponent("v.mp4"))
        let handler = DocSchemeHandler(docRoot: root)
        let done = expectation(description: "finished")
        done.isInverted = true
        let task = FakeSchemeTask(request("v.mp4"), finished: done)
        handler.webView(webView, start: task)
        task.stopped = true
        handler.webView(webView, stop: task)
        await fulfillment(of: [done], timeout: 1)
        XCTAssertEqual(task.callsAfterStop, 0)
    }
}
