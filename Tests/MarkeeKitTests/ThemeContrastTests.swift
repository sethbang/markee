import XCTest
import WebKit
@testable import MarkeeKit

/// WCAG contrast of the rendered page as WebKit actually paints it: the
/// vendored highlight.js sheets load after theme.css and own the code-block
/// background and token colours, so a token-only check would test the wrong
/// pairs.
@MainActor
final class ThemeContrastTests: XCTestCase {
    private static let probe = """
    const rgb = (s) => {
        const m = String(s).match(/[\\d.]+/g).map(Number);
        return { r: m[0], g: m[1], b: m[2], a: m.length > 3 ? m[3] : 1 };
    };
    const lum = (c) => [c.r, c.g, c.b].map((v) => {
        v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
    }).reduce((acc, v, i) => acc + v * [0.2126, 0.7152, 0.0722][i], 0);
    const ratio = (a, b) => {
        const x = lum(rgb(a)), y = lum(rgb(b));
        return Math.round((Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05) * 100) / 100;
    };
    const bgOf = (el) => {
        for (let n = el; n; n = n.parentElement) {
            const c = getComputedStyle(n).backgroundColor;
            if (rgb(c).a > 0) return c;
        }
        return getComputedStyle(document.documentElement).backgroundColor;
    };
    const color = (el) => getComputedStyle(el).color;
    const q = (s) => document.querySelector(s);
    const syntax = document.createElement("span");
    syntax.className = "markee-quickedit-syntax";
    syntax.textContent = "- ";
    q("#content").appendChild(syntax);
    const muted = document.createElement("span");
    muted.style.color = "var(--fg-muted)";
    q("#content").appendChild(muted);
    const checked = q(".task-list-item-checkbox:checked");
    const unchecked = q(".task-list-item-checkbox:not(:checked)");
    const doneItem = checked.closest(".task-list-item");
    const stroke = decodeURIComponent(getComputedStyle(checked).backgroundImage)
        .match(/stroke='([^']+)'/)[1].replace(/^white$/, "rgb(255,255,255)");
    const hex = (h) => "rgb(" + [1, 3, 5].map((i) => parseInt(h.slice(i, i + 2), 16)).join(",") + ")";
    const wiki = q(".markee-wikilink-broken");
    const out = {
        doneTask: ratio(color(doneItem), bgOf(doneItem)),
        checkboxBorder: ratio(getComputedStyle(unchecked).borderTopColor, bgOf(unchecked.parentElement)),
        checkmark: ratio(stroke.startsWith("#") ? hex(stroke) : stroke, getComputedStyle(checked).backgroundColor),
        langBadge: ratio(color(q(".markee-code-lang")), bgOf(q("pre.hljs"))),
        comment: ratio(color(q(".hljs-comment")), bgOf(q("pre.hljs"))),
        quickEditSyntax: ratio(color(syntax), bgOf(syntax)),
        wikiBroken: ratio(color(wiki), bgOf(wiki)),
        wikiTracksMuted: color(wiki) === color(muted),
    };
    syntax.remove(); muted.remove();
    return JSON.stringify(out);
    """

    private func measure(theme: String) async throws -> [String: Any] {
        let webRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(
            atPath: webRoot.appendingPathComponent("vendor/highlight/github-dark.min.css").path),
            "run `just fetch-vendor` first")
        let renderer = WebRenderer(docRoot: URL(fileURLWithPath: NSTemporaryDirectory()), webRoot: webRoot)
        try await renderer.loadTemplate()
        try await withTimeout(seconds: 20) { try await renderer.waitUntilReady() }
        _ = try await renderer.webView.callAsyncJavaScript(
            "window.markee.applySettings({theme: t});", arguments: ["t": theme], contentWorld: .page)
        try await renderer.render(source: """
            # T

            - [x] done
            - [ ] open

            See [[Nowhere]].

            ```swift
            // a comment
            let a = 1
            ```
            """, fileName: "c.md", readOnly: false)
        let json = try await renderer.webView.callAsyncJavaScript(
            Self.probe, contentWorld: .page) as? String ?? "{}"
        return try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] ?? [:]
    }

    func test_renderedColoursMeetWCAGInLightAndDark() async throws {
        for theme in ["light", "dark"] {
            let r = try await measure(theme: theme)
            let text = ["doneTask", "langBadge", "comment", "quickEditSyntax", "wikiBroken"]
            for key in text {
                let v = r[key] as? Double ?? 0
                XCTAssertGreaterThanOrEqual(v, 4.5, "\(theme) \(key) text contrast \(v):1")
            }
            for key in ["checkboxBorder", "checkmark"] {
                let v = r[key] as? Double ?? 0
                XCTAssertGreaterThanOrEqual(v, 3, "\(theme) \(key) non-text contrast \(v):1")
            }
            XCTAssertEqual(r["wikiTracksMuted"] as? Bool, true, "\(theme) broken wiki-link ignores --fg-muted")
        }
    }
}
