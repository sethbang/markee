// render-core.js — the markdown-it pipeline, shared by the in-browser renderer
// (app.js) and Node snapshot tests. UMD: exposes window.markeeRenderCore in the
// browser, module.exports in Node. Construction-only: heading ids and DOM
// post-passes stay in app.js; source-line stamping happens here.

(function (root, factory) {
    if (typeof module !== "undefined" && module.exports) {
        module.exports = factory();
    } else {
        root.markeeRenderCore = factory();
    }
})(typeof self !== "undefined" ? self : (typeof globalThis !== "undefined" ? globalThis : this), function () {
    "use strict";

    function escapeHtml(s) {
        return String(s)
            .replace(/&/g, "&amp;")
            .replace(/</g, "&lt;")
            .replace(/>/g, "&gt;")
            .replace(/"/g, "&quot;")
            .replace(/'/g, "&#39;");
    }

    // YAML front matter: an opening `---` line through a closing `---` or `...`
    // line. CRLF-tolerant; the closer may end the file. An opener followed by a
    // blank line is a thematic break instead, or a note opening with a rule
    // would hide everything up to its next `---`. The single definition
    // shared by rendering, task/heading line numbers and reflow — they must
    // agree on where the body starts or task write-back targets the wrong line.
    const FRONT_MATTER = /^---[ \t]*\r?\n(?![ \t]*\r?\n)(?:[\s\S]*?\r?\n)?(?:---|\.\.\.)[ \t]*(?:\r?\n|$)/;

    // Split `source` into a leading BOM, the verbatim front-matter block, and the
    // body. `lineCount` is the number of source lines before the body, so body
    // line N is source line N + lineCount.
    function splitFrontMatter(source) {
        let src = String(source == null ? "" : source);
        const bom = src.charCodeAt(0) === 0xFEFF ? "\uFEFF" : "";
        if (bom) src = src.slice(1);
        const m = src.match(FRONT_MATTER);
        const frontMatter = m ? m[0] : "";
        return {
            bom: bom,
            frontMatter: frontMatter,
            body: src.slice(frontMatter.length),
            lineCount: (frontMatter.match(/\n/g) || []).length
        };
    }

    function stripFrontMatter(source) {
        const parts = splitFrontMatter(source);
        return { body: parts.body, lineCount: parts.lineCount };
    }

    const STAMP_NAMES = "(?:line|line-end|markee-stamp)";
    const STAMP_ATTR = new RegExp("^data-" + STAMP_NAMES + "$", "i");
    const RANGE_TOKENS = new Set([
        "paragraph_open", "heading_open", "list_item_open", "bullet_list_open", "ordered_list_open", "blockquote_open", "table_open",
        "hr", "dl_open", "dt_open", "dd_open", "math_block"
    ]);

    const VOID_ELEMENTS = new Set([
        "area", "base", "br", "col", "embed", "frame", "hr", "img", "input", "keygen", "link", "meta", "param",
        "source", "track", "wbr"
    ]);
    const HTML_TOKEN = /<!--[\s\S]*?-->|<!\[CDATA\[[\s\S]*?\]\]>|<\?[\s\S]*?\?>|<![^>]*>|<(\/?)([A-Za-z][A-Za-z0-9:-]*)((?:"[^"]*"|'[^']*'|[^<>"'])*)>/g;

    const MAX_HTML_BLOCK = 100000;

    // Calls visit(tag, closing, isVoid) for each tag in `html`, lower-cased;
    // stops early when visit returns false (and then returns false). A
    // trailing `/` only self-closes void elements and svg/math content; on any
    // other tag HTML parsers ignore it, so `<div/>` is an open tag.
    function scanTags(html, visit) {
        const re = new RegExp(HTML_TOKEN.source, "g");
        let m;
        let foreign = 0;
        while ((m = re.exec(html)) !== null) {
            if (!m[2]) continue;
            const tag = m[2].toLowerCase();
            const closing = !!m[1];
            const slash = /\/\s*$/.test(m[3]);
            const root = tag === "svg" || tag === "math";
            const isVoid = !closing && (VOID_ELEMENTS.has(tag) || (slash && (root || foreign > 0)));
            if (root) foreign = closing ? Math.max(0, foreign - 1) : (isVoid ? foreign : foreign + 1);
            if (visit(tag, closing, isVoid) === false) return false;
        }
        return true;
    }

    // True when every tag in `html` closes inside it and something visible is
    // targetable, so a wrapper around the block never splits a construct.
    function isSelfContainedHtml(html) {
        html = String(html);
        if (html.length > MAX_HTML_BLOCK) return false;
        const stack = [];
        let tags = 0;
        const balanced = scanTags(html, function (tag, closing, isVoid) {
            tags++;
            if (closing) return stack.pop() === tag;
            if (!isVoid) stack.push(tag);
        });
        return balanced && tags > 0 && stack.length === 0;
    }

    function isBlankAtDepth(line, depth) {
        for (let i = 0; i < depth; i++) line = line.replace(/^[ \t]*>[ \t]?/, "");
        return line.trim() === "";
    }

    function trackOpenTags(openTags, html, level) {
        scanTags(html, function (tag, closing, isVoid) {
            if (closing) {
                for (let i = openTags.length - 1; i >= 0; i--) {
                    if (openTags[i].tag === tag) { openTags.length = i; break; }
                }
            } else if (!isVoid) {
                openTags.push({ tag: tag, level: level });
            }
        });
    }

    // A rendered block's stamp attributes. `env.stampKey` (a per-render random
    // value from app.js) marks the stamps render-core emitted; app.js drops
    // data-line / data-line-end from anything without it, so raw HTML can't
    // forge a source range. No key (Node tests): no marker.
    function stampAttrs(t, env) {
        const offset = (env && env.lineOffset) || 0;
        const key = env && env.stampKey;
        return ' data-line="' + (t.map[0] + offset) + '" data-line-end="' + (t.map[1] + offset) + '"' +
            (key ? ' data-markee-stamp="' + escapeHtml(key) + '"' : "");
    }

    // Stamp `data-line` / `data-line-end` (0-based, end exclusive, in the ORIGINAL
    // file: env.lineOffset is the front-matter line count) onto each visible
    // RANGE_TOKENS block, the <pre> of fenced/indented code, and wrapped raw HTML,
    // straight from the parser's token maps. Inside footnotes only task items and
    // headings are stamped. Positional pairing of a hand-rolled
    // line scan with the DOM drifted on blockquotes, fences in list items, HTML
    // blocks and front matter, so a checkbox click could rewrite the wrong line.
    function sourceLinePlugin(md) {
        md.core.ruler.push("markee_source_lines", function (state) {
            const offset = (state.env && state.env.lineOffset) || 0;
            const key = state.env && state.env.stampKey;
            const lines = state.src.split("\n");
            let inFootnote = false;
            // Tags left open by earlier partial html_blocks, across the whole
            // document. A wrapper <div> inside one (<p>, <details>, <table>,
            // <ul>) would close or restructure it, so nothing wraps until the
            // context closes. Optional end tags make this overstate: safe.
            // Levels never decrease bottom to top, so popping from the top suffices.
            const openTags = [];
            let unknown = false;
            let quoteDepth = 0;
            for (const t of state.tokens) {
                if (t.nesting === -1) {
                    while (openTags.length && openTags[openTags.length - 1].level > t.level) openTags.pop();
                }
                if (t.type === "html_block") {
                    const contained = !unknown && isSelfContainedHtml(t.content);
                    t.meta = { wrap: contained && !inFootnote && !!t.map && openTags.length === 0 };
                    if (!contained && t.content.length > MAX_HTML_BLOCK) unknown = true;
                    else if (!contained) trackOpenTags(openTags, t.content, t.level);
                }
                if (t.type === "footnote_open") inFootnote = true;
                else if (t.type === "footnote_close") inFootnote = false;
                else if (t.type === "blockquote_open") quoteDepth++;
                else if (t.type === "blockquote_close") quoteDepth--;
                if (!t.map || t.hidden || !RANGE_TOKENS.has(t.type)) continue;
                // Task items and headings keep their stamp inside footnotes so
                // checkbox write-back and the outline behave as before.
                const isTask = t.type === "list_item_open" && /\btask-list-item\b/.test(t.attrGet("class") || "");
                if (inFootnote && !isTask && t.type !== "heading_open") continue;
                // markdown-it-deflist gives <dt> an empty map [n, n].
                let end = Math.max(t.map[1], t.map[0] + 1);
                // A list's (and a loose item's) map swallows the blank lines
                // before the next block; inside a blockquote those read ">".
                // Only the list's own quote markers make a line blank: a
                // trailing ">" of a quote nested in the item is content.
                if (t.type === "bullet_list_open" || t.type === "ordered_list_open" || t.type === "list_item_open") {
                    while (end - t.map[0] > 1 && isBlankAtDepth(lines[end - 1] || "", quoteDepth)) end--;
                }
                // attrSet matches names exactly; the HTML parser lowercases
                // them and keeps the first duplicate, so drop every case variant.
                if (t.attrs) t.attrs = t.attrs.filter((a) => !STAMP_ATTR.test(a[0]));
                t.attrSet("data-line", String(t.map[0] + offset));
                t.attrSet("data-line-end", String(end + offset));
                if (key) t.attrSet("data-markee-stamp", key);
            }
        });
        const innerHtmlBlock = md.renderer.rules.html_block || function (tokens, idx) { return tokens[idx].content; };
        md.renderer.rules.html_block = function (tokens, idx, options, env, slf) {
            const html = innerHtmlBlock(tokens, idx, options, env, slf);
            const t = tokens[idx];
            if (!t.meta || !t.meta.wrap) return html;
            return '<div class="markee-html-block"' + stampAttrs(t, env) + ">" + html + "</div>";
        };
        // The default fence/code_block rules drop token attrs when highlight returns
        // a `<pre`, or put them on <code>; inject on the outer <pre> instead.
        ["fence", "code_block"].forEach(function (rule) {
            const inner = md.renderer.rules[rule];
            md.renderer.rules[rule] = function (tokens, idx, options, env, slf) {
                const html = inner(tokens, idx, options, env, slf);
                const t = tokens[idx];
                if (!t.map || html.indexOf("<pre") !== 0) return html;
                return "<pre" + stampAttrs(t, env) + html.slice(4);
            };
        });
    }

    // ---- math ---------------------------------------------------------------
    // Math is cut out before any other inline rule (escapes, emphasis, the
    // typographer) can rewrite the TeX, and handed to KaTeX verbatim by app.js.
    // Delimiters: `$$…$$` and `\\[…\\]` display, `$…$` and `\\(…\\)` inline
    // (two backslashes in the source: that is what reached KaTeX auto-render
    // after markdown-it's escape rule, so `\(x\)` stays an ordinary escape).
    // A single `$` opens only before a non-space that isn't an ASCII digit
    // ("$5" is money) and closes only after a non-space and before a
    // non-digit; `\$` is a literal dollar.
    const isSpaceAt = (src, i) => i < 0 || i >= src.length || /\s/.test(src[i]);
    const isDigitAt = (src, i) => { const c = src.charCodeAt(i); return c >= 0x30 && c <= 0x39; };

    function escapedAt(src, i) {
        let n = 0;
        while (i - 1 - n >= 0 && src.charCodeAt(i - 1 - n) === 0x5C) n++;
        return n % 2 === 1;
    }

    const MATH_DELIMS = {
        "$": { close: "$", display: false },
        "$$": { close: "$$", display: true },
        "\\\\(": { close: "\\\\)", display: false },
        "\\\\[": { close: "\\\\]", display: true }
    };

    function closerAt(src, kind, i) {
        if (kind === "$") return !isSpaceAt(src, i - 1) && !isDigitAt(src, i + 1) && !escapedAt(src, i);
        if (kind === "$$") return src.charCodeAt(i + 1) === 0x24 && !escapedAt(src, i);
        return true;
    }

    // First closer at or after `from`, or -1. Openers are tried left to right,
    // so the last answer is reused: without it every unclosed `$` would rescan
    // to the end of the paragraph (quadratic).
    function nextCloser(state, kind, from) {
        const memo = state.markeeMath || (state.markeeMath = {});
        const last = memo[kind];
        if (last && from >= last.from && (last.at < 0 || from <= last.at)) return last.at;
        const src = state.src, needle = MATH_DELIMS[kind].close;
        let at = src.indexOf(needle, from);
        while (at >= 0 && !closerAt(src, kind, at)) at = src.indexOf(needle, at + 1);
        memo[kind] = { from: from, at: at };
        return at;
    }

    // A construct that wins over math when it starts between an opener and
    // its closer: a code span, an inline link's `](`, a `[label]` naming a
    // defined reference, or a complete autolink or HTML tag. Other brackets
    // and a bare `<` are ordinary TeX.
    const TAG_AT = /<(?:[A-Za-z][A-Za-z0-9-]*(?:\s+[A-Za-z_:][A-Za-z0-9_.:-]*(?:\s*=\s*(?:[^"'=<>`\x00-\x20]+|'[^']*'|"[^"]*"))?)*\s*\/?|\/[A-Za-z][A-Za-z0-9-]*\s*|!--[\s\S]*?--|[A-Za-z][A-Za-z0-9+.-]{1,31}:[^<>\x00-\x20]*|[A-Za-z0-9.!#$%&'*+\/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9.-]{0,61}[A-Za-z0-9])?)>/y;

    // Link labels are at most 999 characters, which bounds the scan.
    function labelEndAt(src, i) {
        for (let j = i + 1; j < src.length && j <= i + 1000; j++) {
            const c = src.charCodeAt(j);
            if (c === 0x5B && !escapedAt(src, j)) return -1;
            if (c === 0x5D && !escapedAt(src, j)) return j;
        }
        return -1;
    }

    // Only a construct that resolves wins, so `$\mathbb{Z}[[x]]$` stays TeX.
    function wikiOrFootnoteAt(state, i) {
        const src = state.src, env = state.env || {};
        if (src.charCodeAt(i + 1) === 0x5E) {
            const end = labelEndAt(src, i + 1);
            const refs = env.footnotes && env.footnotes.refs;
            return end > i + 2 && !!refs && Object.prototype.hasOwnProperty.call(refs, ":" + src.slice(i + 2, end));
        }
        if (src.charCodeAt(i + 1) !== 0x5B || !env.wikiIndex) return false;
        const end = labelEndAt(src, i + 1);
        if (end < 0 || src.charCodeAt(end + 1) !== 0x5D) return false;
        const target = src.slice(i + 2, end).split("|")[0].split("#")[0].trim().toLowerCase();
        return !!target && Object.prototype.hasOwnProperty.call(env.wikiIndex, target);
    }

    function referenceAt(state, i) {
        if (escapedAt(state.src, i)) return false;
        if (wikiOrFootnoteAt(state, i)) return true;
        const refs = state.env && state.env.references;
        if (!refs) return false;
        const src = state.src, end = labelEndAt(src, i);
        if (end < 0) return false;
        let label = src.slice(i + 1, end);
        if (src.charCodeAt(end + 1) === 0x5B) {
            const end2 = labelEndAt(src, end + 1);
            if (end2 > end + 2) label = src.slice(end + 2, end2);
        }
        const key = state.md.utils.normalizeReference(label);
        return !!key && Object.prototype.hasOwnProperty.call(refs, key);
    }

    function blockerAt(state, i) {
        const src = state.src, c = src.charCodeAt(i);
        if (c === 0x60) return !escapedAt(src, i);
        if (c === 0x5D) return src.charCodeAt(i + 1) === 0x28 && !escapedAt(src, i);
        if (c === 0x5B) return referenceAt(state, i);
        if (c === 0x3C) { TAG_AT.lastIndex = i; return TAG_AT.test(src); }
        return false;
    }

    // Memoized like nextCloser, for the same reason.
    function nextBlocker(state, from) {
        const memo = state.markeeMath || (state.markeeMath = {});
        const last = memo.blocker;
        if (last && from >= last.from && (last.at < 0 || from <= last.at)) return last.at;
        const src = state.src;
        let at = from;
        while (at < src.length && !blockerAt(state, at)) at++;
        if (at >= src.length) at = -1;
        memo.blocker = { from: from, at: at };
        return at;
    }

    function nextRightBracket(state, from) {
        const memo = state.markeeMath || (state.markeeMath = {});
        const last = memo.bracket;
        if (last && from >= last.from && (last.at < 0 || from <= last.at)) return last.at;
        const src = state.src;
        let at = src.indexOf("]", from);
        while (at >= 0 && escapedAt(src, at)) at = src.indexOf("]", at + 1);
        memo.bracket = { from: from, at: at };
        return at;
    }

    // `**$x** and y$`: a run inside the TeX that can only close an emphasis
    // opened before the `$` belongs to that emphasis. Intraword runs
    // (`$a*b$`) can also open, so they stay TeX.
    function nextCloseOnlyRun(state, marker, from) {
        const memo = state.markeeMath || (state.markeeMath = {});
        // scanDelims reads posMax, so a link label's answer is its own.
        const key = "run" + marker + ":" + state.posMax, last = memo[key];
        if (last && from >= last.from && (last.at < 0 || from <= last.at)) return last.at;
        const src = state.src;
        let at = -1;
        for (let i = src.indexOf(String.fromCharCode(marker), from); i >= 0; i = src.indexOf(String.fromCharCode(marker), i + 1)) {
            // `x^*` is a superscript star, not the end of an emphasis.
            if (src.charCodeAt(i - 1) === marker || src.charCodeAt(i - 1) === 0x5E || escapedAt(src, i)) continue;
            const run = state.scanDelims(i, marker === 0x2A);
            if (run.can_close && !run.can_open) { at = i; break; }
        }
        memo[key] = { from: from, at: at };
        return at;
    }

    // Emphasis openers still unmatched, counted incrementally: the list only
    // grows while one inline level is tokenized.
    function openEmphasis(state, marker) {
        const memo = state.markeeMath || (state.markeeMath = {});
        let e = memo.emphasis;
        if (!e || e.list !== state.delimiters || e.n > state.delimiters.length) {
            e = memo.emphasis = { list: state.delimiters, n: 0, 0x2A: 0, 0x5F: 0 };
        }
        for (; e.n < e.list.length; e.n++) {
            const d = e.list[e.n];
            if (d.marker !== 0x2A && d.marker !== 0x5F) continue;
            if (d.close && e[d.marker]) e[d.marker]--;
            else if (d.open) e[d.marker]++;
        }
        return e[marker];
    }

    function closesOpenEmphasis(state, from, to) {
        for (const marker of [0x2A, 0x5F]) {
            const at = nextCloseOnlyRun(state, marker, from);
            if (at >= 0 && at < to && openEmphasis(state, marker) > 0) return true;
        }
        return false;
    }

    function mathInline(state, silent) {
        const src = state.src, pos = state.pos, max = state.posMax;
        let kind;
        if (src.charCodeAt(pos) === 0x24) {
            kind = src.charCodeAt(pos + 1) === 0x24 ? "$$" : "$";
            if (kind === "$" && (pos + 1 >= max || isSpaceAt(src, pos + 1) || isDigitAt(src, pos + 1))) return false;
        } else if (src.charCodeAt(pos) === 0x5C && src.charCodeAt(pos + 1) === 0x5C) {
            const c = src[pos + 2];
            if (c !== "(" && c !== "[") return false;
            kind = "\\\\" + c;
        } else {
            return false;
        }
        const delim = MATH_DELIMS[kind];
        const start = pos + kind.length;
        const at = nextCloser(state, kind, start);
        const blocker = at >= 0 ? nextBlocker(state, start) : -1;
        let closed = at >= 0 && at + delim.close.length <= max && (blocker < 0 || blocker >= at);
        // Silent calls come from link-label scanning: a `]` before the closer
        // may end the label, so let the label win; the label's own
        // (non-silent) parse still finds math that fits inside it.
        if (closed && silent) {
            const bracket = nextRightBracket(state, start);
            if (bracket >= 0 && bracket < at) closed = false;
        }
        if (closed && closesOpenEmphasis(state, start, at)) closed = false;
        const content = closed ? src.slice(start, at) : "";
        if (!content.trim()) {
            if (kind !== "$$") return false;
            // An unpaired `$$` stays text whole; its second `$` opening inline
            // math would pair with some later, unrelated dollar.
            if (!silent) state.pending += "$$";
            state.pos += 2;
            return true;
        }
        if (!silent) {
            const t = state.push("math_inline", "math", 0);
            t.content = content;
            t.markup = kind;
            t.meta = { display: delim.display };
        }
        state.pos = at + delim.close.length;
        return true;
    }

    // Searches [from, to) only: an unbounded indexOf per continuation line
    // rescans the rest of the document each time.
    function firstUnescapedDoubleDollar(src, from, to) {
        for (let i = from; i + 2 <= to; i++) {
            if (src.charCodeAt(i) === 0x24 && src.charCodeAt(i + 1) === 0x24 && !escapedAt(src, i)) return i;
        }
        return -1;
    }

    // A paragraph-level `$$` block: from a line opening with `$$` to the first
    // `$$` that ends a line, with no blank line between (a blank line always
    // split the math before). It never interrupts a paragraph, so `$$` lines
    // inside one stay inline `span.math-display`. Unclosed, or text after the
    // closer: not a block, and the paragraph's inline rule takes it.
    function mathBlock(state, startLine, endLine, silent) {
        const src = state.src;
        if (state.sCount[startLine] - state.blkIndent >= 4) return false;
        let from = state.bMarks[startLine] + state.tShift[startLine];
        let max = state.eMarks[startLine];
        if (src.charCodeAt(from) !== 0x24 || src.charCodeAt(from + 1) !== 0x24) return false;
        from += 2;
        const parts = [];
        let line = startLine;
        for (;;) {
            const k = firstUnescapedDoubleDollar(src, from, max);
            if (k >= 0) {
                if (src.slice(k + 2, max).trim()) return false;
                parts.push(src.slice(from, k));
                break;
            }
            parts.push(src.slice(from, max));
            line++;
            if (line >= endLine) return false;
            from = state.bMarks[line] + state.tShift[line];
            max = state.eMarks[line];
            if (from >= max || state.sCount[line] < state.blkIndent) return false;
        }
        const content = parts.join("\n");
        if (!content.trim()) return false;
        if (silent) return true;
        state.line = line + 1;
        const t = state.push("math_block", "div", 0);
        t.block = true;
        t.content = content;
        t.markup = "$$";
        t.map = [startLine, state.line];
        t.attrSet("class", "math-display");
        return true;
    }

    function mathPlugin(md) {
        md.inline.ruler.before("escape", "math_inline", mathInline);
        md.block.ruler.before("fence", "math_block", mathBlock);
        md.renderer.rules.math_inline = function (tokens, idx) {
            const t = tokens[idx];
            // Backslash kinds are marked so a KaTeX failure can restore them.
            const kind = t.markup === "\\\\(" ? ' data-math-delim="paren"' :
                t.markup === "\\\\[" ? ' data-math-delim="bracket"' : "";
            return '<span class="math-' + (t.meta && t.meta.display ? "display" : "inline") + '"' + kind + ">" +
                escapeHtml(t.content) + "</span>";
        };
        md.renderer.rules.math_block = function (tokens, idx, options, env, slf) {
            return "<div" + slf.renderAttrs(tokens[idx]) + ">" + escapeHtml(tokens[idx].content) + "</div>\n";
        };
    }

    // Local slug for [[Note#Heading]] fragments. Mirrors util.js slugify's base
    // branch; kept inline so render-core stays Node-requirable without util.js.
    function wikiSlug(s) {
        return String(s).toLowerCase().replace(/[^\p{L}\p{N}\s_-]/gu, "").trim().replace(/\s+/g, "-") || "section";
    }

    // Heading ids are slugged from the rendered heading's textContent, after
    // the typographer (`--` → en dash, `(c)` → ©, smart quotes), so the
    // fragment goes through the same inline parse. A fresh env: footnote and
    // stamp state live in the document's.
    function renderedHeadingText(md, heading) {
        let text = "";
        const walk = (tokens) => {
            for (const t of tokens) {
                if (t.type === "text" || t.type === "code_inline" || t.type === "math_inline") text += t.content;
                else if (t.type !== "image" && t.children) walk(t.children);
            }
        };
        walk(md.parseInline(heading, {}));
        return text;
    }

    // markdown-it inline rule for [[target]], [[target#heading]], [[target|alias]].
    // Resolves `target` (case-insensitive) against state.env.wikiIndex
    // (a {stem → markee-doc:// url} map). Unresolved links render as a
    // non-navigating broken span. With no index (Quick Look) everything is broken.
    function wikiLinkPlugin(md) {
        md.inline.ruler.before("link", "wikilink", function (state, silent) {
            const src = state.src, start = state.pos;
            if (src.charCodeAt(start) !== 0x5B || src.charCodeAt(start + 1) !== 0x5B) return false;
            const end = src.indexOf("]]", start + 2);
            if (end < 0) return false;
            const inner = src.slice(start + 2, end);
            if (inner.indexOf("[") >= 0 || inner.indexOf("]") >= 0) return false;
            if (!silent) {
                let rawTarget = inner, alias = null;
                const pipe = inner.indexOf("|");
                if (pipe >= 0) { alias = inner.slice(pipe + 1).trim(); rawTarget = inner.slice(0, pipe); }
                let target = rawTarget, heading = null;
                const hash = rawTarget.indexOf("#");
                if (hash >= 0) { heading = rawTarget.slice(hash + 1).trim(); target = rawTarget.slice(0, hash); }
                target = target.trim();
                const label = alias || rawTarget.trim() || inner;

                const index = (state.env && state.env.wikiIndex) || {};
                // Own keys only: `[[constructor]]` must not resolve to Object.prototype.
                const key = target.toLowerCase();
                const href = target && Object.prototype.hasOwnProperty.call(index, key)
                    && typeof index[key] === "string" ? index[key] : null;
                if (href) {
                    const full = heading ? href + "#" + wikiSlug(renderedHeadingText(state.md, heading)) : href;
                    const open = state.push("link_open", "a", 1);
                    open.attrSet("href", full);
                    open.attrSet("class", "markee-wikilink");
                    state.push("text", "", 0).content = label;
                    state.push("link_close", "a", -1);
                } else {
                    const open = state.push("wikilink_broken_open", "span", 1);
                    open.attrSet("class", "markee-wikilink-broken");
                    open.attrSet("title", "Unresolved link: " + inner);
                    state.push("text", "", 0).content = label;
                    state.push("wikilink_broken_close", "span", -1);
                }
            }
            state.pos = end + 2;
            return true;
        });
        md.renderer.rules.wikilink_broken_open = function (t, i, o, e, self) { return self.renderToken(t, i, o); };
        md.renderer.rules.wikilink_broken_close = function (t, i, o, e, self) { return self.renderToken(t, i, o); };
    }

    // GFM-style autolinks. linkify-it's "fuzzy" mode links any bare domain —
    // including file names, since .md (Moldova) and .py are real TLDs, so
    // "see notes.md" became a link to http://notes.md. Fuzzy matching stays on
    // (v6 turned it off, which also dropped www.example.com), and this rule
    // demotes every fuzzy match that isn't www.-prefixed back to plain text.
    // Scheme-qualified URLs and email addresses are untouched.
    function gfmAutolinkPlugin(md) {
        if (md.linkify && typeof md.linkify.set === "function") md.linkify.set({ fuzzyLink: true });
        const KEEP = /^(?:[a-z][a-z0-9+.-]*:|www\.)/i;
        md.core.ruler.push("markee_gfm_autolinks", function (state) {
            for (const block of state.tokens) {
                if (block.type !== "inline" || !block.children) continue;
                const out = [];
                const kids = block.children;
                for (let i = 0; i < kids.length; i++) {
                    const t = kids[i];
                    const text = kids[i + 1], close = kids[i + 2];
                    if (t.type === "link_open" && t.markup === "linkify" && text && text.type === "text"
                        && close && close.type === "link_close" && !KEEP.test(text.content)
                        && !/^mailto:/i.test(t.attrGet("href") || "")) {
                        out.push(text);
                        i += 2;
                        continue;
                    }
                    out.push(t);
                }
                block.children = out;
            }
        });
    }

    const AUTO_HIGHLIGHT_MAX_CHARS = 20000;
    const AUTO_HIGHLIGHT_MAX_LINES = 500;
    const AUTO_HIGHLIGHT_CACHE_SIZE = 64;

    function autoDetectable(str) {
        if (str.length > AUTO_HIGHLIGHT_MAX_CHARS) return false;
        let lines = 0;
        for (let i = str.indexOf("\n"); i !== -1; i = str.indexOf("\n", i + 1)) {
            if (++lines > AUTO_HIGHLIGHT_MAX_LINES) return false;
        }
        return true;
    }

    // Build a configured markdown-it instance. `deps.markdownit` is required;
    // `deps.hljs` enables syntax highlighting (omitted in Node → escaped code).
    // Plugin deps are optional and skipped when absent.
    function createRenderer(deps) {
        deps = deps || {};
        const markdownit = deps.markdownit;
        const hljs = deps.hljs;
        if (typeof markdownit !== "function") return null;

        const autoCache = new Map();
        const autoHighlight = (str) => {
            if (autoCache.has(str)) {
                const hit = autoCache.get(str);
                autoCache.delete(str);
                autoCache.set(str, hit);
                return hit;
            }
            const html = hljs.highlightAuto(str).value;
            autoCache.set(str, html);
            if (autoCache.size > AUTO_HIGHLIGHT_CACHE_SIZE) autoCache.delete(autoCache.keys().next().value);
            return html;
        };

        const m = markdownit({
            html: true,
            linkify: true,
            typographer: true,
            breaks: false,
            highlight: function (str, lang) {
                if (lang === "mermaid") {
                    return '<pre class="mermaid">' + escapeHtml(str) + "</pre>";
                }
                if (lang && hljs && hljs.getLanguage(lang)) {
                    try {
                        return '<pre class="hljs"><code class="language-' + lang + '">' +
                            hljs.highlight(str, { language: lang, ignoreIllegals: true }).value +
                            "</code></pre>";
                    } catch (_) { /* fall through */ }
                }
                // A named-but-unknown language is never guessed (```dot came out as
                // CSS); auto-detection runs every grammar, so it is capped and memoized.
                if (hljs && !lang && autoDetectable(str)) {
                    try {
                        return '<pre class="hljs"><code>' + autoHighlight(str) + "</code></pre>";
                    } catch (_) { /* fall through */ }
                }
                return '<pre class="hljs"><code>' + escapeHtml(str) + "</code></pre>";
            }
        });

        const use = (plugin, opts) => {
            if (plugin) { try { m.use(plugin, opts); } catch (_) { /* ignore */ } }
        };
        use(deps.footnote);
        use(deps.deflist);
        // Allowlist: unrestricted, `{onmouseover="…"}` emits event-handler
        // attributes — script injection independent of `html: true`. The
        // source-range stamps are render-core's alone.
        use(deps.attrs, { allowedAttributes: ["id", "class", new RegExp("^data-(?!" + STAMP_NAMES + "$)", "i"), "width", "height", "lang", "title", "dir"] });
        use(deps.taskLists, { enabled: true, label: true });
        m.use(mathPlugin);
        m.use(gfmAutolinkPlugin);
        m.use(wikiLinkPlugin);
        m.use(sourceLinePlugin);
        return m;
    }

    return {
        createRenderer: createRenderer,
        escapeHtml: escapeHtml,
        isSelfContainedHtml: isSelfContainedHtml,
        splitFrontMatter: splitFrontMatter,
        stripFrontMatter: stripFrontMatter,
        STAMP_ATTR: STAMP_ATTR
    };
});
