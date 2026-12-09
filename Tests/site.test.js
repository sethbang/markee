// Run with: node --test Tests/site.test.js
// Pins the landing site's (site/) headers, image loading hints, social
// metadata and copy against the files and code they describe.

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const ROOT = path.join(__dirname, "..");
const SITE = path.join(ROOT, "site");
const read = (rel) => fs.readFileSync(path.join(ROOT, rel), "utf8");
const htmlPages = () => fs.readdirSync(SITE).filter((f) => f.endsWith(".html"));

function headerBlocks() {
    const blocks = {};
    let current = null;
    for (const line of read("site/_headers").split("\n")) {
        if (!line.trim() || line.trim().startsWith("#")) continue;
        if (/^\S/.test(line)) blocks[(current = line.trim())] = [];
        else blocks[current].push(line.trim());
    }
    return blocks;
}

function pngSize(rel) {
    const buf = fs.readFileSync(path.join(ROOT, rel));
    return { width: buf.readUInt32BE(16), height: buf.readUInt32BE(20) };
}

const isHashed = (name) => /[.-][0-9a-f]{8,}\./i.test(name);

test("asset Cache-Control detaches the /* header and is immutable only for hashed names", () => {
    const blocks = headerBlocks();
    for (const [route, dir] of [["/img/*", "site/img"], ["/fonts/*", "site/fonts"]]) {
        const lines = blocks[route];
        assert.ok(lines, `${route} block exists`);
        const detach = lines.indexOf("! Cache-Control");
        const set = lines.findIndex((l) => /^Cache-Control:/.test(l));
        assert.ok(detach !== -1, `${route} detaches the inherited Cache-Control`);
        assert.ok(set > detach, `${route} sets its own Cache-Control after detaching`);
        const served = fs.readdirSync(path.join(ROOT, dir)).filter((f) => !f.endsWith(".afdesign"));
        if (!served.every(isHashed)) {
            assert.doesNotMatch(lines[set], /immutable/, `${route} has unhashed names, so no immutable`);
        }
        assert.match(lines[set], /max-age=\d{6,}/, `${route} keeps a long max-age`);
    }
});

test("hero image is high priority; images below it load lazily", () => {
    const html = read("site/index.html");
    const imgs = [...html.matchAll(/<img\b[^>]*>/g)].map((m) => m[0]);
    const hero = imgs.find((i) => /img\/window-/.test(i));
    assert.ok(hero, "hero image found");
    assert.match(hero, /fetchpriority="high"/);
    assert.doesNotMatch(hero, /loading="lazy"/);
    const below = imgs.slice(imgs.indexOf(hero) + 1);
    assert.ok(below.length >= 5, `found ${below.length} below-the-fold images`);
    for (const img of below) {
        assert.match(img, /loading="lazy"/, img);
        assert.match(img, /decoding="async"/, img);
    }
});

test("site's editor count matches EditorLauncher.candidates", () => {
    const swift = read("Sources/Markee/EditorLauncher.swift");
    const m = /static let candidates: \[String\] = \[([^\]]+)\]/.exec(swift);
    assert.ok(m, "candidates list found");
    const count = m[1].split(",").filter((s) => s.trim()).length;
    const words = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"];
    const html = read("site/index.html");
    const claim = /Auto-detects (\w+) editors/.exec(html);
    assert.ok(claim, "editor-count claim found");
    assert.equal(claim[1], words[count]);
});

test("social metadata is complete and matches the og:image file", () => {
    const html = read("site/index.html");
    const meta = (prop) => {
        const m = new RegExp(`<meta property="${prop}" content="([^"]*)">`).exec(html);
        return m && m[1];
    };
    assert.equal(meta("og:type"), "website");
    assert.match(html, /<link rel="canonical" href="https:\/\/markee\.sbang\.dev\/">/);
    assert.equal(meta("og:url"), "https://markee.sbang.dev/");
    const image = meta("og:image");
    assert.ok(image && image.startsWith("https://markee.sbang.dev/img/"), "og:image set");
    const size = pngSize("site/" + image.replace("https://markee.sbang.dev/", ""));
    assert.equal(Number(meta("og:image:width")), size.width);
    assert.equal(Number(meta("og:image:height")), size.height);
    assert.ok((meta("og:image:alt") || "").length > 10, "og:image:alt set");
});

test("no page or SVG uses inline styles, so the CSP needs no 'unsafe-inline'", () => {
    for (const page of htmlPages()) {
        const html = read("site/" + page);
        assert.doesNotMatch(html, /\sstyle\s*=/i, `${page} has an inline style attribute`);
        assert.doesNotMatch(html, /<style\b/i, `${page} has a <style> element`);
    }
    const walk = (dir) => fs.readdirSync(path.join(SITE, dir), { withFileTypes: true }).flatMap((e) =>
        e.isDirectory() ? walk(path.join(dir, e.name)) : [path.join(dir, e.name)]);
    const svgs = walk("").filter((f) => f.endsWith(".svg"));
    assert.ok(svgs.length > 0, "site has SVG files to check");
    for (const svg of svgs) {
        const text = read(path.join("site", svg));
        assert.doesNotMatch(text, /\sstyle\s*=/i, `${svg} has an inline style attribute`);
        assert.doesNotMatch(text, /<style\b/i, `${svg} has a <style> element`);
    }
    const csp = headerBlocks()["/*"].find((l) => l.startsWith("Content-Security-Policy:"));
    const styleSrc = /style-src ([^;]*)/.exec(csp)[1];
    assert.doesNotMatch(styleSrc, /'unsafe-inline'/);
});
