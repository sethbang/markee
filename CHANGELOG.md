# Changelog

All notable changes to Markee are documented here. Format roughly follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); this project uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Security
- Updated bundled markdown-it to 15.0.3, fixing two quadratic-time parsing
  slowdowns a crafted document could trigger (GHSA-vfgh-jcmw-g37q,
  GHSA-gfr2-rv44-r23c).
- Exported HTML now carries its own Content Security Policy, so scripts,
  event handlers, `javascript:` links and forms in a document's raw HTML stay
  inert in the exported file, as they already are in the preview.
- Links to SVG images, playlists (`.m3u`/`.m3u8`/`.pls`) and CSV/TSV files
  now reveal the file in Finder instead of opening it in its default app,
  which could run embedded script, fetch remote URLs or evaluate spreadsheet
  formulas.
- A Markdown attribute block with mixed-case names such as `{data-Line=0}`
  can no longer change the source range Quick Edit opens or where the outline
  and Open in Editor jump to.
- Exported HTML no longer keeps a document's `<meta http-equiv="refresh">`
  redirect.

### Fixed
- Ticking a checkbox in a file with a stray old-Mac line ending (a lone CR)
  no longer ticks the wrong box; the click is refused and the box snaps back.
- Ticking a checkbox in a read-only file no longer rewrites it; the box
  snaps back with a "read-only" notice, as Quick Edit already did. While a
  Quick Edit is open, a refused or failed tick no longer shows a false
  "File changed on disk" notice.
- Quick Edit is no longer offered for a file whose folder isn't writable,
  where every save would fail. A hard-linked file, saved in place, still is.
- Ticking a checkbox while a Quick Edit is open, after the file changed in
  another editor, no longer ticks a different task that moved into its place;
  the click is refused with the "File changed on disk" notice.
- Ticking a checkbox while a Quick Edit is open no longer shows a false
  "File changed on disk" notice; only changes from other apps raise it.
- Ticking a checkbox or saving a Quick Edit no longer strips the file's
  Finder tags and other extended attributes, and no longer splits a
  hard-linked file from its other links.
- Pressing Esc in a Quick Edit with unsaved changes now asks before
  discarding them, instead of throwing them away.
- Logging out, restarting or shutting down while a Quick Edit has unsaved
  changes no longer quits Markee silently; you get the Discard prompt.
- Update Now asks before discarding an unsaved Quick Edit. If you keep
  editing, the update is postponed cleanly instead of leaving an
  "Installing update…" panel stuck on screen.
- A document containing `<meta http-equiv="refresh">` no longer blanks the
  preview.
- With a Quick Edit open, clicking a checkbox whose line changed in another
  editor now snaps the box back right away instead of showing the wrong
  state until the edit closes.
- A Markdown file containing `<meta http-equiv="refresh">` no longer leaves
  its Quick Look preview blank.
- Raw HTML whose `name` matches a page built-in (such as
  `<img name="getElementById">`) no longer breaks the preview until the
  window is reopened.
- A note that opens with a horizontal rule (`---` then a blank line) no
  longer hides everything up to its next `---` as front matter.
- Code fences in a language the highlighter doesn't recognise (such as `dot`
  or `log`) now show as plain text instead of being coloured as some other
  language, and large unlabelled code blocks no longer slow down every save.
- A document that exists but can't be read (for example a linked file with
  no read permission) no longer makes the window re-render several times a
  second; Markee retries with backoff and picks the file up as soon as it
  becomes readable.
- Open in Editor no longer stays broken for the whole session when your
  login shell is slow to start, and finds editors installed while Markee is
  running.
- Export HTML now embeds the document's local images.
- Very large or special files (pipes, devices) referenced from a document
  no longer stall the preview; workspace files are read off the main thread.
- Quick Look previews of very large (over 10 MB) or pathological Markdown
  files fall back to the system preview instead of spinning indefinitely.
- Releases are now checked against the same signature requirement installed
  copies use to accept updates, so a wrongly signed build can no longer ship
  and break auto-update.
- Dimmed text (completed tasks, code-language labels, broken wiki-links) and
  the dark-mode checkbox tick now meet WCAG contrast.
- The editor command in Settings now saves when you leave the field, not only
  on Return.
- The last row of the Files sidebar is no longer hidden under the window edge.
- Files with any Markdown extension Markee opens (`.mdown`, `.mkd`, `.mkdn`,
  `.mdwn`, `.mdtxt`, `.mdtext`, `.multimarkdown`) now appear in the Files
  sidebar, search and wiki-links, and links to them open in the same window
  like `.md` links.
- Copy Link to Heading now produces a working Markdown link when the file
  name has spaces or parentheses.
- `[[Note#Heading]]` wiki-links now land on headings that contain `--`,
  `(c)`, `...` or quotes.
- Links to legacy `<a name="…">` anchors now scroll to them.
- Inlined images in exported HTML are capped (10 MB each, 50 MB in total);
  larger ones stay as relative links.
- Raw HTML forms whose fields share names with built-in DOM methods (such as
  `<input name="remove">`) no longer break Export, Find, the outline, task
  toggles or Quick Edit.
- Toggling a task or saving a Quick Edit in a file that was moved or deleted
  now says so, instead of calling it read-only.
- Pressing Esc twice quickly in a Quick Edit with unsaved changes no longer
  opens two discard prompts.
- Going back or forward to a file that can't be read leaves the current
  document, its history and any open edit as they were, instead of showing
  the old page under the new file's name.
- Entering a license key again while activation is still in progress no
  longer uses a second device slot; the menu and drawer show "Activating…"
  until Polar answers.
- The Terminal command suggested by Install Command Line Tool now creates
  `/usr/local/bin` first, which is often missing on Apple Silicon Macs.
- "Days with Markee" now counts every day you use Markee, not just the days
  it launches.
- Math renders as written: Markdown no longer alters TeX before KaTeX sees
  it, so `\\` row breaks in `aligned`/`cases`, `\{…\}`, `\%`, `a*b*c` and
  `f'(x)` render correctly, and `\\(…\\)` / `\\[…\\]` work. Amounts like $5
  still stay plain text.
- Find matches phrases across bold, italic, links, inline code and
  highlighted code within a paragraph or block, and no longer misplaces
  highlights (or stops counting) in text containing a capital İ.
- Saving a file no longer moves the preview away from the paragraph you are
  reading, even with Mermaid diagrams or images above it.
- Unchanged Mermaid diagrams are no longer redrawn on every save, so their
  source text no longer flashes.
- Renaming or moving the open Markdown file in Finder or from the shell no
  longer shows a "moved or deleted" banner: the window follows the file to
  its new name, keeping your place, back/forward history and any open
  Quick Edit.
- Touching a file, changing its permissions or tags, or re-saving it
  unchanged no longer redraws the preview or clears your find results.

### Added
- Local audio and video embedded in a document are served with proper media
  types and support seeking.
- Keyboard focus is now visible on checkboxes and the code and heading copy
  buttons.
- The preview respects Reduce Motion and Increase Contrast.
- VoiceOver: icon-only buttons have labels, the font-size slider is labelled,
  the Files sidebar reports folder and current-file state, and "copied"
  confirmations and errors are announced. Error banners show their full text.
- ↑/↓ and ↩ pick results in the workspace search palette.
- ⌘E uses the selection for Find.
- Update prompts show readable release notes and a Release Notes… button.

### Changed
- `$ x $` with a space just inside a dollar sign is no longer treated as
  math, and math inside raw HTML blocks is no longer typeset. A math block
  can be opened with Quick Edit as "Edit Math".
- The Quick Edit discard prompt names the file, makes Keep Editing the
  default for Return and Esc, and binds Discard Changes to ⌘D.
- The right-click menu no longer offers Reload, Open … in New Window or
  Download items, which blanked the preview or did nothing.
- Releases are built with a pinned Xcode and checked for matching app and
  extension versions before building, and the signing step no longer
  installs third-party tools.
- Build: vendored library downloads retry transient failures and refuse
  non-HTTPS redirects; CI also lints shell scripts and workflows.
- Export Standalone HTML moves to ⌥⇧⌘E (⌘E is now Use Selection for Find).
- Docs: SECURITY.md now covers Quick Edit's bridge messages and write path,
  the exported-HTML CSP and which file types are revealed in Finder; the
  README's license summary names the MPL-2.0 and OFL components.
- Development: `just reset-sandbox` refuses, before wiping anything, unless
  `.env.local` points at the Polar sandbox.
- Tests: file-watcher and Quick Edit tests wait for the watcher instead of
  sleeping (and fail if it stops firing); task-checkbox lines are checked
  against one fixture shared by the JavaScript and Swift tests; the
  `markee-app://`/`markee-doc://` request paths and Quick Look's blocking of
  remote loads are now tested end to end.
- Landing site: images and fonts cache as intended, off-screen screenshots
  load lazily, link previews carry proper metadata, the editor count is
  corrected to six, and the site's CSP no longer allows inline styles.
- Performance: saving a Quick Edit redraws the preview once instead of
  twice, and saving in a large workspace no longer resends the whole
  wiki-link index to the preview.
- Performance: the Files sidebar and workspace search no longer re-scan the
  whole folder each time you show the Files tab or press ⌘P (a scan from the
  last 5 seconds is reused), Open Folder scans once instead of twice, and a
  scan stops after 200,000 entries, so huge folders of generated files no
  longer keep the disk busy.
- Performance: workspace search no longer lowercases every file again on
  each keystroke, and its in-memory file cache is capped (least recently
  used files are dropped first) and forgets deleted files.
- Performance: the Files sidebar no longer rebuilds its list on unrelated
  preview updates (scrolling past headings, word counts, find results), so
  large expanded workspaces stay responsive.
- Performance: Quick Look previews and thumbnails build the remote-content
  block list once instead of for every file.

## [1.3.0] — 2026-10-30

### Added
- **Quick Edit** (⌘↩): select text and fix it in place. The block turns into
  its Markdown, ⌘↩ saves, Esc cancels. It also appears in the right-click menu
  (Edit Paragraph, Edit Heading, Edit Code Block, …), warns before closing,
  quitting or navigating away from an unsaved edit, and refuses to overwrite a
  file that changed under it. Where a block can't be edited in place, the
  right-click menu offers **Open in Editor at This Line** instead.
  - **Edit List**: a selection across list items edits the whole list.
  - **Edit Block**: raw HTML opens as its source, in the code font.
  - The Quick Edit menu item is greyed out for read-only files.
- **Optional supporter license, now live.** Nothing is feature-gated;
  supporting only silences the throttled nudges: a pink titlebar heart that
  beats every few minutes, a support note at most every two weeks, and a
  brief thank-you when you cross a usage milestone (100 re-renders, 30 days
  with Markee, each year with Markee, …) that closes itself after a few
  seconds. Pay what you want once, from $4.99, or $5 a year as a
  Sustainer. A key covers up to 3 Macs; free a slot any time from the Polar
  customer portal. **Markee ▸ Enter License Key…** redeems it.
- **Team licenses**: a voluntary commercial-support license at $10 per seat per
  year (minimum 5), bought self-serve at
  [markee.sbang.dev/teams/checkout](https://markee.sbang.dev/teams/checkout).
  Includes priority support, a signed support agreement on request, and
  invoices; each seat holder gets their own key. See `COMMERCIAL.md`.
- **Debug menu** (`MARKEE_DEV_TOOLS=1`): new **Preview Milestone
  Celebration** item, which shows a celebration without using up a real one,
  and **Reset Nudge Timers** now also clears celebrated milestones.

### Changed
- **Shorter right-click menu.** The Edit item comes first, Markee's three
  copies sit in a **Copy As** submenu under Copy, and the always-disabled
  Copy Link with Highlight and the Speech submenu are gone.

## [1.2.0] — 2026-10-03

### Added
- **Files sidebar context menu**: right-click a folder for **Set as Workspace
  Root** (any folder containing the open file), or anywhere in the panel for
  Expand All / Collapse All.

### Security
- The preview page now has a strict Content-Security-Policy: document script
  (inline `<script>`, `on*=` handlers, `javascript:` URLs, workspace `.js`)
  never runs, and `{…}` attribute syntax is limited to an allowlist.
  Visible effects: `<iframe>` embeds (e.g. videos) no longer load, and remote
  images load only over `https:` (`http:` images are blocked).
- The native bridge only accepts messages from the preview's own main frame,
  and the main frame can no longer be navigated away from the preview.
- Quick Look previews and thumbnails block all remote loads.
- Updates must carry Markee's Developer ID signature before they're installed.
- Workspace root inference never widens to your home folder or above.
- A symlink inside the workspace can no longer be used to display a file from
  outside it (via an encoded `..` path).
- Vendored JS is re-verified against its SHA-256 manifest on every build;
  CI actions are pinned by commit and releases require a commit on `main`.

### Fixed
- Clicking a task checkbox could rewrite the wrong line (blockquoted tasks,
  code in list items, HTML blocks, CRLF or `...` front matter, `1)` lists).
  Write-back now follows symlinks, keeps the file's encoding and BOM, and
  re-syncs the checkbox when it can't apply.
- Closed windows were never freed (WebView, file watcher and observers leaked).
- Legacy-encoded (Windows-1252/Latin-1) files no longer render as CJK mojibake.
- Exported HTML keeps a light page in a dark-mode browser, keeps its math
  fonts, and is titled with the file name.
- A heading named "Toast" or "Content" no longer breaks the page layout.
- Open in Editor no longer freezes the UI on slow shell startup files.
- Footnote and in-page `#links` scroll instead of breaking the preview;
  links to images/PDFs in the workspace open in their default app.
- Many smaller fixes: search result races, slug collisions and non-ASCII
  heading anchors, Mermaid following the theme override, Find ignoring
  KaTeX's hidden MathML, outline lines with raw-HTML headings, `#`/`%` in
  workspace paths, deleted-file detection, WebContent crash recovery, the
  CLI opening multiple files, the titlebar filename overlapping the
  back/forward buttons, Quick Look hanging on a stalled render, Finder
  thumbnails following dark mode, `[[wiki-links]]` picking the shallowest of
  two same-named files, and the updater never swapping over a running app.

### Changed
- Terminal editors (`nvim`, `vim`, `hx`) are no longer auto-detected for
  Open in Editor — they can't run without a terminal.
- Markee registers as a Markdown *viewer*, and as only an alternate app for
  plain text; it no longer claims `.mmd` (Mermaid) files.
- The Files sidebar starts with folders collapsed, revealing only the folders
  that lead to the open file; folders you expand stay open as you navigate.
  Expanding everything in a large folder no longer freezes the app.
- `just app` no longer replaces `/Applications/Markee.app`; use `just install`.
- Updated bundled libraries: markdown-it 15.0.2 (includes fixes for
  quadratic-time parsing), markdown-it-deflist 4.0.0, markdown-it-attrs
  5.0.1, highlight.js 11.12.0, KaTeX 0.19.0 and Mermaid 11.17.2 (with
  DOMPurify 3.4.12). Mermaid stays on 11.x for now.
- Autolinks follow GitHub: `www.` addresses and `https://…` URLs link, but bare
  file names like `notes.md` or `setup.py` no longer turn into web links.

## [1.1.0] — 2026-07-24

### Added
- **Docs navigation** — click `.md` links to navigate in-window with
  back/forward history (⌘[ / ⌘]), a sidebar file tree, `[[wiki-links]]`
  resolved across the workspace, and a workspace-wide full-text search palette
  (⇧⌘O). *File ▸ Open Folder as Workspace…* sets the root explicitly.
- **Preferences window (⌘,)** — override the theme (System/Light/Dark), accent
  color, and base font size, and load a custom CSS file (Settings scene).
- **Window pinning** — Window-menu commands: Float on Top (⌥⌘P), Visible on All
  Spaces, Move to Active Space, and a Ghost Mode that dims the window until you
  hover or hold a modifier.
- **Rendering polish** — copy-code buttons and language badges on code blocks,
  heading anchor links, and a live word-count pill.
- **Copy Reflowed Markdown (⌥⌘C)** and **Copy as Rendered Text (⇧⌥⌘C)** —
  copy the source with soft-wrapped paragraphs unwrapped, or the rendered
  content as flowing plain text (also in the preview's right-click menu).
- **Export PDF… (⇧⌘E)** — write the rendered document straight to a PDF,
  alongside the existing Export Standalone HTML.
- **Commercial / Team license materials** (`COMMERCIAL.md`,
  `docs/commercial-agreement-template.md`).

### Changed
- **Print / Save as PDF** now uses a print-tuned `@media print` stylesheet
  (forced light palette, page-break avoidance for code/tables/diagrams, printed
  link URLs) for cleaner pagination.
- **Find in preview** is reimplemented as a JS-owned engine using the CSS Custom
  Highlight API — no DOM mutation, so highlights never leak into Export/Print.
- `fetch-vendor.sh` now verifies every downloaded library against a pinned
  SHA-256 manifest (`scripts/vendor.sha256`) and fails on mismatch.

### Removed
- The "Stay Visible in Full Screen" pinning option — unachievable for Markee's
  activating DocumentGroup windows.

### Fixed
- Mermaid and KaTeX render failures now surface in the in-app error banner
  instead of failing silently.

## [1.0.0] — 2026-05-19

The first publicly distributable release — Developer ID signed and notarized,
so Markee installs and opens without Gatekeeper warnings.

### Added
- **Quick Look preview** — press Space on a Markdown file in Finder to see it
  fully rendered instead of as raw source. A sandboxed Quick Look extension
  that reuses the app's renderer.
- **Per-file Finder thumbnails** — `.md` files show a thumbnail of their
  rendered content in Finder's icon views, falling back to the document icon.
- **Markdown document icon** — `.md` files now carry a branded Markee document
  icon in place of the generic plain-text page.
- **Developer ID signing & notarization** — the app and both Quick Look
  extensions are signed with a Developer ID certificate and notarized by Apple,
  so they install and open without Gatekeeper warnings. `make notarize` and the
  release workflow handle it end to end.

### Changed
- Mermaid now loads lazily — only documents that contain a diagram pay its
  ~2.5 MB parse cost, so cold-start render is faster for everything else.
- Bundle version bumped to `1.0.0` (CFBundleShortVersionString) / `6`
  (CFBundleVersion).

## [0.5.0] — 2026-05-18

### Added
- **Copy Markdown Source (⌘⇧C)** — copy the file's raw Markdown to the
  clipboard, read fresh from disk. In the File menu and the preview
  right-click menu.
- **Reveal in Finder (⌘⇧R)** — reveal the current file in Finder. In the
  File menu and the preview right-click menu.
- **In-app updates** — Markee checks GitHub Releases for a newer version on
  launch (at most once a day) and on demand via *Markee ▸ Check for
  Updates…*. When a newer release exists it downloads, validates, and
  installs it, then relaunches — clearing quarantine so there is no repeat
  Gatekeeper prompt. Falls back to opening the release page in the browser
  when it cannot replace itself in place.

### Changed
- Bundle version bumped to `0.5.0` (CFBundleShortVersionString) / `5`
  (CFBundleVersion).

### Fixed
- The custom title bar no longer disappears after the window loses and
  regains focus. AppKit resets `titlebarAppearsTransparent` during window
  reactivation; the window configuration is now re-applied via KVO
  whenever that happens.

## [0.4.0] — 2026-05-18

### Added
- **Zoom (⌘+ / ⌘= / ⌘- / ⌘0)** — resize the rendered preview. Zoom is
  reflow-based: text re-wraps and code blocks, images, KaTeX, and Mermaid
  output scale together. The level is one global preference, shared across
  all open windows and remembered across launches. ⌘+ and ⌘= both zoom in
  (the latter needs no Shift). Driven through a `window.markee.setZoom()`
  bridge call applying CSS `zoom`; native `WKWebView.pageZoom` is macOS 14+
  and the deployment target is macOS 13.
- **Find Next / Previous (⌘G / ⌘⇧G)** — step through find-bar matches with
  the standard macOS shortcuts, with matching Edit-menu items. ⌘G with no
  active query opens the find bar.
- **Reload (⌘R)** — manually re-read and re-render the file from disk; a
  fallback for the rare save the file watcher does not catch.

### Changed
- Bundle version bumped to `0.4.0` (CFBundleShortVersionString) / `4`
  (CFBundleVersion).

## [0.3.0] — 2026-05-15

### Added
- **Find in preview (⌘F)** — an in-app find bar. macOS `WKWebView` has no
  built-in find UI, so Markee ships its own: find-as-you-type, ↩ / chevrons
  to step through matches, wrap-around, a "Not found" indicator, and ⎋ to
  dismiss. Driven by `WKWebView.find(_:configuration:)`.
- **Print / Save as PDF (⌘P)** — opens the system print panel via
  `WKWebView.printOperation(with:)`; the panel's PDF menu covers
  print-to-PDF.

### Fixed
- **Export Standalone HTML (⌘E)** failed with *"JavaScript execution
  returned a result of an unsupported type."* `exportStandalone()` is async
  (it inlines images as data URIs), so it returns a Promise;
  `evaluateJavaScript` cannot await one. The bridge now uses
  `callAsyncJavaScript`, which resolves the Promise before returning to Swift.

### Changed
- CI builds on `macos-14` + `macos-15`; the retired `macos-13` hosted
  runner was queueing jobs indefinitely.
- Bundle version bumped to `0.3.0` (CFBundleShortVersionString) / `3`
  (CFBundleVersion).

## [0.2.0] — 2026-05-14

### Added
- **Open in Editor at Current Heading** — ⌥⌘E or right-click an outline row to
  jump to that heading's source line in your editor of choice. Auto-detects
  Cursor, VS Code, Zed, Sublime, TextMate, MacVim, and Helix; override with
  `defaults write com.markee.preview editor "<name>"`.
- Soft Modern UI/UX redesign:
  - Integrated window chrome (no system titlebar divider, custom 44pt gradient bar).
  - Spring-animated outline drawer (⌘⌥\ to toggle).
  - Live active-heading highlight in the outline, driven by an
    IntersectionObserver in the WebView.
  - New `theme.css` with `--surface` / `--accent` token palette,
    soft-modern typography, custom task-list checkboxes, faded `<hr>`, and a
    lede-paragraph treatment after H1.
  - Dark + light themes follow `prefers-color-scheme`.
- Article max-width widened from 740px → 1000px.
- `MIT` license, `THIRD-PARTY-NOTICES.md`, `SECURITY.md`, `CONTRIBUTING.md`,
  `CHANGELOG.md`, and a `docs/demo.md` showcase document.
- GitHub Actions CI workflow that builds and tests on every push and PR.

### Security
- **`BundleSchemeHandler` path-traversal hardening** — requests like
  `markee-app://app/../../Info.plist` no longer escape the bundle's
  `Resources/web/` directory.
- **`DocSchemeHandler` symlink-escape fix** — symlinks inside the document
  directory pointing at files outside (e.g. `~/.ssh/id_rsa`) are now rejected.
  Resolution moved from `standardizedFileURL` to `resolvingSymlinksInPath()`
  with a trailing-slash boundary so sibling directories with the root as a
  prefix (`/notes_secret` vs root `/notes`) cannot match.
- **External-link allowlist** — only `http`, `https`, and `mailto` schemes are
  handed to `NSWorkspace.shared.open`; `javascript:`, `file://`, custom
  app-handler schemes are blocked.
- **EditorLauncher input validation** — user-supplied editor names from
  `UserDefaults` are validated against `^[A-Za-z0-9._+-]+$` before being
  interpolated into the `zsh -ilc 'command -v <name>'` fallback, closing a
  self-targeted shell-injection vector.
- All `HTTPURLResponse(...)!` and `task.request.url!` force-unwraps in the
  scheme handlers replaced with `guard let` early-outs.

### Changed
- `Makefile` `app` target now depends on a `Resources/web/vendor/.fetched`
  sentinel — a fresh clone running `make app` automatically fetches vendored
  libraries instead of silently building a broken bundle.
- `LICENSE` and `THIRD-PARTY-NOTICES.md` are now copied into
  `Markee.app/Contents/Resources/` at build time so the obligations travel
  with the binary.
- Bundle version bumped to `0.2.0` (CFBundleShortVersionString) / `2`
  (CFBundleVersion).

### Fixed
- `fixtures/sample.md` references to the old "Macdown" name updated to
  "Markee" + smoke-test stragglers removed.

## [0.1.0] — initial release

### Added
- Watch + re-render a Markdown file on every save (kqueue-backed
  `FileWatcher` with atomic-save reattach).
- Markdown features: GitHub-flavored, footnotes, definition lists, attribute
  lists, task lists, YAML front matter.
- KaTeX math (inline and display), highlight.js syntax highlighting,
  Mermaid diagrams.
- Outline sidebar (⌘⌥\ to toggle).
- Interactive task-list checkboxes that write back to the source file.
- Export Standalone HTML with inlined CSS + images (⌘E).
- `markee` CLI launcher with menu installer.
- Custom app icon, 1000×800 default window, custom titlebar.
- 22 tests passing (18 JS + 4 Swift).
