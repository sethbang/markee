// Run with: node --test Tests/render.test.js
// Snapshots the real markdown-it pipeline (render-core.js + the vendored
// bundles) against fixtures/sample.md. Update goldens with:
//   UPDATE_SNAPSHOTS=1 node --test Tests/render.test.js
//
// Requires `just fetch-vendor` to have run (CI does this before `just test`).

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { assertNearLinear } = require("./support/scaling.js");

const ROOT = path.join(__dirname, "..");
const VENDOR = path.join(ROOT, "Resources", "web", "vendor", "markdown-it");
const { createRenderer, stripFrontMatter, isSelfContainedHtml } = require(path.join(ROOT, "Resources", "web", "render-core.js"));

function buildNodeRenderer() {
    return createRenderer({
        markdownit: require(path.join(VENDOR, "markdown-it.min.js")),
        footnote: require(path.join(VENDOR, "markdown-it-footnote.min.js")),
        deflist: require(path.join(VENDOR, "markdown-it-deflist.min.js")),
        attrs: require(path.join(VENDOR, "markdown-it-attrs.min.js")),
        taskLists: require(path.join(VENDOR, "markdown-it-task-lists.min.js"))
        // no hljs → fenced code renders as escaped <pre><code>, deterministic.
    });
}

test("sample.md renders to the committed snapshot", () => {
    const md = buildNodeRenderer();
    assert.ok(md, "renderer should build");
    const src = fs.readFileSync(path.join(ROOT, "fixtures", "sample.md"), "utf8");
    const { body } = stripFrontMatter(src);
    const html = md.render(body);

    const snapPath = path.join(__dirname, "snapshots", "sample.html");
    if (process.env.UPDATE_SNAPSHOTS === "1") {
        fs.mkdirSync(path.dirname(snapPath), { recursive: true });
        fs.writeFileSync(snapPath, html);
        return;
    }
    const expected = fs.readFileSync(snapPath, "utf8");
    assert.equal(html, expected);
});

test("markdown-it-attrs never emits event-handler or style attributes", () => {
    const md = buildNodeRenderer();
    const html = md.render('para {onmouseover="alert(1)" onclick=x style="color:red" .ok #anchor data-k=v}\n');
    assert.doesNotMatch(html, /\son\w+=/i);
    assert.doesNotMatch(html, /style=/);
    assert.match(html, /class="ok"/);
    assert.match(html, /id="anchor"/);
    assert.match(html, /data-k="v"/);
});

test("markdown-it-attrs can't forge source-line stamps in any letter case", () => {
    const md = buildNodeRenderer();
    const src = "intro\n\npara {data-Line=0 data-LINE-END=9 Data-Markee-Stamp=k data-ok=1}\n\n# Title {DATA-LINE=0}\n";
    const html = md.render(src, { stampKey: "KEY" });
    // The HTML parser lowercases names and keeps the first duplicate, so any
    // case variant ahead of the real stamp would win in the DOM.
    const stampAttrs = html.match(/\sdata-(?:line|line-end|markee-stamp)=/gi) || [];
    assert.ok(stampAttrs.every((a) => a === a.toLowerCase()), html);
    assert.match(html, /<p data-ok="1" data-line="2" data-line-end="3" data-markee-stamp="KEY">/);
    assert.match(html, /<h1 data-line="4" data-line-end="5" data-markee-stamp="KEY">Title<\/h1>/);
});

test("source-line stamping drops case-variant stamps that bypass markdown-it-attrs", () => {
    const md = buildNodeRenderer();
    md.core.ruler.before("markee_source_lines", "forge_stamps", (state) => {
        state.tokens.forEach((t) => {
            if (t.type === "paragraph_open") {
                t.attrPush(["data-Line", "0"]);
                t.attrPush(["DATA-LINE-END", "9"]);
                t.attrPush(["Data-Markee-Stamp", "forged"]);
            }
        });
    });
    const html = md.render("intro\n\npara\n", { stampKey: "KEY" });
    const stampAttrs = html.match(/\sdata-(?:line|line-end|markee-stamp)=/gi) || [];
    assert.ok(stampAttrs.every((a) => a === a.toLowerCase()), html);
    assert.ok(!html.includes("forged"), html);
    assert.match(html, /<p data-line="2" data-line-end="3" data-markee-stamp="KEY">para<\/p>/);
});

// ---- source-line stamping (task write-back targets) -------------------------
// Tests/fixtures/task-lines.json records each source and the task lines
// render-core stamps in it; TaskLineFixtureTests (Swift) checks TaskToggle
// accepts every one, so the stamped line must be the task's own marker line
// or a click would rewrite some other line of the file.
const TASK_LINE_CASES = JSON.parse(fs.readFileSync(path.join(__dirname, "fixtures", "task-lines.json"), "utf8"));

function taskLines(source) {
    const md = buildNodeRenderer();
    const fm = stripFrontMatter(source);
    const html = md.render(fm.body, { lineOffset: fm.lineCount });
    const items = html.match(/<li class="task-list-item[^"]*"[^>]*>/g) || [];
    return items.map((tag) => {
        const m = tag.match(/data-line="(\d+)"/);
        return m ? Number(m[1]) : null;
    });
}

function assertTaskLines(source, expected) {
    const lines = taskLines(source);
    assert.deepEqual(lines, expected);
    assert.ok(TASK_LINE_CASES.some((c) => c.source === source && String(c.lines) === String(expected)),
        `add ${JSON.stringify(source)} with lines ${JSON.stringify(expected)} to Tests/fixtures/task-lines.json`);
}

test("task lines: every task-lines.json case matches what render-core stamps", () => {
    assert.ok(TASK_LINE_CASES.length > 0);
    for (const c of TASK_LINE_CASES) {
        const source = c.file ? fs.readFileSync(path.join(ROOT, c.file), "utf8") : c.source;
        assert.ok(c.lines.length > 0, c.name);
        assert.deepEqual(taskLines(source), c.lines, c.name);
    }
});

test("task lines: plain list, prose, numeric and paren ordered lists", () => {
    assertTaskLines("- [ ] a\n\ntext\n\n* [x] b\n1. [ ] c\n\n2) [ ] d\n", [0, 4, 5, 7]);
});

test("task lines: blockquoted tasks", () => {
    assertTaskLines("> - [ ] quoted\n> - [x] two\n\n- [ ] a\n", [0, 1, 3]);
});

test("task lines: fences, indented code and HTML blocks hold no tasks", () => {
    const src = [
        "- item",                 // 0
        "  ```",                  // 1
        "  - [ ] in fence",       // 2
        "  ```",                  // 3
        "",                       // 4
        "````",                   // 5
        "```",                    // 6
        "- [ ] in longer fence",  // 7
        "````",                   // 8
        "",                       // 9
        "    - [ ] indented code", // 10
        "",                       // 11
        "<div>",                  // 12
        "- [ ] in html block",    // 13
        "</div>",                 // 14
        "",                       // 15
        "- [ ] real",             // 16
    ].join("\n");
    assertTaskLines(src, [16]);
});

test("task lines: front matter offsets (LF, CRLF, ... closer)", () => {
    assertTaskLines("---\ntitle: x\n---\n- [ ] a\n", [3]);
    assertTaskLines("---\r\ntags:\r\n  - [ ] not a task\r\n---\r\n- [ ] a\r\n", [4]);
    assertTaskLines("---\ntitle: x\n...\n\n- [ ] a\n", [4]);
    assertTaskLines("﻿---\na: 1\n---\n- [ ] a\n", [3]);
});

test("task lines: nested tasks each get their own line", () => {
    assertTaskLines("- [ ] parent\n  - [x] child\n    - [ ] grandchild\n", [0, 1, 2]);
});

test("headings carry their source line; raw HTML headings don't", () => {
    const md = buildNodeRenderer();
    const html = md.render("# One\n\n<h2>raw</h2>\n\n## Two\n", { lineOffset: 2 });
    assert.match(html, /<h1 data-line="2" data-line-end="3">One<\/h1>/);
    assert.match(html, /<h2>raw<\/h2>/);
    assert.match(html, /<h2 data-line="6" data-line-end="7">Two<\/h2>/);
});

test("splitFrontMatter keeps BOM and block verbatim", () => {
    const { splitFrontMatter } = require(path.join(ROOT, "Resources", "web", "render-core.js"));
    const parts = splitFrontMatter("﻿---\r\na: 1\r\n---\r\nbody\n");
    assert.equal(parts.bom, "﻿");
    assert.equal(parts.frontMatter, "---\r\na: 1\r\n---\r\n");
    assert.equal(parts.body, "body\n");
    assert.equal(parts.lineCount, 3);
    assert.equal(splitFrontMatter("--- not fm\n").frontMatter, "");
    assert.equal(splitFrontMatter("---\na: 1\n---").body, "");
});

test("a leading --- followed by a blank line is a thematic break, not front matter", () => {
    const { splitFrontMatter } = require(path.join(ROOT, "Resources", "web", "render-core.js"));
    const src = "---\n\n# Title\n\nSome text\n\n---\n\nMore\n";
    const parts = splitFrontMatter(src);
    assert.equal(parts.frontMatter, "");
    assert.equal(parts.body, src);
    assert.equal(parts.lineCount, 0);
    assert.equal(splitFrontMatter("---\r\n\r\n# T\r\n---\r\n").frontMatter, "");
    assert.equal(splitFrontMatter("---\n   \n# T\n---\n").frontMatter, "");
    assert.equal(splitFrontMatter("---\r\ntitle: x\r\n---\r\nb").frontMatter, "---\r\ntitle: x\r\n---\r\n");
    assert.equal(splitFrontMatter("---\n---\nb\n").frontMatter, "---\n---\n");
    const html = buildNodeRenderer().render(stripFrontMatter(src).body);
    assert.match(html, /<hr/);
    assert.match(html, /<h1[^>]*>Title<\/h1>/);
    assertTaskLines("---\n\n- [ ] a\n\n---\n", [2]);
});

test("autolinks follow GFM: www. and schemes link, bare file names don't", () => {
    const html = buildNodeRenderer().render(
        "Visit www.example.com, https://example.com/x, mail me@example.com, read notes.md, README.md and example.com.\n");
    assert.match(html, /<a href="http:\/\/www\.example\.com">www\.example\.com<\/a>/);
    assert.match(html, /<a href="https:\/\/example\.com\/x">/);
    assert.match(html, /<a href="mailto:me@example\.com">/);
    assert.doesNotMatch(html, /href="http:\/\/notes\.md"/);
    assert.doesNotMatch(html, /href="http:\/\/README\.md"/);
    assert.doesNotMatch(html, /href="http:\/\/example\.com"/);
    assert.match(html, /read notes\.md, README\.md and example\.com\./);
});

test("a bare domain with @ in its path stays plain text", () => {
    const html = buildNodeRenderer().render("See medium.com/@user and github.com/foo.\n");
    assert.doesNotMatch(html, /<a /);
});

function decodeEntities(s) {
    return s.replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, "&");
}

// No DOM in Node: walk the tag stream and collect the text under each stamped element.
function stampedElements(html) {
    const VOID = new Set(["hr", "br", "img", "input", "meta", "link"]);
    const out = [];
    const stack = [];
    const re = /<(\/?)([a-zA-Z][a-zA-Z0-9]*)([^>]*)>|([^<]+)/g;
    let m;
    while ((m = re.exec(html))) {
        if (m[4] !== undefined) {
            const text = decodeEntities(m[4]);
            for (const e of stack) e.text += text;
            continue;
        }
        const [, closing, tag, attrs] = m;
        if (closing) {
            const e = stack.pop();
            if (e && e.stamped) out.push(e);
            continue;
        }
        const line = attrs.match(/data-line="(\d+)"/);
        const end = attrs.match(/data-line-end="(\d+)"/);
        const el = {
            tag,
            parent: [...stack].reverse().find((e) => e.stamped) || null,
            cls: (attrs.match(/class="([^"]*)"/) || [])[1] || "",
            start: line && Number(line[1]),
            end: end && Number(end[1]),
            stamped: !!line,
            text: ""
        };
        if (VOID.has(tag.toLowerCase())) {
            if (el.stamped) out.push(el);
        } else {
            stack.push(el);
        }
    }
    return out;
}

const alnum = (s) => (s.match(/[\p{L}\p{N}]/gu) || []).join("");

test("every stamped block range round-trips to its source", () => {
    const md = buildNodeRenderer();
    const src = fs.readFileSync(path.join(ROOT, "fixtures", "sample.md"), "utf8");
    const fm = stripFrontMatter(src);
    const html = md.render(fm.body, { lineOffset: fm.lineCount });
    const lines = src.split("\n");
    const els = stampedElements(html);
    assert.ok(els.length > 10, "fixture should stamp many blocks");
    for (const el of els) {
        assert.ok(el.end > el.start, `${el.tag} ${el.start}..${el.end}`);
        const slice = lines.slice(el.start, el.end).join("\n");
        assert.ok(slice.trim().length > 0, `${el.tag} slice empty at ${el.start}`);
        if (el.tag === "pre" && el.cls.includes("mermaid")) continue;
        if (el.tag === "ol" || el.tag === "ul") continue;
        const head = alnum(el.text).slice(0, 12);
        assert.ok(alnum(slice).includes(head), `${el.tag} at ${el.start}..${el.end}: "${head}" not in "${slice}"`);
    }
});

test("fence outputs carry their range on <pre>", () => {
    const md = buildNodeRenderer();
    for (const src of ["```js\nx\n```\n", "```mermaid\ngraph TD\n```\n", "```\nx\n```\n"]) {
        assert.match(md.render(src), /^<pre data-line="0" data-line-end="3"/, src);
    }
});

test("tight list items carry the range, hidden paragraphs don't", () => {
    const html = buildNodeRenderer().render("- a\n- b\n");
    assert.equal((html.match(/<li data-line="\d+" data-line-end="\d+">/g) || []).length, 2);
    assert.doesNotMatch(html, /<p data-line/);
});

test("task items inside footnotes keep data-line", () => {
    const html = buildNodeRenderer().render("a[^1]\n\n[^1]: note\n\n    - [ ] t\n");
    assert.match(html, /<li class="task-list-item[^"]*" data-line="\d+"/);
});

test("lists carry their own range", () => {
    const html = buildNodeRenderer().render("- a\n- b\n\n1. x\n2. y\n");
    assert.match(html, /<ul data-line="0" data-line-end="2"/);
    assert.match(html, /<ol data-line="3" data-line-end="5"/);
});

test("lists inside footnotes get no new range", () => {
    const html = buildNodeRenderer().render("a[^1]\n\n[^1]: note\n\n    - x\n    - y\n");
    assert.doesNotMatch(html, /<ul data-line/);
});

test("exact ranges with a front-matter offset", () => {
    const md = buildNodeRenderer();
    const r = (src) => md.render(src, { lineOffset: 3 });
    assert.match(r("para\nmore\n"), /<p data-line="3" data-line-end="5">/);
    assert.match(r("# H\n"), /<h1 data-line="3" data-line-end="4">/);
    assert.match(r("    code\n    more\n"), /^<pre data-line="3" data-line-end="5"/);
    assert.match(r("- item\n\n  ```\n  x\n  ```\n"), /<pre data-line="5" data-line-end="8"/);
    assert.match(r("> q\n>\n> ```\n> x\n> ```\n"), /<pre data-line="5" data-line-end="8"/);
    assert.match(r("a\n\n---\n\nb\n"), /<hr data-line="5" data-line-end="6"/);
    const dl = r("Term\n:   Def\n");
    assert.match(dl, /<dl data-line="3" data-line-end="5">/);
    assert.match(dl, /<dt data-line="3" data-line-end="4">/);
    assert.match(dl, /<dd data-line="4" data-line-end="5">/);
});

test("heading inside a footnote keeps data-line", () => {
    const html = buildNodeRenderer().render("a[^1]\n\n[^1]: note\n\n    # H\n");
    assert.match(html, /<h1 data-line="\d+" data-line-end="\d+">H<\/h1>/);
});

test("self-contained html block is wrapped with its range", () => {
    const html = buildNodeRenderer().render("<div>\n<b>x</b>\n</div>\n");
    assert.match(html, /^<div class="markee-html-block" data-line="0" data-line-end="3"><div>\n<b>x<\/b>\n<\/div>\n<\/div>/);
});

test("html block range honours the front-matter offset", () => {
    const html = buildNodeRenderer().render("<p>x</p>\n", { lineOffset: 4 });
    assert.match(html, /<div class="markee-html-block" data-line="4" data-line-end="5">/);
});

test("partial html block is not wrapped", () => {
    const html = buildNodeRenderer().render("<details>\n<summary>s</summary>\n\nbody\n\n</details>\n");
    assert.doesNotMatch(html, /markee-html-block/);
    assert.match(html, /<details>\n<summary>s<\/summary>/);
    assert.match(html, /<\/details>/);
});

test("isSelfContainedHtml", () => {
    assert.equal(isSelfContainedHtml("<div><p>a</p></div>"), true);
    assert.equal(isSelfContainedHtml("<div>\n<b>x</b>\n</div>\n"), true);
    assert.equal(isSelfContainedHtml("<p>a<br>b<img src=x></p>"), true);
    assert.equal(isSelfContainedHtml("<x/>"), false);
    assert.equal(isSelfContainedHtml("<DIV></div>"), true);
    assert.equal(isSelfContainedHtml("<!-- c --><div>x</div>"), true);
    assert.equal(isSelfContainedHtml("<!-- only a comment -->"), false);
    assert.equal(isSelfContainedHtml("<div><p>a</div>"), false);
    assert.equal(isSelfContainedHtml("<div>x"), false);
    assert.equal(isSelfContainedHtml("<b><i>x</b></i>"), false);
    assert.equal(isSelfContainedHtml("</div>"), false);
    assert.equal(isSelfContainedHtml("<details>\n<summary>s</summary>\n"), false);
});

test("a self-closed non-void tag is an open tag", () => {
    assert.equal(isSelfContainedHtml("<div/>"), false);
    assert.equal(isSelfContainedHtml("<div><span/></div>"), false);
    assert.equal(isSelfContainedHtml("<br/>"), true);
    assert.equal(isSelfContainedHtml("<img src=x />"), true);
    assert.equal(isSelfContainedHtml("<hr/>"), true);
    assert.equal(isSelfContainedHtml("<param name=a/>"), true);
    assert.equal(isSelfContainedHtml("<svg><path d=\"M0\"/></svg>"), true);
    assert.equal(isSelfContainedHtml("<math><mspace/></math>"), true);
    assert.equal(isSelfContainedHtml("<svg/>"), true);
});

test("a lone <div/> html block is not wrapped", () => {
    assert.doesNotMatch(buildNodeRenderer().render("<div/>\n"), /markee-html-block/);
});

test("<div/> opens a context: later html blocks are not wrapped inside it", () => {
    const html = buildNodeRenderer().render("<div/>\n\n<div>y</div>\n");
    assert.doesNotMatch(html, /markee-html-block/);
});

test("list inside a blockquote excludes the quote-only separator line", () => {
    const html = buildNodeRenderer().render("> - a\n> - b\n>\n> para\n");
    assert.match(html, /<ul data-line="0" data-line-end="2"/);
});

test("isSelfContainedHtml scales linearly on in-cap unterminated tags and rejects oversized input", () => {
    assertNearLinear((k) => "<a ".repeat(7500 * k), isSelfContainedHtml);
    assert.equal(isSelfContainedHtml("<a ".repeat(30000)), false);
    assert.equal(isSelfContainedHtml("<a href=x>y</a>"), true);
    assert.equal(isSelfContainedHtml("<div>" + "x".repeat(100001) + "</div>"), false);
});

test("html block inside a footnote is not wrapped", () => {
    const html = buildNodeRenderer().render("a[^1]\n\n[^1]: note\n\n    <div>x</div>\n");
    assert.doesNotMatch(html, /markee-html-block/);
});

test("self-contained html inside an open partial html context is not wrapped", () => {
    const md = buildNodeRenderer();
    const shapes = [
        "<p align=\"center\">\n\n<img src=\"logo.png\">\n\n</p>\n",
        "<details>\n\n<summary>More</summary>\n\nBody\n\n</details>\n",
        "<table>\n\n<tr><td>a</td></tr>\n\n</table>\n",
        "<ul>\n\n<li>a</li>\n\n</ul>\n"
    ];
    for (const src of shapes) assert.doesNotMatch(md.render(src), /markee-html-block/, src);
});

test("html wrapping resumes once the partial context closes", () => {
    const html = buildNodeRenderer().render("<div>x</div>\n\n<details>\n\n<summary>s</summary>\n\n</details>\n\n<div>y</div>\n");
    const wraps = html.match(/<div class="markee-html-block"[^>]*><div>[xy]<\/div>/g) || [];
    assert.equal(wraps.length, 2, html);
    assert.doesNotMatch(html, /markee-html-block[^>]*><summary>/);
});

test("a stray closing tag doesn't poison later wrapping", () => {
    const html = buildNodeRenderer().render("</div>\n\n<div>y</div>\n");
    assert.match(html, /<div class="markee-html-block"[^>]*><div>y<\/div>/);
});

test("a partial html context closed by its markdown container frees later blocks", () => {
    const html = buildNodeRenderer().render("> <div>\n\npara\n\n<div>y</div>\n");
    assert.match(html, /<div class="markee-html-block"[^>]*><div>y<\/div>/);
});

test("an over-cap html block stops wrapping for the rest of the document", () => {
    const big = "<table>" + "x".repeat(100001) + "\n";
    const html = buildNodeRenderer().render(big + "\n<div>y</div>\n");
    assert.ok(!html.includes("markee-html-block"), "a block after the over-cap one was wrapped");
});

// Every stamp render-core emits carries env.stampKey; app.js drops data-line /
// data-line-end from any element without it, so raw HTML can't forge a range.
function openTags(html) {
    return html.match(/<[a-zA-Z][^>]*>/g) || [];
}

test("every render-core stamp carries the render's stamp key", () => {
    const md = buildNodeRenderer();
    const src = "# H\n\npara\n\n- a\n- b\n\n> q\n\n```js\nx\n```\n\n    code\n\n<div>raw</div>\n\n---\n\n| a |\n|---|\n| 1 |\n\nTerm\n:   Def\n";
    const tags = openTags(md.render(src, { stampKey: "k1" })).filter((t) => /data-line=/.test(t));
    assert.ok(tags.length > 10, tags.join("\n"));
    for (const t of tags) assert.match(t, /data-markee-stamp="k1"/, t);
});

test("no stamp key, no stamp attribute (Node snapshot stays put)", () => {
    assert.doesNotMatch(buildNodeRenderer().render("# H\n\n<div>x</div>\n"), /data-markee-stamp/);
});

test("author-written stamps never carry the key", () => {
    const md = buildNodeRenderer();
    const forged = [
        "<div><p data-line=\"0\" data-line-end=\"99\">x</p></div>\n",
        "<details>\n\n<p data-line=\"0\" data-line-end=\"99\">x</p>\n\n</details>\n",
        "<p data-line=\"0\" data-line-end=\"99\" data-markee-stamp=\"guess\">x</p>\n"
    ];
    for (const src of forged) {
        const p = openTags(md.render(src, { stampKey: "k1" })).find((t) => /^<p /.test(t));
        assert.doesNotMatch(p, /data-markee-stamp="k1"/, src);
    }
});

test("markdown-it-attrs can't set stamp attributes", () => {
    const html = buildNodeRenderer().render("a *x*{data-line=0 data-line-end=99 data-markee-stamp=k1 data-ok=1}\n", { stampKey: "k1" });
    const em = openTags(html).find((t) => /^<em/.test(t));
    assert.doesNotMatch(em, /data-line|data-markee-stamp/);
    assert.match(em, /data-ok="1"/);
});

const { sliceLines } = require(path.join(ROOT, "Resources", "web", "quick-edit-core.js"));

// Every stamped element's presented range (what Quick Edit would open, after
// sliceLines' trim) lies within its nearest stamped ancestor's.
function assertContained(source) {
    const md = buildNodeRenderer();
    const fm = stripFrontMatter(source);
    const html = md.render(fm.body, { lineOffset: fm.lineCount });
    const shown = (el) => (sliceLines(source, el.start, el.end) || { end: el.end }).end;
    for (const el of stampedElements(html)) {
        if (!el.parent) continue;
        const where = `${el.tag} [${el.start},${el.end}) in ${el.parent.tag} [${el.parent.start},${el.parent.end})`;
        assert.ok(el.start >= el.parent.start, where);
        assert.ok(el.end <= el.parent.end, where);
        assert.ok(shown(el) <= shown(el.parent), where);
    }
}

test("stamped ranges nest within their stamped ancestors", () => {
    assertContained(fs.readFileSync(path.join(ROOT, "fixtures", "sample.md"), "utf8"));
    for (const src of [
        "> - a\n>   > q\n>   >\n\nx\n",
        "> - a\n> - b\n>\n> c\n",
        "- a\n\n  b\n\n- c\n\npara\n",
        "> > - a\n> >\n> > b\n",
        "1. x\n\n   > q\n   >\n\n2. y\n"
    ]) assertContained(src);
});

test("a list keeps its nested quote's empty line; an item drops its own quote's", () => {
    const md = buildNodeRenderer();
    const nested = md.render("> - a\n>   > q\n>   >\n\nx\n");
    assert.match(nested, /<ul data-line="0" data-line-end="3"/);
    assert.match(nested, /<li data-line="0" data-line-end="3"/);
    const sibling = md.render("> - a\n> - b\n>\n> c\n");
    assert.match(sibling, /<li data-line="1" data-line-end="2"/);
});

test("many open tags between paragraphs scale linearly", () => {
    const md = buildNodeRenderer();
    const src = (k) => "<span>\n\npara\n\n".repeat(2500 * k) + "<div>y</div>\n";
    assertNearLinear(src, (s) => md.render(s));
    const html = md.render(src(4));
    assert.ok(!html.includes("markee-html-block"));
});

function buildHighlightingRenderer() {
    const real = require(path.join(ROOT, "Resources", "web", "vendor", "highlight", "highlight.min.js"));
    const calls = { auto: 0 };
    const hljs = {
        getLanguage: (l) => real.getLanguage(l),
        highlight: (s, o) => real.highlight(s, o),
        highlightAuto: (s) => { calls.auto++; return real.highlightAuto(s); }
    };
    const md = createRenderer({
        markdownit: require(path.join(VENDOR, "markdown-it.min.js")),
        hljs
    });
    return { md, calls };
}

test("a fence naming an unknown language renders as escaped plain text", () => {
    const { md, calls } = buildHighlightingRenderer();
    const html = md.render("```dot\ndigraph G { a -> b; b -> c [label=\"x\"]; }\n```\n");
    assert.equal(calls.auto, 0);
    assert.ok(!html.includes("hljs-"), html);
    assert.match(html, /<pre data-line="0" data-line-end="3" class="hljs"><code>digraph G \{ a -&gt; b; b -&gt; c \[label=&quot;x&quot;\]; \}\n<\/code><\/pre>/);
});

test("a known-language fence still highlights", () => {
    const { md } = buildHighlightingRenderer();
    assert.match(md.render("```js\nconst a = 1;\n```\n"), /<code class="language-js"><span class="hljs-keyword">const<\/span>/);
});

test("a large unlabeled fence skips auto-detection", () => {
    const { md, calls } = buildHighlightingRenderer();
    const body = "2026-12-08 12:00:00 INFO worker=1 processed id=42 status=ok\n".repeat(5000);
    const html = md.render("```\n" + body + "```\n");
    assert.equal(calls.auto, 0);
    assert.ok(!html.includes("hljs-"));
    assert.match(html, /^<pre data-line="0" data-line-end="5002" class="hljs"><code>2026-12-08/);
});

test("an unlabeled fence over the line cap skips auto-detection even when short", () => {
    const over = buildHighlightingRenderer();
    over.md.render("```\n" + "x\n".repeat(501) + "```\n");
    assert.equal(over.calls.auto, 0);
    const at = buildHighlightingRenderer();
    at.md.render("```\n" + "x\n".repeat(500) + "```\n");
    assert.equal(at.calls.auto, 1);
});

test("unlabeled fence auto-detection is memoized across renders", () => {
    const { md, calls } = buildHighlightingRenderer();
    const src = "```\nfunction f(x) { return x + 1; }\n```\n";
    const first = md.render(src);
    const second = md.render(src);
    assert.equal(calls.auto, 1);
    assert.equal(first, second);
    assert.ok(first.includes("hljs-"));
});

// ---- math tokenizer ---------------------------------------------------------
// Math is captured before inline Markdown parsing, so KaTeX gets the TeX the
// author wrote. Each entry: [tag, kind, tex] in document order.
function mathOf(html) {
    return [...html.matchAll(/<(span|div) class="math-(inline|display)"[^>]*>([^<]*)<\/\1>/g)]
        .map((m) => [m[1], m[2], decodeEntities(m[3])]);
}
const renderMath = (src, env) => buildNodeRenderer().render(src, env);

test("math: TeX reaches KaTeX verbatim (escapes, emphasis, typographer)", () => {
    const cases = {
        "$a*b*c$": "a*b*c",
        "$a_1 * b_2$": "a_1 * b_2",
        "$a_b_c$": "a_b_c",
        "$\\{x\\}$": "\\{x\\}",
        "$x = 50\\%$": "x = 50\\%",
        "$f'(x)$": "f'(x)",
        "$a -- b$": "a -- b",
        "$a \\$ b$": "a \\$ b",
        "$\\\\$": "\\\\"
    };
    for (const [src, tex] of Object.entries(cases)) {
        assert.deepEqual(mathOf(renderMath(src + "\n")), [["span", "inline", tex]], src);
    }
    const aligned = "$$\\begin{aligned} a &= b \\\\ c &= d \\end{aligned}$$";
    assert.deepEqual(mathOf(renderMath(aligned + "\n")),
        [["div", "display", "\\begin{aligned} a &= b \\\\ c &= d \\end{aligned}"]]);
});

test("math: TeX content is HTML-escaped", () => {
    const html = renderMath("$a<b & c>d$ and $\"q\"$\n");
    assert.match(html, /<span class="math-inline">a&lt;b &amp; c&gt;d<\/span>/);
    assert.deepEqual(mathOf(html).map((m) => m[2]), ["a<b & c>d", "\"q\""]);
});

test("math: double-backslash delimiters work, single-backslash stay escapes", () => {
    assert.deepEqual(mathOf(renderMath("\\\\(x^2\\\\) and \\\\[y\\\\]\n")),
        [["span", "inline", "x^2"], ["span", "display", "y"]]);
    assert.match(renderMath("\\\\(x\\\\) \\\\[y\\\\] $z$ $$w$$\n"),
        /<span class="math-inline" data-math-delim="paren">x<\/span> <span class="math-display" data-math-delim="bracket">y<\/span> <span class="math-inline">z<\/span> <span class="math-display">w<\/span>/);
    assert.equal(renderMath("\\(x\\) and \\[y\\]\n"),
        "<p data-line=\"0\" data-line-end=\"1\">(x) and [y]</p>\n");
});

test("math: dollar rules (whitespace, money, escapes)", () => {
    const none = ["$ x $", "$x $", "$ x$", "$2x$", "$x$5", "\\$x\\$", "costs \\$5 and \\$x\\$", "a $ b", "$$", "$$$$"];
    for (const src of none) assert.deepEqual(mathOf(renderMath(src + "\n")), [], src);
    assert.match(renderMath("\\$x\\$\n"), /<p[^>]*>\$x\$<\/p>/);
    assert.deepEqual(mathOf(renderMath("It costs $5 when $x$ is small\n")), [["span", "inline", "x"]]);
    assert.match(renderMath("It costs $5 when $x$ is small\n"), /It costs \$5 when <span class="math-inline">x<\/span> is small/);
    assert.deepEqual(mathOf(renderMath("$x$, $y$.\n")), [["span", "inline", "x"], ["span", "inline", "y"]]);
});

// The rules util.js's maskCurrencyDollars enforced before KaTeX auto-render:
// a `$` followed by an ASCII digit is money; `$$` pairs regardless.
test("math: currency sentences keep today's math/non-math outcome", () => {
    assert.deepEqual(mathOf(renderMath("peak need is ~$127k, Prolific ~$350M\n")), []);
    assert.deepEqual(mathOf(renderMath("paid $100/hour\n")), []);
    assert.deepEqual(mathOf(renderMath("Inline: $a^2 + b^2 = c^2$.\n")), [["span", "inline", "a^2 + b^2 = c^2"]]);
    assert.deepEqual(mathOf(renderMath("no dollars here\n")), []);
    assert.equal(renderMath(""), "");
    assert.deepEqual(mathOf(renderMath("$$5 + 5$$\n")), [["div", "display", "5 + 5"]]);
    assert.deepEqual(mathOf(renderMath("$$\n1 + 2\n$$\n")), [["div", "display", "\n1 + 2\n"]]);
    assert.deepEqual(mathOf(renderMath("between $5 and $10 there is $x$\n")), [["span", "inline", "x"]]);
});

test("math: nothing inside code spans, fences or raw HTML", () => {
    assert.match(renderMath("`$x$` and `a $ b`\n"), /<code>\$x\$<\/code> and <code>a \$ b<\/code>/);
    assert.deepEqual(mathOf(renderMath("```\n$x$\n$$\ny\n$$\n```\n")), []);
    assert.deepEqual(mathOf(renderMath("    $x$\n")), []);
    assert.deepEqual(mathOf(renderMath("<div>$x$</div>\n")), []);
    assert.deepEqual(mathOf(renderMath("a <span title=\"$x$\">b</span>\n")), []);
});

test("math: links, headings and emphasis around math", () => {
    assert.match(renderMath("[$x$](u)\n"), /<a href="u"><span class="math-inline">x<\/span><\/a>/);
    assert.match(renderMath("*a $b*c$ d*\n"), /<em>a <span class="math-inline">b\*c<\/span> d<\/em>/);
    assert.match(renderMath("## Area $x^2$\n"), /<h2[^>]*>Area <span class="math-inline">x\^2<\/span><\/h2>/);
});

// A `$` that opens math must not pair with a closer past a construct that
// starts after it: the code span, link or tag wins, as it did before math was
// tokenized (auto-render only matched within one text node, never in code).
test("math: code spans, links, tags and emphasis started after an opener win", () => {
    const cases = [
        ["[$a](x) and $b$\n", /<a href="x">\$a<\/a> and <span class="math-inline">b<\/span>/, ["b"]],
        ["Price: [US$](x) costs $b$\n", /<a href="x">US\$<\/a> costs <span class="math-inline">b<\/span>/, ["b"]],
        ["See $HOME then [docs](http://x/a$b).\n", /See \$HOME then <a href="http:\/\/x\/a\$b">docs<\/a>\./, []],
        ["Add it to $PATH (see `$PATH`).\n", /Add it to \$PATH \(see <code>\$PATH<\/code>\)\./, []],
        ["Use $HOME or `${HOME}` here\n", /Use \$HOME or <code>\$\{HOME\}<\/code> here/, []],
        ["**$x** and y$\n", /<strong>\$x<\/strong> and y\$/, []],
        ["Mail $me <a@b.co> or $x$\n", /\$me <a href="mailto:a@b.co">a@b.co<\/a> or <span class="math-inline">x<\/span>/, ["x"]],
        ["Go $to <https://e.x/$> now\n", /\$to <a href="https:\/\/e.x\/\$">https:\/\/e.x\/\$<\/a> now/, []],
        ["Tag $a <b>bold$</b>\n", /\$a <b>bold\$<\/b>/, []],
        ["See $HOME then [docs][d] and $b$\n\n[d]: http://x\n", /See \$HOME then <a href="http:\/\/x">docs<\/a> and <span class="math-inline">b<\/span>/, ["b"]],
        ["See $HOME then [docs] and $b$\n\n[docs]: http://x\n", /See \$HOME then <a href="http:\/\/x">docs<\/a> and <span class="math-inline">b<\/span>/, ["b"]],
        ["See $HOME then [docs][] and $b$\n\n[docs]: http://x\n", /See \$HOME then <a href="http:\/\/x">docs<\/a> and <span class="math-inline">b<\/span>/, ["b"]]
    ];
    for (const [src, re, tex] of cases) {
        const html = renderMath(src);
        assert.match(html, re, src);
        assert.deepEqual(mathOf(html).map((m) => m[2]), tex, src);
    }
    // A defined footnote and a resolving wiki-link win; unresolved ones are TeX.
    const fn = renderMath("$x[^1] and y$\n\n[^1]: n\n");
    assert.match(fn, /\$x<sup class="footnote-ref">/);
    assert.deepEqual(mathOf(fn), []);
    const env = { wikiIndex: { note: "markee-doc://doc/Note.md" } };
    for (const link of ["[[Note]]", "[[note#Intro|n]]"]) {
        const html = renderMath("$HOME in " + link + " costs y$\n", env);
        assert.match(html, /\$HOME in <a href="markee-doc:\/\/doc\/Note\.md(#intro)?" class="markee-wikilink">/, link);
        assert.deepEqual(mathOf(html), [], link);
    }
    assert.deepEqual(mathOf(renderMath("$HOME in [[Missing]] costs y$\n", env)).map((m) => m[2]),
        ["HOME in [[Missing]] costs y"]);
});

test("math: brackets, angle brackets and intraword emphasis inside TeX stay math", () => {
    const cases = {
        "$x \\in [0,1]$": "x \\in [0,1]",
        "$\\sqrt[3]{x}$": "\\sqrt[3]{x}",
        "$a[i][j]$": "a[i][j]",
        "$(0,1]$": "(0,1]",
        "$a<b, c>d$": "a<b, c>d",
        "$a < b > c$": "a < b > c",
        "*a* then $x* + y$": "x* + y",
        "*Let $x^* \\in X$ hold*": "x^* \\in X",
        "$a[i][j]$ and [i]\n\n[k]: http://x": "a[i][j]",
        "$\\mathbb{Z}[[x]]$": "\\mathbb{Z}[[x]]",
        "$a[^b]$ and [^c]\n\n[^c]: n": "a[^b]"
    };
    for (const [src, tex] of Object.entries(cases)) {
        assert.deepEqual(mathOf(renderMath(src + "\n")).map((m) => m[2]), [tex], src);
    }
    assert.match(renderMath("[see $x_{[0]}$](u)\n"),
        /<a href="u">see <span class="math-inline">x_\{\[0\]\}<\/span><\/a>/);
});

test("math: display math inside a paragraph is a span, never a div", () => {
    const html = renderMath("text\n$$\nx\n$$\n");
    assert.equal(html, "<p data-line=\"0\" data-line-end=\"4\">text\n<span class=\"math-display\">\nx\n</span></p>\n");
    assert.deepEqual(mathOf(renderMath("a $$x$$ b\n")), [["span", "display", "x"]]);
    assert.deepEqual(mathOf(renderMath("$$a$$ and $$b$$\n")), [["span", "display", "a"], ["span", "display", "b"]]);
    for (const src of ["- a $$x$$\n", "> q \\\\[x\\\\]\n", "| $$x$$ |\n|---|\n"]) {
        assert.doesNotMatch(renderMath(src), /<div/, src);
    }
});

test("math: a $$ block is a stamped div", () => {
    assert.equal(renderMath("$$\nx\n$$\n", { lineOffset: 2 }),
        "<div class=\"math-display\" data-line=\"2\" data-line-end=\"5\">\nx\n</div>\n");
    assert.match(renderMath("$$x$$\n\npara\n"), /^<div class="math-display" data-line="0" data-line-end="1">x<\/div>\n<p data-line="2"/);
    assert.match(renderMath("$$\nx\n$$\n", { stampKey: "K" }), /data-markee-stamp="K"/);
});

test("math: $$ blocks in quotes and lists drop the container prefix", () => {
    assert.deepEqual(mathOf(renderMath("> $$\n> a \\\\ b\n> $$\n")), [["div", "display", "\na \\\\ b\n"]]);
    assert.deepEqual(mathOf(renderMath("- item\n\n  $$\n  x\n  $$\n")), [["div", "display", "\nx\n"]]);
    for (const src of [
        "> $$\n> a\n> $$\n",
        "- item\n\n  $$\n  x\n  $$\n\n- next\n",
        "> - a\n>\n>   $$\n>   x\n>   $$\n",
        "intro\n\n$$\nx\n$$\nafter\n"
    ]) assertContained(src);
});

test("math: an unclosed or trailing-text $$ is not a block", () => {
    assert.equal(renderMath("$$\nx\n\ny\n"), "<p data-line=\"0\" data-line-end=\"2\">$$\nx</p>\n<p data-line=\"3\" data-line-end=\"4\">y</p>\n");
    assert.deepEqual(mathOf(renderMath("$$x$$ tail\n")), [["span", "display", "x"]]);
    assert.doesNotMatch(renderMath("$$x$$ tail\n"), /<div/);
});

test("math: unclosed openers scale linearly", () => {
    const md = buildNodeRenderer();
    for (const unit of ["$a ", "\\\\(a ", "\\\\[a ", "$$a\n\n"]) {
        assertNearLinear((k) => unit.repeat(5000 * k), (s) => md.render(s));
    }
    // Every opener's closer lies past a construct that wins over it: the
    // construct must be found once, not rescanned per opener.
    for (const tail of ["`c` b$", "[l](u) b$", "<a@b.co> b$", "**z** b$", "[r] b$\n\n[r]: u", "[^1] b$\n\n[^1]: n"]) {
        assertNearLinear((k) => "**" + "$a ".repeat(5000 * k) + tail, (s) => md.render(s));
    }
    const wiki = { wikiIndex: { note: "u" } };
    assertNearLinear((k) => "$a ".repeat(5000 * k) + "[[Note]] b$", (s) => md.render(s, wiki));
    assertNearLinear((k) => "$a [[x ".repeat(5000 * k) + "b$", (s) => md.render(s, wiki));
    // Inside link-label scanning each opener looks for a `]` before its closer.
    assertNearLinear((k) => "[" + "$a ".repeat(5000 * k) + "] b$", (s) => md.render(s));
    assertNearLinear((k) => "[".repeat(5000 * k) + "$a b$", (s) => md.render(s));
    // One unclosed `$$` line followed by a long paragraph: each continuation
    // line must be searched once, not to the end of the document.
    assertNearLinear((k) => "$$a\n" + "b\n".repeat(50000 * k), (s) => md.render(s));
});

test("math: many closed display spans scale linearly", () => {
    const md = buildNodeRenderer();
    assertNearLinear((k) => "$$a ".repeat(5000 * k), (s) => md.render(s));
});
