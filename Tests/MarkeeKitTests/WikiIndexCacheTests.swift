import XCTest
@testable import MarkeeKit

/// The app omits an unchanged wiki index from render payloads, so the real
/// page must keep the last one it was sent, replace it on `{}`, and never use
/// it for a readOnly (Quick Look) render.
@MainActor
final class WikiIndexCacheTests: XCTestCase {
    func test_pageKeepsTheLastSentIndexButReadOnlyIgnoresIt() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }

        func render(_ extra: String) async throws -> String {
            let script = """
                window.markee.render(Object.assign(
                    { source: "See [[other]].\\n", fileName: "doc.md", docBase: "markee-doc://doc/" }, \(extra)));
                (() => {
                    const c = document.getElementById('content');
                    if (c.querySelector('a.markee-wikilink')) return 'link';
                    if (c.querySelector('.markee-wikilink-broken')) return 'broken';
                    return 'none';
                })()
                """
            return try await renderer.webView.evaluateJavaScript(script) as? String ?? "error"
        }

        let index = #"{ wikiIndex: { other: "markee-doc://doc/other.md" }, readOnly: false }"#
        let r1 = try await render(index)
        XCTAssertEqual(r1, "link", "the sent index resolves the link")
        let r2 = try await render("{ readOnly: false }")
        XCTAssertEqual(r2, "link",
                       "a render without the key keeps the page's last index")
        let r3 = try await render("{ readOnly: true }")
        XCTAssertEqual(r3, "broken",
                       "a readOnly render never uses the cached index")
        let r4 = try await render("{ readOnly: false }")
        XCTAssertEqual(r4, "link",
                       "a readOnly render leaves the cached index alone")
        let r5 = try await render("{ wikiIndex: {}, readOnly: false }")
        XCTAssertEqual(r5, "broken",
                       "an empty index replaces the cached one")
        let r6 = try await render("{ readOnly: false }")
        XCTAssertEqual(r6, "broken",
                       "and stays replaced")
    }
}
