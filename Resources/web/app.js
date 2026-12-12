// Markee renderer — runs inside WKWebView.
// Receives render({source, fileName, docBase, readOnly, wikiIndex, navigated, scrollTo})
// from Swift; wikiIndex only when it changed (omitted = keep the page's last one). Posts back (kind) ready/outline/error/findResult/scrollSection/
// docStats/copyText/taskToggle/navigate via webkit.messageHandlers.markee;
// quick-edit.js adds blockEdit/editState/contextBlock/discardRequest.

(function () {
    "use strict";

    const post = (kind, payload = {}) => {
        try {
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.markee) {
                window.webkit.messageHandlers.markee.postMessage(Object.assign({ kind }, payload));
            }
        } catch (_) { /* ignore */ }
    };

    const errMsg = (e) => (e && e.message) ? e.message : String(e);

    // A <form>'s controls shadow its own members by name (`<input
    // name="remove">` makes `form.remove` that input), so any element that can
    // come from the document is only ever handled through these.
    const EL = Element.prototype;
    const getterOf = (proto, p) => Object.getOwnPropertyDescriptor(proto, p).get;
    const CLASS_LIST = getterOf(EL, "classList");
    const CHILD_NODES = getterOf(Node.prototype, "childNodes");
    const LOCAL_NAME = getterOf(EL, "localName");
    const PARENT_ELEMENT = getterOf(Node.prototype, "parentElement");
    const FIRST_ELEMENT_CHILD = getterOf(EL, "firstElementChild");
    const IS_CONNECTED = getterOf(Node.prototype, "isConnected");
    const INNER_HTML = Object.getOwnPropertyDescriptor(EL, "innerHTML");
    const hasAttr = (e, n) => EL.hasAttribute.call(e, n);
    const getAttr = (e, n) => EL.getAttribute.call(e, n);
    const setAttr = (e, n, v) => EL.setAttribute.call(e, n, v);
    const boxOf = (e) => EL.getBoundingClientRect.call(e);
    const removeAttr = (e, n) => EL.removeAttribute.call(e, n);
    const attrNames = (e) => EL.getAttributeNames.call(e);
    const closestOf = (e, sel) => EL.closest.call(e, sel);
    const matchesOf = (e, sel) => EL.matches.call(e, sel);
    const removeEl = (e) => EL.remove.call(e);
    const classListOf = (e) => CLASS_LIST.call(e);
    const unwrapEl = (e) => EL.replaceWith.apply(e, Array.from(CHILD_NODES.call(e)));

    let isReadOnly = false;        // set per-render; gates navigation + chrome
    let currentFileName = "";      // set per-render; the export's <title>
    let wikiIndex = {};            // the last index Swift sent; omitted from unchanged renders

    const scrollBehavior = () => window.markeeUtil.scrollBehavior((q) => window.matchMedia(q));

    // Unhidden before the text changes: a live region announces changes made
    // while it is exposed, not text set while it was display:none.
    const showToast = (msg) => {
        const t = document.getElementById("toast");
        if (!t) return;
        t.hidden = false;
        t.textContent = msg;
        clearTimeout(showToast._t);
        showToast._t = setTimeout(() => { t.hidden = true; }, 4500);
    };

    // ---- markdown-it setup -------------------------------------------------
    // The pipeline itself lives in render-core.js (shared with Node tests).
    const core = window.markeeRenderCore;
    const escapeHtml = core.escapeHtml;
    let md = null;
    function buildRenderer() {
        const pick = (...names) => {
            for (const n of names) { if (window[n]) return window[n]; }
            return undefined;
        };
        return core.createRenderer({
            markdownit: window.markdownit,
            footnote: pick("markdownitFootnote", "markdownItFootnote"),
            deflist: pick("markdownitDeflist", "markdownItDeflist"),
            attrs: pick("markdownItAttrs", "markdownitAttrs"),
            taskLists: pick("markdownitTaskLists", "markdownItTaskLists"),
            hljs: window.hljs
        });
    }

    // ---- active-heading scroll-spy -----------------------------------------
    let headingObserver = null;
    let lastActiveID = null;
    let currentHeadings = [];
    let scrollRAF = null;
    let editWrapper = null;

    // A heading hidden behind an open Quick Edit has no box; the edit stands
    // in for it, for both scrolling and the active-heading pick.
    function headingBox(h) {
        return editWrapper && closestOf(h, ".markee-quickedit-source") ? editWrapper : h;
    }

    function setEditStandIn(wrapper) {
        // The open editor owns the scroll from here (focusQuickEdit).
        if (wrapper) stopSettling();
        if (headingObserver && editWrapper) headingObserver.unobserve(editWrapper);
        editWrapper = wrapper || null;
        if (headingObserver && editWrapper) headingObserver.observe(editWrapper);
        recomputeActiveHeading(currentHeadings);
    }

    function rebuildHeadingObserver(headings) {
        if (headingObserver) {
            headingObserver.disconnect();
            headingObserver = null;
        }
        lastActiveID = null;
        currentHeadings = headings || [];
        if (!headings || headings.length === 0 || !("IntersectionObserver" in window)) return;

        // Fire when a heading is anywhere in the top 20% strip of the viewport.
        // rootMargin "0px 0px -80% 0px" shrinks the bottom of the observation
        // box to leave only the top 20% — any heading crossing in/out of that
        // band triggers a re-pick.
        headingObserver = new IntersectionObserver(() => {
            recomputeActiveHeading(headings);
        }, { rootMargin: "0px 0px -80% 0px", threshold: 0 });

        headings.forEach((h) => headingObserver.observe(h));
        if (editWrapper) headingObserver.observe(editWrapper);

        // Initial pick
        recomputeActiveHeading(headings);
    }

    function scrollHandler() {
        if (scrollRAF) return;
        scrollRAF = requestAnimationFrame(() => {
            scrollRAF = null;
            recomputeActiveHeading(currentHeadings);
        });
    }

    function recomputeActiveHeading(headings) {
        const positions = headings.map((h) => ({ id: h.id, top: headingBox(h).getBoundingClientRect().top }));
        const id = pickActiveHeading(positions, window.innerHeight);
        if (id !== lastActiveID) {
            lastActiveID = id;
            post("scrollSection", { id });
        }
    }

    // Pure helpers (slugify, pickActiveHeading) live in util.js so they're
    // testable from Node. util.js exposes them via window.markeeUtil.
    const { slugify, pickActiveHeading } = window.markeeUtil;

    function onTaskToggle(ev) {
        const cb = ev.currentTarget;
        const li = cb.closest("li.task-list-item");
        if (!li || !li.dataset.line) return;
        const line = parseInt(li.dataset.line, 10);
        if (Number.isNaN(line)) return;
        post("taskToggle", { line, checked: !!cb.checked });
    }

    // Swift refused a toggle without re-rendering (a Quick Edit is open).
    function setTaskChecked(line, checked) {
        const items = document.querySelectorAll("#content li.task-list-item[data-line]");
        for (const li of items) {
            if (parseInt(li.dataset.line, 10) !== line) continue;
            const cb = li.querySelector('input[type="checkbox"]');
            if (cb) cb.checked = !!checked;
            return;
        }
    }

    // Post-render DOM pass for screen-only affordances (copy buttons, language
    // badges, heading anchors). Every injected element carries `markee-chrome`
    // so it is stripped from Export HTML and hidden in Print/PDF. Skipped in
    // read-only contexts (Quick Look preview/thumbnail) where there is no
    // pasteboard/menu to back the affordances.
    function decorateContent(article, payload) {
        if (!article || payload.readOnly) return;
        decorateCodeBlocks(article);
        decorateHeadings(article, payload.fileName);
    }

    // Add a language badge (when labeled) + hover copy button to each
    // highlighted code block. Skips mermaid blocks (replaced by SVG).
    function decorateCodeBlocks(article) {
        const { codeLanguageFromClass } = window.markeeUtil;
        article.querySelectorAll("pre.hljs").forEach((pre) => {
            if (pre.querySelector(":scope > .markee-code-toolbar")) return;
            const code = pre.querySelector("code");
            const toolbar = document.createElement("div");
            toolbar.className = "markee-chrome markee-code-toolbar";

            const lang = code ? codeLanguageFromClass(code.className) : null;
            if (lang) {
                const badge = document.createElement("span");
                badge.className = "markee-code-lang";
                badge.textContent = lang;
                toolbar.appendChild(badge);
            }

            const btn = document.createElement("button");
            btn.type = "button";
            btn.className = "markee-code-copy";
            btn.textContent = "Copy";
            btn.setAttribute("aria-label", "Copy code");
            btn.addEventListener("click", () => {
                const text = code ? code.textContent : "";
                post("copyText", { text: text, note: "Code copied" });
            });
            toolbar.appendChild(btn);

            pre.appendChild(toolbar);
        });
    }

    // Add a hover "copy link to heading" affordance. The visible glyph is a CSS
    // ::after on the button (never a text node), and this runs after outline
    // building, so heading textContent / the outline stay clean.
    function decorateHeadings(article, fileName) {
        const { headingLinkMarkdown } = window.markeeUtil;
        article.querySelectorAll("h1, h2, h3, h4, h5, h6").forEach((h) => {
            if (!h.id) return;
            if (h.querySelector(":scope > .markee-heading-anchor")) return;
            const btn = document.createElement("button");
            btn.type = "button";
            btn.className = "markee-chrome markee-heading-anchor";
            btn.setAttribute("aria-label", "Copy link to this heading");
            btn.title = "Copy link to heading";
            btn.addEventListener("click", () => {
                const text = headingLinkMarkdown(h.textContent, fileName || "", h.id);
                post("copyText", { text: text, note: "Heading link copied" });
            });
            h.appendChild(btn);
        });
    }

    // ---- math ---------------------------------------------------------------
    // render-core cut the TeX out before Markdown parsing; typeset each piece
    // in place. Without KaTeX, or if it throws, the source stays readable
    // with its delimiters back.
    const TEXT_CONTENT = Object.getOwnPropertyDescriptor(Node.prototype, "textContent");
    // Tag-qualified, so a raw `<form class="math-inline">` (whose named
    // controls could shadow textContent/classList) is never picked up.
    const MATH_SELECTOR = "span.math-inline, span.math-display, div.math-display";
    // What the text reads as without math: `\\(x\\)` in the source is `\(x\)`.
    const fallbackDelims = (kind, display) =>
        kind === "paren" ? ["\\(", "\\)"] : kind === "bracket" ? ["\\[", "\\]"] :
        display ? ["$$", "$$"] : ["$", "$"];

    function renderMath(root) {
        const els = root.querySelectorAll(MATH_SELECTOR);
        if (!els.length) return;
        const katex = window.katex;
        // One table per render, as auto-render had: a `\gdef` in one formula
        // is visible to the ones after it.
        const macros = {};
        let failure = null;
        els.forEach((el) => {
            const tex = TEXT_CONTENT.get.call(el);
            const display = !classListOf(el).contains("math-inline");
            try {
                if (!katex || typeof katex.render !== "function") throw new Error("KaTeX not loaded");
                katex.render(tex, el, { displayMode: display, throwOnError: false, macros: macros });
            } catch (e) {
                if (katex && !failure) failure = e;
                const d = fallbackDelims(getAttr(el, "data-math-delim"), display);
                TEXT_CONTENT.set.call(el, d[0] + tex + d[1]);
            }
        });
        if (failure) post("error", { message: "Math rendering failed: " + errMsg(failure) });
    }

    // ---- render -------------------------------------------------------------
    // Returns true once the document is in the DOM, false if it couldn't be
    // rendered (Quick Look then falls back to the system preview/icon).
    function render(payload) {
        // Before any early return: Swift counts the index as delivered once
        // this call returns, so it must be stored even if the render fails.
        const sentIndex = Object.prototype.hasOwnProperty.call(payload, "wikiIndex")
            ? (payload.wikiIndex && typeof payload.wikiIndex === "object" ? payload.wikiIndex : {})
            : null;
        if (!payload.readOnly && sentIndex) wikiIndex = sentIndex;
        const renderIndex = payload.readOnly ? (sentIndex || {}) : wikiIndex;
        const article = document.getElementById("content");
        if (!article) return false;
        stopSettling();
        const gen = ++renderGen;
        isReadOnly = !!payload.readOnly;
        const isNav = !!payload.navigated;   // true on cross-file navigation
        // Re-render invalidates find ranges; reset the Swift counter to the
        // neutral "unknown" state (total -1) rather than a false "0 of 0".
        clearFind();
        post("findResult", { current: 0, total: -1 });
        if (!md) md = buildRenderer();
        if (!md) {
            showToast("Renderer not loaded. Run 'just fetch-vendor' to install vendored libs.");
            article.innerHTML = `<pre style="white-space:pre-wrap">${escapeHtml(payload.source || "")}</pre>`;
            post("outline", { items: [] });
            return false;
        }

        // Update <base> so relative URLs in the source resolve against the doc dir
        let base = document.querySelector("base");
        if (!base) {
            base = document.createElement("base");
            document.head.appendChild(base);
        }
        if (payload.docBase) base.setAttribute("href", payload.docBase);

        // Preserve scroll position: by content when the block being read can
        // be found again, by pixels otherwise.
        const prevScroll = window.scrollY;
        const prevHeight = document.documentElement.scrollHeight;
        const anchor = !isNav && lastSource !== null ? captureScrollAnchor(article) : null;
        const oldSource = lastSource;

        currentFileName = payload.fileName || "";

        // Per-render slug counter for heading-id de-duplication
        const slugCount = new Map();

        const fm = core.stripFrontMatter(payload.source || "");
        const src = fm.body;
        const frontMatterLines = fm.lineCount;

        // Parse → tokens (with line maps) → render, instead of md.render(),
        // so we can pull heading source-line numbers off the tokens.
        let tokens;
        let html;
        const stampKey = newStampKey();
        try {
            const env = { wikiIndex: renderIndex, lineOffset: frontMatterLines, stampKey: stampKey };
            tokens = md.parse(src, env);
            html = md.renderer.render(tokens, md.options, env);
        } catch (err) {
            const msg = "Markdown render error: " + (err && err.message ? err.message : String(err));
            post("error", { message: msg });
            showToast(msg);
            return false;
        }

        article.innerHTML = html;
        dropClobberingNames(article);
        dropForgedStamps(article, stampKey);
        lastSource = payload.source || "";

        // Document stats for the native word-count pill — computed here, before
        // decorateContent injects chrome text ("Copy", language badges) and
        // before KaTeX/Mermaid run, so the count reflects only document prose.
        {
            const { wordCount, readingMinutes } = window.markeeUtil;
            const words = wordCount(article.textContent || "");
            post("docStats", { words: words, minutes: readingMinutes(words) });
        }

        // Assign ids to headings + build outline
        const items = [];
        const headingEls = Array.from(article.querySelectorAll("h1, h2, h3, h4, h5, h6"));
        // The page's own ids (#content, #toast, …) are reserved: a "## Toast"
        // heading taking id="toast" picked up the toast's fixed-position CSS
        // and was overwritten by the next toast. Explicit document ids that
        // collide are dropped; the rest are taken before slugging so generated
        // slugs never duplicate them.
        const pageIds = new Set();
        document.querySelectorAll("[id]").forEach((el) => {
            if (el === article || !article.contains(el)) pageIds.add(getAttr(el, "id"));
        });
        article.querySelectorAll("[id]").forEach((el) => {
            const id = getAttr(el, "id");
            if (pageIds.has(id)) removeAttr(el, "id");
            else slugCount.set(id, 1);
        });
        pageIds.forEach((id) => slugCount.set(id, 1));
        // Markdown headings carry data-line from render-core; raw-HTML <hN>
        // tags have no source map, so their outline entry has no line.
        headingEls.forEach((h) => {
            const level = parseInt(h.tagName.substring(1), 10);
            const title = h.textContent || "";
            const id = h.id || slugify(title, slugCount);
            h.id = id;
            const item = { id, level, title };
            if (h.dataset.line !== undefined) item.line = Number(h.dataset.line);
            items.push(item);
        });
        post("outline", { items });

        // Re-wire the active-heading observer to the new heading set.
        // Disconnect happens inside rebuildHeadingObserver — calling it
        // here (rather than at the end of render) prevents the old
        // observer from briefly observing detached nodes.
        rebuildHeadingObserver(headingEls);

        // Task items arrive with data-line (their line in the ORIGINAL file,
        // front matter included) stamped by render-core from the token maps.
        // readOnly (Quick Look) renders checkboxes non-interactive — a click
        // there cannot write back to the file, so don't pretend it can.
        const readOnly = !!payload.readOnly;
        const taskItems = article.querySelectorAll("li.task-list-item[data-line]");
        taskItems.forEach((li) => {
            const cb = li.querySelector('input[type="checkbox"]');
            if (cb) {
                if (readOnly) {
                    cb.disabled = true;
                } else {
                    cb.addEventListener("click", onTaskToggle);
                }
            }
        });

        // Screen-only affordances (copy/lang badges, heading anchors). After
        // outline + task wiring so it can't perturb heading textContent.
        decorateContent(article, payload);

        renderMath(article);

        // Mermaid — the 2.5 MB bundle is loaded on demand only when the
        // document actually contains a diagram. Diagram-free renders never
        // pay the parse cost (matters most for fresh Quick Look processes).
        // Unchanged diagrams come from the cache now, before the scroll is
        // restored, so only new ones change height later.
        const diagrams = prepareMermaid(article);
        if (diagrams.total) {
            ensureMermaid(() => runMermaid(article, gen, false));
        }

        // Restore scroll — but a navigation lands at the top of the new doc
        // (then jumps to a fragment if the link had one). Same-file re-renders
        // keep the reader's position.
        const anchorEl = anchor ? findScrollAnchor(article, anchor, oldSource, lastSource) : null;
        if (isNav) {
            window.scrollTo(0, 0);
            if (payload.scrollTo) scrollToHeading(payload.scrollTo);
        } else if (anchorEl) {
            scrollToAnchor(anchorEl, anchor);
            if (!readOnly) startSettling(article, anchorEl, anchor, gen, diagrams.uncached === 0);
        } else {
            const newHeight = document.documentElement.scrollHeight;
            const ratio = prevHeight > 0 ? prevScroll / prevHeight : 0;
            const targetY = Math.min(prevScroll, Math.max(0, newHeight - window.innerHeight));
            if (Math.abs(newHeight - prevHeight) / Math.max(prevHeight, 1) > 0.5) {
                window.scrollTo(0, ratio * newHeight);
            } else {
                window.scrollTo(0, targetY);
            }
        }
        return true;
    }

    // ---- content-anchored scroll ------------------------------------------
    let renderGen = 0;
    let lastSource = null;     // the source the page shows, for mapping lines

    // The innermost stamped block straddling the viewport top. With none (the
    // top falls in a gap), the last block ending above it, held by its
    // bottom edge, so text inserted into the gap stays in view; with none of
    // those either (the top of the document), null: the pixel restore keeps
    // scrollY. Boxless blocks (display: contents wrappers, a block hidden
    // behind Quick Edit) report an all-zero rect and are skipped.
    function captureScrollAnchor(article) {
        let best = null, above = null;
        for (const e of article.querySelectorAll("[data-line]")) {
            const r = boxOf(e);
            if (r.width === 0 && r.height === 0) continue;
            if (r.top > 0) {
                if (!best && above) best = { el: above.el, offset: above.bottom, edge: "bottom" };
                break;
            }
            if (r.bottom > 0) best = { el: e, offset: r.top, edge: "top" };
            else above = { el: e, bottom: r.bottom };
        }
        if (!best) return null;
        const line = Number(getAttr(best.el, "data-line"));
        if (!Number.isInteger(line)) return null;
        const tag = LOCAL_NAME.call(best.el);
        return { line, tag, depth: sameLineDepth(best.el, article, line, tag), offset: best.offset, edge: best.edge };
    }

    // ul > li > p (and nested lists) can share a start line; same-line,
    // same-tag blocks nest, so their depth picks the same one back.
    function sameLineDepth(el, article, line, tag) {
        let depth = 0;
        for (let p = PARENT_ELEMENT.call(el); p && p !== article; p = PARENT_ELEMENT.call(p)) {
            if (LOCAL_NAME.call(p) === tag && Number(getAttr(p, "data-line")) === line) depth++;
        }
        return depth;
    }

    function findScrollAnchor(article, anchor, oldSource, newSource) {
        const line = window.markeeUtil.mapLineThroughEdit(oldSource, newSource, anchor.line);
        if (line === null) return null;
        for (const e of article.querySelectorAll('[data-line="' + line + '"]')) {
            if (LOCAL_NAME.call(e) !== anchor.tag || sameLineDepth(e, article, line, anchor.tag) !== anchor.depth) continue;
            const r = boxOf(e);
            return r.width === 0 && r.height === 0 ? null : e;
        }
        return null;
    }

    // Instant on purpose: this restores a position, it isn't a jump. A block
    // that lost its box since (Quick Edit hid it) reads as all zeros: leave
    // the view alone rather than scroll by the stale offset.
    function scrollToAnchor(el, anchor) {
        if (!IS_CONNECTED.call(el)) return;
        const r = boxOf(el);
        if (r.width === 0 && r.height === 0) return;
        const dy = (anchor.edge === "bottom" ? r.bottom : r.top) - anchor.offset;
        if (Math.abs(dy) >= 0.5) window.scrollTo(0, window.scrollY + dy);
    }

    // Diagrams drawn and images decoded after the restore move the anchor;
    // follow it until they are all in (or 2 s pass), unless the reader
    // scrolls first. Never in readOnly (Quick Look).
    let settling = null;

    function stopSettling() {
        if (!settling) return;
        if (settling.observer) settling.observer.disconnect();
        clearTimeout(settling.timer);
        settling = null;
    }

    function startSettling(article, el, anchor, gen, mermaidDone) {
        stopSettling();
        const s = { gen, mermaidDone, images: 0 };
        settling = s;
        s.reapply = () => {
            if (settling !== s) return;
            scrollToAnchor(el, anchor);
            if (s.mermaidDone && s.images === 0) stopSettling();
        };
        article.querySelectorAll("img").forEach((img) => {
            // Images above the anchor move it; with a bottom edge, so do its own.
            const pos = EL.compareDocumentPosition.call(img, el);
            const moves = (pos & Node.DOCUMENT_POSITION_FOLLOWING) ||
                (anchor.edge === "bottom" && (pos & Node.DOCUMENT_POSITION_CONTAINS));
            if (img.complete || !moves) return;
            s.images++;
            const done = () => { s.images--; s.reapply(); };
            img.addEventListener("load", done, { once: true });
            img.addEventListener("error", done, { once: true });
        });
        if ("ResizeObserver" in window) {
            s.observer = new ResizeObserver(() => s.reapply());
            s.observer.observe(article);
        }
        s.timer = setTimeout(() => { if (settling === s) stopSettling(); }, 2000);
        s.reapply();
    }

    function mermaidSettled(gen) {
        if (!settling || settling.gen !== gen) return;
        settling.mermaidDone = true;
        settling.reapply();
    }

    // Not `scroll`: our own scrollTo fires that.
    const SCROLL_KEYS = new Set(["ArrowUp", "ArrowDown", "PageUp", "PageDown", "Home", "End", " ", "Spacebar"]);
    window.addEventListener("wheel", stopSettling, { capture: true, passive: true });
    window.addEventListener("touchstart", stopSettling, { capture: true, passive: true });
    window.addEventListener("mousedown", stopSettling, true);
    window.addEventListener("keydown", (ev) => { if (SCROLL_KEYS.has(ev.key)) stopSettling(); }, true);

    // decodeURIComponent throws on stray `%` (e.g. `#50%-off`); fall back raw.
    function safeDecode(s) {
        try { return decodeURIComponent(s); } catch (_) { return s; }
    }

    // As in HTML's own fragment lookup, a legacy `<a name="…">` (common in
    // READMEs converted from HTML) is the target when no element has the id.
    function scrollToHeading(id) {
        stopSettling();
        const content = document.getElementById("content");
        const el = document.getElementById(id) ||
            (content && content.querySelector('a[name="' + CSS.escape(String(id)) + '"]'));
        if (el) EL.scrollIntoView.call(headingBox(el), { behavior: scrollBehavior(), block: "start" });
    }

    // ---- lazy Mermaid -------------------------------------------------------
    // "unloaded" | "loading" | "ready"
    let mermaidState = "unloaded";
    let mermaidWaiters = [];

    // Load mermaid.min.js (UMD bundle — not the ESM split build) once. On load,
    // dispatch markee:mermaid-ready (the existing listener runs mermaid.initialize
    // synchronously during dispatch), THEN invoke each queued `then`. On failure
    // the queue is dropped — diagrams stay as code — and a later render retries.
    function ensureMermaid(then) {
        if (mermaidLib()) { then(); return; }
        mermaidWaiters.push(then);
        if (mermaidState === "loading") return;
        mermaidState = "loading";
        const s = document.createElement("script");
        s.src = "markee-app://app/vendor/mermaid/mermaid.min.js";
        s.onload = () => {
            mermaidState = "ready";
            window.dispatchEvent(new Event("markee:mermaid-ready"));
            const waiters = mermaidWaiters;
            mermaidWaiters = [];
            waiters.forEach((fn) => fn());
        };
        s.onerror = () => {
            mermaidState = "unloaded";
            mermaidWaiters = [];
            post("error", { message: "Mermaid failed to load; diagrams are shown as code." });
        };
        document.head.appendChild(s);
    }

    // Effective theme: the Preferences override (data-theme) wins over the OS.
    function mermaidTheme() {
        const forced = document.documentElement.getAttribute("data-theme");
        const dark = forced ? forced === "dark" : matchMedia("(prefers-color-scheme: dark)").matches;
        return dark ? "dark" : "default";
    }

    // The loaded library, or null. Never test `window.mermaid` for truthiness:
    // a heading slugged "mermaid" (`## Mermaid`) makes it the <h2> element via
    // named window access until the script loads.
    function mermaidLib() {
        const m = window.mermaid;
        return mermaidState === "ready" && m && typeof m.run === "function" ? m : null;
    }

    // The theme Mermaid was last initialized with; a redraw happens only when
    // the effective theme moves away from it.
    let mermaidThemeInUse = null;

    function initMermaid() {
        try {
            mermaidThemeInUse = mermaidTheme();
            // look/layout pinned explicitly: Mermaid 12 changes both defaults
            // (re-laying out and recolouring existing diagrams), so a future
            // bump keeps today's appearance unless we opt in.
            mermaidLib().initialize({
                startOnLoad: false, theme: mermaidThemeInUse, look: "classic", layout: "dagre"
            });
        } catch (_) { /* ignore */ }
    }

    // mermaid.run calls are chained, never concurrent: two overlapping runs
    // over the same <pre> fight over its contents ("x.firstChild is null").
    let mermaidQueue = Promise.resolve();

    // Drawn SVG markup by theme + epoch + source, kept across renders so an
    // unchanged diagram is never laid out again. The epoch moves on every
    // clear (theme, settings, zoom), so a run that started before a clear
    // can't store what it drew under the new settings.
    const mermaidCache = new Map();
    let mermaidEpoch = 0;
    let mermaidIdSeq = 0;
    // The source each diagram had at render time, read by us, not from the
    // document's own (forgeable) attributes.
    const mermaidSources = new WeakMap();

    const mermaidKey = (source) => mermaidTheme() + "\n" + mermaidEpoch + "\n" + source;

    function clearMermaidCache() {
        mermaidCache.clear();
        mermaidEpoch++;
    }

    // The ids a Mermaid SVG cross-references (markers, url(#…) refs, the
    // scoped <style>, aria-labelledby) begin with the root svg's
    // `mermaid-<Date.now()>`, so a copy gets a fresh root in a namespace
    // Mermaid never emits. (Sequence diagrams also emit fixed `actorN` ids
    // that every drawing shares, cached or not.) The root ends in a digit;
    // the lookahead keeps `mermaid-12` out of `mermaid-123`.
    function reIdSvg(markup, id) {
        const m = /^\s*<svg\b[^>]*?\sid="([^"]+)"/.exec(markup);
        if (!m) return markup;
        const root = m[1].replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
        return markup.replace(new RegExp(root + "(?![0-9])", "g"), id);
    }
    const nextMermaidId = () => "markee-mermaid-" + (++mermaidIdSeq);

    const mermaidSvgOf = (el) => {
        const svg = FIRST_ELEMENT_CHILD.call(el);
        return svg && LOCAL_NAME.call(svg) === "svg" ? svg : null;
    };

    // Runs during render(): records each diagram's source and swaps in the
    // cached drawing where there is one, marked as Mermaid marks its own.
    function prepareMermaid(article) {
        const els = article.querySelectorAll("pre.mermaid");
        let uncached = 0;
        els.forEach((el) => {
            const source = TEXT_CONTENT.get.call(el);
            mermaidSources.set(el, source);
            removeAttr(el, "data-processed");
            const svg = mermaidLib() ? mermaidCache.get(mermaidKey(source)) : undefined;
            if (svg === undefined) { uncached++; return; }
            INNER_HTML.set.call(el, reIdSvg(svg, nextMermaidId()));
            setAttr(el, "data-processed", "true");
        });
        return { total: els.length, uncached };
    }

    // Only a clean drawing is cached: Mermaid's error output is a <div>
    // around an svg[aria-roledescription=error] with an .error-icon.
    function harvestMermaid(pending) {
        pending.forEach(({ el, source, key }) => {
            if (!IS_CONNECTED.call(el) || mermaidSources.get(el) !== source) return;
            const svg = mermaidSvgOf(el);
            if (!svg || getAttr(svg, "aria-roledescription") === "error" || svg.querySelector(".error-icon")) return;
            mermaidCache.set(key, INNER_HTML.get.call(el));
        });
    }

    // Mermaid removes, then draws into, whatever element already has the id
    // it picks (`mermaid-<Date.now()>`): two diagrams drawn in the same
    // millisecond put the second into the first one's <svg>. Each drawing
    // moves to our namespace before the next is drawn.
    function reIdDrawn(pending, id) {
        for (const { el } of pending) {
            const svg = mermaidSvgOf(el);
            if (!svg || getAttr(svg, "id") !== id) continue;
            INNER_HTML.set.call(el, reIdSvg(INNER_HTML.get.call(el), nextMermaidId()));
            return;
        }
    }

    function pruneMermaidCache(article) {
        const keep = new Set();
        article.querySelectorAll("pre.mermaid").forEach((el) => {
            if (mermaidSources.has(el)) keep.add(mermaidKey(mermaidSources.get(el)));
        });
        for (const k of Array.from(mermaidCache.keys())) if (!keep.has(k)) mermaidCache.delete(k);
    }

    // Draws the diagrams render() couldn't take from the cache. A run queued
    // for an older render does nothing (its DOM is gone; the newer render
    // queued its own). `redraw` (theme change) draws every diagram again.
    function runMermaid(article, gen, redraw) {
        const mermaid = mermaidLib();
        if (!mermaid) return;
        mermaidQueue = mermaidQueue.then(() => {
            if (gen !== renderGen) return;
            // The theme may have changed while no diagram was on screen.
            if (mermaidTheme() !== mermaidThemeInUse) initMermaid();
            const epoch = mermaidEpoch;
            const pending = [];
            article.querySelectorAll("pre.mermaid").forEach((el) => {
                const source = mermaidSources.has(el) ? mermaidSources.get(el) : TEXT_CONTENT.get.call(el);
                if (redraw && hasAttr(el, "data-processed")) {
                    TEXT_CONTENT.set.call(el, source);
                    removeAttr(el, "data-processed");
                }
                if (hasAttr(el, "data-processed")) return;
                pending.push({ el, source, key: mermaidKey(source) });
            });
            // mermaid.run rejects with the first error only after drawing
            // every node, so the good ones are harvested either way.
            const finish = () => {
                if (epoch === mermaidEpoch) harvestMermaid(pending);
                pruneMermaidCache(article);
                if (!redraw) mermaidSettled(gen);
            };
            if (!pending.length) { finish(); return; }
            return mermaid.run({ nodes: pending.map((p) => p.el), postRenderCallback: (id) => reIdDrawn(pending, id) })
                .then(finish, (e) => { finish(); throw e; });
        }).catch((e) => {
            post("error", { message: "Diagram rendering failed: " + errMsg(e) });
        });
    }

    // ---- find ---------------------------------------------------------------
    // JS-owned find. Primary path uses the CSS Custom Highlight API (Range-keyed,
    // no DOM mutation, never leaks into Export/Print). When unavailable, falls
    // back to window.find (current match only; total reported as -1 = unknown).
    let findState = { query: "", ranges: [], current: -1 };

    // The two Highlight objects are registered once and mutated in place.
    // Swapping a fresh Highlight in under the same registry key makes WebKit
    // repaint only the *incoming* ranges' text nodes, so a text node that
    // matched the old query but not the new one keeps its stale paint — typing
    // "f" then "freeze" left stray "f"s highlighted in every text node with no
    // "freeze" in it (inline markup splits a paragraph into many such nodes).
    // Removing each range from the registered Highlight invalidates it.
    let hlAll = null, hlCurrent = null;

    function highlightSupported() {
        return !!(window.CSS && CSS.highlights && typeof window.Highlight === "function");
    }

    function ensureHighlights() {
        if (!hlAll) { hlAll = new Highlight(); CSS.highlights.set("markee-find", hlAll); }
        if (!hlCurrent) { hlCurrent = new Highlight(); CSS.highlights.set("markee-find-current", hlCurrent); }
    }

    // Per-range delete rather than clear(): each removal invalidates its own
    // text node, which is exactly the repaint that was going missing.
    function emptyHighlight(hl) {
        if (!hl) return;
        for (const r of Array.from(hl)) hl.delete(r);
    }

    function clearFind() {
        findState = { query: "", ranges: [], current: -1 };
        if (highlightSupported()) {
            ensureHighlights();
            emptyHighlight(hlAll);
            emptyHighlight(hlCurrent);
        }
    }

    // .katex-mathml is KaTeX's visually-hidden MathML twin, and
    // .markee-quickedit-source the block hidden behind an open edit: matches
    // there would be counted but never visible. Form controls' text isn't prose.
    const FIND_REJECT_CLASSES = ".markee-chrome, .markee-quickedit-source, .katex-mathml";
    const FIND_REJECT_TAGS = new Set(["script", "style", "button", "select", "textarea"]);
    // Inline but not text: a phrase never runs across one.
    const FIND_BREAK_TAGS = new Set(["br", "img", "picture", "video", "audio", "iframe", "object", "embed",
        "canvas", "input"]);
    // A match never spans two of these. A `.katex` span keeps a formula's
    // spans one run of text, apart from the prose around it.
    const FIND_BLOCK_TAGS = new Set(["address", "article", "aside", "blockquote", "caption", "dd", "details",
        "dialog", "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3",
        "h4", "h5", "h6", "header", "hgroup", "hr", "legend", "li", "main", "menu", "nav", "ol", "p", "pre",
        "section", "summary", "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul"]);
    const isFindBlock = (el, name) =>
        FIND_BLOCK_TAGS.has(name) || (name === "span" && classListOf(el).contains("katex"));

    // The group a text node belongs to: its nearest block (or `root`), or the
    // node itself inside an SVG, where each Mermaid label stands alone.
    function findGroupKey(node, root) {
        let block = null;
        for (let el = PARENT_ELEMENT.call(node); el && el !== root; el = PARENT_ELEMENT.call(el)) {
            const name = LOCAL_NAME.call(el);
            if (name === "svg") return node;
            if (!block && isFindBlock(el, name)) block = el;
        }
        return block || root;
    }

    // Matches run across the adjacent text nodes of one block (inline markup
    // and highlight.js split a phrase into many), so the text is gathered into
    // groups: a new one starts at a block boundary, a <br>, image, media or
    // form control, a skipped subtree, and for every text node of an SVG.
    // Element checks are tag-name set lookups, and text nodes sharing a parent
    // share a group, so a keystroke's walk stays cheap on long documents.
    function buildFindRanges(root, query) {
        const { findMatchesInSegments } = window.markeeUtil;
        const ranges = [];
        let group = [], groupKey = null, lastParent = null, broken = false;
        const flush = () => {
            if (!group.length) return;
            for (const m of findMatchesInSegments(group.map((n) => n.nodeValue), query)) {
                try {
                    const r = document.createRange();
                    r.setStart(group[m.startSeg], m.startOff);
                    r.setEnd(group[m.endSeg], m.endOff);
                    ranges.push(r);
                } catch (_) { /* one bad node must not abort find */ }
            }
            group = [];
        };
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
            acceptNode(node) {
                if (!(node instanceof Element)) {
                    return node.nodeValue ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP;
                }
                const name = LOCAL_NAME.call(node);
                if (FIND_REJECT_TAGS.has(name) || matchesOf(node, FIND_REJECT_CLASSES)) {
                    broken = true;
                    return NodeFilter.FILTER_REJECT;
                }
                if (FIND_BREAK_TAGS.has(name) || isFindBlock(node, name)) broken = true;
                return NodeFilter.FILTER_SKIP;
            }
        });
        let node;
        while ((node = walker.nextNode())) {
            const parent = PARENT_ELEMENT.call(node);
            if (!parent) continue;
            let key = groupKey;
            // An SVG label's key is the text node itself: never reused.
            if (parent !== lastParent || broken || !(groupKey instanceof Element)) {
                key = findGroupKey(node, root);
                lastParent = parent;
            }
            if (broken || key !== groupKey || key === node) flush();
            broken = false;
            groupKey = key;
            group.push(node);
        }
        flush();
        return ranges;
    }

    function applyFindHighlights() {
        if (!highlightSupported()) return;
        ensureHighlights();
        emptyHighlight(hlAll);
        for (const r of findState.ranges) hlAll.add(r);
        emptyHighlight(hlCurrent);
        if (findState.current >= 0 && findState.ranges[findState.current]) {
            hlCurrent.add(findState.ranges[findState.current]);
        }
    }

    function scrollRangeIntoView(range) {
        stopSettling();
        const rect = range.getBoundingClientRect();
        if (rect.top < 0 || rect.bottom > window.innerHeight) {
            window.scrollTo({ top: window.scrollY + rect.top - window.innerHeight * 0.3, behavior: scrollBehavior() });
        }
    }

    function find(query, opts) {
        opts = opts || {};
        const article = document.getElementById("content");
        const q = String(query || "");
        if (!article || !q) { clearFind(); post("findResult", { current: 0, total: 0 }); return; }

        if (!highlightSupported()) {
            const found = typeof window.find === "function"
                ? window.find(q, false, !!opts.backwards, true, false, false, false)
                : false;
            post("findResult", { current: found ? 1 : 0, total: found ? -1 : 0 });
            return;
        }

        if (q !== findState.query) {
            const ranges = buildFindRanges(article, q);
            findState = { query: q, ranges: ranges, current: -1 };
        }
        const total = findState.ranges.length;
        if (total === 0) { applyFindHighlights(); post("findResult", { current: 0, total: 0 }); return; }
        findState.current = opts.backwards
            ? (findState.current - 1 + total) % total
            : (findState.current + 1) % total;
        applyFindHighlights();
        scrollRangeIntoView(findState.ranges[findState.current]);
        post("findResult", { current: findState.current + 1, total: total });
    }

    // ---- export standalone HTML --------------------------------------------
    async function fetchAsDataURL(url) {
        return blobAsDataURL(await (await fetch(url)).blob());
    }

    function blobAsDataURL(blob) {
        return new Promise((resolve, reject) => {
            const r = new FileReader();
            r.onerror = reject;
            r.onload = () => resolve(r.result);
            r.readAsDataURL(blob);
        });
    }

    // Replace each relative woff2 url() in `css` with a data URI. The woff/ttf
    // fallbacks in the same src list aren't vendored and are left to fail.
    async function inlineFontURLs(css, sheetHref) {
        const urls = Array.from(new Set(css.match(/url\((?!data:)[^)]+\.woff2\)/g) || []));
        for (const u of urls) {
            const rel = u.slice(4, -1).replace(/^["']|["']$/g, "");
            try {
                const data = await fetchAsDataURL(new URL(rel, sheetHref).href);
                css = css.split(u).join(`url(${data})`);
            } catch (_) { /* leave it */ }
        }
        return css;
    }

    // Document named properties override its built-ins: raw `<img
    // name="getElementById">` or `<form name="body">` turned document.* into
    // that element and broke every later render. Captured at load, so a
    // clobbered `document` can't vouch for itself. An <img> is exposed by id
    // only when it also has a name, so `img[name]` covers that case.
    const DOC_PROTO = Object.getPrototypeOf(document);
    const NAMED_SELECTOR = "embed[name], form[name], iframe[name], img[name], object[name], object[id]";
    const clobbers = (v) => v in DOC_PROTO || v === "location";
    function dropClobberingNames(root) {
        root.querySelectorAll(NAMED_SELECTOR).forEach((e) => {
            ["name", "id"].forEach((a) => {
                if (hasAttr(e, a) && clobbers(getAttr(e, a))) removeAttr(e, a);
            });
        });
    }

    function newStampKey() {
        const bytes = new Uint8Array(16);
        if (window.crypto && window.crypto.getRandomValues) window.crypto.getRandomValues(bytes);
        else for (let i = 0; i < bytes.length; i++) bytes[i] = Math.floor(Math.random() * 256);
        return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
    }

    // Raw HTML can carry its own data-line / data-line-end, which task
    // write-back and Quick Edit would follow. Only stamps that carry this
    // render's key came from render-core's token maps.
    // Names are matched case-insensitively: attribute-name case only folds for
    // HTML elements, not foreign (SVG/MathML) content.
    const STAMP_ATTR = core.STAMP_ATTR;
    function dropForgedStamps(root, key) {
        root.querySelectorAll("*").forEach((e) => {
            const names = attrNames(e).filter((n) => STAMP_ATTR.test(n));
            if (!names.length) return;
            const genuine = names.length === 3 && getAttr(e, "data-markee-stamp") === key &&
                hasAttr(e, "data-line") && hasAttr(e, "data-line-end");
            names.forEach((n) => {
                if (!genuine || n === "data-markee-stamp") removeAttr(e, n);
            });
        });
    }

    // The wrapper only carries a raw-HTML block's source range for Quick Edit.
    function unwrapHtmlBlocks(root) {
        root.querySelectorAll(".markee-html-block").forEach(unwrapEl);
    }

    // `file:`: images the export couldn't inline stay relative to the file.
    const EXPORT_CSP = "default-src 'none'; img-src data: file: https: http:; style-src 'unsafe-inline'; " +
        "font-src data:; media-src data: file: https:; form-action 'none'; base-uri 'none'";

    // Inlined images bloat the export by a third again (base64); past these
    // an image stays relative, which EXPORT_CSP's `file:` lets load beside it.
    const EXPORT_IMAGE_LIMITS = { image: 10 * 1024 * 1024, total: 50 * 1024 * 1024 };

    async function fetchImageBlob(src, maxBytes) {
        const res = await fetch(src);
        if (!res.ok) return null;
        if (Number(res.headers.get("Content-Length")) > maxBytes) {
            if (res.body) res.body.cancel().catch(() => {});
            return null;
        }
        const blob = await res.blob();
        return blob.size <= maxBytes ? blob : null;
    }

    // `limits` ({image, total} bytes) is a test hook; Swift passes none.
    async function exportStandalone(limits) {
        const caps = Object.assign({}, EXPORT_IMAGE_LIMITS, limits);
        const article = document.getElementById("content");
        if (!article) return "";
        const clone = article.cloneNode(true);
        // Screen-only chrome (copy buttons, badges, heading anchors) never
        // ships in canonical exports.
        clone.querySelectorAll(".markee-chrome").forEach(removeEl);
        // EXPORT_CSP can't stop navigation: a document's meta refresh would
        // redirect whoever opens the exported file.
        clone.querySelectorAll("meta[http-equiv]").forEach((e) => {
            if (getAttr(e, "http-equiv").trim().toLowerCase() === "refresh") removeEl(e);
        });
        // A block open in Quick Edit is only hidden on screen; export its saved form.
        clone.querySelectorAll(".markee-quickedit-source").forEach((e) => classListOf(e).remove("markee-quickedit-source"));
        // Source-line stamps only mean something next to the file on disk.
        clone.querySelectorAll("[data-line],[data-line-end]").forEach((e) => { removeAttr(e, "data-line"); removeAttr(e, "data-line-end"); });
        unwrapHtmlBlocks(clone);
        clone.querySelectorAll("[data-mermaid-source]").forEach((e) => removeAttr(e, "data-mermaid-source"));

        // Inline images as data URIs. Fetched in parallel, but the total cap
        // is spent in document order so the result doesn't depend on timing.
        const imgs = Array.from(clone.querySelectorAll("img")).filter((img) => {
            const src = img.getAttribute("src");
            return src && !/^data:/i.test(src);
        });
        const blobs = await Promise.all(imgs.map((img) =>
            fetchImageBlob(img.getAttribute("src"), caps.image).catch(() => null)));
        let inlined = 0;
        await Promise.all(imgs.map(async (img, i) => {
            const blob = blobs[i];
            if (!blob || inlined + blob.size > caps.total) return;
            inlined += blob.size;
            try {
                img.setAttribute("src", await blobAsDataURL(blob));
            } catch (_) { /* leave src as-is */ }
        }));

        // Gather stylesheets. Skip the screen-scoped user-css block and the
        // dark highlight sheet: exported HTML ships canonical (default, light)
        // look, like Print/PDF — the recipient shouldn't inherit the author's
        // theme, accent, font or custom CSS. Any other sheet keeps its media
        // scope, which inlining would otherwise drop.
        const hasMath = !!clone.querySelector(".katex");
        const sheets = Array.from(document.querySelectorAll('link[rel="stylesheet"], style'));
        const cssParts = [];
        for (const s of sheets) {
            if (s.id === "markee-user-css" || s.id === "hljs-dark") continue;
            let css;
            if (s.tagName === "STYLE") {
                css = s.textContent;
            } else {
                const href = s.getAttribute("href"); if (!href) continue;
                try {
                    css = await (await fetch(href)).text();
                    // KaTeX's @font-face urls are relative to its sheet and
                    // wouldn't resolve beside the exported file: inline them.
                    if (hasMath && /katex/i.test(href)) css = await inlineFontURLs(css, href);
                } catch (_) { continue; }
            }
            const media = s.getAttribute("media");
            cssParts.push(media && media !== "all" ? `@media ${media} {\n${css}\n}` : css);
        }

        // The export leaves template.html's CSP behind, and the raw HTML it
        // carries would run wherever the file is opened. Nothing in it needs
        // script: styles are inline, fonts and local images are data: URLs.
        const head = `<!doctype html>
<html lang="en" data-theme="light">
<head>
<meta http-equiv="Content-Security-Policy" content="${EXPORT_CSP}">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${escapeHtml(currentFileName || "Markee export")}</title>
<style>
${cssParts.join("\n\n")}
</style>
</head>
<body>
`;
        const foot = "\n</body>\n</html>\n";
        return head + clone.outerHTML + foot;
    }

    // Flowing plain text of the rendered content: syntax stripped, paragraphs
    // flow. Mirrors exportStandalone's clone-and-strip. innerText (not
    // textContent) so block boundaries become newlines and soft wraps collapse.
    function renderedText() {
        const article = document.getElementById("content");
        if (!article) return "";
        const clone = article.cloneNode(true);
        // Screen-only chrome + KaTeX's hidden MathML tree would pollute/duplicate
        // the text; drop them (same markee-chrome contract exportStandalone uses).
        clone.querySelectorAll(".markee-chrome, .katex-mathml").forEach(removeEl);
        clone.querySelectorAll(".markee-quickedit-source").forEach((e) => classListOf(e).remove("markee-quickedit-source"));
        unwrapHtmlBlocks(clone);
        // innerText needs a laid-out element; a detached clone degrades to
        // textContent (no block breaks). Attach off-screen to force layout.
        clone.style.position = "absolute";
        clone.style.left = "-99999px";
        clone.style.top = "0";
        clone.setAttribute("aria-hidden", "true");
        document.body.appendChild(clone);
        let text = "";
        try { text = clone.innerText || ""; } finally { clone.remove(); }
        return text.replace(/[ \t]+\n/g, "\n").replace(/\n{3,}/g, "\n\n").trim();
    }

    // Unwrapped Markdown (syntax kept). Delegates to reflow.js, reusing the
    // renderer's md instance so it sees the same block grammar; lazily builds it
    // in case reflow is invoked before the first render().
    function reflowMarkdown(source) {
        if (!md) md = buildRenderer();
        if (!window.markeeReflow || !md) return String(source == null ? "" : source);
        return window.markeeReflow.reflow(source, md);
    }

    // ---- zoom ---------------------------------------------------------------
    // Swift drives zoom by calling window.markee.setZoom(factor). CSS `zoom`
    // on <html> reflows text and scales code blocks, images, KaTeX, and
    // Mermaid output uniformly. Invalid/non-positive factors reset to 1.
    function setZoom(factor) {
        const f = Number(factor);
        const zoom = (Number.isFinite(f) && f > 0) ? String(f) : "1";
        if (document.documentElement.style.zoom !== zoom) clearMermaidCache();
        document.documentElement.style.zoom = zoom;
    }

    // ---- settings / theming -------------------------------------------------
    // Swift calls window.markee.applySettings(payload) on ready and on every
    // settings change. Everything here is delivered through the screen-scoped
    // <style id="markee-user-css"> block or the data-theme attribute, so none of
    // it reaches the print stylesheet — PDFs/print stay canonical by construction.
    function applySettings(s) {
        s = s || {};
        const root = document.documentElement;
        // Base font and custom CSS can change the text metrics diagrams were
        // laid out with.
        clearMermaidCache();

        // Theme override: system clears the attribute (OS governs); light/dark
        // force it. The dark highlight.js sheet is OS-gated by default; retarget
        // its media query so syntax colors follow the forced theme.
        const theme = s.theme === "light" || s.theme === "dark" ? s.theme : "system";
        if (theme === "system") {
            root.removeAttribute("data-theme");
        } else {
            root.setAttribute("data-theme", theme);
        }
        const darkSheet = document.getElementById("hljs-dark");
        if (darkSheet) {
            // "screen" (not "all"): the .hljs dark background/foreground come from
            // this sheet directly and outrank theme.css's pre/code rules, so an
            // "all" media would leak the dark code background into Print/PDF/Export.
            // Keep it screen-only so the print path stays canonical (light).
            if (theme === "dark") darkSheet.media = "screen";
            else if (theme === "light") darkSheet.media = "not all";
            else darkSheet.media = "screen and (prefers-color-scheme: dark)";
        }
        redrawMermaidIfThemeChanged();

        // Accent + base font as :root variable overrides, then the user's CSS,
        // all inside the one screen-scoped block.
        const styleEl = document.getElementById("markee-user-css");
        if (styleEl) {
            const vars = [];
            const accent = typeof s.accent === "string" && /^#([0-9a-f]{3}|[0-9a-f]{6})$/i.test(s.accent)
                ? s.accent : "";
            // !important so a user override beats the theme token blocks, which
            // are higher specificity (e.g. :root[data-theme="dark"] is (0,2,0))
            // and set --accent themselves. Safe for print: this whole block is
            // media="screen", so it's inert in PDF/Print regardless of !important.
            if (accent) {
                vars.push(`--accent:${accent} !important`);
                vars.push(`--accent-bg-soft:color-mix(in srgb, ${accent} 7%, transparent) !important`);
            }
            const bf = Number(s.baseFont);
            if (Number.isFinite(bf) && bf > 0) vars.push(`--base-font:${bf}px !important`);
            const rootRule = vars.length ? `:root{${vars.join(";")}}` : "";
            const userCSS = typeof s.userCSS === "string" ? s.userCSS : "";
            styleEl.textContent = rootRule + (userCSS ? "\n" + userCSS : "");
        }
    }

    // ---- expose API ---------------------------------------------------------
    window.markee = {
        render,
        scrollToHeading,
        exportStandalone,
        reflow: reflowMarkdown,
        renderedText,
        setZoom,
        applySettings,
        toast: showToast,
        find,
        clearFind,
        selectedText: () => String(window.getSelection() || ""),
        setEditStandIn,
        setTaskChecked,
        isReadOnly: () => isReadOnly
    };

    // Mermaid loads as a classic UMD <script> on demand (ensureMermaid). Its
    // onload dispatches markee:mermaid-ready; this listener initializes mermaid
    // with the current OS color scheme. Actual diagram rendering is driven by
    // the onload waiter callback queued in render(), not from here.
    window.addEventListener("markee:mermaid-ready", () => {
        if (mermaidLib()) initMermaid();
    });

    // Diagrams are drawn in the theme current at render time; redraw them when
    // the effective theme changes (Preferences override or OS appearance).
    function redrawMermaidIfThemeChanged() {
        if (mermaidThemeInUse === null || mermaidTheme() === mermaidThemeInUse) return;
        clearMermaidCache();
        const article = document.getElementById("content");
        if (!mermaidLib() || !article || !article.querySelector("pre.mermaid")) return;
        initMermaid();
        runMermaid(article, renderGen, true);
    }
    matchMedia("(prefers-color-scheme: dark)").addEventListener("change", redrawMermaidIfThemeChanged);

    window.addEventListener("scroll", scrollHandler, { passive: true });
    window.addEventListener("resize", scrollHandler, { passive: true });

    // Intercept clicks on markee-doc:// links ending in .md — navigate in-window
    // (or open a new window on ⌘/ctrl/middle-click). Capture phase so it beats
    // the default anchor handling. Other link schemes keep their existing path.
    function interceptLinkClick(ev, forceNewWindow) {
        const a = ev.target instanceof Element ? closestOf(ev.target, "a[href]") : null;
        if (!a) return;
        let url;
        try { url = new URL(a.href); } catch (_) { return; }
        if (url.protocol !== "markee-doc:") return;
        const fragment = url.hash ? safeDecode(url.hash.slice(1)) : "";
        // `#id` links (footnotes, TOCs) resolve against <base href> — the doc's
        // directory — so they'd otherwise navigate the main frame away.
        const base = document.querySelector("base");
        const basePath = base ? new URL(base.href).pathname : "";
        if (url.hash && url.pathname === basePath && url.search === "") {
            ev.preventDefault();
            scrollToHeading(fragment);
            return;
        }
        if (isReadOnly) return;
        if (!window.markeeUtil.isMarkdownPath(url.pathname)) return;
        ev.preventDefault();
        post("navigate", {
            path: url.pathname,
            fragment: fragment,
            newWindow: forceNewWindow || ev.metaKey || ev.ctrlKey
        });
    }
    document.addEventListener("click", (ev) => interceptLinkClick(ev, false), true);

    // markdown-it-task-lists wraps each task item's text in a <label>, so a
    // click anywhere in the item activates the checkbox. That made checklist
    // text impossible to select: releasing a selection drag fired a click on
    // the label, which flipped the box (writing to the file) and collapsed the
    // selection. Cancel the label's activation for clicks that end a selection;
    // a deliberate click still toggles. Capture phase, no stopPropagation, so
    // the link interceptor above keeps seeing its clicks.
    let taskPointerDown = { x: 0, y: 0 };
    document.addEventListener("mousedown", (ev) => {
        taskPointerDown = { x: ev.clientX, y: ev.clientY };
    }, true);
    document.addEventListener("click", (ev) => {
        const t = ev.target;
        if (!(t instanceof Element) || !closestOf(t, "li.task-list-item")) return;
        const sel = window.getSelection();
        const suppress = window.markeeUtil.shouldSuppressTaskToggle({
            onCheckbox: matchesOf(t, 'input[type="checkbox"]'),
            hasSelection: !!sel && !sel.isCollapsed,
            dx: ev.clientX - taskPointerDown.x,
            dy: ev.clientY - taskPointerDown.y
        });
        if (suppress) ev.preventDefault();
    }, true);
    document.addEventListener("auxclick", (ev) => {
        if (ev.button === 1) interceptLinkClick(ev, true);   // middle-click
    }, true);

    // Tell Swift we're ready to receive render() calls
    post("ready");
})();
