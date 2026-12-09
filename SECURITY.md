# Security

## Threat model

Markee is a local Markdown viewer. It renders the source file you point it at,
including any raw HTML embedded in the Markdown — `markdown-it` is configured
with `html: true` so documents can use `<details>`, `<kbd>`, `<img width>` and
the like. Raw HTML is untrusted, so the preview page is locked down instead of
the HTML being stripped.

## What a malicious `.md` can and can't do

The preview runs in a WKWebView whose page (`template.html`) carries a strict
Content-Security-Policy:

- **No document script runs.** Scripts load only from the app bundle
  (`markee-app://`); inline `<script>`, `on*=` event handlers, `javascript:`
  URLs and `.js` files inside the workspace are all refused. The
  `markdown-it-attrs` `{…}` syntax is limited to an allowlist (`id`, `class`,
  `data-*`, `width`, `height`, `lang`, `title`, `dir`), so it can't add
  event handlers either.
- **No frames, plugins or forms** (`frame-src`/`object-src`/`form-action`
  `'none'`), and `fetch`/XHR may only reach the bundle and the workspace.
- **Remote content is limited to `https:` images and media** in the app — so a
  document *can* act as a tracking pixel and reveal your IP when opened. Quick
  Look (Finder previews and thumbnails) additionally blocks every remote load
  with a content-blocking rule list, since it renders files with no user action.

The native bridge (`webkit.messageHandlers.markee`) only accepts messages from
the template's own main frame. Its messages are:

- UI state: `ready`, `outline`, `scrollSection`, `docStats`, `findResult`,
  `error`, plus Quick Edit's `editState` (an edit is open/dirty/focused),
  `contextBlock` (what the right-clicked block is, for the context menu) and
  `discardRequest` (Esc on a dirty edit; Markee asks before discarding).
- `copyText` writes the clipboard (code-block copy buttons, heading links).
- `navigate` opens another Markdown file inside the workspace.
- `taskToggle` rewrites one `[ ]`/`[x]` checkbox line in the open file.
- `blockEdit` (Quick Edit's save) replaces one block's line range in the
  open file.

Because document script can't run, a document can only trigger these through
Markee's own UI: you clicking a checkbox, copy button or link, or opening Quick
Edit (⌘↩ or the context menu) and saving.

The main frame never leaves `template.html`: every document change is an
in-place re-render, and the navigation policy cancels any other main-frame
load. Clicked links are handed off: `http`/`https`/`mailto` go to your
browser, and a non-Markdown workspace file opens in its default app only if it
is an image, PDF, audio/video or plain text and not SVG (it can carry script
when a browser handles it), an executable or script, source code, a playlist
(it can reference remote URLs) or CSV/TSV (spreadsheet formula injection).
Everything else, including files of unknown type, `.command` files and app
bundles, is revealed in Finder rather than opened. Other schemes are blocked.

The serving boundary is the **workspace root**, inferred from the file you
open: the enclosing git repository if there is one, otherwise the nearest parent
folder holding more than one Markdown file, otherwise the file's own folder.
Inference never climbs to your home folder, anything above it, or `/` — a
dotfiles repo at `~` doesn't make your whole home folder the workspace — and a
root that *is* one of those (a file saved directly in `~`) is indexed one level
deep only.
*File ▸ Open Folder as Workspace…* sets it explicitly, and right-clicking a
folder in the Files sidebar (*Set as Workspace Root*) narrows it to any folder
that still contains the open document. Images and links can
reference any file under that root via `markee-doc://doc/...`; nothing outside
it is served (path traversal, percent-encoded `..` and symlink escapes are
blocked).

There are two write paths, and both go through one writer
(`PreviewController.writeBack`):

- **Task toggle**: clicking a checkbox rewrites that single line, only if the
  re-read file still has a task item on that line that matches the line Markee
  last rendered apart from the `[ ]`/`[x]` mark.
- **Quick Edit**: saving replaces the block's line range (stamped by the
  renderer from markdown-it's source map, not forgeable from raw HTML), only if
  the re-read file's lines still equal what the editor opened with.

Either way a concurrent change on disk is never overwritten: a mismatch refuses
the write. Both refuse a file containing a lone `\r` line break, and
`writeBack` re-checks before every write that the file is writable (and its
folder, unless a hard-linked file is rewritten in place). Writes keep the file's encoding, BOM, line endings, symlink target,
extended attributes and hard links. Quick Look has no write path: its checkboxes
are disabled and it has no Quick Edit.

## Exported HTML

*Export HTML* writes a standalone file with its own `<meta>` CSP:
`default-src 'none'`, `img-src data: file: https: http:`,
`style-src 'unsafe-inline'`, `font-src data:`, `media-src data: file: https:`,
`form-action 'none'` and `base-uri 'none'`. So no script runs in an export,
no form can submit and no `<base>` can redirect its links, wherever it is
opened. Local images are inlined as `data:` URLs; to read them, `markee-doc://`
sends `Access-Control-Allow-Origin` only for files whose resolved (post-symlink)
type is an image, so a document can't pull Markdown, text or other workspace
files into an HTML file you share. An image over 10 MB, or one that would take
the export's inlined images past 50 MB in total (counted in document order), is
not inlined; it and anything else that can't be inlined stays a relative link.
A CSP can't stop navigation, so the export also drops any
`<meta http-equiv="refresh">` from the document: opening the file never
redirects to another page.

## Reporting a vulnerability

Open a private security advisory on GitHub
([Security tab → Report a vulnerability](https://github.com/sethbang/markee/security/advisories/new)),
or email howdy@sbang.dev — please don't open a public issue for
security-sensitive reports.

I'll aim to respond within a week.
