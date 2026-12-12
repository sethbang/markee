import XCTest
import WebKit
@testable import MarkeeKit

@MainActor
final class WebRendererTests: XCTestCase {
    func test_constructsWithAWebView() {
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: "/tmp"))
        XCTAssertNotNil(renderer.webView)
    }

    /// No loaded renderer → render throws, so Quick Look falls back instead of
    /// handing back a blank card.
    func test_renderThrowsWhenRendererIsMissing() async {
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: "/tmp"))
        do {
            try await renderer.render(source: "# x", fileName: "x.md", readOnly: true)
            XCTFail("expected render to throw")
        } catch {}
    }

    func test_remoteBlockListCompiles() async throws {
        _ = try await WebRenderer.remoteBlockList()
    }

    /// The rules are constant, so Quick Look compiles them once per process,
    /// not once per preview/thumbnail request.
    func test_secondLoadTemplateReusesCompiledBlockList() async throws {
        try await WebRenderer(docRoot: URL(fileURLWithPath: "/tmp")).loadTemplate()
        let before = WebRenderer.blockListCompiles
        try await WebRenderer(docRoot: URL(fileURLWithPath: "/tmp")).loadTemplate()
        try await WebRenderer(docRoot: URL(fileURLWithPath: "/tmp")).loadTemplate()
        XCTAssertEqual(WebRenderer.blockListCompiles, before)
    }

    func test_concurrentBlockListRequestsShareOneCompile() async throws {
        WebRenderer.resetRemoteBlockList()
        let before = WebRenderer.blockListCompiles
        async let first = WebRenderer.remoteBlockList()
        async let second = WebRenderer.remoteBlockList()
        _ = try await (first, second)
        XCTAssertEqual(WebRenderer.blockListCompiles, before + 1)
    }

    /// Fails closed, and the failure isn't cached: the next request compiles.
    func test_failedBlockListCompileFailsLoadAndIsRetried() async throws {
        defer { WebRenderer.resetRemoteBlockList() }
        WebRenderer.resetRemoteBlockList()
        WebRenderer.compileBlockList = { throw URLError(.cannotLoadFromNetwork) }
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: "/tmp"))
        do {
            try await renderer.loadTemplate()
            XCTFail("expected loadTemplate to fail closed")
        } catch {}
        XCTAssertNil(renderer.webView.url)

        // Only the compile is restored: the cache is left as the failure left it.
        WebRenderer.compileBlockList = WebRenderer.compileRemoteBlockList
        let before = WebRenderer.blockListCompiles
        try await WebRenderer(docRoot: URL(fileURLWithPath: "/tmp")).loadTemplate()
        XCTAssertEqual(WebRenderer.blockListCompiles, before + 1)
    }

    func test_loadTemplateDoesNotCrash() async throws {
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: "/tmp"))
        try await renderer.loadTemplate()
        XCTAssertNotNil(renderer.webView.configuration)
    }

    func test_deallocatesAfterLastReference() {
        weak var weakRenderer: WebRenderer?
        autoreleasepool {
            let renderer = WebRenderer(docRoot: URL(fileURLWithPath: "/tmp"))
            weakRenderer = renderer
            XCTAssertNotNil(weakRenderer)
        }
        // Drain autorelease pools / let WebKit settle.
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertNil(weakRenderer,
                     "WebRenderer must not be retained by its own WKWebView's message handler")
    }

    /// End-to-end against the real template + vendored libs: the CSP must let
    /// Markee's own pipeline render (incl. KaTeX) while untrusted inline
    /// script in the document never runs.
    func test_templateCSPBlocksDocumentScriptButRenders() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        let source = """
            # Title

            <img src="nope.png" onerror="document.title='pwned-onerror'">
            <a id="lnk" href="javascript:document.title='pwned-href'">x</a>
            <svg><script>document.title='pwned-svg'</script></svg>

            para {onmouseover="document.title='pwned-attrs'"}

            $e^{i\\pi}$
            """
        try await renderer.render(source: source, fileName: "t.md", readOnly: true)
        try await Task.sleep(for: .milliseconds(300))
        let probe = try await renderer.webView.evaluateJavaScript("""
            JSON.stringify({title: document.title,
                            h1: !!document.querySelector('#content h1'),
                            katex: !!document.querySelector('#content .katex'),
                            onAttr: !!document.querySelector('#content [onmouseover]')})
            """) as? String
        let result = try JSONSerialization.jsonObject(with: Data((probe ?? "{}").utf8)) as? [String: Any]
        XCTAssertEqual(result?["h1"] as? Bool, true)
        XCTAssertEqual(result?["katex"] as? Bool, true)
        XCTAssertEqual(result?["onAttr"] as? Bool, false)
        XCTAssertFalse((result?["title"] as? String ?? "").hasPrefix("pwned"))
    }

    /// Math is tokenized before Markdown parsing, so KaTeX typesets the TeX as
    /// written (no `<em>` from `*`), money stays text, and a `$$` block keeps
    /// its source stamps. readOnly is the Quick Look path.
    func test_mathRendersTheTeXAsWritten() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/katex/katex.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        let source = #"""
            It costs $5 when $a_1 * b_2$ is small, or ~$127k and ~$350M.

            Macros carry over: $\gdef\markeeMacro{x}$ then $\markeeMacro$.

            $$
            \begin{aligned} a &= b \\ c &= \{d\} \end{aligned}
            $$
            """#
        try await renderer.render(source: source, fileName: "m.md", readOnly: true)
        let probe = try await renderer.webView.evaluateJavaScript("""
            (() => {
                const c = document.getElementById('content');
                const inline = c.querySelector('span.math-inline');
                const block = c.querySelector('div.math-display');
                return JSON.stringify({
                    katex: c.querySelectorAll('.katex').length,
                    em: c.querySelectorAll('em').length,
                    subs: inline ? inline.querySelectorAll('.msupsub').length : -1,
                    errors: c.querySelectorAll('.katex-error').length,
                    macro: Array.from(c.querySelectorAll('span.math-inline')).pop().querySelector('.katex-html').textContent,
                    inlineTeX: inline ? inline.querySelector('annotation').textContent.trim() : null,
                    blockTeX: block ? block.querySelector('annotation').textContent.trim() : null,
                    blockLine: block ? block.getAttribute('data-line') : null,
                    money: c.querySelector('p').firstChild.nodeValue,
                    moneyTail: c.querySelector('p').lastChild.nodeValue
                });
            })()
            """) as? String
        let result = try JSONSerialization.jsonObject(with: Data((probe ?? "{}").utf8)) as? [String: Any] ?? [:]
        XCTAssertEqual(result["katex"] as? Int, 4, "\(result)")
        XCTAssertEqual(result["em"] as? Int, 0, "\(result)")
        XCTAssertEqual(result["subs"] as? Int, 2, "\(result)")
        XCTAssertEqual(result["errors"] as? Int, 0, "\(result)")
        XCTAssertEqual(result["macro"] as? String, "x", "\(result)")
        XCTAssertEqual(result["inlineTeX"] as? String, "a_1 * b_2", "\(result)")
        XCTAssertEqual(result["blockTeX"] as? String, #"\begin{aligned} a &= b \\ c &= \{d\} \end{aligned}"#, "\(result)")
        XCTAssertEqual(result["blockLine"] as? String, "4", "\(result)")
        XCTAssertEqual(result["money"] as? String, "It costs $5 when ", "\(result)")
        XCTAssertEqual(result["moneyTail"] as? String, " is small, or ~$127k and ~$350M.", "\(result)")

        // Without a working KaTeX the source stays readable, delimiters restored.
        let fallback = try await renderer.webView.evaluateJavaScript("""
            (() => {
                const real = window.katex.render;
                window.katex.render = () => { throw new Error('boom'); };
                try {
                    window.markee.render({source: 'a $x^2$ b $$y$$ c \\\\\\\\(p\\\\\\\\) d \\\\\\\\[q\\\\\\\\]', fileName: 'm.md', readOnly: true});
                    return document.getElementById('content').textContent.trim();
                } finally { window.katex.render = real; }
            })()
            """) as? String
        XCTAssertEqual(fallback, #"a $x^2$ b $$y$$ c \(p\) d \[q\]"#)
    }

    /// Mermaid is lazy-loaded and injects inline styles: it must survive the CSP.
    func test_mermaidRendersUnderCSP() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/mermaid/mermaid.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        try await renderer.render(source: "```mermaid\ngraph TD; A-->B\n```\n", fileName: "m.md", readOnly: true)
        var hasSVG = false
        for _ in 0..<200 where !hasSVG {
            try await Task.sleep(for: .milliseconds(100))
            hasSVG = (try await renderer.webView.evaluateJavaScript(
                "!!document.querySelector('#content pre.mermaid svg')") as? Bool) ?? false
        }
        XCTAssertTrue(hasSVG)

        // A theme change redraws the diagram from its kept source.
        _ = try await renderer.webView.evaluateJavaScript(
            "document.querySelector('#content pre.mermaid svg').setAttribute('data-stale', '1');" +
            // Flip to whichever theme the OS isn't in, so it's a real change.
            "window.markee.applySettings({theme: matchMedia('(prefers-color-scheme: dark)').matches ? 'light' : 'dark'}); true")
        var redrawn = false
        for _ in 0..<200 where !redrawn {
            try await Task.sleep(for: .milliseconds(100))
            redrawn = (try await renderer.webView.evaluateJavaScript(
                "!!document.querySelector('#content pre.mermaid svg:not([data-stale])')") as? Bool) ?? false
        }
        XCTAssertTrue(redrawn, "diagram not redrawn after theme change")
    }

    /// A renderer in an offscreen window (so it lays out, scrolls and runs
    /// ResizeObserver), light theme, with Mermaid's `run` wrapped from the
    /// moment it loads (see `instrumentMermaid`).
    private func mermaidWindowRenderer(docRoot: URL = URL(fileURLWithPath: NSTemporaryDirectory()))
        async throws -> (WebRenderer, NSWindow) {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/mermaid/mermaid.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: docRoot, webRoot: webRoot)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 800, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = renderer.webView
        window.orderFrontRegardless()
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        _ = try await renderer.webView.evaluateJavaScript(Self.instrumentMermaid)
        _ = try await renderer.webView.evaluateJavaScript("window.markee.applySettings({theme: 'light'}); true")
        return (renderer, window)
    }

    /// Wraps `mermaid.run` as soon as the bundle loads (app.js's own
    /// `markee:mermaid-ready` listener runs first, the queued runs after):
    /// `nodes` counts diagrams handed to it unprocessed, `pending` counts runs
    /// not yet finished, `hold` (see `holdMermaid`) keeps runs from starting,
    /// and `pinNow` freezes `Date.now` for a run, as when two diagrams are
    /// drawn in the same millisecond.
    private static let instrumentMermaid = """
        window.__mmd = {nodes: 0, pending: 0, hold: null, pinNow: false};
        window.addEventListener('markee:mermaid-ready', () => {
            const m = window.mermaid, orig = m.run.bind(m), mmd = window.__mmd;
            m.run = (o) => {
                const els = o && o.nodes ? Array.from(o.nodes) : Array.from(document.querySelectorAll(o.querySelector));
                mmd.nodes += els.filter((e) => !e.hasAttribute('data-processed')).length;
                mmd.pending++;
                const go = () => {
                    const now = Date.now, pin = mmd.pinNow;
                    if (pin) Date.now = () => 1700000000000;
                    return Promise.resolve().then(() => orig(o)).finally(() => { if (pin) Date.now = now; });
                };
                return (mmd.hold ? mmd.hold.promise : Promise.resolve()).then(go)
                    .finally(() => { mmd.pending--; });
            };
        });
        true
        """

    private static let holdMermaid = """
        (() => { let release; const promise = new Promise((r) => { release = r; });
                 window.__mmd.hold = {promise, release}; return true; })()
        """
    private static let releaseMermaid = "window.__mmd.hold.release(); window.__mmd.hold = null; true"

    /// Waits until Mermaid has loaded, no run is in flight and every diagram
    /// is processed, then lets layout (and any re-anchoring) settle. Fails the
    /// test when that never happens.
    private func waitForMermaid(_ renderer: WebRenderer) async throws {
        for _ in 0..<200 {
            let done = try await renderer.webView.evaluateJavaScript("""
                typeof window.mermaid === 'object' && typeof window.mermaid.run === 'function' &&
                !!window.__mmd && window.__mmd.pending === 0 &&
                Array.from(document.querySelectorAll('#content pre.mermaid')).every((p) => p.hasAttribute('data-processed'))
                """) as? Bool ?? false
            if done {
                try await Task.sleep(for: .milliseconds(600))
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NSError(domain: "WebRendererTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Mermaid did not settle"])
    }

    private func renderNow(_ renderer: WebRenderer, _ source: String, probe: String = "null") async throws -> Any? {
        try await renderer.webView.callAsyncJavaScript("""
            window.markee.render({source: src, fileName: 'm.md', docBase: 'markee-doc://doc/', readOnly: false});
            return \(probe);
            """, arguments: ["src": source], contentWorld: .page)
    }

    /// Swift sends the wiki index only when it changed since the page last
    /// received one: an omitted field keeps the page's index, an empty one
    /// replaces it, and a read-only render never uses the cached index.
    func test_omittedWikiIndexKeepsThePagesIndex() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }

        func link(_ extra: [String: Any]) async throws -> String? {
            var payload: [String: Any] = ["source": "[[Note]]", "fileName": "a.md",
                                          "docBase": "markee-doc://doc/", "readOnly": false]
            payload.merge(extra) { _, new in new }
            return try await renderer.webView.callAsyncJavaScript("""
                window.markee.render(payload);
                const a = document.querySelector('#content a.markee-wikilink');
                return a ? a.getAttribute('href') : null;
                """, arguments: ["payload": payload], contentWorld: .page) as? String
        }
        let url = "markee-doc://doc/Note.md"
        let index = ["note": url]

        let first = try await link(["wikiIndex": index])
        let omitted = try await link([:])
        let readOnly = try await link(["readOnly": true])
        let afterReadOnly = try await link([:])
        let emptied = try await link(["wikiIndex": [String: String]()])
        let afterEmpty = try await link([:])
        XCTAssertEqual(first, url)
        XCTAssertEqual(omitted, url, "omitted: the page keeps its index")
        XCTAssertNil(readOnly, "read-only never uses the cached index")
        XCTAssertEqual(afterReadOnly, url, "a read-only render leaves the cache alone")
        XCTAssertNil(emptied, "an empty index replaces it")
        XCTAssertNil(afterEmpty)
    }

    private func jsDouble(_ renderer: WebRenderer, _ script: String) async throws -> Double {
        try await renderer.webView.evaluateJavaScript(script) as? Double ?? .nan
    }

    private static let filler = (1...30).map { "Filler paragraph \($0) with enough words to wrap a little in the window." }
        .joined(separator: "\n\n")
    private static let target = "Array.from(document.querySelectorAll('#content p')).find((p) => p.textContent.includes('TARGET'))"
    /// Puts TARGET across the viewport top, `y` px above it, so it is the anchor.
    private static func targetAcrossTop(_ y: Int) -> String {
        "(() => { const t = \(target); window.scrollTo(0, window.scrollY + t.getBoundingClientRect().top + \(y)); return window.scrollY; })()"
    }
    private static let targetTo100 = """
        (() => { const t = \(target); window.scrollTo(0, window.scrollY + t.getBoundingClientRect().top - 100);
                 return t.getBoundingClientRect().top; })()
        """

    /// A re-render keeps the paragraph being read where it was, even with a
    /// line added above a diagram, and an unchanged diagram comes from the
    /// cache, in place before the scroll is restored.
    func test_rerenderKeepsReaderAnchoredAndReusesUnchangedDiagrams() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        let doc = "# Title\n\n```mermaid\ngraph TD; A-->B; B-->C; C-->D; D-->E\n```\n\n" +
            Self.filler + "\n\nTARGET paragraph.\n\n" + Self.filler + "\n"
        _ = try await renderNow(renderer, doc)
        try await waitForMermaid(renderer)
        _ = try await renderer.webView.evaluateJavaScript("window.__mmd.nodes = 0; true")
        let before = try await jsDouble(renderer, Self.targetTo100)
        XCTAssertEqual(before, 100, accuracy: 1)

        let now = try await renderNow(renderer, "Intro line added above.\n\n" + doc,
                                      probe: "document.querySelectorAll('#content pre.mermaid svg').length") as? Int
        XCTAssertEqual(now, 1, "unchanged diagram not swapped in from the cache during render()")
        try await waitForMermaid(renderer)
        let after = try await renderer.webView.evaluateJavaScript(
            "JSON.stringify({top: \(Self.target).getBoundingClientRect().top, nodes: window.__mmd.nodes})") as? String ?? "{}"
        let obj = try JSONSerialization.jsonObject(with: Data(after.utf8)) as? [String: Double] ?? [:]
        XCTAssertEqual(obj["top"] ?? -1, 100, accuracy: 2, "reader not kept on the paragraph: \(after)")
        XCTAssertEqual(obj["nodes"], 0, "unchanged diagram laid out again: \(after)")
    }

    /// Same at a zoomed size: getBoundingClientRect and scrollY must agree on
    /// units under `html { zoom }`, or the reader drifts by a fraction of
    /// what was inserted above.
    func test_rerenderKeepsReaderAnchoredWhenZoomed() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        _ = try await renderer.webView.evaluateJavaScript("window.markee.setZoom(1.5); true")
        let doc = "# Title\n\n```mermaid\ngraph TD; A-->B; B-->C; C-->D; D-->E\n```\n\n" +
            Self.filler + "\n\nTARGET paragraph.\n\n" + Self.filler + "\n"
        _ = try await renderNow(renderer, doc)
        try await waitForMermaid(renderer)
        let before = try await jsDouble(renderer, Self.targetTo100)
        XCTAssertEqual(before, 100, accuracy: 1)
        let added = (1...6).map { "Inserted line \($0) above everything." }.joined(separator: "\n\n")
        _ = try await renderNow(renderer, added + "\n\n" + doc)
        try await waitForMermaid(renderer)
        let top = try await jsDouble(renderer, "\(Self.target).getBoundingClientRect().top")
        XCTAssertEqual(top, 100, accuracy: 2, "reader not kept on the paragraph at zoom 1.5")
    }

    private static let svgIdProbe = """
        (() => {
            const svgs = Array.from(document.querySelectorAll('#content pre.mermaid svg'));
            const ids = Array.from(document.querySelectorAll('#content [id]'), (e) => e.id);
            let refs = 0, badRefs = 0, badStyles = 0;
            for (const s of svgs) {
                for (const e of s.querySelectorAll('[marker-end], [marker-start]')) {
                    for (const a of ['marker-end', 'marker-start']) {
                        const m = /url\\(#([^)]+)\\)/.exec(e.getAttribute(a) || '');
                        if (!m) continue;
                        refs++;
                        const t = document.getElementById(m[1]);
                        if (!t || !s.contains(t)) badRefs++;
                    }
                }
                const st = s.querySelector('style');
                if (!st || !st.textContent.includes('#' + s.id + ' ') || st.textContent.includes('#mermaid-') && !s.id.startsWith('mermaid-')) badStyles++;
            }
            return JSON.stringify({svgs: svgs.length, roots: new Set(svgs.map((s) => s.id)).size,
                                   dupIds: ids.length - new Set(ids).size,
                                   refs, badRefs, badStyles, nodes: window.__mmd.nodes});
        })()
        """

    private func svgIds(_ renderer: WebRenderer) async throws -> (String, [String: Int]) {
        let probe = try await renderer.webView.evaluateJavaScript(Self.svgIdProbe) as? String ?? "{}"
        return (probe, try JSONSerialization.jsonObject(with: Data(probe.utf8)) as? [String: Int] ?? [:])
    }

    /// Identical diagrams, and cached ones next to fresh ones, never share
    /// ids: Mermaid's markers and scoped <style> address everything by id.
    func test_cachedDiagramIdsStayUniqueAndResolve() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        let same = "```mermaid\ngraph TD; A-->B\n```\n\n"
        let doc = "# D\n\n" + same + same + "```mermaid\ngraph LR; X-->Y; Y-->Z\n```\n"
        _ = try await renderNow(renderer, doc)
        try await waitForMermaid(renderer)
        _ = try await renderer.webView.evaluateJavaScript("window.__mmd.nodes = 0; true")
        // Two cached copies, the third diagram changed (fresh), one added.
        _ = try await renderNow(renderer, doc.replacingOccurrences(of: "Y-->Z", with: "Y-->W") + "\n" + same)
        try await waitForMermaid(renderer)
        let (probe, obj) = try await svgIds(renderer)
        XCTAssertEqual(obj["svgs"], 4, probe)
        XCTAssertEqual(obj["roots"], 4, probe)
        XCTAssertEqual(obj["dupIds"], 0, probe)
        XCTAssertGreaterThanOrEqual(obj["refs"] ?? 0, 4, probe)
        XCTAssertEqual(obj["badRefs"], 0, probe)
        XCTAssertEqual(obj["badStyles"], 0, probe)
        XCTAssertEqual(obj["nodes"], 1, "only the changed diagram should be laid out: \(probe)")
    }

    /// Two diagrams drawn fresh in the same millisecond: with Mermaid's
    /// default `mermaid-<Date.now()>` ids the second is drawn into the first
    /// one's <svg>, leaving its own empty.
    func test_freshDiagramsDrawnInTheSameMillisecondGetDistinctIds() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        _ = try await renderer.webView.evaluateJavaScript("window.__mmd.pinNow = true; true")
        let same = "```mermaid\ngraph TD; A-->B\n```\n\n"
        _ = try await renderNow(renderer, "# D\n\n" + same + same)
        try await waitForMermaid(renderer)
        let (probe, obj) = try await svgIds(renderer)
        XCTAssertEqual(obj["nodes"], 2, probe)
        XCTAssertEqual(obj["svgs"], 2, probe)
        XCTAssertEqual(obj["roots"], 2, probe)
        XCTAssertEqual(obj["dupIds"], 0, probe)
        XCTAssertGreaterThanOrEqual(obj["refs"] ?? 0, 2, probe)
        XCTAssertEqual(obj["badRefs"], 0, probe)
        XCTAssertEqual(obj["badStyles"], 0, probe)
    }

    /// Mermaid removes, and draws into, whatever element already carries the
    /// id it picks for a diagram: a document's own ids must never be one.
    func test_documentIdsNeverCollideWithMermaidIds() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        let doc = "## Mermaid 0\n\n<div id=\"dmermaid-0\">raw</div>\n\n## Mermaid 1\n\n" +
            "```mermaid\ngraph TD; A-->B\n```\n\n```mermaid\ngraph TD; C-->D\n```\n"
        _ = try await renderNow(renderer, doc)
        try await waitForMermaid(renderer)
        let probe = try await renderer.webView.evaluateJavaScript("""
            JSON.stringify({headings: document.querySelectorAll('#content h2').length,
                            raw: !!document.querySelector('#content [id="dmermaid-0"]'),
                            drawn: Array.from(document.querySelectorAll('#content pre.mermaid'),
                                              (p) => !!p.querySelector(':scope > svg g *')),
                            stray: document.querySelectorAll('#content h2 svg, #content div:not(.markee-html-block) svg').length})
            """) as? String ?? ""
        XCTAssertEqual(probe, #"{"headings":2,"raw":true,"drawn":[true,true],"stray":0}"#)
    }

    /// A theme or zoom change redraws diagrams that came from the cache; a
    /// diagram that failed is never cached; export still carries cached
    /// diagrams.
    func test_cachedDiagramsRedrawOnThemeChangeAndErrorsAreNotCached() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        let doc = "# D\n\n```mermaid\ngraph TD; A-->B\n```\n\n```mermaid\ngraph TD; A--\n```\n"
        _ = try await renderNow(renderer, doc)
        try await waitForMermaid(renderer)
        _ = try await renderer.webView.evaluateJavaScript("window.__mmd.nodes = 0; true")
        for round in 1...2 {
            _ = try await renderNow(renderer, doc + "\nround \(round)\n")
            try await waitForMermaid(renderer)
            let nodes = try await renderer.webView.evaluateJavaScript("window.__mmd.nodes") as? Int
            XCTAssertEqual(nodes, round, "the broken diagram must go through mermaid.run every time")
        }
        _ = try await renderer.webView.evaluateJavaScript("window.__mmd.nodes = 0; window.markee.setZoom(1.25); true")
        _ = try await renderNow(renderer, doc + "\nzoomed\n")
        try await waitForMermaid(renderer)
        let zoomed = try await renderer.webView.evaluateJavaScript("window.markee.setZoom(1); window.__mmd.nodes") as? Int
        XCTAssertEqual(zoomed, 2, "a zoom change must lay cached diagrams out again")

        let html = try await renderer.webView.callAsyncJavaScript(
            "return await window.markee.exportStandalone();", contentWorld: .page) as? String ?? ""
        let body = html.components(separatedBy: "<body>").last ?? ""
        XCTAssertTrue(body.contains("aria-roledescription=\"flowchart-v2\""), "cached diagram missing from export")
        XCTAssertFalse(body.contains("data-mermaid-source"))

        _ = try await renderer.webView.evaluateJavaScript("""
            document.querySelector('#content pre.mermaid svg').setAttribute('data-stale', '1');
            window.markee.applySettings({theme: 'dark'}); true
            """)
        try await waitForMermaid(renderer)
        let redrawn = try await renderer.webView.evaluateJavaScript("""
            (() => { const s = document.querySelector('#content pre.mermaid svg');
                     return !!s && !s.hasAttribute('data-stale') && !s.querySelector('style').textContent.toLowerCase().includes('#ececff'); })()
            """) as? Bool
        XCTAssertEqual(redrawn, true, "cached diagram not redrawn after theme change")
    }

    /// A changed diagram above the reader is drawn after the scroll restore;
    /// the view follows it so the paragraph being read stays put.
    func test_rerenderReanchorsAfterAChangedDiagramIsDrawn() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        let doc = "# Title\n\n```mermaid\ngraph TD; A-->B\n```\n\n" +
            Self.filler + "\n\nTARGET paragraph.\n\n" + Self.filler + "\n"
        _ = try await renderNow(renderer, doc)
        try await waitForMermaid(renderer)
        _ = try await jsDouble(renderer, Self.targetTo100)
        _ = try await renderer.webView.evaluateJavaScript(Self.holdMermaid)
        let taller = doc.replacingOccurrences(of: "A-->B", with: "A-->B; B-->C; C-->D; D-->E; E-->F")
        _ = try await renderNow(renderer, taller)
        _ = try await renderer.webView.evaluateJavaScript(Self.releaseMermaid)
        try await waitForMermaid(renderer)
        let top = try await jsDouble(renderer, "\(Self.target).getBoundingClientRect().top")
        XCTAssertEqual(top, 100, accuracy: 2, "view not re-anchored once the changed diagram was drawn")
    }

    /// The reader's own scrolling ends the settling window at once: a late
    /// diagram must not pull the view back to the old anchor.
    func test_userScrollCancelsReanchoring() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        let filler = (1...40).map { "Filler paragraph \($0) with enough words to wrap a little in the window." }
        let doc = "# T\n\n```mermaid\ngraph TD; A-->B; B-->C; C-->D; D-->E; E-->F\n```\n\n" +
            filler.joined(separator: "\n\n") + "\n"
        _ = try await renderNow(renderer, doc)
        try await waitForMermaid(renderer)
        let inputs = [
            "new WheelEvent('wheel', {deltaY: 1})",
            "new MouseEvent('mousedown')",
            "new KeyboardEvent('keydown', {key: 'PageDown'})",
            "new Event('touchstart')"
        ]
        for (i, input) in inputs.enumerated() {
            _ = try await renderer.webView.evaluateJavaScript("window.scrollTo(0, 1200); true")
            _ = try await renderer.webView.evaluateJavaScript(Self.holdMermaid)
            // A changed diagram is drawn late; the reader's input comes first.
            let edges = (0...i).map { "F-->G\($0)" }.joined(separator: "; ")
            _ = try await renderNow(renderer, doc.replacingOccurrences(of: "E-->F", with: "E-->F; " + edges),
                                    probe: "(window.dispatchEvent(\(input)), window.scrollTo(0, 50), true)")
            _ = try await renderer.webView.evaluateJavaScript(Self.releaseMermaid)
            try await waitForMermaid(renderer)
            let y = try await jsDouble(renderer, "window.scrollY")
            XCTAssertEqual(y, 50, accuracy: 1, "re-anchored after the reader's \(input)")
        }
    }

    /// At the top of the document there is nothing to anchor: text added
    /// above the title stays in view.
    func test_insertionAtTheTopOfTheDocumentStaysVisible() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        let doc = "# Title\n\n" + Self.filler + "\n"
        _ = try await renderNow(renderer, doc)
        let y = try await renderNow(renderer, "NEW line at the top.\n\n" + doc, probe: "window.scrollY") as? Double
        XCTAssertEqual(y ?? -1, 0, accuracy: 0.5)
    }

    /// With the viewport top in the gap between two blocks, a paragraph
    /// inserted into that gap stays in view: the block ending above holds.
    func test_insertionIntoTheGapAtTheViewportTopStaysVisible() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        let doc = "# Title\n\n" + Self.filler + "\n\nTARGET paragraph.\n\n" + Self.filler + "\n"
        _ = try await renderNow(renderer, doc)
        let gapTop = try await jsDouble(renderer, """
            (() => { const t = \(Self.target); window.scrollTo(0, window.scrollY + t.getBoundingClientRect().top - 4);
                     return t.previousElementSibling.getBoundingClientRect().bottom; })()
            """)
        XCTAssertLessThan(gapTop, 0, "viewport top not in the gap")
        let inserted = try await renderNow(
            renderer, doc.replacingOccurrences(of: "TARGET paragraph.", with: "INSERTED paragraph.\n\nTARGET paragraph."),
            probe: "Array.from(document.querySelectorAll('#content p')).find((p) => p.textContent.includes('INSERTED')).getBoundingClientRect().top"
        ) as? Double ?? -1
        XCTAssertEqual(inserted, 4, accuracy: 1, "inserted paragraph scrolled out of view")
    }

    /// An image above the anchor that loads after the restore is followed.
    func test_rerenderReanchorsAfterALateImageAbove() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 400, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let name = UUID().uuidString + ".png"
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent(name))

        let (renderer, window) = try await mermaidWindowRenderer(docRoot: root)
        defer { window.orderOut(nil) }
        let doc = "# Title\n\n" + Self.filler + "\n\nTARGET paragraph.\n\n" + Self.filler + "\n"
        _ = try await renderNow(renderer, doc)
        _ = try await jsDouble(renderer, Self.targetTo100)
        let pending = try await renderNow(renderer, "![](\(name))\n\n" + doc,
                                          probe: "!document.querySelector('#content img').complete") as? Bool
        XCTAssertEqual(pending, true, "image already loaded during render(): the test proves nothing")
        var loaded = false
        for _ in 0..<100 where !loaded {
            try await Task.sleep(for: .milliseconds(50))
            loaded = try await renderer.webView.evaluateJavaScript(
                "document.querySelector('#content img').naturalHeight > 0") as? Bool ?? false
        }
        XCTAssertTrue(loaded, "image never loaded")
        try await Task.sleep(for: .milliseconds(300))
        let top = try await jsDouble(renderer, "\(Self.target).getBoundingClientRect().top")
        XCTAssertEqual(top, 100, accuracy: 2, "view not re-anchored once the image loaded")
    }

    /// An edit to the anchored block's own line can't be mapped (another
    /// block now starts on its old line): the pixel restore keeps the view
    /// where it was.
    func test_editingTheAnchoredBlockFallsBackToThePixelRestore() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        let doc = "# Title\n\n" + Self.filler + "\n\nTARGET paragraph.\n\n" + Self.filler + "\n"
        _ = try await renderNow(renderer, doc)
        let before = try await jsDouble(renderer, Self.targetAcrossTop(5))
        let after = try await renderNow(
            renderer, "Intro " + (1...60).map { "word\($0)" }.joined(separator: " ") + "\n\n" +
                doc.replacingOccurrences(of: "TARGET paragraph.", with: "TARGET paragraph, edited."),
            probe: "window.scrollY") as? Double ?? -1
        XCTAssertEqual(after, before, accuracy: 0.5)
    }

    /// Nested list items starting on the same line are told apart by depth,
    /// so the inner item being read is found again and kept in place.
    func test_rerenderKeepsTheSameLineNestedItemAnchored() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        let long = (1...80).map { "word\($0)" }.joined(separator: " ")
        let doc = "# Title\n\n" + Self.filler + "\n\n- - INNER " + long + "\n\n" + Self.filler + "\n"
        _ = try await renderNow(renderer, doc)
        let inner = "document.querySelector('#content li li')"
        _ = try await jsDouble(renderer, """
            (() => { const i = \(inner); window.scrollTo(0, window.scrollY + i.getBoundingClientRect().top + 10); return 0; })()
            """)
        let top = try await renderNow(renderer, "Intro line added above.\n\n" + doc,
                                      probe: "\(inner).getBoundingClientRect().top") as? Double ?? 0
        XCTAssertEqual(top, -10, accuracy: 1, "same-line nested item not found again")
    }

    /// Quick Edit opening takes the scroll over: a late diagram no longer
    /// re-anchors the view.
    func test_quickEditOpeningEndsReanchoring() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        // WebKit 27 anchors scrolling natively (overflow-anchor); this test
        // checks that our re-anchoring stays off, so it turns the native one off.
        let native = try await renderer.webView.evaluateJavaScript(
            "document.documentElement.style.overflowAnchor = 'none'; CSS.supports('overflow-anchor', 'auto')") as? Bool
        print("WebKit native overflow-anchor support: \(String(describing: native))")
        let doc = "# Title\n\n```mermaid\ngraph TD; A-->B\n```\n\n" +
            Self.filler + "\n\nTARGET paragraph.\n\n" + Self.filler + "\n"
        _ = try await renderNow(renderer, doc)
        try await waitForMermaid(renderer)
        _ = try await jsDouble(renderer, Self.targetTo100)
        _ = try await renderer.webView.evaluateJavaScript(Self.holdMermaid)
        let taller = doc.replacingOccurrences(of: "A-->B", with: "A-->B; B-->C; C-->D; D-->E; E-->F")
        let before = try await renderNow(renderer, taller,
                                         probe: "(window.markee.setEditStandIn(document.createElement('div')), window.scrollY)")
            as? Double ?? -1
        _ = try await renderer.webView.evaluateJavaScript(Self.releaseMermaid)
        try await waitForMermaid(renderer)
        let after = try await jsDouble(renderer, "window.markee.setEditStandIn(null), window.scrollY")
        XCTAssertEqual(after, before, accuracy: 1, "re-anchored after Quick Edit opened")
    }

    /// A block that loses its box during the settling window (Quick Edit
    /// hides it) never makes the view jump by the stale offset.
    func test_boxlessAnchorIsNotReapplied() async throws {
        let (renderer, window) = try await mermaidWindowRenderer()
        defer { window.orderOut(nil) }
        // WebKit 27 anchors scrolling natively (overflow-anchor); this test
        // checks that our re-anchoring stays off, so it turns the native one off.
        let native = try await renderer.webView.evaluateJavaScript(
            "document.documentElement.style.overflowAnchor = 'none'; CSS.supports('overflow-anchor', 'auto')") as? Bool
        print("WebKit native overflow-anchor support: \(String(describing: native))")
        let doc = "# Title\n\n```mermaid\ngraph TD; A-->B\n```\n\n" +
            Self.filler + "\n\nTARGET " + (1...80).map { "word\($0)" }.joined(separator: " ") + "\n\n" +
            Self.filler + "\n"
        _ = try await renderNow(renderer, doc)
        try await waitForMermaid(renderer)
        _ = try await jsDouble(renderer, Self.targetAcrossTop(40))
        _ = try await renderer.webView.evaluateJavaScript(Self.holdMermaid)
        let taller = doc.replacingOccurrences(of: "A-->B", with: "A-->B; B-->C; C-->D; D-->E; E-->F")
        let before = try await renderNow(renderer, taller, probe: """
            (\(Self.target).classList.add('markee-quickedit-source'),
             document.getElementById('content').append(document.createElement('div')), window.scrollY)
            """) as? Double ?? -1
        try await Task.sleep(for: .milliseconds(200))
        _ = try await renderer.webView.evaluateJavaScript(Self.releaseMermaid)
        try await waitForMermaid(renderer)
        let after = try await jsDouble(renderer, "window.scrollY")
        XCTAssertEqual(after, before, accuracy: 1, "scrolled by the hidden anchor's stale offset")
    }

    /// Export ships the canonical light look and self-contained math fonts.
    func test_exportStandaloneIsLightAndInlinesKaTeXFonts() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/katex/katex.min.css").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        try await renderer.render(source: "# T\n\n$x^2$\n\n```swift\nlet a = 1\n```\n",
                              fileName: "e.md", readOnly: false)
        let html = try await renderer.webView.callAsyncJavaScript(
            "return await window.markee.exportStandalone();", contentWorld: .page) as? String ?? ""
        XCTAssertFalse(html.contains("#0d1117"), "github-dark leaked into the export")
        XCTAssertTrue(html.contains("url(data:font/woff2"), "KaTeX fonts not inlined")
        XCTAssertFalse(html.contains("url(fonts/KaTeX_Main-Regular.woff2)"))
        XCTAssertFalse(html.contains("data-line="))
        XCTAssertFalse(html.contains("data-line-end="))
        // Forced light, or a dark-mode reader gets theme.css's OS-dark block.
        XCTAssertTrue(html.contains("<html lang=\"en\" data-theme=\"light\">"))
        XCTAssertTrue(html.contains("<title>e.md</title>"))
    }

    /// The Quick Edit wrapper around a raw-HTML block is screen-only plumbing.
    func test_exportUnwrapsHtmlBlocks() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        try await renderer.render(source: "<div class=\"box\">\n<b>x</b>\n</div>\n\npara\n",
                                  fileName: "h.md", readOnly: false)
        let wrapped = try await renderer.webView.evaluateJavaScript(
            "!!document.querySelector('#content .markee-html-block')") as? Bool
        XCTAssertEqual(wrapped, true)
        let html = try await renderer.webView.callAsyncJavaScript(
            "return await window.markee.exportStandalone();", contentWorld: .page) as? String ?? ""
        let body = html.components(separatedBy: "<body>").last ?? ""
        XCTAssertFalse(body.contains("markee-html-block"))
        XCTAssertTrue(body.contains("<div class=\"box\">"))
        XCTAssertTrue(body.contains("<b>x</b>"))
    }

    /// The exported file has no template CSP around it, so it carries its own:
    /// the document's raw script stays dead, while math fonts, highlighting,
    /// diagrams and inlined images still display offline.
    func test_exportCarriesScriptBlockingCSP() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/mermaid/mermaid.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        let pixel = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        let source = """
            # T

            $x^2$

            ```swift
            let a = 1
            ```

            ```mermaid
            graph TD; A-->B
            ```

            ![p](\(pixel))

            <img src="nope.png" onerror="window.pwned='onerror'">
            <script>window.pwned='script'</script>
            <META HTTP-EQUIV="Refresh" content="30">
            """
        try await renderer.render(source: source, fileName: "x.md", readOnly: false)
        var hasSVG = false
        for _ in 0..<200 where !hasSVG {
            try await Task.sleep(for: .milliseconds(100))
            hasSVG = (try await renderer.webView.evaluateJavaScript(
                "!!document.querySelector('#content pre.mermaid svg')") as? Bool) ?? false
        }
        XCTAssertTrue(hasSVG)
        let html = try await renderer.webView.callAsyncJavaScript(
            "return await window.markee.exportStandalone();", contentWorld: .page) as? String ?? ""

        // CSP doesn't govern navigation: a document's meta refresh would
        // still redirect the exported file.
        XCTAssertNil(html.range(of: "http-equiv=\"refresh\"", options: .caseInsensitive),
                     "meta refresh survived into the export")
        let afterHead = html.components(separatedBy: "<head>\n").dropFirst().first ?? ""
        let csp = "<meta http-equiv=\"Content-Security-Policy\" content=\""
        XCTAssertTrue(afterHead.hasPrefix(csp), "CSP meta must be the first thing in <head>")
        let policy = afterHead.dropFirst(csp.count).prefix { $0 != "\"" }
        XCTAssertTrue(policy.contains("default-src 'none'"))
        XCTAssertFalse(policy.contains("script-src"))
        XCTAssertTrue(policy.contains("form-action 'none'"))
        XCTAssertTrue(policy.contains("base-uri 'none'"))

        // Open the export as a browser would and record every CSP violation.
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(WKUserScript(source: """
            window.__violations = [];
            document.addEventListener('securitypolicyviolation', (e) => {
                window.__violations.push(e.effectiveDirective + ' ' + e.blockedURI);
            });
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        let viewer = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        viewer.loadHTMLString(html, baseURL: nil)
        var probe: [String: Any] = [:]
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(100))
            let json = try? await viewer.callAsyncJavaScript("""
                if (document.readyState !== 'complete') return null;
                await document.fonts.ready;
                const img = document.querySelector('img[alt="p"]');
                return JSON.stringify({
                    pwned: window.pwned || null,
                    violations: window.__violations,
                    katexFont: Array.from(document.fonts).some((f) => /KaTeX/.test(f.family) && f.status === 'loaded'),
                    hljs: !!document.querySelector('.hljs-keyword') &&
                        getComputedStyle(document.querySelector('.hljs-keyword')).color !== getComputedStyle(document.body).color,
                    svg: !!document.querySelector('pre.mermaid svg'),
                    img: !!img && img.complete && img.naturalWidth === 1
                });
                """, contentWorld: .page) as? String
            if let json, let obj = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] {
                probe = obj
                break
            }
        }
        XCTAssertTrue(probe["pwned"] is NSNull, "document script ran in the export: \(probe)")
        let violations = (probe["violations"] as? [String]) ?? []
        XCTAssertTrue(violations.allSatisfy { $0.hasPrefix("script-src") || $0.hasPrefix("img-src") },
                      "export rendering blocked by its own CSP: \(violations)")
        XCTAssertEqual(probe["katexFont"] as? Bool, true, "\(probe)")
        XCTAssertEqual(probe["hljs"] as? Bool, true, "\(probe)")
        XCTAssertEqual(probe["svg"] as? Bool, true, "\(probe)")
        XCTAssertEqual(probe["img"] as? Bool, true, "\(probe)")
    }

    /// Local images are inlined as data: URLs. One the export can't inline
    /// (not served as an image, so no CORS) stays relative and must still show
    /// beside the exported file: the export's CSP must allow `file:`.
    func test_exportedLocalImageStillLoadsBesideTheFile() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("export-img-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEklEQVR42mP8z8DwnwEJMCIAAD8gBP1g0Q8VAAAAAElFTkSuQmCC")!
        try png.write(to: dir.appendingPathComponent("pic.png"))
        try png.write(to: dir.appendingPathComponent("raw.bin"))
        let renderer = WebRenderer(docRoot: dir, webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        try await renderer.render(source: "# I\n\n![p](pic.png) ![q](raw.bin)\n", fileName: "i.md", readOnly: true)
        let html = try await renderer.webView.callAsyncJavaScript(
            "return await window.markee.exportStandalone();", contentWorld: .page) as? String ?? ""
        let out = dir.appendingPathComponent("i.html")
        try html.write(to: out, atomically: true, encoding: .utf8)
        let viewer = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        viewer.loadFileURL(out, allowingReadAccessTo: dir)
        var images: [String: [String: Any]] = [:]
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(100))
            let json = try? await viewer.callAsyncJavaScript("""
                const imgs = Array.from(document.querySelectorAll('img[alt]'));
                if (document.readyState !== 'complete' || imgs.length < 2 || imgs.some((i) => !i.complete)) return null;
                return JSON.stringify(Object.fromEntries(imgs.map((i) =>
                    [i.alt, {w: i.naturalWidth, src: i.getAttribute('src').slice(0, 30)}])));
                """, contentWorld: .page) as? String
            if let json, let o = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [String: Any]] {
                images = o
                break
            }
        }
        let p = images["p"] ?? [:], q = images["q"] ?? [:]
        XCTAssertEqual(p["w"] as? Int, 2, "local image blocked or missing in export: \(images)")
        XCTAssertTrue((p["src"] as? String ?? "").hasPrefix("data:image/"), "local image not inlined in export: \(images)")
        XCTAssertEqual(q["src"] as? String, "raw.bin", "non-image response inlined: \(images)")
        XCTAssertEqual(q["w"] as? Int, 2, "relative image blocked in export: \(images)")
    }

    /// Inlining is capped per image and in total (in document order); an
    /// image past either cap stays relative, which the export CSP allows.
    func test_exportInliningIsCappedPerImageAndInTotal() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("export-cap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEklEQVR42mP8z8DwnwEJMCIAAD8gBP1g0Q8VAAAAAElFTkSuQmCC")!
        try png.write(to: dir.appendingPathComponent("a.png"))
        try png.write(to: dir.appendingPathComponent("b.png"))
        try (png + Data(count: 2000)).write(to: dir.appendingPathComponent("big.png"))
        let renderer = WebRenderer(docRoot: dir, webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        try await renderer.render(source: "# I\n\n![a](a.png) ![big](big.png) ![b](b.png)\n",
                                  fileName: "i.md", readOnly: true)
        func srcs(_ limits: String) async throws -> [String: String] {
            let json = try await renderer.webView.callAsyncJavaScript("""
                const html = await window.markee.exportStandalone(\(limits));
                const doc = new DOMParser().parseFromString(html, 'text/html');
                return JSON.stringify(Object.fromEntries(Array.from(doc.querySelectorAll('img[alt]'),
                    (i) => [i.alt, i.getAttribute('src').slice(0, 11)])));
                """, contentWorld: .page) as? String ?? "{}"
            return try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String] ?? [:]
        }
        let all = try await srcs("")
        XCTAssertEqual(all, ["a": "data:image/", "b": "data:image/", "big": "data:image/"])
        let totalCapped = try await srcs("{image: \(png.count + 1000), total: \(png.count + 10)}")
        XCTAssertEqual(totalCapped, ["a": "data:image/", "b": "b.png", "big": "big.png"])
        // Only the per-image cap can refuse big.png here.
        let imageCapped = try await srcs("{image: \(png.count + 1000), total: \(10 * png.count + 10000)}")
        XCTAssertEqual(imageCapped, ["a": "data:image/", "b": "data:image/", "big": "big.png"])
        // A skipped image spends none of the budget: b.png after it still fits.
        let skipFree = try await srcs("{image: \(png.count + 1000), total: \(2 * png.count + 10)}")
        XCTAssertEqual(skipFree, ["a": "data:image/", "b": "data:image/", "big": "big.png"])
    }

    /// A theme change while no diagram is on screen must still reach the next
    /// diagram drawn.
    func test_mermaidPicksUpThemeChangedWhileNoDiagramShown() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/mermaid/mermaid.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        let diagram = "```mermaid\ngraph TD; A-->B\n```\n"
        let svgStyle = "(document.querySelector('#content pre.mermaid svg style') || {}).textContent || ''"
        func waitForSVG() async throws -> String {
            for _ in 0..<200 {
                let css = try await renderer.webView.evaluateJavaScript(svgStyle) as? String ?? ""
                if !css.isEmpty { return css }
                try await Task.sleep(for: .milliseconds(100))
            }
            return ""
        }

        _ = try await renderer.webView.evaluateJavaScript("window.markee.applySettings({theme: 'light'}); true")
        try await renderer.render(source: diagram, fileName: "m.md", readOnly: true)
        let light = try await waitForSVG()
        XCTAssertTrue(light.lowercased().contains("#ececff"), "expected Mermaid's default (light) palette")

        try await renderer.render(source: "# No diagram\n", fileName: "n.md", readOnly: true)
        _ = try await renderer.webView.evaluateJavaScript("window.markee.applySettings({theme: 'dark'}); true")
        try await renderer.render(source: diagram, fileName: "m.md", readOnly: true)
        let dark = try await waitForSVG()
        XCTAssertFalse(dark.isEmpty)
        XCTAssertFalse(dark.lowercased().contains("#ececff"), "diagram drawn with the stale light theme")
    }

    /// The page's own ids (#toast, #content) are never handed to document
    /// headings or explicit {#id}s.
    func test_headingsNeverTakeThePagesOwnIds() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        try await renderer.render(source: "## Toast\n\n## Content\n\npara {#toast}\n",
                                  fileName: "t.md", readOnly: false)
        let probe = try await renderer.webView.evaluateJavaScript("""
            JSON.stringify({toasts: document.querySelectorAll('[id="toast"]').length,
                            contents: document.querySelectorAll('[id="content"]').length,
                            toastTag: document.getElementById('toast').tagName,
                            ids: Array.from(document.querySelectorAll('#content h2')).map(h => h.id)})
            """) as? String
        let result = try JSONSerialization.jsonObject(with: Data((probe ?? "{}").utf8)) as? [String: Any]
        XCTAssertEqual(result?["toasts"] as? Int, 1)
        XCTAssertEqual(result?["contents"] as? Int, 1)
        XCTAssertEqual(result?["toastTag"] as? String, "DIV")
        let ids = result?["ids"] as? [String] ?? []
        XCTAssertEqual(ids.count, 2)
        XCTAssertFalse(ids.contains("toast") || ids.contains("content") || ids.contains(""), "\(ids)")
    }

    /// Form controls shadow their form's own members by name, so the strip
    /// passes must not call methods through a document element.
    func test_formControlsCannotShieldClobberingOrForgedStamps() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        let poison = """
            <form name="x"><input name="hasAttribute"><input name="getAttribute"><input name="removeAttribute"></form>
            <form data-line="0" data-line-end="9"><input name="attributes"><input name="getAttributeNames"></form>
            <img name="getElementById" alt="a">

            text
            """
        try await renderer.render(source: poison, fileName: "f.md", readOnly: false)
        try await renderer.render(source: poison + "\n\nagain\n", fileName: "f.md", readOnly: false)
        let probe = try await renderer.webView.evaluateJavaScript("""
            JSON.stringify({gebi: typeof document.getElementById,
                            forged: Element.prototype.querySelectorAll.call(document.documentElement,
                                '#content form[data-line], #content form[data-line-end]').length,
                            again: Element.prototype.querySelector.call(document.documentElement, '#content').textContent.includes('again')})
            """) as? String ?? ""
        XCTAssertTrue(probe.contains("\"gebi\":\"function\""), probe)
        XCTAssertTrue(probe.contains("\"forged\":0"), probe)
        XCTAssertTrue(probe.contains("\"again\":true"), probe)
    }

    /// A raw `<form>`'s controls shadow its members (`<input name="remove">`
    /// makes `form.remove` the input), so nothing that can reach a document
    /// element may call or read through it: render, outline, export, plain
    /// text, find, link/task clicks, the context menu and fragment scrolls.
    func test_formControlsCannotBreakPageFeatures() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        let poison = """
            # Heading

            - [ ] task

            <form class="markee-chrome"><input name="remove"></form>
            <form class="markee-html-block"><input name="replaceWith"><input name="childNodes"></form>
            <form data-mermaid-source="x"><input name="removeAttribute"></form>
            <form id="toast"><input name="removeAttribute"></form>
            <form id="dup"><input name="id"></form>
            <form id="frm"><input name="closest"><input name="scrollIntoView"></form>
            <form id="txt"><input name="closest"><input name="matches"><input name="getAttribute"><input name="querySelectorAll">findme</form>
            <p id="pf">lead <form><input name="closest"><input name="tagName"><input name="localName"><input name="parentElement">poisoned <b>phrase</b></form></p>
            <div>alphaword <form>betaword<input name="localName"></form></div>

            <svg id="svgx" width="40" height="20"><a href="other.md"><text id="svgt" x="0" y="15">svgfind</text></a></svg>

            <math id="mathx"><mi>x</mi><mo>=</mo><mn>1</mn></math> and $y^2$ inline math

            ## Dup
            """
        _ = try await renderer.webView.evaluateJavaScript("""
            window.__errors = [];
            window.addEventListener('error', (e) => window.__errors.push(String(e.message)));
            window.__posts = [];
            const h = window.webkit.messageHandlers.markee, orig = h.postMessage.bind(h);
            h.postMessage = (m) => { window.__posts.push(m.kind); return orig(m); };
            true
            """)
        let result = try await renderer.webView.callAsyncJavaScript("""
            const out = {};
            const step = async (name, fn) => {
                try { out[name] = await fn(); } catch (e) { out[name] = 'threw: ' + e; }
            };
            await step('render', () => window.markee.render({source: src, fileName: 'f.md', readOnly: false}));
            await step('math', () => document.querySelectorAll('#content .katex').length === 1 &&
                !window.__posts.includes('error'));
            await step('outline', () => Array.from(document.querySelectorAll('#content h1, #content h2')).map((h) => h.id).join(','));
            await step('export', async () => {
                const body = (await window.markee.exportStandalone()).split('<body>')[1] || '';
                return body.includes('<h1') && !body.includes('markee-chrome') && !body.includes('markee-html-block') &&
                    !body.includes('data-mermaid-source');
            });
            await step('text', () => window.markee.renderedText().includes('task'));
            await step('find', () => { window.markee.find('findme'); return true; });
            await step('findAcross', () => {
                window.__posts.length = 0;
                window.markee.find('poisoned phrase');
                const hl = CSS.highlights.get('markee-find');
                return window.__posts.includes('findResult') && Array.from(hl).map((r) => r.toString()).join('|');
            });
            // The form is a block even with its localName shadowed, so the
            // words on either side of its boundary never join.
            await step('findFormBlock', () => {
                window.__posts.length = 0;
                window.markee.find('alphaword betaword');
                return window.__posts.includes('findResult') && Array.from(CSS.highlights.get('markee-find')).length;
            });
            await step('scroll', () => { window.markee.scrollToHeading('frm'); return true; });
            const txt = document.getElementById('txt');
            await step('click', () => { txt.dispatchEvent(new MouseEvent('click', {bubbles: true, cancelable: true})); return true; });
            await step('context', () => { txt.dispatchEvent(new MouseEvent('contextmenu', {bubbles: true, cancelable: true})); return true; });
            const svgt = document.getElementById('svgt'), mathx = document.getElementById('mathx');
            await step('svgClick', () => { svgt.dispatchEvent(new MouseEvent('click', {bubbles: true, cancelable: true})); return true; });
            await step('svgContext', () => { svgt.dispatchEvent(new MouseEvent('contextmenu', {bubbles: true, cancelable: true})); return true; });
            await step('mathContext', () => { mathx.dispatchEvent(new MouseEvent('contextmenu', {bubbles: true, cancelable: true})); return true; });
            await step('svgFind', () => { window.markee.find('svgfind'); return true; });
            await step('export2', async () => (await window.markee.exportStandalone()).includes('svgfind'));
            await step('text2', () => window.markee.renderedText().includes('inline math'));
            await step('task', () => {
                window.__posts.length = 0;
                document.querySelector('#content li.task-list-item input[type=checkbox]').click();
                return window.__posts.join(',');
            });
            out.errors = window.__errors.join(' | ');
            return JSON.stringify(out);
            """, arguments: ["src": poison], contentWorld: .page) as? String ?? ""
        let obj = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any] ?? [:]
        XCTAssertEqual(obj["render"] as? Bool, true, result)
        XCTAssertEqual(obj["outline"] as? String, "heading,dup-1", result)
        XCTAssertEqual(obj["export"] as? Bool, true, result)
        XCTAssertEqual(obj["text"] as? Bool, true, result)
        XCTAssertEqual(obj["find"] as? Bool, true, result)
        XCTAssertEqual(obj["findAcross"] as? String, "poisoned phrase", result)
        XCTAssertEqual(obj["findFormBlock"] as? Int, 0, result)
        XCTAssertEqual(obj["scroll"] as? Bool, true, result)
        XCTAssertEqual(obj["click"] as? Bool, true, result)
        XCTAssertEqual(obj["context"] as? Bool, true, result)
        XCTAssertEqual(obj["math"] as? Bool, true, result)
        for key in ["svgClick", "svgContext", "mathContext", "svgFind", "export2", "text2"] {
            XCTAssertEqual(obj[key] as? Bool, true, "\(key): \(result)")
        }
        XCTAssertTrue((obj["task"] as? String ?? "").contains("taskToggle"), result)
        XCTAssertEqual(obj["errors"] as? String, "", result)
    }

    /// Find matches a phrase across the text nodes of one block (inline
    /// markup, highlight.js spans, a soft line break), never across block
    /// boundaries, and highlights exactly the matched characters.
    func test_findMatchesAcrossInlineMarkupWithinOneBlock() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        let source = """
            ```js
            function foo() {}
            ```

            Some **bold** text here.

            a phrase across a soft
            line break

            <ul><li>alpha<ul><li>x</li></ul>omega</li></ul>

            <ul><li>gamma <ul><li></li></ul> delta</li></ul>

            pre <style>x</style>post

            end of one

            start of two

            İstanbul foo

            cell one | cell two
            --- | ---
            left | right

            Then $y^2$ math

            hard\\
            break

            <svg width="40" height="20"><text>ab</text><text>cd</text></svg>

            left ![pic](p.png) right of image

            - [ ] task item text
            """
        let result = try await renderer.webView.callAsyncJavaScript("""
            await window.markee.render({source: src, fileName: 'f.md', readOnly: false});
            const posts = [];
            const h = window.webkit.messageHandlers.markee, orig = h.postMessage.bind(h);
            h.postMessage = (m) => { if (m.kind === 'findResult') posts.push(m); return orig(m); };
            const out = {};
            for (const q of ['function foo', 'bold text', 'SOFT LINE', 'alphaomega', 'gamma delta', 'pre post', 'one start',
                             'İstanbul foo', 'foo', 'one cell', 'left right', 'y2', 'then y', 'hard break', 'abcd',
                             'left right of', 'task item', 'nonexistent']) {
                posts.length = 0;
                let err = '';
                try { window.markee.clearFind(); window.markee.find(q); } catch (e) { err = 'threw: ' + e; }
                const hl = CSS.highlights.get('markee-find');
                out[q] = {total: posts.length ? posts[0].total : 'none', err,
                          texts: hl ? Array.from(hl).map((r) => r.toString()) : []};
            }
            return JSON.stringify(out);
            """, arguments: ["src": source], contentWorld: .page) as? String ?? ""
        let obj = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: [String: Any]] ?? [:]
        func total(_ q: String) -> Int? { obj[q]?["total"] as? Int }
        func texts(_ q: String) -> [String] { obj[q]?["texts"] as? [String] ?? [] }
        XCTAssertEqual(total("function foo"), 1, result)
        XCTAssertEqual(texts("function foo"), ["function foo"], result)
        XCTAssertEqual(total("bold text"), 1, result)
        XCTAssertEqual(texts("bold text"), ["bold text"], result)
        XCTAssertEqual(total("SOFT LINE"), 1, result)
        XCTAssertEqual(total("alphaomega"), 0, result)
        // Same block on both sides: only entering the nested list, or the
        // skipped <style>, splits the text.
        XCTAssertEqual(total("gamma delta"), 0, result)
        XCTAssertEqual(total("pre post"), 0, result)
        XCTAssertEqual(total("one start"), 0, result)
        XCTAssertEqual(total("one cell"), 0, result)
        XCTAssertEqual(total("left right"), 0, result)
        XCTAssertEqual(total("İstanbul foo"), 1, result)
        XCTAssertEqual(total("foo"), 2, result)
        XCTAssertEqual(texts("foo"), ["foo", "foo"], result)
        // KaTeX output is one run of text: a match may cross its spans, but
        // not out of the math into the surrounding prose.
        XCTAssertEqual(total("y2"), 1, result)
        XCTAssertEqual(total("then y"), 0, result)
        XCTAssertEqual(total("hard break"), 0, result)
        XCTAssertEqual(total("abcd"), 0, result)
        // An image breaks the run; a task's text is still found past its box.
        XCTAssertEqual(total("left right of"), 0, result)
        XCTAssertEqual(texts("task item"), ["task item"], result)
        XCTAssertEqual(total("nonexistent"), 0, result)
        for (q, v) in obj { XCTAssertEqual(v["err"] as? String, "", "\(q): \(result)") }
    }

    /// `[Top](#top)` must reach a legacy `<a name="top">` anchor when no
    /// element has that id; an id still wins, and other named elements don't.
    func test_fragmentFallsBackToNamedAnchor() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        let source = """
            # T

            <a name="top"></a> <a name='q"x'></a> <a name="both"></a> <span id="both"></span>

            <form name="frm"><input name="scrollIntoView"></form>

            text
            """
        try await renderer.render(source: source, fileName: "n.md", readOnly: false)
        let result = try await renderer.webView.callAsyncJavaScript("""
            const hits = [];
            const orig = Element.prototype.scrollIntoView;
            Element.prototype.scrollIntoView = function () {
                hits.push(this.tagName + ':' + (this.getAttribute('name') || this.id));
            };
            try {
                for (const f of ['top', 'q"x', 'both', 'frm', 'missing']) window.markee.scrollToHeading(f);
            } finally { Element.prototype.scrollIntoView = orig; }
            return hits.join(',');
            """, contentWorld: .page) as? String ?? ""
        XCTAssertEqual(result, "A:top,A:q\"x,SPAN:both", "only <a name> is a fragment target, as in HTML")
    }

    /// Every stamp render-core emits must survive `dropForgedStamps`, or Quick
    /// Edit and line jumps silently lose that block.
    func test_genuineStampsAllSurviveTheForgeryFilter() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let sample = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/sample.md")
        let source = try String(contentsOf: sample, encoding: .utf8)
        let renderer = WebRenderer(docRoot: sample.deletingLastPathComponent(), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        try await renderer.render(source: source, fileName: "sample.md", readOnly: false)
        // Render the same body through an identical renderer with a known key:
        // every stamp it emits must still be on the page after the filter.
        let counts = try await renderer.webView.callAsyncJavaScript("""
            const core = window.markeeRenderCore;
            const md = core.createRenderer({
                markdownit: window.markdownit, footnote: window.markdownitFootnote || window.markdownItFootnote,
                deflist: window.markdownitDeflist || window.markdownItDeflist,
                attrs: window.markdownItAttrs || window.markdownitAttrs,
                taskLists: window.markdownitTaskLists || window.markdownItTaskLists, hljs: window.hljs });
            const fm = core.stripFrontMatter(src);
            const env = { wikiIndex: {}, lineOffset: fm.lineCount, stampKey: 'K' };
            const html = md.renderer.render(md.parse(fm.body, env), md.options, env);
            const emitted = (html.match(/ data-markee-stamp="K"/g) || []).length;
            const kept = document.querySelectorAll('#content [data-line][data-line-end]').length;
            return JSON.stringify({emitted, kept});
            """, arguments: ["src": source], contentWorld: .page) as? String ?? ""
        let obj = try JSONSerialization.jsonObject(with: Data(counts.utf8)) as? [String: Int] ?? [:]
        XCTAssertGreaterThan(obj["emitted"] ?? 0, 10, counts)
        XCTAssertEqual(obj["kept"], obj["emitted"], "genuine stamps dropped by dropForgedStamps: \(counts)")
    }

    /// Range responses are clamped to `maxRangeBytes` (8 MB); WebKit's media
    /// loader must still load and seek past that clamp in a large local file.
    func test_largeLocalAudioLoadsAndSeeksPastTheRangeCap() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // 8 kHz mono 8-bit PCM: 40 MB (5,243 s) is past both the 8 MB range
        // clamp and this renderer's 32 MB whole-file cap, so it only plays
        // through ranges.
        let samples = 40 * 1024 * 1024
        var wav = Data("RIFF".utf8)
        func le32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
        func le16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) } }
        wav += le32(36 + samples) + Data("WAVEfmt ".utf8) + le32(16) + le16(1) + le16(1)
        wav += le32(8000) + le32(8000) + le16(1) + le16(8) + Data("data".utf8) + le32(samples)
        wav += Data(repeating: 0x80, count: samples)
        try wav.write(to: dir.appendingPathComponent("a.wav"))

        let renderer = WebRenderer(docRoot: dir, webRoot: webRoot)
        // WebKit defers media loads in a web view that isn't in a window.
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 400, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = renderer.webView
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        try await renderer.render(source: "# A\n\n<audio id=\"au\" src=\"a.wav\" preload=\"auto\"></audio>\n",
                                  fileName: "a.md", readOnly: false)
        let result = try await renderer.webView.callAsyncJavaScript("""
            const a = document.getElementById('au');
            const wait = (ev) => new Promise((res, rej) => {
                const t = setTimeout(() => rej(new Error('timeout ' + ev + ' err=' + (a.error && a.error.code))), 15000);
                a.addEventListener(ev, () => { clearTimeout(t); res(); }, { once: true });
                a.addEventListener('error', () => { clearTimeout(t); rej(new Error('media error ' + (a.error && a.error.code))); }, { once: true });
            });
            if (a.readyState < 1) await wait('loadedmetadata');
            const duration = a.duration;
            const seekableEnd = () => a.seekable.length ? a.seekable.end(a.seekable.length - 1) : 0;
            for (let i = 0; i < 100 && seekableEnd() < 5000; i++) await new Promise((r) => setTimeout(r, 100));
            const sk = seekableEnd();
            // Offscreen, WebKit now and then snaps a first seek back to 0 (as
            // often with an unclamped handler), so allow a second attempt.
            for (let i = 0; i < 2 && a.currentTime < 4900; i++) {
                const seeked = wait('seeked');
                a.currentTime = 5000;
                await seeked;
            }
            if (a.readyState < 2) await wait('canplay');
            return JSON.stringify({duration, sk, time: a.currentTime, ready: a.readyState});
            """, arguments: [:], contentWorld: .page) as? String ?? ""
        let obj = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Double] ?? [:]
        XCTAssertEqual(obj["duration"] ?? 0, 5242.88, accuracy: 1, result)
        XCTAssertGreaterThan(obj["time"] ?? 0, 4900, result)
        XCTAssertGreaterThanOrEqual(obj["ready"] ?? 0, 2, result)
    }

    /// Raw HTML named after a Document built-in (`<img name="getElementById">`,
    /// `<form name="body">`) must not clobber `document`: it broke every later
    /// render until the window was reopened.
    func test_rawHtmlNamesCannotClobberDocument() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        let poison = """
            <img name="getElementById" alt="a">
            <img name="querySelector" alt="b">
            <form name="body"></form>
            <img name="logo" id="documentElement" alt="c">
            <img name="logo2" alt="d"> <a name="legacy">x</a>
            <object id="getElementsByTagName"></object>
            <iframe name="createElement"></iframe>
            <embed name="createTextNode">
            <img id="title" alt="e">

            text
            """
        try await renderer.render(source: poison, fileName: "p.md", readOnly: false)
        let probe = try await renderer.webView.evaluateJavaScript("""
            JSON.stringify({gebi: typeof document.getElementById, qs: typeof document.querySelector,
                            body: String(document.body && document.body.tagName),
                            root: String(document.documentElement && document.documentElement.tagName),
                            logo: !!Element.prototype.querySelector.call(document.documentElement, '#content img[name="logo2"]'),
                            legacy: !!Element.prototype.querySelector.call(document.documentElement, '#content a[name="legacy"]'),
                            gebtn: typeof document.getElementsByTagName, ce: typeof document.createElement,
                            ctn: typeof document.createTextNode,
                            titleId: !!Element.prototype.querySelector.call(document.documentElement, '#content img#title')})
            """) as? String
        let result = try JSONSerialization.jsonObject(with: Data((probe ?? "{}").utf8)) as? [String: Any]
        XCTAssertEqual(result?["gebi"] as? String, "function")
        XCTAssertEqual(result?["qs"] as? String, "function")
        XCTAssertEqual(result?["body"] as? String, "BODY")
        XCTAssertEqual(result?["root"] as? String, "HTML")
        XCTAssertEqual(result?["logo"] as? Bool, true, "a harmless img name is kept")
        XCTAssertEqual(result?["legacy"] as? Bool, true, "<a name> anchors are kept")
        XCTAssertEqual(result?["gebtn"] as? String, "function", "<object id> can't clobber")
        XCTAssertEqual(result?["ce"] as? String, "function", "<iframe name> can't clobber")
        XCTAssertEqual(result?["ctn"] as? String, "function", "<embed name> can't clobber")
        XCTAssertEqual(result?["titleId"] as? Bool, true, "an unnamed <img> keeps its id")

        try await renderer.render(source: "# Fixed\n", fileName: "p.md", readOnly: false)
        let heading = try await renderer.webView.evaluateJavaScript(
            "Element.prototype.querySelector.call(document.documentElement, '#content h1')?.textContent ?? ''") as? String
        XCTAssertEqual(heading, "Fixed")
    }

    /// A document's `<meta http-equiv="refresh">` must not reload or replace
    /// the template: Quick Look renders once, so a reload leaves a blank card.
    func test_metaRefreshCannotBlankThePreview() async throws {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/markdown-it/markdown-it.min.js").path),
            "run `just fetch-vendor` first")
        for meta in ["<meta http-equiv=\"refresh\" content=\"0\">",
                     "<meta http-equiv=\"refresh\" content=\"0;url=https://example.com\">",
                     "<meta http-equiv=\"refresh\" content=\"0;url=markee-app://app/template.html\">"] {
            let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
            try await renderer.loadTemplate()
            try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
            try await renderer.render(source: "# Survives\n\n\(meta)\n\nbody text\n",
                                      fileName: "r.md", readOnly: true)
            _ = try await renderer.webView.evaluateJavaScript("window.__markeeProbe = 1; true")
            try await Task.sleep(for: .milliseconds(1500))
            let probe = try await renderer.webView.evaluateJavaScript("""
                JSON.stringify({probe: window.__markeeProbe === 1,
                                url: location.href,
                                h1: document.querySelector('#content h1')?.textContent ?? ''})
                """) as? String
            let result = try JSONSerialization.jsonObject(with: Data((probe ?? "{}").utf8)) as? [String: Any]
            XCTAssertEqual(result?["url"] as? String, "markee-app://app/template.html", meta)
            XCTAssertEqual(result?["probe"] as? Bool, true, "template reloaded: \(meta)")
            XCTAssertEqual(result?["h1"] as? String, "Survives", meta)
        }
    }
}
