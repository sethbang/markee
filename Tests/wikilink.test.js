// Run with: node --test Tests/wikilink.test.js
const test = require("node:test");
const assert = require("node:assert/strict");
const path = require("node:path");

const ROOT = path.join(__dirname, "..");
const VENDOR = path.join(ROOT, "Resources", "web", "vendor", "markdown-it");
const { createRenderer } = require(path.join(ROOT, "Resources", "web", "render-core.js"));

function md() {
    return createRenderer({ markdownit: require(path.join(VENDOR, "markdown-it.min.js")) });
}
const INDEX = { note: "markee-doc://doc/Note.md", "api/ref": "markee-doc://doc/api/ref.md" };

test("resolved [[Note]] becomes a wiki anchor", () => {
    const html = md().render("See [[Note]].", { wikiIndex: INDEX });
    assert.match(html, /<a href="markee-doc:\/\/doc\/Note\.md" class="markee-wikilink">Note<\/a>/);
});

test("[[Note#Heading]] appends a slug fragment", () => {
    const html = md().render("[[Note#Big Heading]]", { wikiIndex: INDEX });
    assert.match(html, /href="markee-doc:\/\/doc\/Note\.md#big-heading"/);
});

test("[[Note|Alias]] uses the alias as label", () => {
    const html = md().render("[[Note|Click me]]", { wikiIndex: INDEX });
    assert.match(html, />Click me<\/a>/);
});

test("unresolved [[Missing]] renders a broken span", () => {
    const html = md().render("[[Missing]]", { wikiIndex: INDEX });
    assert.match(html, /<span class="markee-wikilink-broken"[^>]*>Missing<\/span>/);
    assert.doesNotMatch(html, /<a /);
});

test("no wikiIndex (Quick Look) → everything broken, never an anchor", () => {
    const html = md().render("[[Note]]", {});
    assert.match(html, /markee-wikilink-broken/);
    assert.doesNotMatch(html, /<a /);
});

test("prototype keys never resolve ([[constructor]], [[__proto__]])", () => {
    for (const name of ["constructor", "__proto__", "toString", "hasOwnProperty"]) {
        const html = md().render(`[[${name}]]`, { wikiIndex: INDEX });
        assert.match(html, /markee-wikilink-broken/, name);
        assert.doesNotMatch(html, /<a |function/, name);
    }
});

// Heading ids are slugged from the rendered heading text (typographer on), so
// a [[Note#Heading]] fragment must be slugged from that text too.
test("[[Note#Heading]] fragment matches the id of the typographer-rendered heading", () => {
    const { slugify } = require(path.join(ROOT, "Resources", "web", "util.js"));
    const r = md();
    const headingId = (heading) => {
        const html = r.render("## " + heading, {});
        const text = html.replace(/<[^>]*>/g, "").trim()
            .replace(/&quot;/g, '"').replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");
        return slugify(text);
    };
    const cases = {
        "Don't stop -- now": "dont-stop-now",
        "Copyright (c) notes": "copyright-notes",
        "Wait... what": "wait-what",
        "Q & A": "q-a",
        "Use *emphasis* `code`": "use-emphasis-code"
    };
    for (const [heading, slug] of Object.entries(cases)) {
        assert.equal(headingId(heading), slug, heading);
        const html = r.render("[[Note#" + heading + "]]", { wikiIndex: INDEX });
        const href = (html.match(/href="([^"]*)"/) || [])[1];
        assert.equal(href, "markee-doc://doc/Note.md#" + slug, heading);
    }
});

// The fragment's nested inline parse must not disturb the document's own
// render under the full plugin set (footnotes, attrs, task lists, stamps).
test("[[Note#Heading]] fragment parse leaves the rest of the document untouched", () => {
    const full = createRenderer({
        markdownit: require(path.join(VENDOR, "markdown-it.min.js")),
        footnote: require(path.join(VENDOR, "markdown-it-footnote.min.js")),
        deflist: require(path.join(VENDOR, "markdown-it-deflist.min.js")),
        attrs: require(path.join(VENDOR, "markdown-it-attrs.min.js")),
        taskLists: require(path.join(VENDOR, "markdown-it-task-lists.min.js"))
    });
    const doc = (link) => "# H\n\n<div>\nraw\n</div>\n\n- [ ] task " + link + "\n\nfoot[^1]\n\n[^1]: note\n";
    const env = () => ({ wikiIndex: INDEX, stampKey: "K" });
    const withFragment = full.render(doc("[[Note#Setup -- macOS|L]]"), env());
    const plain = full.render(doc("[[Note|L]]"), env());
    assert.ok(withFragment.includes("Note.md#setup-macos"), withFragment);
    assert.equal(withFragment.replace("#setup-macos", ""), plain);
    assert.match(full.render("[[Note#Title {.x}]]", env()), /href="markee-doc:\/\/doc\/Note\.md#title-x"/);
});

// The heading's DOM text holds the TeX without its delimiters (KaTeX runs
// after ids are assigned), so the fragment slugs math the same way.
test("[[Note#Heading $x$]] fragment matches the id of a heading with math", () => {
    const { slugify } = require(path.join(ROOT, "Resources", "web", "util.js"));
    const r = md();
    for (const [heading, slug] of [["Heading $x$", "heading-x"], ["Area $a_1 * b$", "area-a_1-b"]]) {
        const text = r.render("## " + heading, {}).replace(/<[^>]*>/g, "").trim();
        assert.equal(slugify(text), slug, heading);
        const href = (r.render("[[Note#" + heading + "]]", { wikiIndex: INDEX }).match(/href="([^"]*)"/) || [])[1];
        assert.equal(href, "markee-doc://doc/Note.md#" + slug, heading);
    }
});
