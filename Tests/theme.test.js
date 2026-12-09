// Run with: node --test Tests/theme.test.js
// Pins the rendered page's accessibility rules in theme.css / template.html /
// app.js. Screen light/dark contrast is measured in WebKit by
// ThemeContrastTests.swift; Increase Contrast and print ratios are computed here.

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const WEB = path.join(__dirname, "..", "Resources", "web");
const read = (f) => fs.readFileSync(path.join(WEB, f), "utf8");

// Flat list of style rules: { media: [conditions…], selectors: [...], body, index }.
function parseCSS(src) {
    src = src.replace(/\/\*[\s\S]*?\*\//g, "");
    const rules = [];
    let i = 0;
    function block(media) {
        while (i < src.length) {
            const open = src.indexOf("{", i);
            const close = src.indexOf("}", i);
            if (close !== -1 && (open === -1 || close < open)) { i = close + 1; return; }
            if (open === -1) { i = src.length; return; }
            const prelude = src.slice(i, open).trim();
            i = open + 1;
            if (prelude.startsWith("@media")) {
                block(media.concat(prelude.slice(6).trim()));
            } else {
                const end = src.indexOf("}", i);
                rules.push({
                    media,
                    selectors: prelude.split(",").map((s) => s.trim()),
                    body: src.slice(i, end).replace(/\s+/g, " ").trim(),
                    index: rules.length
                });
                i = end + 1;
            }
        }
    }
    block([]);
    return rules;
}

const rules = parseCSS(read("theme.css"));
const ruleFor = (selector, pred = () => true) =>
    rules.find((r) => r.selectors.includes(selector) && pred(r));

function customProps(body) {
    const props = {};
    for (const m of body.matchAll(/(--[\w-]+):\s*((?:"[^"]*"|[^;"])+);/g)) props[m[1]] = m[2].trim();
    return props;
}

const hexRGB = (hex) => {
    const m = /^#([0-9a-f]{6})$/i.exec(hex);
    assert.ok(m, `${hex} is a 6-digit hex colour`);
    return [0, 2, 4].map((i) => parseInt(m[1].slice(i, i + 2), 16));
};
// color-mix(in srgb, A p%, B): a straight mix of gamma-encoded sRGB channels.
const mixSRGB = (a, b, p) => a.map((c, i) => c * p + b[i] * (1 - p));
const luminance = (rgb) => {
    const [r, g, b] = rgb.map((c) => {
        c /= 255;
        return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
    });
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};
const contrast = (x, y) => {
    const [hi, lo] = [luminance(x), luminance(y)].sort((p, q) => q - p);
    return (hi + 0.05) / (lo + 0.05);
};

const lightTokens = () => customProps(rules.find((r) => !r.media.length && r.selectors.includes(":root")).body);
const osDarkTokens = () => customProps(rules.find((r) => r.selectors.includes(":root:not([data-theme])") &&
    r.media.some((m) => /prefers-color-scheme:\s*dark/.test(m))).body);
const forcedDarkTokens = () => customProps(ruleFor(':root[data-theme="dark"]', (r) => /--/.test(r.body)).body);

test("keyboard focus is visible on task checkboxes, Copy buttons and heading anchors", () => {
    for (const sel of [".task-list-item-checkbox:focus-visible",
        ".markee-code-copy:focus-visible", ".markee-heading-anchor:focus-visible"]) {
        const r = ruleFor(sel, (r) => /outline:/.test(r.body));
        assert.ok(r, `${sel} has an outline rule`);
        assert.match(r.body, /outline: 2px solid var\(--accent\)/, sel);
        assert.match(r.body, /outline-offset: 2px/, sel);
    }
    for (const sel of ["pre.hljs:focus-within .markee-code-copy",
        ".markee-code-copy:focus-visible", ".markee-heading-anchor:focus-visible"]) {
        const r = ruleFor(sel, (r) => /opacity: 1/.test(r.body));
        assert.ok(r, `${sel} becomes opaque`);
    }
});

test("no undefined --muted token (broken wiki-links use the theme's --fg-muted)", () => {
    assert.doesNotMatch(read("theme.css"), /var\(--muted\b/);
    const r = ruleFor(".markee-wikilink-broken");
    assert.match(r.body, /color: var\(--fg-muted\)/);
});

test("reduced motion turns off transitions and animations", () => {
    const r = rules.find((r) => r.media.some((m) => /prefers-reduced-motion:\s*reduce/.test(m)));
    assert.ok(r, "a prefers-reduced-motion: reduce block exists");
    assert.match(r.body, /transition: none !important/);
    assert.match(r.body, /animation: none !important/);
    assert.match(r.body, /scroll-behavior: auto !important/);
});

test("the OS-dark and forced-dark token blocks declare identical custom properties", () => {
    const os = osDarkTokens();
    assert.ok(Object.keys(os).length > 10, "OS-dark tokens found");
    assert.deepEqual(os, forcedDarkTokens());
});

test("increased contrast meets WCAG AAA for dim text and 3:1 for dividers in light and dark", () => {
    const r = rules.find((r) => r.media.some((m) => /prefers-contrast:\s*more/.test(m)) && /--fg-muted:/.test(r.body));
    const more = customProps(r.body);
    const pct = (name) => {
        const m = /^color-mix\(in srgb, var\(--fg\) (\d+)%, var\(--surface\)\)$/.exec(more[name]);
        assert.ok(m, `${name} mixes --fg into --surface: ${more[name]}`);
        return Number(m[1]) / 100;
    };
    assert.equal(more["--fg-dim"], "var(--fg-muted)");
    for (const [theme, t] of [["light", lightTokens()], ["dark", osDarkTokens()]]) {
        const fg = hexRGB(t["--fg"]);
        const surface = hexRGB(t["--surface"]);
        const muted = contrast(mixSRGB(fg, surface, pct("--fg-muted")), surface);
        const divider = contrast(mixSRGB(fg, surface, pct("--divider-mid")), surface);
        assert.ok(muted >= 7, `${theme} --fg-muted ${muted.toFixed(2)}:1`);
        assert.ok(divider >= 3, `${theme} --divider-mid ${divider.toFixed(2)}:1`);
    }
});

test("print text tokens meet WCAG AA on the print surface", () => {
    const print = customProps(rules.find((r) => r.media.some((m) => /^print/.test(m)) &&
        r.selectors.includes(":root")).body);
    const surface = hexRGB(print["--surface"]);
    for (const name of ["--fg", "--fg-strong", "--fg-muted", "--fg-dim", "--accent", "--code-fg", "--hl-com"]) {
        const ratio = contrast(hexRGB(print[name]), surface);
        assert.ok(ratio >= 4.5, `print ${name} ${ratio.toFixed(2)}:1`);
    }
});

test("increased contrast strengthens dim text and hairlines in light and dark, screen only", () => {
    const more = rules.filter((r) => r.media.some((m) => /prefers-contrast:\s*more/.test(m)));
    assert.ok(more.length, "a prefers-contrast: more block exists");
    for (const r of more) assert.ok(r.media.some((m) => /\bscreen\b/.test(m)), "screen-scoped");
    const tokens = more.find((r) => /--fg-dim:/.test(r.body) && /--hairline:/.test(r.body));
    assert.ok(tokens, "raises --fg-dim and --hairline");
    // Must outrank both dark token blocks, which are (0,2,0) selectors.
    assert.ok(tokens.selectors.includes(":root:not([data-theme])"), tokens.selectors);
    assert.ok(tokens.selectors.includes(":root[data-theme]"), tokens.selectors);
    const lastDark = Math.max(...rules.filter((r) =>
        r.selectors.includes(':root[data-theme="dark"]') ||
        r.selectors.includes(":root:not([data-theme])") && r.media.some((m) => /dark/.test(m))
    ).map((r) => r.index));
    assert.ok(tokens.index > lastDark, "placed after the dark token blocks");
    const firstPrint = rules.find((r) => r.media.some((m) => /^print/.test(m))).index;
    assert.ok(tokens.index < firstPrint, "placed before the print block");
});

test("the toast is a polite live region", () => {
    const tag = read("template.html").match(/<div id="toast"[^>]*>/)[0];
    assert.match(tag, /role="status"/);
    assert.match(tag, /aria-live="polite"/);
});

test("app.js scrolls through util.scrollBehavior so reduced motion is honoured per call", () => {
    const js = read("app.js");
    assert.doesNotMatch(js, /behavior:\s*["'`]smooth["'`]/);
    assert.match(js, /const scrollBehavior = \(\) => window\.markeeUtil\.scrollBehavior\(/);
    const calls = [...js.matchAll(/(?:\.(?:scrollIntoView|scrollTo)\(|\.scrollIntoView\.call\([^,]+,\s*)\{[^}]*\}/g)].map((m) => m[0]);
    assert.ok(calls.length >= 2, `found ${calls.length} options-object scroll calls`);
    for (const call of calls) assert.match(call, /behavior: scrollBehavior\(\)/, call);
});
