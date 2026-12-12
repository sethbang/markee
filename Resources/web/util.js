// Pure utility functions shared between the in-browser renderer and Node tests.
// UMD-ish: exposes `window.markeeUtil` in the browser, `module.exports` in Node.

(function (root, factory) {
    if (typeof module !== "undefined" && module.exports) {
        module.exports = factory();
    } else {
        root.markeeUtil = factory();
    }
})(typeof self !== "undefined" ? self : (typeof globalThis !== "undefined" ? globalThis : this), function () {
    "use strict";

    /**
     * Slug a heading-text string into an html-id-safe form. Unicode letters and
     * digits are kept (CJK headings don't all collapse to "section", "café"
     * stays "café").
     *
     * `used` (optional Map) de-duplicates across calls: a repeat gets the first
     * free `-N` suffix, never one already emitted — or pre-registered, which is
     * how explicit `{#id}` anchors are kept unique (`used.set(id, 1)`).
     */
    function slugify(text, used) {
        const base = String(text)
            .toLowerCase()
            .replace(/[^\p{L}\p{N}\s_-]/gu, "")
            .trim()
            .replace(/\s+/g, "-") || "section";
        if (!used) return base;
        if (!used.has(base)) { used.set(base, 1); return base; }
        let n = used.get(base);
        let slug;
        do { slug = `${base}-${n}`; n++; } while (used.has(slug));
        used.set(base, n);
        used.set(slug, 1);
        return slug;
    }

    /**
     * Given an in-document-order list of heading positions `{id, top}` (top in
     * px relative to the viewport, as from getBoundingClientRect().top) and the
     * current viewport height, return the id of the "active" heading — the
     * last one whose top is at-or-above the 20% line. If none qualify (we're
     * above the first heading), returns the first heading's id. Returns null
     * for an empty list.
     */
    function pickActiveHeading(positions, viewportHeight) {
        if (!Array.isArray(positions) || positions.length === 0) return null;
        const threshold = viewportHeight * 0.2;
        let active = positions[0].id;
        for (let i = 0; i < positions.length; i++) {
            if (positions[i].top <= threshold) {
                active = positions[i].id;
            }
        }
        return active;
    }

    /**
     * Pull the language token out of a code element's className, e.g.
     * "hljs language-swift" → "swift". Returns null when there is no
     * non-empty `language-…` token.
     */
    function codeLanguageFromClass(className) {
        const m = String(className || "").match(/(?:^|\s)language-([^\s]+)/);
        return m && m[1] ? m[1] : null;
    }

    /** Count whitespace-delimited words; 0 for empty/null. */
    function wordCount(text) {
        const t = String(text || "").trim();
        if (!t) return 0;
        return t.split(/\s+/).length;
    }

    /** Estimated reading time in whole minutes at 225 wpm, minimum 1. */
    function readingMinutes(words) {
        const w = Number(words) || 0;
        return Math.max(1, Math.ceil(w / 225));
    }

    /**
     * Build a paste-ready relative markdown link to a heading:
     * "[Title](file.md#slug)". Brackets in the title are escaped so the link
     * text stays well-formed. A destination a bare link can't hold (spaces,
     * parentheses, `<>`, backslashes) goes in `<…>`, as CommonMark allows.
     */
    function headingLinkMarkdown(title, fileName, slug) {
        const safeTitle = String(title || "").replace(/\[/g, "\\[").replace(/\]/g, "\\]");
        // "#" or "?" in the name would start the fragment or query early;
        // "%" goes first so a literal "%20" in a name isn't read as a space.
        const file = String(fileName || "").replace(/%/g, "%25").replace(/#/g, "%23").replace(/\?/g, "%3F");
        let dest = file + "#" + String(slug || "");
        if (/[\s()<>\\]/.test(dest)) {
            dest = "<" + dest.replace(/[\\<>]/g, "\\$&").replace(/[\r\n]/g, encodeURIComponent) + ">";
        }
        return "[" + safeTitle + "](" + dest + ")";
    }

    /**
     * Find's matcher: a case-insensitive RegExp over the original text, never
     * a lower-cased copy (`"İ".toLowerCase()` is two code units, which shifted
     * every later offset). Each whitespace run in the query matches any
     * whitespace run, so a phrase is found across a soft line break. A
     * leading run is preceded by `(^|\S)`, consumed and then skipped: without
     * it a failed `\s+x` rescans a long whitespace run from every position.
     * (Lookbehind would say this directly, but Safari before 16.4 can't parse
     * it.) Returns null for a query with nothing to match.
     */
    let lastPattern = { query: null, pat: null };
    function findPattern(query) {
        const q = String(query || "");
        if (lastPattern.query !== q) lastPattern = { query: q, pat: compileFindPattern(q) };
        if (lastPattern.pat) lastPattern.pat.re.lastIndex = 0;
        return lastPattern.pat;
    }

    function compileFindPattern(query) {
        const parts = String(query || "").split(/\s+/);
        const leading = parts[0] === "";
        // A trailing run matches one whitespace character, so the highlight
        // stops at what was typed instead of swallowing a newline and indent.
        const trailing = parts.length > 1 && parts[parts.length - 1] === "";
        const body = (trailing ? parts.slice(0, -1) : parts)
            .map((p) => p.replace(/[\^$\\.*+?()[\]{}|/]/g, "\\$&")).join("\\s+") + (trailing ? "\\s" : "");
        if (!/\S/.test(String(query || ""))) return null;
        try {
            return { re: new RegExp(leading ? "(^|[^\\s])(" + body + ")" : body, "giu"), leading };
        } catch (_) {
            return null;
        }
    }

    // [start, end) UTF-16 offsets of every non-overlapping match in `text`.
    function findMatchSpans(text, query) {
        const pat = findPattern(query);
        const out = [];
        if (!pat) return out;
        const { re, leading } = pat;
        let m;
        while ((m = re.exec(text)) !== null) {
            const start = leading ? m.index + m[1].length : m.index;
            const end = m.index + m[0].length;
            if (end === start) { re.lastIndex = end + 1; continue; }
            out.push([start, end]);
            // The match's last character may be the next leading match's prefix.
            if (leading) {
                const c = text.charCodeAt(end - 1);
                re.lastIndex = end - (c >= 0xDC00 && c <= 0xDFFF && end - 2 >= start ? 2 : 1);
            }
        }
        return out;
    }

    /**
     * Find over one group of text nodes (adjacent nodes within one block):
     * `segments` are their texts in document order, matched as one string.
     * Returns each match as {startSeg, startOff, endSeg, endOff}, end
     * exclusive; a match starting at a boundary starts in the later segment.
     */
    function findMatchesInSegments(segments, query) {
        const segs = Array.isArray(segments) ? segments.map((x) => String(x == null ? "" : x)) : [];
        const text = segs.join("");
        const spans = findMatchSpans(text, query);
        const out = [];
        if (!spans.length) return out;
        const starts = new Array(segs.length);
        let acc = 0;
        for (let i = 0; i < segs.length; i++) { starts[i] = acc; acc += segs[i].length; }
        // Matches come in order, so one forward walk maps them all.
        let si = 0, ei = 0;
        for (const [s, e] of spans) {
            while (si + 1 < segs.length && starts[si + 1] <= s) si++;
            if (ei < si) ei = si;
            while (ei + 1 < segs.length && starts[ei + 1] <= e - 1) ei++;
            out.push({ startSeg: si, startOff: s - starts[si], endSeg: ei, endOff: e - starts[ei] });
        }
        return out;
    }

    /**
     * markdown-it-task-lists wraps a task item's text in a <label>, so any
     * click inside the item activates the checkbox. That makes selecting text
     * in a checklist impossible: releasing a selection drag toggles the box and
     * collapses the selection. Decide whether such a click should be
     * suppressed — true when the click ends a selection (drag or double-click),
     * false for a deliberate click on the checkbox itself.
     */
    function shouldSuppressTaskToggle(opts) {
        opts = opts || {};
        if (opts.onCheckbox) return false;
        if (opts.hasSelection) return true;
        const dx = Number(opts.dx) || 0;
        const dy = Number(opts.dy) || 0;
        const threshold = Number(opts.threshold) > 0 ? Number(opts.threshold) : 4;
        return Math.sqrt(dx * dx + dy * dy) > threshold;
    }

    // Takes matchMedia so it is asked per scroll: the system setting can
    // change while a window is open.
    function scrollBehavior(matchMedia) {
        const reduce = typeof matchMedia === "function" &&
            matchMedia("(prefers-reduced-motion: reduce)").matches;
        return reduce ? "auto" : "smooth";
    }

    /**
     * Where source line `line` (0-based, front matter included, as `data-line`
     * counts) of `oldSource` sits in `newSource`, or null when the edit
     * touched it. Lines split as markdown-it splits them (`\r\n`, `\r`, `\n`).
     * Lines inside the unchanged prefix keep their number; lines inside the
     * unchanged suffix move by the change in line count.
     */
    function mapLineThroughEdit(oldSource, newSource, line) {
        const a = String(oldSource == null ? "" : oldSource).split(/\r\n|\r|\n/);
        const b = String(newSource == null ? "" : newSource).split(/\r\n|\r|\n/);
        if (!Number.isInteger(line) || line < 0 || line >= a.length) return null;
        const max = Math.min(a.length, b.length);
        let prefix = 0;
        while (prefix < max && a[prefix] === b[prefix]) prefix++;
        if (line < prefix) return line;
        let suffix = 0;
        while (suffix < max - prefix && a[a.length - 1 - suffix] === b[b.length - 1 - suffix]) suffix++;
        if (line >= a.length - suffix) return line + (b.length - a.length);
        return null;
    }

    // Must equal Info.plist's Markdown extensions and Swift's
    // `MarkdownFile.extensions`; Tests/util.test.js checks the plist.
    const MARKDOWN_EXTENSIONS = Object.freeze([
        "md", "markdown", "mdown", "mkd", "mkdn", "mdwn", "mdtxt", "mdtext", "multimarkdown"
    ]);

    /** True when a URL pathname names a Markdown file (case-insensitive). */
    function isMarkdownPath(pathname) {
        const m = /\.([^./]+)$/.exec(String(pathname));
        return !!m && MARKDOWN_EXTENSIONS.includes(m[1].toLowerCase());
    }

    return {
        MARKDOWN_EXTENSIONS, isMarkdownPath,
        slugify, pickActiveHeading, scrollBehavior,
        codeLanguageFromClass, wordCount, readingMinutes,
        headingLinkMarkdown, findMatchesInSegments, shouldSuppressTaskToggle,
        mapLineThroughEdit
    };
});
