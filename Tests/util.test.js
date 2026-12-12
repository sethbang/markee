// Run with: node --test Tests/util.test.js
// (or `just test-js` from the repo root)

const test = require("node:test");
const assert = require("node:assert/strict");
const path = require("node:path");
const fs = require("node:fs");
const { assertNearLinear } = require("./support/scaling.js");

const {
    slugify, pickActiveHeading,
    codeLanguageFromClass, wordCount, readingMinutes,
    headingLinkMarkdown, findMatchesInSegments, shouldSuppressTaskToggle,
    scrollBehavior, MARKDOWN_EXTENSIONS, isMarkdownPath, mapLineThroughEdit
} = require(path.join(__dirname, "..", "Resources", "web", "util.js"));

test("slugify — basic kebabification", () => {
    assert.equal(slugify("Hello World"), "hello-world");
    assert.equal(slugify("Why & How?"), "why-how");
    assert.equal(slugify("   spaced   "), "spaced");
});

test("slugify — empty falls back to 'section'", () => {
    assert.equal(slugify(""), "section");
    assert.equal(slugify("!@#$"), "section");
});

test("slugify — keeps Unicode letters and digits", () => {
    assert.equal(slugify("Café au lait"), "café-au-lait");
    assert.equal(slugify("概要"), "概要");
    assert.equal(slugify("Шаг 2"), "шаг-2");
});

test("slugify — suffixes never collide with emitted or reserved slugs", () => {
    const used = new Map();
    assert.equal(slugify("Foo", used), "foo");
    assert.equal(slugify("Foo", used), "foo-1");
    assert.equal(slugify("Foo 1", used), "foo-1-1");
    assert.equal(slugify("Foo", used), "foo-2");
    const reserved = new Map([["intro", 1]]);
    assert.equal(slugify("Intro", reserved), "intro-1");
});

test("slugify — counts map de-duplicates across calls", () => {
    const counts = new Map();
    assert.equal(slugify("Setup", counts), "setup");
    assert.equal(slugify("Setup", counts), "setup-1");
    assert.equal(slugify("Setup", counts), "setup-2");
    assert.equal(slugify("Other", counts), "other");
});

test("pickActiveHeading — empty list returns null", () => {
    assert.equal(pickActiveHeading([], 800), null);
});

test("pickActiveHeading — scrolled to top picks first heading", () => {
    // All heading tops are below the 20% threshold (160px) → first heading wins.
    const positions = [
        { id: "intro", top: 300 },
        { id: "setup", top: 600 },
    ];
    assert.equal(pickActiveHeading(positions, 800), "intro");
});

test("pickActiveHeading — last heading at-or-above the 20% line wins", () => {
    // viewport 800, threshold = 160. Heading tops as seen via getBoundingClientRect:
    // 'intro' at top 50 (passed), 'setup' at top 150 (just barely passed),
    // 'next' at top 220 (not yet). Active = 'setup'.
    const positions = [
        { id: "intro", top: 50 },
        { id: "setup", top: 150 },
        { id: "next", top: 220 },
    ];
    assert.equal(pickActiveHeading(positions, 800), "setup");
});

test("pickActiveHeading — exactly at the threshold is active", () => {
    // threshold = 0.2 * 800 = 160. Heading at top = 160 is active.
    assert.equal(
        pickActiveHeading([{ id: "h", top: 160 }, { id: "h2", top: 161 }], 800),
        "h"
    );
});

test("pickActiveHeading — all headings below threshold picks first", () => {
    const positions = [
        { id: "a", top: 1000 },
        { id: "b", top: 2000 },
    ];
    assert.equal(pickActiveHeading(positions, 800), "a");
});

test("pickActiveHeading — preserves document order, not visual position", () => {
    // Caller passes positions in document order. We pick last qualifying entry
    // in that order, even if positions are non-monotonic (shouldn't happen,
    // but be tolerant).
    const positions = [
        { id: "first", top: 100 },
        { id: "second", top: 50 },
    ];
    // threshold 160. Both qualify. Last in order = 'second'.
    assert.equal(pickActiveHeading(positions, 800), "second");
});

test("codeLanguageFromClass — extracts language token", () => {
    assert.equal(codeLanguageFromClass("language-swift"), "swift");
    assert.equal(codeLanguageFromClass("hljs language-python foo"), "python");
    assert.equal(codeLanguageFromClass("language-objective-c"), "objective-c");
});

test("codeLanguageFromClass — null when no language token", () => {
    assert.equal(codeLanguageFromClass("hljs"), null);
    assert.equal(codeLanguageFromClass(""), null);
    assert.equal(codeLanguageFromClass(null), null);
    assert.equal(codeLanguageFromClass("language-"), null);
});

test("wordCount — splits on whitespace, ignores empties", () => {
    assert.equal(wordCount("one two three"), 3);
    assert.equal(wordCount("  leading   and   trailing  "), 3);
    assert.equal(wordCount(""), 0);
    assert.equal(wordCount("\n\n"), 0);
    assert.equal(wordCount(null), 0);
});

test("readingMinutes — ceil at 225 wpm, floor of 1", () => {
    assert.equal(readingMinutes(0), 1);
    assert.equal(readingMinutes(1), 1);
    assert.equal(readingMinutes(225), 1);
    assert.equal(readingMinutes(226), 2);
    assert.equal(readingMinutes(450), 2);
    assert.equal(readingMinutes(451), 3);
});

test("headingLinkMarkdown — builds a relative markdown link", () => {
    assert.equal(
        headingLinkMarkdown("Installation", "guide.md", "installation"),
        "[Installation](guide.md#installation)"
    );
});

test("headingLinkMarkdown — escapes brackets in the title", () => {
    assert.equal(
        headingLinkMarkdown("See [note]", "a.md", "see-note"),
        "[See \\[note\\]](a.md#see-note)"
    );
});

test("headingLinkMarkdown — file names with spaces, parentheses, angle brackets, #, ? or % stay one link", () => {
    const { createRenderer } = require(path.join(__dirname, "..", "Resources", "web", "render-core.js"));
    const md = createRenderer({
        markdownit: require(path.join(__dirname, "..", "Resources", "web", "vendor", "markdown-it", "markdown-it.min.js"))
    });
    const cases = {
        "My Notes.md": "My%20Notes.md#intro",
        "notes (draft).md": "notes%20(draft).md#intro",
        "a(b.md": "a(b.md#intro",
        "a<b>.md": "a%3Cb%3E.md#intro",
        "back\\slash<.md": "back%5Cslash%3C.md#intro",
        "C# notes.md": "C%23%20notes.md#intro",
        "C#.md": "C%23.md#intro",
        "a%20b.md": "a%2520b.md#intro",
        "100%.md": "100%25.md#intro",
        "Why?.md": "Why%3F.md#intro"
    };
    for (const [name, href] of Object.entries(cases)) {
        const link = headingLinkMarkdown("Intro", name, "intro");
        const html = md.render(link, {});
        assert.match(html, new RegExp('<a href="' + href.replace(/[.()%]/g, "\\$&") + '">Intro</a>'), link + " → " + html);
    }
    assert.equal(headingLinkMarkdown("Intro", "My Notes.md", "intro"), "[Intro](<My Notes.md#intro>)");
    assert.equal(headingLinkMarkdown("Intro", "C#.md", "intro"), "[Intro](C%23.md#intro)");
});

const starts = (text, q) => findMatchesInSegments([text], q).map((m) => m.startOff);

test("findMatchesInSegments — case-insensitive, non-overlapping", () => {
    assert.deepEqual(starts("aXaXa", "x"), [1, 3]);
    assert.deepEqual(starts("AaAa", "aa"), [0, 2]);
    assert.deepEqual(starts("aaaa", "aa"), [0, 2]);
    assert.deepEqual(starts("aaa", "aa"), [0]);
    assert.deepEqual(starts("hello", "z"), []);
    assert.deepEqual(starts("abc", ""), []);
});

test("findMatchesInSegments — offsets index the original string, never a lower-cased copy", () => {
    assert.deepEqual(starts("İstanbul foo", "foo"), [9]);
    assert.deepEqual(starts("istanbul İstanbul", "İSTANBUL"), [9]);
});

// Each match as the text it covers, so a drifted offset shows as wrong text.
const covered = (segs, ms) => ms.map((m) => {
    let s = "";
    for (let i = m.startSeg; i <= m.endSeg; i++) {
        s += segs[i].slice(i === m.startSeg ? m.startOff : 0, i === m.endSeg ? m.endOff : segs[i].length);
    }
    return s;
});

test("findMatchesInSegments — maps matches back to segment offsets", () => {
    const segs = ["function", " ", "foo", "() {}"];
    const ms = findMatchesInSegments(segs, "function foo");
    assert.deepEqual(ms, [{ startSeg: 0, startOff: 0, endSeg: 2, endOff: 3 }]);
    assert.deepEqual(covered(["bold", " text"], findMatchesInSegments(["bold", " text"], "bold text")), ["bold text"]);
    assert.deepEqual(findMatchesInSegments(["ab", "cd"], "b"), [{ startSeg: 0, startOff: 1, endSeg: 0, endOff: 2 }]);
    // A match starting exactly at a boundary starts in the later segment.
    assert.deepEqual(findMatchesInSegments(["ab", "cd"], "cd"), [{ startSeg: 1, startOff: 0, endSeg: 1, endOff: 2 }]);
    assert.deepEqual(findMatchesInSegments(["xa", "Ax", "aA"], "aa").length, 2);
    assert.deepEqual(findMatchesInSegments([], "a"), []);
    assert.deepEqual(findMatchesInSegments(["abc"], ""), []);
});

test("findMatchesInSegments — case-insensitive without length drift", () => {
    const segs = ["İstanbul ", "FOO"];
    assert.deepEqual(covered(segs, findMatchesInSegments(segs, "foo")), ["FOO"]);
    assert.deepEqual(findMatchesInSegments(["İİ ab"], "ab"), [{ startSeg: 0, startOff: 3, endSeg: 0, endOff: 5 }]);
});

test("findMatchesInSegments — ß does not fold to ss", () => {
    assert.deepEqual(covered(["Straße STRASSE"], findMatchesInSegments(["Straße STRASSE"], "straße")), ["Straße"]);
});

test("findMatchesInSegments — a whitespace run matches any whitespace run", () => {
    const segs = ["a phrase across a soft", "\n", "line break"];
    assert.deepEqual(covered(segs, findMatchesInSegments(segs, "soft line")), ["soft\nline"]);
    assert.deepEqual(covered(["a  \t b"], findMatchesInSegments(["a  \t b"], "a b")), ["a  \t b"]);
    assert.deepEqual(covered(["x a b"], findMatchesInSegments(["x a b"], " a")), [" a"]);
    assert.deepEqual(covered(["a b"], findMatchesInSegments(["a b"], "a ")), ["a "]);
    // A trailing run takes one whitespace character, not the run after it.
    assert.deepEqual(findMatchesInSegments(["foo\n    bar"], "foo "), [{ startSeg: 0, startOff: 0, endSeg: 0, endOff: 4 }]);
    assert.deepEqual(covered(["foo   bar"], findMatchesInSegments(["foo   bar"], "foo  ")), ["foo "]);
    assert.deepEqual(covered(["x a  b"], findMatchesInSegments(["x a  b"], " a ")), [" a "]);
    assert.deepEqual(findMatchesInSegments(["a b c"], " "), []);
    assert.deepEqual(findMatchesInSegments(["a b c"], " \n\t"), []);
    // Leading whitespace: every whitespace-preceded word, back to back.
    assert.deepEqual(covered(["a a a"], findMatchesInSegments(["a a a"], " a")), [" a", " a"]);
    assert.deepEqual(covered(["  a"], findMatchesInSegments(["  a"], " a")), ["  a"]);
    assert.deepEqual(covered(["x😀 a😀 a"], findMatchesInSegments(["x😀 a😀 a"], " a")), [" a", " a"]);
    assert.deepEqual(covered(["😀 😀 😀"], findMatchesInSegments(["😀 😀 😀"], " 😀")), [" 😀", " 😀"]);
});

test("findMatchesInSegments — RegExp syntax in the query is literal", () => {
    for (const q of ["-", "/", "]", "(", ".", "*", "a-b", "x/y", "[1]", "(c)", "a.b", "a*", "$5", "^x", "a|b",
        "\\d", "{2}", "?", "+"]) {
        const hay = "zz " + q + " zz";
        assert.deepEqual(covered([hay], findMatchesInSegments([hay], q)), [q], q);
    }
    assert.deepEqual(findMatchesInSegments(["abc"], "."), []);
    assert.deepEqual(findMatchesInSegments(["aaa"], "a*"), []);
    assert.deepEqual(findMatchesInSegments(["aaa"], "\\"), []);
});

test("findMatchesInSegments — scales linearly with segments and whitespace runs", () => {
    assertNearLinear((k) => Array.from({ length: 20000 * k }, (_, i) => (i % 2 ? " " : "word")),
        (segs) => findMatchesInSegments(segs, "word word"));
    assertNearLinear((k) => [" ".repeat(20000 * k) + "b"], (segs) => findMatchesInSegments(segs, " a"));
    assertNearLinear((k) => [" ".repeat(20000 * k) + "b"], (segs) => findMatchesInSegments(segs, " \t a"));
    assertNearLinear((k) => ["a" + " ".repeat(20000 * k) + "c"], (segs) => findMatchesInSegments(segs, "a b"));
    assertNearLinear((k) => Array.from({ length: 20000 * k }, () => " "), (segs) => findMatchesInSegments(segs, " a"));
});

test("shouldSuppressTaskToggle — a plain click still toggles", () => {
    assert.equal(shouldSuppressTaskToggle({ dx: 0, dy: 0 }), false);
    assert.equal(shouldSuppressTaskToggle({ dx: 2, dy: 2 }), false);
    assert.equal(shouldSuppressTaskToggle({}), false);
});

test("shouldSuppressTaskToggle — a selection drag does not toggle", () => {
    assert.equal(shouldSuppressTaskToggle({ dx: 60, dy: 0 }), true);
    assert.equal(shouldSuppressTaskToggle({ dx: 0, dy: -30 }), true);
    assert.equal(shouldSuppressTaskToggle({ dx: 0, dy: 0, hasSelection: true }), true);
});

test("shouldSuppressTaskToggle — the checkbox itself always toggles", () => {
    assert.equal(shouldSuppressTaskToggle({ onCheckbox: true, hasSelection: true }), false);
    assert.equal(shouldSuppressTaskToggle({ onCheckbox: true, dx: 90, dy: 90 }), false);
});

test("scrollBehavior — smooth unless reduced motion is requested", () => {
    const mm = (reduce) => (q) => ({ matches: reduce && q === "(prefers-reduced-motion: reduce)" });
    assert.equal(scrollBehavior(mm(false)), "smooth");
    assert.equal(scrollBehavior(mm(true)), "auto");
    assert.equal(scrollBehavior(undefined), "smooth");
});

test("MARKDOWN_EXTENSIONS matches Info.plist's declared Markdown extensions", () => {
    const plist = fs.readFileSync(path.join(__dirname, "..", "Resources", "Info.plist"), "utf8");
    const block = plist.match(/<key>public\.filename-extension<\/key>\s*<array>([\s\S]*?)<\/array>/);
    assert.ok(block, "Info.plist declares filename extensions");
    const declared = [...block[1].matchAll(/<string>([^<]+)<\/string>/g)].map((m) => m[1]);
    assert.deepEqual([...MARKDOWN_EXTENSIONS].sort(), declared.sort());
});

test("isMarkdownPath accepts every declared extension, case-insensitively", () => {
    for (const ext of ["md", "markdown", "mdown", "mkd", "mkdn", "mdwn", "mdtxt", "mdtext", "multimarkdown"]) {
        assert.ok(isMarkdownPath(`/docs/notes.${ext}`), ext);
        assert.ok(isMarkdownPath(`/docs/notes.${ext.toUpperCase()}`), ext.toUpperCase());
    }
    for (const p of ["/docs/notes.txt", "/docs/notes.mdx", "/docs/md", "/docs.md/notes", "/docs/", ""]) {
        assert.equal(isMarkdownPath(p), false, p);
    }
});

test("app.js decides in-window navigation with isMarkdownPath, not its own extension list", () => {
    const app = fs.readFileSync(path.join(__dirname, "..", "Resources", "web", "app.js"), "utf8");
    assert.match(app, /isMarkdownPath\(url\.pathname\)/);
    assert.doesNotMatch(app, /md\|markdown/);
});

test("mapLineThroughEdit — lines before the edit keep their number", () => {
    const old = "a\nb\nc\nd\n";
    assert.equal(mapLineThroughEdit(old, "a\nb\nc\nCHANGED\n", 0), 0);
    assert.equal(mapLineThroughEdit(old, "a\nb\nc\nCHANGED\n", 2), 2);
    // Typing inside the paragraph being read: its start line is untouched.
    assert.equal(mapLineThroughEdit("p1\np1 more\n", "p1\np1 more and more\n", 0), 0);
});

test("mapLineThroughEdit — lines after the edit shift by the line delta", () => {
    const old = "a\n\nb\n\nc\n";
    assert.equal(mapLineThroughEdit(old, "new\n\na\n\nb\n\nc\n", 2), 4);
    assert.equal(mapLineThroughEdit(old, "a\n\nc\n", 4), 2);
    assert.equal(mapLineThroughEdit(old, "a\nX\nY\n\nb\n\nc\n", 4), 6);
});

test("mapLineThroughEdit — an edit touching the line gives null", () => {
    assert.equal(mapLineThroughEdit("a\nb\nc\n", "a\nB\nc\n", 1), null);
    assert.equal(mapLineThroughEdit("a\nb\nc\n", "a\nc\n", 1), null);
});

test("mapLineThroughEdit — identical sources and out-of-range lines", () => {
    assert.equal(mapLineThroughEdit("a\nb\n", "a\nb\n", 1), 1);
    assert.equal(mapLineThroughEdit("a\nb\n", "a\nb\n", 7), null);
    assert.equal(mapLineThroughEdit("a\nb\n", "a\nb\n", -1), null);
    assert.equal(mapLineThroughEdit("a\nb\n", "a\nb\n", 1.5), null);
    assert.equal(mapLineThroughEdit("", "", 0), 0);
    assert.equal(mapLineThroughEdit("a", "", 0), null);
});

test("mapLineThroughEdit — CRLF and lone CR count as one break, as in markdown-it", () => {
    assert.equal(mapLineThroughEdit("a\r\nb\r\nc\r\n", "new\r\na\r\nb\r\nc\r\n", 2), 3);
    assert.equal(mapLineThroughEdit("a\rb\rc", "new\ra\rb\rc", 2), 3);
    // A changed line ending alone is no edit: both split to the same lines.
    assert.equal(mapLineThroughEdit("a\nb\nc\n", "a\r\nb\nc\n", 2), 2);
});

test("mapLineThroughEdit — front matter lines count, like data-line", () => {
    const old = "---\ntitle: x\n---\n# H\n\npara\n";
    assert.equal(mapLineThroughEdit(old, "---\ntitle: x\ntags: y\n---\n# H\n\npara\n", 5), 6);
    assert.equal(mapLineThroughEdit(old, "---\ntitle: x\n---\n# H\n\npara\n\nmore\n", 5), 5);
});

test("mapLineThroughEdit — linear in the document size", () => {
    const make = (k) => {
        const lines = Array.from({ length: 40000 * k }, (_, i) => "line " + i);
        const old = lines.join("\n");
        lines[lines.length >> 1] = "edited";
        return { old, neu: lines.join("\n"), line: lines.length - 5 };
    };
    assertNearLinear(make, ({ old, neu, line }) => mapLineThroughEdit(old, neu, line),
        // Splitting allocates per line, so a runner's GC pause can spike one
        // timing; 12 still tells linear (~4x) from quadratic (16x).
        { runs: 5, maxRatio: 12 });
});
