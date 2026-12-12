# Markee — orientation for Claude Code

A native macOS app that watches a Markdown file on disk and re-renders a
preview every time it's saved. Editor-agnostic. Built with SwiftUI + WKWebView;
the actual rendering happens in JavaScript inside the WebView (markdown-it +
plugins, KaTeX, highlight.js, Mermaid). It also ships a Quick Look preview
extension, per-file Finder thumbnails, and a Markdown document icon, and is
distributed outside the App Store as a Developer-ID-signed, notarized `.app`.

## Run

```sh
just fetch-vendor   # downloads JS/CSS into Resources/web/vendor/ (gitignored) + verifies the manifest
just app            # builds Markee.app at the repo root (never touches /Applications)
just run            # builds + opens
just reset          # wipe ALL local state + relaunch a fresh, un-licensed install
just reset-nudges   # like reset, but force the supporter nudges on immediately (no grace period)
just reset-sandbox  # like reset-nudges, but point at the Polar sandbox (sources .env.local; refuses before wiping unless it names a sandbox URL + org) for licensing tests
just clean-install  # full from-scratch: remove + rebuild + reinstall + wipe + relaunch
just test           # swift test + node --test Tests/*.test.js
just dev            # launch with the Debug menu (MARKEE_DEV_TOOLS=1) + forced nudge/supporter state
just install        # builds, quits Markee, replaces /Applications/Markee.app
just notarize       # builds, signs, notarizes, and staples (see "Signing & notarization")
```

Swift tests need full Xcode — the Command Line Tools have no XCTest. Only if
`xcode-select -p` points at CommandLineTools, prefix with
`DEVELOPER_DIR="$(ls -d /Applications/Xcode*.app | head -1)/Contents/Developer"`
(same for `swiftlint`), or run `sudo xcode-select -s` once. Never run `just reset*`/`clean-install` casually: see the
Polar activation note under invariants.

`swift build` alone produces just the executables in `.build/`; `just app`
assembles the usable `.app` bundle — Info.plist, icons, `Resources/`, and the
two Quick Look extensions under `Contents/PlugIns/`.

## Layout

- `Sources/MarkeeKit/` — shared library used by the app and both extensions
  - `WebRenderer.swift` — headless WKWebView Markdown renderer (Quick Look:
    remote-load block list, template-pinned navigation, throwing `render`)
  - `WeakScriptMessageHandler.swift` — weak trampoline every `markee`
    message-handler registration goes through (avoids the retain cycle)
  - `SchemeHandlers.swift` — `markee-app://` (bundle resources, served
    synchronously on purpose: small, trusted files) and `markee-doc://`
    (rooted at the workspace root; each document keeps its own `<base href>`
    so relative links still resolve — path traversal above the root blocked
    by `resolveSandboxed`). `markee-doc` reads run off the main thread on a
    width-limited queue, refuse non-regular files (403), honour single
    `Range` requests (206 chunks capped by `maxRangeBytes`) and refuse
    whole-file reads over `maxResponseBytes` (413; lower in Quick Look);
    nothing is delivered to a task after WebKit stops it.
  - `FileReader.swift` — encoding-tolerant reader (`readDecodedFile` returns
    the detected encoding + BOM so write-back is byte-compatible)
  - `Timeout.swift`, `ThumbnailLayout.swift` — async-timeout and thumbnail
    page-fit helpers
  - `MarkdownFile.swift` — the shared Markdown extension set (equal to
    Info.plist's declared extensions)
- `Sources/Markee/` — the SwiftUI app
  - `MarkeeApp.swift` — `@main`, `DocumentGroup`, menu commands, CLI installer
  - `MarkdownDocument.swift` — read-only `FileDocument` (no content stored;
    `PreviewView` reloads from disk)
  - `PreviewController.swift` — per-window controller owning the WKWebView +
    FileWatcher; routes JS messages, drives in-window navigation (back/forward)
    and the workspace search palette, and handles export-HTML/PDF, print, zoom,
    settings push, window pinning, open-in-editor, and task-toggle write-back
  - `PreviewView.swift` — SwiftUI view: titlebar + sidebar (outline/files) +
    WebView, plus the workspace search palette overlay (↑/↓ move
    `searchSelection` via a window-scoped `NSEvent` keyDown monitor, since
    `onKeyPress` needs macOS 14; it passes keys through during IME
    composition; ↩ opens the selected row). `PreviewContent` forwards a
    changed `fileURL` (a renamed/moved document) to
    `PreviewController.documentMoved(to:)`
  - `RenameFollow.swift` — pure rename/move-follow decision (injected file
    system queries) and the one path normaliser (`pathKey`/`samePath`, which
    reads the disk to resolve symlinked folders)
  - `WorkspaceModel.swift` / `NavigationHistory.swift` / `WorkspaceSearch.swift`
    — Phase 5 docs-navigation units: the workspace root + `.md` index + file
    tree (`ObservableObject`), the back/forward stack (pure except
    `replacing`, which compares paths through `RenameFollow.samePath`), and full-text
    search with pure ranking and palette-selection (`movedSelection`, clamped)
    functions. `PreviewController` wires them together.
  - `FileWatcher.swift` — kqueue-backed (DispatchSource) with atomic-save
    reattach logic
  - `SupportNudgeState.swift` / `SupportController.swift` / `SupportViews.swift`
    / `LicenseActivation.swift` — optional Polar.sh supporter license: pure
    nudge-cadence logic, the `UserDefaults`-backed controller + key redemption,
    the SwiftUI surfaces (titlebar ♥ → `SupportDrawer` popover, menu, About
    credits), and the pure Polar wire format. Nothing is feature-gated; paying
    only silences the throttled nudges (a support doc at most every 14 days,
    plus milestone celebrations from `SupportMilestones.swift`: the drawer opens
    itself on the highest newly crossed threshold of a kind, and the lower tiers
    it skipped are marked done unshown, deliberately, so nobody gets a backlog;
    each other kind's top tier queues for a later day. At most one a day, never
    on a launch that opens the support doc, in the key window only, re-picked
    and stamped on display, closing itself after 8s unless hovered;
    thresholds continue in fixed steps past the hand-picked list, never
    geometrically) and removes the heart. Activation hits Polar's public
    (unauthenticated) customer-portal endpoint, so no API key ships in the app. `SupportConfig` reads
    `MARKEE_POLAR_BASE_URL`/`MARKEE_POLAR_ORG_ID` from the environment to point
    a local build at the Polar sandbox for testing. **Kill switch:** blanking
    `SupportConfig.productionOrganizationID` hides the whole supporter surface
    (heart, menu items, support doc, milestones); pull the `/support` redirect
    and footer link with it. Live since 1.3.0. Polar products: the one-time "Markee
    License" + yearly "Markee Sustainer" (both on the `/support` checkout) and
    the seat-based yearly "Markee Team License" (`/teams/checkout`). All three
    carry the same license-key benefit, which **must keep an activation limit**:
    the app redeems through `/activate`, and Polar 403s `/activate` for keys
    without activations — which the app reports as "limit reached".
  - `UsageStats.swift` / `UsageTracker.swift` — local-only usage counters
    (documents previewed, re-renders watched, active days, boxes checked) shown
    in the support drawer. Markee's own writes (task toggle, Quick Edit save)
    re-render but aren't "re-renders watched". File paths are stored only as salted, truncated SHA-256
    hashes (salt kept in the same defaults domain — it prevents lookup tables,
    not local guessing); nothing here is ever transmitted.
  - `SettingsStore.swift` / `SettingsView.swift` — Preferences window (Settings
    scene, ⌘,): the `UserDefaults`-backed source of truth (theme override,
    accent, base font, custom-CSS path, update-check, default-float, editor),
    broadcasting `.settingsDidChange`; and the General/Appearance `TabView`.
  - `WindowPinState.swift` / `WindowPinController.swift` /
    `WindowPinCommands.swift` — window pinning: the pure state→AppKit mappings
    (float-on-top, all-spaces/follow-active, ghost-mode dimming), the
    controller applying them with hover/key tracking, and the Window-menu pin
    commands (Float on Top ⌥⌘P, Visible on All Spaces, Move to Active Space,
    Ghost Mode).
  - `MarkeeTitlebar.swift` / `WindowAccessor.swift` — the custom titlebar view
    (centered filename, sidebar toggle, back/forward chevrons, support heart,
    word-count pill) and the `NSWindow` accessor that flips the titlebar flags.
  - `TaskToggle.swift` — pure checkbox-line rewrite behind task write-back.
  - `BlockEdit.swift` / `QuickEditState.swift` / `WindowCloseGuard.swift` /
    `SuddenTerminationGuard.swift` —
    Quick Edit (⌘↩): the pure conflict-checked line-range replacement behind
    write-back, the pure begin/save/focus decision plus the last `editState` /
    `contextBlock` the page reported and `QuickEditMenuChoice` (the right-click
    item: Edit Paragraph/List Item/List/Block/…, Open in Editor at This Line,
    or nothing), the window-delegate shim that vetoes a close over an
    unsaved edit (forwards everything else to SwiftUI's delegate), and the
    per-window sudden-termination hold that keeps logout/restart from killing
    the app past an unsaved edit (one disable at most, given back on deinit). Wiring lives
    in `PreviewController` (⌘↩ command, `saveBlockEdit`, discard confirmation)
    and `MarkeeWebView` (the context item). The main-menu item
    (`QuickEditMenuButton` in `MarkeeApp`) is greyed through the
    `canQuickEdit` focused-scene value, fed `quickEditMenuEnabled`.
  - `DebugCommands.swift` — Debug menu (only with `MARKEE_DEV_TOOLS=1`, i.e.
    `just dev`): licensing-state controls such as Deactivate This Mac.
  - `PreviewController+Export.swift` — print, Export PDF, Export HTML.
  - `BridgeMessage.swift` — typed, pure parse of every `markee` bridge
    message; the trust check stays in `userContentController`.
  - `NavigationPolicy.swift` — pure main-frame/link navigation decisions
    (template-only main frame, link hand-off, safe-to-open file types).
  - `MarkeeWebView.swift` — `WKWebView` subclass reshaping the native
    right-click menu (`arrange`: Quick Edit's Edit … / Open in Editor at This
    Line first, a Copy As ▸ submenu under Copy, Reveal in Finder last; drops
    WebKit's Copy Link with Highlight, Speech, Reload (it would load a fresh
    template: blank preview, orphaned Quick Edit) and the Open … in New
    Window / Download … items (no `WKUIDelegate` or download delegate, so
    they do nothing) by their private `WKMenuItemIdentifier…` strings, which
    `ContextMenuLayoutTests` resolves against WebKit's exported constants).
  - `Updater.swift` — in-app updater (checks GitHub Releases, downloads,
    validates, swaps in place, relaunches); `EditorLauncher.swift` —
    open-in-editor binary resolution + per-editor line-jump argv.
  (This list is a curated overview, not an exhaustive file index.)
- `Sources/MarkeeQuickLookPreview/` — Quick Look preview extension
  (`QLPreviewingController`) → `QuickLookPreview.appex`
- `Sources/MarkeeQuickLookThumbnail/` — Quick Look thumbnail extension
  (`QLThumbnailProvider`) → `QuickLookThumbnail.appex`
- `Resources/web/` — HTML/JS/CSS shipped into every bundle
  - `template.html` — strict CSP, then vendor scripts, then `util.js`,
    `render-core.js`, `reflow.js`, `quick-edit-core.js`, `app.js`, then
    `quick-edit.js` (it extends `window.markee`, so it loads after `app.js`)
  - `app.js` — IIFE wrapping `render`, `scrollToHeading`, `exportStandalone`,
    `reflow`, `renderedText`, `setZoom`, `applySettings`, `find`/`clearFind`,
    `toast`, `selectedText` (seeds ⌘E Use Selection for Find),
    `setEditStandIn` (the open Quick Edit stands in for a heading it hides,
    for scrolling and the active-heading pick), `setTaskChecked`
    (Swift resets a refused click's box during a Quick Edit), `isReadOnly` (read by
    `quick-edit.js`), plus the task-toggle, `#fragment` and in-window `.md`-link
    navigation handlers. Exposes `window.markee`.
  - `util.js` — pure helpers (`slugify`, `pickActiveHeading`, find/selection
    helpers, `scrollBehavior`), UMD so Node can require
    them for tests. Every `app.js` `scrollIntoView`/`scrollTo` with options
    passes `behavior: scrollBehavior()` so Reduce Motion is honoured
    (`theme.test.js` enforces it)
  - `render-core.js` — markdown-it pipeline construction (`createRenderer`,
    `splitFrontMatter`/`stripFrontMatter`, `escapeHtml`, `isSelfContainedHtml`,
    the math tokenizer, the source-range `data-line`/`data-line-end` stamping
    and the `.markee-html-block` wrapper); UMD so Node snapshot tests can require it
  - `quick-edit-core.js` / `quick-edit.js` — Quick Edit: the pure part (UMD,
    Node-tested by `quickedit.test.js`: syntax greying, selection→block
    mapping, context labels, source-line slicing) and the in-place editor that
    swaps a block for a textarea of its source lines. Exposes `beginQuickEdit`,
    `focusQuickEdit`, `saveQuickEdit`, `cancelQuickEdit`, `noticeQuickEdit` and
    `resolveQuickEdit({ok, reason})` on `window.markee` (`reason`: `conflict`
    refuses further saves; `encoding`/`write` show a notice and stay retryable).
  - `reflow.js` — Copy Reflowed Markdown (⌥⌘C): unwraps soft-wrapped
    paragraphs using the same markdown-it parse; exposes `window.markeeReflow`
  - `theme.css` — built-in light/dark theme; code blocks and Quick Edit's
    code-mode editor share `--markee-code-font` / `--markee-code-size`. Text
    tokens (`--fg-dim` included) stay >=4.5:1 on their background in both
    themes, non-text >=3:1; the vendored highlight.js sheets load after it and
    own the code-block background and token colours. Keyboard focus,
    reduced-motion and Increase Contrast rules live here too.
    `ThemeContrastTests` measures the painted colours in WebKit (forced
    light/dark); `Tests/theme.test.js` pins the a11y rules, keeps the two dark
    token blocks identical and checks the Increase Contrast and print ratios.
  - `vendor/` — fetched libs; **gitignored**
- `Resources/Info.plist`, `Resources/QuickLookPreview-Info.plist`,
  `Resources/QuickLookThumbnail-Info.plist` — app and extension bundle plists
- `Resources/QuickLookExtension.entitlements` — App Sandbox entitlements for
  the extensions (see "Signing & notarization")
- `Resources/AppIcon.svg`, `Resources/DocIcon.svg` — icon sources; the `.icns`
  files are built and gitignored
- `Resources/cli/markee` — shell launcher (`open -b com.markee.preview`)
- `scripts/` — `fetch-vendor.sh` (pinned jsdelivr downloads, verified against
  `vendor.sha256`), `build-icon.sh` (`sips` + `iconutil`), `build-app.sh`
  (the one bundle-assembly definition behind `just app` and the release job),
  `sign-app.sh`, `notarize-app.sh`, `check-plist-versions.sh` (the three
  `Resources/*Info.plist` must share CFBundleShortVersionString and
  CFBundleVersion; `--tag` also matches them to a release tag),
  `check-sandbox-env.sh` (the `reset-sandbox` guard: the env file must exist,
  name a `sandbox` base URL and a non-empty org ID)
- `scripts/update-requirement.txt` + `verify-update-requirement.sh` — the
  updater's code requirement for the release pipeline, and the check of a
  built bundle against it
- `scripts/vendor.sha256` — SHA-256 manifest of every vendored file;
  `fetch-vendor.sh` fails on mismatch
- `Tests/MarkeeTests/`, `Tests/MarkeeKitTests/` — Swift unit tests;
  `Tests/{util,render,wikilink,reflow,quickedit,theme}.test.js` — Node `--test` suites
  (helpers, render snapshot + source lines + attrs allowlist, wiki-links,
  reflow, page a11y rules); `Tests/snapshots/sample.html` is the render golden;
  `Tests/fixtures/task-lines.json` is the task-line fixture shared by
  `render.test.js` and `TaskLineFixtureTests`;
  `Tests/ci-config.test.js` pins the workflow hardening below and the plist
  version check; `Tests/docs.test.js` keeps SECURITY/CONTRIBUTING/README in
  step with the code (bridge kinds, export CSP, reveal-in-Finder types,
  licenses) and pins the sandbox guard. Performance tests use `Tests/support/scaling.js`
  (`assertNearLinear`: 4x input must cost well under a quadratic's 16x),
  never a wall-clock budget, which flakes on a loaded runner and can block a
  release (`verify` runs `just test`)
- `.github/workflows/` — `ci.yml` (on push/PR: plist-version check,
  SwiftLint, ShellCheck on `scripts/*.sh` + `Resources/cli/markee`,
  actionlint, then build/test) and `release.yml` (tag-triggered signed +
  notarized release)
- `fixtures/sample.md` — exercises most rendering features
- `site/` + `wrangler.toml` — the markee.sbang.dev landing page, deployed as
  Cloudflare Workers static assets (`_headers` carries its CSP/HSTS; its
  `style-src` has no `'unsafe-inline'`, so no `style=`/`<style>` in any page,
  and asset rules detach `/*`'s Cache-Control with `! Cache-Control`).
  `Tests/site.test.js` pins headers, image hints, OG tags and copy

## How the JS↔Swift bridge works

- Swift loads `markee-app://app/template.html` into the WebView at window open.
- After `app.js` finishes setup, it posts `{kind: "ready"}` via `webkit.messageHandlers.markee` → Swift flips `templateLoaded` and flushes any queued `render`.
- Every file change: Swift reads the file, serializes `{source, fileName, docBase, wikiIndex, readOnly}` to JSON (plus `navigated` and `scrollTo` on cross-file navigation), calls `evaluateJavaScript("window.markee.render(<json>);")`. `wikiIndex` is sent only when it differs from what the page holds (`pageWikiIndex`, reset on every `ready` and failed render); an omitted field means "keep the page's index", and `readOnly` renders never use the cached one.
- JS posts back `ready`, `outline` (sidebar items), `scrollSection` (active heading), `docStats` (word-count pill), `findResult`, `error` (banner), `copyText` (writes the pasteboard), `taskToggle` (checkbox write-back) and `navigate` (in-window/new-window `.md` navigation), and Quick Edit's `blockEdit` (save request: `start`/`end` source lines, `original`, `replacement`), `editState` (`open`/`dirty`/`focused`), `contextBlock` (label/editable/line of the right-clicked block) and `discardRequest` (Esc on a dirty edit; Swift asks, then cancels or refocuses). The full list lives at the top of `app.js`.
- Relative URLs in markdown (e.g. `![](pic.png)`) resolve via a `<base href>` that `app.js` injects per render from the payload's `docBase` (`markee-doc://doc/<docDir-relative-to-workspace-root>/`, from `WorkspaceModel.docBase`). Swift's `DocSchemeHandler` is rooted at the workspace root and serves any file beneath it, with path traversal above the root blocked by `resolveSandboxed`.

## Non-obvious invariants (don't break these)

- **Rendered Markdown is untrusted; `template.html`'s CSP is the boundary.**
  `script-src markee-app:` only — never add `'unsafe-inline'`/`'unsafe-eval'`
  or `markee-doc:` to it (that re-enables `onerror=` handlers and workspace
  `.js`). `markdown-it-attrs` runs with an `allowedAttributes` allowlist; an
  unrestricted attrs plugin emits `on*` attributes regardless of `html: true`.
  `WebRendererTests.test_templateCSPBlocksDocumentScriptButRenders` covers both.
  Exported HTML is a second boundary: `exportStandalone` writes `EXPORT_CSP`
  (`app.js`) as a `<meta>` CSP with `default-src 'none'`, no `script-src`,
  and `base-uri`/`form-action 'none'`. Never loosen its script/form/base
  rules; anything the export emits must fit it (no inline script for
  KaTeX/Mermaid, fonts only as `data:` URLs). A CSP can't stop navigation,
  so `exportStandalone` also strips `<meta http-equiv=refresh>` (covered by
  `test_exportCarriesScriptBlockingCSP`); keep that in its clean-up loop.
  Images are inlined up to `EXPORT_IMAGE_LIMITS` (10 MB each, 50 MB total,
  spent in document order); past those they stay relative. The export inlines local
  images by fetching them cross-origin from `markee-doc:`, which works only
  because `DocFileResponse.read` sends `Access-Control-Allow-Origin` on
  image responses: only when the RESOLVED (post-symlink) file's UTType
  conforms to `.image` (a `leak.png` symlink to `notes.md` gets none), and
  always the fixed `DocSchemeHandler.exportOrigin` (derived from
  `BundleSchemeHandler.scheme`), never an echo of the request's `Origin`.
  Never widen it to text/Markdown/JSON or other types: a document could then
  pull arbitrary workspace files into an HTML file the user shares. Anything
  the export can't inline stays relative, which is why `img-src`/`media-src`
  allow `file:`. `test_exportCarriesScriptBlockingCSP`,
  `test_exportedLocalImageStillLoadsBesideTheFile` and
  `DocSchemeHandlerServingTests.test_corsHeaderOnlyOnImages` cover it.
  Raw HTML can also clobber `document.*` through named elements (`<img
  name=getElementById>`, `<form name=body>`, `<object id=…>`):
  `dropClobberingNames` (checked against `DOC_PROTO`, captured at script
  load) must run immediately after any `innerHTML` insertion of rendered
  document HTML, before any `document` lookup.
  `test_rawHtmlNamesCannotClobberDocument` covers it. Form controls clobber
  their `<form>` the same way (`<input name=remove>` shadows `form.remove`),
  so in `app.js` and `quick-edit.js` any element that can come from the
  document is handled only through the captured `Element.prototype`/
  `Node.prototype` helpers (`closestOf`, `matchesOf`, `removeEl`, `getAttr`,
  `classListOf`, `unwrapEl`, `EL.scrollIntoView.call`), never `el.closest()`
  or `el.remove()` directly, and event targets are checked with
  `instanceof Element`, not by duck-typing `.closest`.
  `test_formControlsCannotBreakPageFeatures` covers it.
- **The main frame only ever holds `template.html`** (`NavigationPolicy`). Any
  other main-frame load would replace the preview and inherit the bridge.
  `#fragment` links resolve against `<base href>` (the doc's directory), so
  `app.js` scrolls them in place instead of letting them navigate. Even the
  template itself loads only when `loadTemplate` asked for it
  (`expectsTemplateLoad`): a document's `<meta http-equiv=refresh>` or
  `location.reload()` is cancelled, or the `ready` recovery would re-render
  the same document and re-arm the reload in a tight loop.
- **The web view owns a private undo manager** (`MarkeeWebView.undoManager`).
  Never let page editing reach the window's/document's: the read-only
  `FileDocument` gets marked edited → autosave → failed Revert → close hang.
- **The `markee` bridge only accepts the template's main frame**
  (`frameInfo.isMainFrame` + template request URL), and is registered through
  `WeakScriptMessageHandler` — registering the controller directly is a retain
  cycle that leaks every closed window.
- **Quick Look blocks all remote loads** with a `WKContentRuleList`
  (`WebRenderer.loadTemplate`, fails closed). Content-blocker regexes have no
  `|` alternation — one rule per scheme. The shared template CSP still allows
  `https:` images/media (the app shows them), so in Quick Look this list is
  the only barrier; `QuickLookRemoteBlockTests` renders remote images and
  media against a loopback listener and asserts no connection is made. The
  list compiles once per process; a failed compile is dropped, not cached.
  `compileBlockList`, `blockListCompiles` and `resetRemoteBlockList` are test
  hooks: production never reassigns `compileBlockList`.
- **FileWatcher.attach() must not call cancelInternal().** It would clobber the `changeDebounce` that `scheduleReattach()` schedules right before invoking `attach()`. Use `releaseSource()` (just the dispatch source). Caught by `test_atomicRenameFiresCallbackAfterReattach`. Each work item clears its own `changeDebounce`/`reattachItem` slot when it runs, so the test-only `watchedInode`, `hasPendingChange` and `hasPendingReattach` (combined as `isSettled(on:)` in `FileWatcherTestSupport.swift`) tell tests when a save's event burst is over.
- **Task and heading source lines come from markdown-it's token maps**, stamped
  as `data-line` by `sourceLinePlugin` in `render-core.js` with
  `env.lineOffset` = the front-matter line count, so they index the ORIGINAL
  file. Never pair a separate line scan with the DOM by position — that drifted
  on blockquotes, fences in list items, HTML blocks and CRLF front matter and
  rewrote the wrong line. The same rule stamps `data-line-end` (exclusive) on
  every range block, lists included (`bullet/ordered_list_open`), plus `<pre>`
  and raw-HTML wrapper ranges. A list's and a loose item's trailing blank lines
  are trimmed, counting a line blank only after stripping the list's OWN
  blockquote depth of `>` (a nested quote's `>` is content), so the ranges
  Quick Edit presents (after trimming trailing blank lines) nest inside their
  stamped ancestor's; raw stamps can overflow (an unclosed fence at EOF inside
  a list item). Each stamp carries the render's
  random `env.stampKey` (`data-markee-stamp`); `app.js` drops `data-line`/
  `data-line-end` from anything without it, and markdown-it-attrs can't set
  them, so raw HTML can't forge a range. `splitFrontMatter` is the one
  front-matter definition (render, lines, reflow); `Tests/render.test.js`
  checks range nesting and that every stamped task line matches
  `Tests/fixtures/task-lines.json`, whose lines `TaskLineFixtureTests` feeds
  to `TaskToggle`.
- **`.markee-html-block` wraps only self-contained raw HTML outside an open
  partial HTML context.** One open-tag stack runs across the document's
  `html_block`s; a wrapper inside an open `<p>`, `<details>`, `<table>` or
  `<ul>` would close or restructure the author's element (it also renders in
  Quick Look). The raw HTML inside is emitted byte-for-byte. The wrapper is
  `display: contents`, is NOT `markee-chrome`, and is unwrapped by
  `exportStandalone` and `renderedText`; any child/sibling selector in
  `theme.css` must account for it, as the lede rules do.
- **Swift's `toggleTask` re-reads the file before writing** and bails unless the target line still matches `TaskToggle`'s regex (which must accept every marker render-core stamps: bullets, `1.`/`1)`, `>` prefixes) AND equals that line of `lastGoodSource` apart from the `[ ]`/`[x]` mark (`TaskToggle.toggledText(_:matching:line:checked:)`). The regex alone is NOT enough: an outside edit can shift a different task onto the clicked line, and re-renders pause for minutes during a Quick Edit. This comparison is the protection against clobbering concurrent edits; keep it. `lastGoodSource` is the text last sent to the page, so one render in flight is a known (IPC-sized) gap. Sources with a lone `\r` (on disk or rendered) are refused (`hasLoneCR`), and unwritable files are refused by `writeBack`. Every refusal snaps the clicked checkbox back: with no edit open by re-rendering from disk, with an edit open by resetting just that box via `setTaskChecked` (`undoTaskClick`). A drift bail during an edit also raises the page's disk-changed notice; refusals where nothing on disk changed (read-only, encoding, failed write) never do.
- **Every write to the user's file goes through `PreviewController.writeBack`** (task toggle and Quick Edit save; never add a writer that bypasses it). It re-checks `isFileWritable`, then writes byte-compatibly: through symlinks (to the resolved target), in the encoding and BOM `readDecodedFile` detected. Writes go through `writePreservingMetadata` (`replaceItemAt`, or in place when hard-linked) so xattrs/Finder tags, mode and hard links survive — never `Data.write(.atomic)`.
- **Line endings are preserved** in `TaskToggle` by splitting on `"\n"`, leaving trailing `\r` inside each line, and joining on `"\n"`. Don't "normalize" them.
- **`Resources/Support Markee.md` must contain no task checkboxes.** It's opened from the read-only app bundle; a `- [ ]`/`- [x]` would invite a task-toggle write-back that fails against the signed bundle. Keep the support-nudge copy checkbox-free.
- **Bumping a vendored library means regenerating the manifest in the same diff.** Change the URL/version in `scripts/fetch-vendor.sh`, run `just clean` (or `rm -rf Resources/web/vendor`) so the bumped file is actually re-downloaded rather than skipped (`fetch-vendor.sh` skips any existing non-empty output file), then `scripts/fetch-vendor.sh --write-manifest`, and commit the updated `scripts/vendor.sha256` alongside — otherwise the next fetch fails integrity verification.
- **Mermaid uses the UMD bundle (`mermaid.min.js`), not the ESM split build.** The ESM entry imports a tree of separate chunk files that doesn't resolve cleanly under our custom URL scheme. **Held on 11.x** (see `fetch-vendor.sh`): 12 bundles EPL-2.0 ELK, doubles the bundle and needs Safari 17.4+. Dependabot only manages GitHub Actions; vendored JS bumps are manual.
- **Unchanged Mermaid diagrams come from an SVG cache, never a new layout.**
  `mermaidCache` (app.js) maps effective theme (`mermaidTheme()`, not
  `mermaidThemeInUse`) + `mermaidEpoch` + source to the drawn markup.
  `prepareMermaid` swaps cached drawings in during `render()`, after
  docStats/ids/outline/math and BEFORE the scroll restore, marking them
  `data-processed` (sources are read at render time into a WeakMap; the
  document's own attributes are never trusted, and `data-mermaid-source` is
  only stripped from exports). `runMermaid` passes only unprocessed nodes to `mermaid.run`;
  a run queued for an older render (`renderGen`) does nothing, and nothing
  else awaits `mermaidQueue`. `clearMermaidCache` (bumps the epoch, so an
  in-flight run can't store old-settings output) runs in `applySettings`,
  on a zoom change and on a theme change, whose redraw still redraws every
  diagram. Only clean drawings are cached: never Mermaid's error output
  (`svg[aria-roledescription=error]`, `.error-icon`, inside a `<div>`). The
  ids a Mermaid SVG cross-references (markers, `url(#…)`, the scoped
  `<style>`) start with the root `mermaid-<Date.now()>` (sequence diagrams
  also emit fixed `actorN`/`root-N` ids every drawing shares, cached or
  not), so each cached copy is re-id'd on insertion (`reIdSvg`,
  `markee-mermaid-N`), and so is each fresh drawing, from `mermaid.run`'s
  `postRenderCallback` (`reIdDrawn`) before the next is drawn: Mermaid
  removes and then draws into whatever element already has its id, so two
  diagrams drawn in the same millisecond put the second into the first
  one's `<svg>`. Don't switch on `deterministicIds`: its `mermaid-0`, … are
  ids a document owns (`## Mermaid 0`), and Mermaid draws into those.
  The cache is pruned after each run to the current document's keys.
- **Same-file re-renders anchor the scroll to content, not pixels.** Before
  replacing `#content`, `captureScrollAnchor` records the innermost stamped
  block straddling the viewport top by its top edge; with none, the last
  block ending above the top by its BOTTOM edge (so text inserted into the
  gap stays visible); with neither (top of the document), no anchor, so
  scrollY 0 stays 0. Boxless ones are skipped. It records the `data-line`,
  tag, same-line nesting depth, edge and viewport offset. `mapLineThroughEdit` (util.js, Node-tested, linear) maps that
  START line through the edit by common prefix/suffix lines (split as
  markdown-it splits: `\r\n`, `\r`, `\n`); an edit touching it, or no
  matching block, falls back to the old pixel/ratio restore. The restore is
  an instant `scrollTo`. A settling window then re-applies the anchor on
  `#content` resize, image load/error above the anchor (or inside it, for a
  bottom edge) and Mermaid finishing, for at most 2s; `scrollToAnchor` does
  nothing once the anchor is boxless or detached. It is cancelled by a new
  render, `scrollToHeading`, a find jump, Quick Edit opening and user input (wheel, scroll keys,
  mousedown, touchstart; never `scroll`, which our own `scrollTo` fires),
  and is never started when `readOnly`. Navigation keeps scroll-to-top /
  fragment behaviour. WebKit 27 also anchors natively (`overflow-anchor`;
  15 and 26 don't). The two coexist because `scrollToAnchor` scrolls to a
  measured position rather than applying a delta, so tests asserting that
  our re-anchoring stays off must turn the native one off too.
- **Quick Edit writes go through `BlockEdit`'s re-read-and-compare, and the
  block's lines come from `data-line`/`data-line-end`.** Those are stamped from
  markdown-it token maps (same rule as task lines); never pair the DOM with a
  separate line scan. `saveBlockEdit` re-reads the file and refuses (page keeps
  the edit open) unless the lines still equal what the editor opened with, so a
  concurrent edit elsewhere is never clobbered; it ignores `blockEdit` unless an
  edit is open (a repeated ⌘↩ must not apply twice). Re-renders pause while an
  edit is open (an outside watcher change only raises a notice; a task-toggle
  drift bail raises it and resets just the clicked box; `index-ready` is
  skipped), and
  `quickEdit` is cleared BEFORE the write so the watcher event for our own save
  takes the normal path (not the paused one), where `skipIfUnchanged` drops it
  because `loadFromDisk("quick-edit")` already rendered those inputs.
  Watcher (`fs-change`) renders are skipped when `RenderInputs` (source,
  fileName, docBase, wikiIndex) equal `lastRendered`, so anything that changes
  the page without a render (a task toggle `.ok`, the `error` banner, `ready`,
  a failed render) must reset `lastRendered = nil`, or an outside revert to
  the last rendered bytes leaves the page stale. Writes go through `writeBack`, keeping the symlink
  target, encoding/BOM, metadata and per-line `\r`; `BlockEdit`'s doc comment pins which `\r`
  each new line gets. A source with a lone `\r` is never editable (markdown-it
  counts it as a line break, `split("\n")` doesn't); task toggles refuse such
  sources too. Everything injected carries `markee-chrome`,
  and none of it exists when `readOnly` or the file isn't writable.
  `writeBack` re-checks writability for every save and toggle (swapping in a
  replacement would succeed even on a 0444 file) and refuses with a banner:
  `isFileWritable` needs the file and, unless it is hard linked (rewritten in
  place, `rewritesInPlace`), its folder. The main-menu item is greyed when that
  fails, but stays enabled while an edit is open so a refused save can be
  retried; a `.failed` write restores `quickEdit` so the retry is accepted.
  Own writes set `lastSelfWrite`; `consumeSelfWrite` matches the watcher's
  next event against those bytes once (cleared on navigation), so only outside
  changes count as re-renders watched or raise the disk-changed notice; a
  touch or a byte-identical rewrite neither renders nor counts. A clean
  edit is closed inside `confirmDiscardQuickEdit` so the page's closing
  `editState` doesn't render twice. Every path that replaces the page resets
  `quickEdit` (its text is gone): `reloadTemplateAndRerender` (a WebContent
  crash reload), the crash-cap branch, and a `ready` arriving while
  `templateLoaded` is already true, which means something reloaded the
  template behind our back and re-renders `sourceForFreshPage()`. That last
  check relies on every intended template reload setting `templateLoaded =
  false` first; a new reload path that skips it wipes the open edit. Esc on a
  dirty edit never drops it in the page: the page posts `discardRequest`,
  Swift asks, and only then calls `cancelQuickEdit` (which closes without
  asking), clearing `quickEdit` first so `loadFromDisk` is the only re-render;
  a held (repeating) Esc neither asks nor dismisses the alert. `quickEdit`'s
  `didSet` drives `SuddenTerminationGuard` from `needsDiscardConfirmation`, so
  every assignment toggles the process-wide sudden-termination count; that
  hold is what keeps Info.plist's `NSSupportsSuddenTermination` safe.
  `onJSCall`, `jsResult`, `jsError`, `writeFile`, `appBundleURL`, `discardPrompt`,
  `onAnnounce`, `findPasteboard`, `renameFollowDelay`, `renameFileSystem`, `onWatcherChange` and the `suddenTermination:` and `workspaceClock:` init parameters are test hooks, `openSearchPalette` is non-private only for tests, and `watcher` is `private(set)` only so tests can read it.
  `WorkspaceModel`'s `walkCount`, `displayedRowsBuilds` and its `now:` init parameter are
  test hooks too.
- **Renaming the app means updating four things in lockstep**: bundle id (`com.markee.preview`), URL schemes (`markee-app`, `markee-doc`), JS global (`window.markee`), and the `webkit.messageHandlers` name (`markee`).
- **The custom titlebar relies on `WindowAccessor` flipping `titlebarAppearsTransparent` / `titleVisibility` / `.fullSizeContentView` on the host `NSWindow`.** SwiftUI's `.toolbar` modifier reintroduces a toolbar area — don't add it back. The traffic-light gutter in `MarkeeTitlebar` is reserved by `leftGutter: 78` and mirrored on the right; the centered filename's symmetric inset (`titleInset`) is derived from the gutter plus the toggle and chevron widths, so adding a titlebar control means adding its width there. The filename truncates (middle) rather than drawing under the controls.
- **`pickActiveHeading` (util.js) and the IntersectionObserver (app.js) are paired.** The observer uses `rootMargin: "0px 0px -80% 0px"` to fire when a heading enters the top 20% of the viewport; the helper picks the last heading whose top is ≤ 20% of viewport height. If you change one, change the other to match.
- **WKWebView does NOT render `::before` / `::after` pseudo-elements on `<input>`.** The custom task-list checkbox checkmark uses a `background-image: url("data:image/svg+xml;...")` instead. Do not try to switch back to `::after`.
- **`markee-chrome` is the single contract for screen-only injected
  affordances.** Copy buttons, language badges, and heading anchors all carry
  it; `exportStandalone` strips it and `@media print` hides it. Anything
  injected into `#content` that must not appear in Export/Print/PDF must carry
  this class. DOM chrome is also gated on `!payload.readOnly` so it never
  renders in the Quick Look preview/thumbnail extensions.
- **The heading copy-link glyph is a CSS `::after`**, and `decorateHeadings`
  runs after the outline loop — so the link glyph never contaminates heading
  `textContent` or the outline.
- **Find is JS-owned** (`window.markee.find` / `clearFind`) using the CSS
  Custom Highlight API when available (Range-keyed — no DOM mutation, no
  Export/Print leak), falling back to `window.find`. Swift only drives it and
  reads `{kind:"findResult", current, total}` back. `buildFindRanges` groups
  adjacent text nodes within one block (`FIND_BLOCK_TAGS`; `.katex` counts as one)
  and matches each group as one string (`findMatchesInSegments` in `util.js`),
  so a phrase is found across inline markup and highlight.js spans; a group
  breaks at a block boundary, a `<br>`, image, media or form control
  (`FIND_BREAK_TAGS`), a skipped subtree (`FIND_REJECT_*`, including button,
  select and textarea text), and around every SVG text node, so matches never
  cross a nested list or cell. Element checks are tag-name set lookups and text
  nodes sharing a parent share a group: it runs per keystroke, so keep it at
  least as fast as a plain per-node scan.
  Matching is a `giu` RegExp over the original text, never a lower-cased copy
  (`İ` lower-cases to two code units and shifted every offset); a whitespace
  run in the query matches any whitespace run, and a leading run is anchored
  with a consumed `(^|\S)` prefix rather than lookbehind (WebKit before
  Safari 16.4, i.e. macOS 13.0-13.2, can't parse it) so it stays linear.
  Each Range is built in a try/catch. Do not reintroduce a
  `<mark>`-mutation engine or call `webView.find` directly. ⌘E (Use Selection
  for Find; Export HTML is ⌥⇧⌘E) reads `window.markee.selectedText`, seeds
  `findQuery` and writes the system find pasteboard (`findPasteboard`).
- **A new `errorBanner` is announced to VoiceOver** (`announcementRequested`
  from its `didSet`, only when the text changes): the banner never takes
  focus, so nothing else would read it.
- **The two `Highlight` objects are registered once and mutated in place**
  (per-range `add`/`delete` in `applyFindHighlights`). Replacing them wholesale
  under the same registry key makes WebKit repaint only the *incoming* ranges'
  text nodes, so a node that matched the old query but not the new one keeps
  its stale paint — typing "f" then "freeze" left stray "f"s highlighted in
  every text node without a "freeze" in it (inline markup splits a paragraph
  into many such nodes). Don't go back to `CSS.highlights.set(name, new
  Highlight(...))` per keystroke.
- **Math is tokenized by markdown-it, before inline Markdown parsing**
  (`mathPlugin` in `render-core.js`), so escapes, emphasis and the typographer
  never touch TeX (`\\`, `\{`, `\%`, `*`, `'` reach KaTeX as written). Inline
  rule (before `escape`): `$…$`, `$$…$$`, and the double-backslash `\\(…\\)` /
  `\\[…\\]` (single-backslash `\(x\)` stays a Markdown escape, as before). A
  single `$` opens only before a non-space that isn't an ASCII digit (`$5` is
  money, so "~$127k … ~$350M" stays text) and closes only after a non-space
  and before a non-digit; `\$` is a literal dollar; `$$` pairs regardless; an
  unpaired `$$` stays text whole. Closer lookups are memoized per inline
  parse (`nextCloser`): unclosed openers must not rescan the paragraph.
  Markdown that starts between an opener and its closer wins over the math
  (`blockerAt`): a code span, an inline link's `](`, a `[label]` naming a
  defined reference, a defined footnote `[^n]`, a wiki-link in the index, a
  complete autolink or HTML tag, or a `*`/`_` run that can only close an
  emphasis opened before the `$`; so `$PATH` in prose can't swallow a later
  link or code span. Other brackets and `<` stay TeX (`[0,1]`, `\sqrt[3]`,
  `\mathbb{Z}[[x]]`). These searches are memoized like `nextCloser`. The
  inline rule emits only `span.math-inline` / `span.math-display`, never a
  `<div>` (it would close the `<p>` and break stamp nesting). The block rule
  (a line opening with `$$` up to the `$$` ending a line, no blank line
  between, never interrupting a paragraph) emits `div.math-display`, stamped
  like any range block (`math_block` in `RANGE_TOKENS`; Quick Edit labels it
  Edit Math). The TeX is the escaped text of the element, delimiters stripped,
  so heading ids, the outline and `[[Note#Heading $x$]]` fragments (which
  collect `math_inline` content) see it the same way; app.js's `renderMath`
  runs `katex.render` on those elements after ids/outline (no `trust`; one
  `macros` table per render so `\gdef` carries over, as with auto-render), and
  restores the source with its delimiters if KaTeX is missing or throws
  (`data-math-delim` marks the `\\(`/`\\[` kinds). KaTeX
  auto-render is not shipped; don't bring it back (it re-parses rendered
  prose). Reflow leaves a paragraph verbatim when its math spans lines.
- **Task items are wrapped in an implicit `<label>`**
  (markdown-it-task-lists `label: true`), so *any* click inside the item
  activates the checkbox. A capture-phase click guard cancels that activation
  when the click ends a text selection (`shouldSuppressTaskToggle` in
  `util.js`). Without it, drag-selecting checklist text toggles the box, writes
  the file, re-renders, and collapses the selection — which also wipes find
  highlights via `clearFind()`.
- **Menu commands reach every window; only the key window acts.**
  `PreviewController.registerCommands` is the one table: key-window commands
  share a single `isKeyWindow` guard, while `.zoomDidChange` and
  `.settingsDidChange` are deliberate broadcasts every window applies. The
  observers are block-based, so their tokens are removed in `deinit` and
  they capture `self` weakly (the deallocation test catches a strong capture).
  Call into the page through `callJS` (JSON-encoded arguments), never by
  interpolating strings into `evaluateJavaScript`.
- **The word-count pill is SwiftUI, not DOM** — keep doc stats out of `#content`
  so they never reach Export/Print/Quick Look.
- **`render-core.js` owns markdown-it construction** and is loaded before
  `app.js`; it is also `require`d by `Tests/render.test.js`. Changing the
  pipeline means regenerating the snapshot:
  `UPDATE_SNAPSHOTS=1 node --test Tests/render.test.js`.
- **The `markee-doc://` sandbox is rooted at the workspace root, not the
  document's folder.** Each document keeps its own `<base href>`
  (`WorkspaceModel.docBase`) so relative images/links resolve correctly while
  `resolveSandboxed` still blocks escape above the root. Widening the root
  enlarges the in-app serving boundary — the nav policy makes no outbound
  request, and only links to a Markdown extension retarget the window.
- **One Markdown extension list.** `MarkdownFile.extensions` (MarkeeKit) is
  what Swift means by "Markdown" (file tree, search, wiki-index, root
  inference, link navigation, `text/markdown` MIME); `MARKDOWN_EXTENSIONS` /
  `isMarkdownPath` in `util.js` is the JS copy `app.js` uses for in-window
  links. Both must equal Info.plist's `public.filename-extension` list for
  `net.daringfireball.markdown` (`MarkdownFileTests`, `Tests/util.test.js`);
  adding an extension means changing all three. Match case-insensitively.
- **Navigation re-renders in place; it never reloads `template.html`.** Swift
  owns `NavigationHistory` (the authoritative back/forward stack behind the
  titlebar chevrons + `⌘[`/`⌘]`). `navigate(to:fragment:history:)` reads the
  target first (an unreadable one changes nothing, open edit included), then
  asks about a dirty Quick Edit, and only then commits `history`, `fileURL`
  and a fresh FileWatcher (not a reattach), reads the file again (it may have
  changed while the alert was up) and re-renders. Callers pass the new history
  as a value and never call `confirmDiscardQuickEdit` themselves; mutating
  `history` directly or asking first brings back dropped edits and stale
  titles.
- **A renamed or moved document is followed, never navigated to.** The
  controller keeps two URLs: `documentURL` (the window's NSDocument file as
  SwiftUI last reported it) and `fileURL` (what the window shows). SwiftUI
  re-runs the `DocumentGroup` closure with the new URL but keeps the
  `@StateObject` controller, so `PreviewContent`'s `.onChange(of: fileURL)`
  calls `documentMoved(to:)`. Paths are compared only through
  `RenameFollow.samePath` (the new URL can arrive as `/private/tmp/…` for a
  `/tmp/…` file, and the old path no longer exists). The window follows only
  if it was showing the document, and only if `RenameFollow.shouldFollow`
  agrees after a ~0.3 s debounce: a Markdown file, outside any Trash, whose
  old path is gone or is the same inode (an editor's backup-rename save puts
  a different file back there). `retarget` never goes through `navigate()`:
  no discard prompt, history push, `navigated`/scroll reset or "documents
  previewed" count, and an open Quick Edit stays open (its save writes to the
  new path through `writeBack`). It rewrites the old URL inside
  `NavigationHistory` (`replacing`), re-spells the path through the workspace
  root when it is still under it (otherwise the URL is kept and the next
  render re-infers the root: `adoptRootIfOutside` runs on every render, so
  Back/Forward to an entry outside the current root works too; while a Quick
  Edit is open nothing renders, so the root, sandbox and wiki index stay on
  the old root the page was built against until the edit closes, and after an
  in-root move to another folder the page's `<base href>` names the old folder
  until then), starts a fresh watcher
  (old watchers' queued callbacks are dropped by `watchGeneration`), clears
  only the moved-or-deleted banner, and re-renders from disk unless an edit
  is open, never counting it as a re-render watched. Known and deliberately
  unfixed: after in-window navigation the NSDocument still names the file the
  window opened with, so reopening that file from Finder or Open Recent
  focuses this window showing the navigated file; `DocumentGroup` offers no
  documented hook to reroute it.
- **Wiki-links resolve against `state.env.wikiIndex` ({stem → markee-doc url}),
  passed in the render payload.** With no index (Quick Look / `readOnly`) every
  `[[link]]` degrades to a non-navigating broken span. The rule lives in
  `render-core.js`. Its resolving (anchor) path is covered by the
  assertion-based `Tests/wikilink.test.js`; `render.test.js` passes no
  `wikiIndex`, so a resolving-path change leaves the snapshot green. The
  broken-span fallback IS in the render snapshot, so if that markup changes,
  regenerate it too (`UPDATE_SNAPSHOTS=1 node --test Tests/render.test.js`).
- **License keys are redeemed through Polar's `/activate` endpoint, not
  `/validate`.** The benefit caps activations at 3 devices, and Polar requires
  an `activation_id` on validate whenever a limit is set — so the activate
  response (which already carries `license_key.status`) is the single source of
  truth at key entry. `SupportController.redeem(key:)` is the UI entry point;
  `LicenseActivation` owns the wire format. There is no launch-time
  re-validation, deliberately: it would enforce nothing and break offline use.
- **Run Debug ▸ Deactivate This Mac BEFORE `just reset`.** `_wipe` deletes the
  whole defaults domain including `support.activationId`, which strands that
  activation on Polar's side and burns one of three slots until it's cleared in
  the customer portal.
- **Updates must pass `Updater.updateRequirement`** (Developer ID Application,
  team `N8427TN2XH`, bundle id `com.markee.preview`, strict nested-code check)
  before the swap helper runs. `scripts/update-requirement.txt` is the same
  string for the release pipeline: `release.yml` runs
  `scripts/verify-update-requirement.sh` (`codesign --verify --deep --strict
  --all-architectures -R`) on the signed and again on the stapled bundle, and
  `test_releaseRequirementFileMatchesUpdater` fails unless the file equals
  `Updater.updateRequirement`. Changing the signing team or bundle id means
  updating both in the same release — otherwise every installed copy
  refuses the update and falls back to the manual download page. Ad-hoc dev
  builds can't self-update by design.
- **No `polar_oat_` token may enter the app bundle.** The customer-portal
  endpoints are unauthenticated by design; only the organization UUID ships.

## Conventions

- Default to **no comments**; annotate WHY only when non-obvious (invariants,
  workarounds, bug references).
- Build products are gitignored and must never be committed: `Markee.app`,
  `Resources/AppIcon.icns`, `Resources/DocIcon.icns`, `Resources/web/vendor/`.
- `.claude/` and `docs/superpowers/` are gitignored — intentionally local.

## Signing & notarization

Markee is distributed as a Developer-ID-signed, notarized app. Both the app and
its two Quick Look `.appex` extensions are signed with the **Developer ID
Application** certificate and the Hardened Runtime, then the bundle is notarized
by Apple and the ticket stapled. The app itself is **not** sandboxed — it watches and writes Markdown files at arbitrary paths. The two Quick Look `.appex` extensions, however, **are** sandboxed (`Resources/QuickLookExtension.entitlements`): `pkd` refuses to register an unsandboxed Quick Look extension. Their entitlements are `com.apple.security.app-sandbox`, `com.apple.security.files.user-selected.read-only` (to read the previewed file), and `com.apple.security.network.client` — the last is **load-bearing**: without it `WKWebView`'s helper processes crash inside the sandboxed extension and the renderer hangs forever (preview shows an endless spinner). `sign-app.sh` signs the extensions with those entitlements and the app without.

- `scripts/sign-app.sh` signs the bundle inside-out. With a Developer ID
  identity in the keychain it signs Developer ID + Hardened Runtime; with none
  it falls back to ad-hoc (so CI build-test and contributors still build).
- `scripts/notarize-app.sh` zips, submits to `notarytool`, and staples.
- `just app` signs; `just notarize` builds + signs + notarizes + staples.

**Local setup (one-time):**
- Install the "Developer ID Application" certificate in your login keychain
  (Xcode → Settings → Accounts → Manage Certificates, or the developer portal).
- Store the App Store Connect API key as a notarytool keychain profile:
  `xcrun notarytool store-credentials markee-notary --key <AuthKey.p8> --key-id <KEY_ID> --issuer <ISSUER_ID>`
- Then `NOTARY_KEYCHAIN_PROFILE=markee-notary just notarize` produces a
  notarized, stapled bundle.

**CI:** `release.yml` (tag-triggered) imports the cert and notarizes
automatically. It needs five repo secrets: `MACOS_CERT_P12` (base64 of the
Developer ID `.p12`), `MACOS_CERT_PASSWORD`, `NOTARY_KEY_P8` (base64 of the API
key `.p8`), `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID`. The job runs in the `release`
environment and refuses tags whose commit isn't on `main`; give that
environment required reviewers (and move the five secrets into it) so a pushed
tag alone can't sign and publish. It runs after an unprivileged `verify` job
(read-only token, no environment) that checks on-main, then the tag against
the plists, then lints and tests; the Homebrew tools (`just`, SwiftLint) run
only there. The `release` job holds the only `contents: write` token and must
run nothing but system tools and `scripts/` (no `brew`, no `just`) while the
signing keychain is unlocked. Both pin Xcode via `DEVELOPER_DIR`
(`Xcode_16.4`), matched by `ci.yml`'s macos-15 leg and `RELEASE_XCODE` in
the config test: bump them together,
to a path the runner image's README lists. The macos-26 and macOS 27 legs
use their image's default Xcode; GitHub labels macOS 27 `xcode-27`, and a
runner label actionlint doesn't know yet goes in `.github/actionlint.yaml`.
Every job has `timeout-minutes`,
checkouts set `persist-credentials: false`, and `notarytool` waits at most
30m. `ci.yml` (push/PR) stays ad-hoc — signing
secrets must never reach PR builds. Its lint job fails every push on a
plist-version mismatch (bump all three `Resources/*Info.plist` together, not
just at tag time) and on any ShellCheck or actionlint finding; locally,
`Tests/ci-config.test.js` skips its lint-clean tests when `shellcheck` or
`actionlint` isn't installed, so CI is the gate. Actions are pinned by commit SHA (version
in a trailing comment); `.github/dependabot.yml` keeps them current.

## Not yet built

- DMG installer / Homebrew cask
- True MultiMarkdown citation / cross-reference support (GFM-ish via plugins today)

## Useful one-liners

```sh
# Quit any running instance before rebuilding
osascript -e 'tell application "Markee" to quit'

# Check the running process
pgrep -fl Markee.app/Contents/MacOS/Markee
```
