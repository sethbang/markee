import Foundation
import UniformTypeIdentifiers
import WebKit

/// Serves files from the app bundle's Resources/web/ directory.
/// URLs look like: markee-app://app/template.html, markee-app://app/vendor/katex/katex.min.css
public final class BundleSchemeHandler: NSObject, WKURLSchemeHandler {
    nonisolated public static let scheme = "markee-app"
    private let webRoot: URL

    public override init() {
        let resources = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        self.webRoot = resources.appendingPathComponent("web", isDirectory: true)
        super.init()
    }

    /// Serve from an explicit directory (tests point this at `Resources/web`).
    public init(webRoot: URL) {
        self.webRoot = webRoot
        super.init()
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL)); return
        }
        guard let candidate = resolveSandboxed(root: webRoot, requestPath: url.path) else {
            fail(task: urlSchemeTask, status: 403, message: "Forbidden"); return
        }
        serve(fileURL: candidate, task: urlSchemeTask)
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    private func serve(fileURL: URL, task: WKURLSchemeTask) {
        guard let requestURL = task.request.url else {
            task.didFailWithError(URLError(.badURL)); return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let mime = mimeType(for: fileURL.pathExtension)
            guard let response = HTTPURLResponse(
                url: requestURL,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": mime,
                    "Content-Length": String(data.count),
                ]
            ) else {
                task.didFailWithError(URLError(.cannotParseResponse)); return
            }
            task.didReceive(response)
            task.didReceive(data)
            task.didFinish()
        } catch {
            guard let response = HTTPURLResponse(
                url: requestURL,
                statusCode: 404,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/plain"]
            ) else {
                task.didFailWithError(URLError(.cannotParseResponse)); return
            }
            task.didReceive(response)
            task.didReceive(Data("Not found".utf8))
            task.didFinish()
        }
    }

    private func fail(task: WKURLSchemeTask, status: Int, message: String) {
        guard let requestURL = task.request.url,
              let response = HTTPURLResponse(
                  url: requestURL,
                  statusCode: status,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "text/plain"]
              ) else {
            task.didFailWithError(URLError(.cannotParseResponse)); return
        }
        task.didReceive(response)
        task.didReceive(Data(message.utf8))
        task.didFinish()
    }
}

/// Serves files from its configured `docRoot` (mutable via `setDocRoot`). In the
/// app this is the WORKSPACE ROOT, so every `.md` sibling / image under the
/// workspace resolves; per-document relative resolution is handled by each file's
/// `<base href>` (docBase), not by this root. In the Quick Look extensions there
/// is no workspace, so `docRoot` is the previewed file's own directory.
/// URLs look like: markee-doc://doc/image.png  → <docRoot>/image.png
public final class DocSchemeHandler: NSObject, WKURLSchemeHandler {
    nonisolated public static let scheme = "markee-doc"
    /// The export inlines local images by fetching them from the template's
    /// origin; only image responses carry this, so a document can't pull other
    /// workspace files (its Markdown, notes, keys) into an export.
    static let exportOrigin = "\(BundleSchemeHandler.scheme)://app"
    public private(set) var docRoot: URL
    /// Most bytes a whole-file response reads; bigger files get 413 unless
    /// asked for by Range.
    var maxResponseBytes: Int64
    /// Most bytes one 206 reads. Media clients take short chunks and ask for
    /// the rest, so a `bytes=0-` on a huge video stays small.
    var maxRangeBytes: Int64 = 8 * 1024 * 1024
    private var activeTasks = Set<ObjectIdentifier>()
    // Width-limited so a page referencing many large files can't hold them
    // all in memory (or park a GCD thread per blocking read) at once.
    private static let readQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "markee.doc-scheme.read"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 4
        return q
    }()

    public init(docRoot: URL, maxResponseBytes: Int64 = 256 * 1024 * 1024) {
        self.docRoot = docRoot
        self.maxResponseBytes = maxResponseBytes
        super.init()
    }

    public func setDocRoot(_ url: URL) { self.docRoot = url }

    public func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL)); return
        }
        guard let candidate = resolveSandboxed(root: docRoot, requestPath: url.path) else {
            deliver(DocFileResponse.text(403, "Forbidden"), url: url, to: urlSchemeTask); return
        }
        let id = ObjectIdentifier(urlSchemeTask)
        activeTasks.insert(id)
        let range = urlSchemeTask.request.value(forHTTPHeaderField: "Range")
        let cap = maxResponseBytes
        let rangeCap = maxRangeBytes
        Self.readQueue.addOperation { [weak self] in
            let response = DocFileResponse.read(candidate, range: range, cap: cap, rangeCap: rangeCap)
            DispatchQueue.main.async {
                // Calling into a task WebKit has stopped raises.
                guard let self, self.activeTasks.remove(id) != nil else { return }
                self.deliver(response, url: url, to: urlSchemeTask)
            }
        }
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        activeTasks.remove(ObjectIdentifier(urlSchemeTask))
    }

    private func deliver(_ r: DocFileResponse, url: URL, to task: WKURLSchemeTask) {
        guard let response = HTTPURLResponse(
            url: url, statusCode: r.status, httpVersion: "HTTP/1.1", headerFields: r.headers
        ) else {
            task.didFailWithError(URLError(.cannotParseResponse)); return
        }
        task.didReceive(response)
        task.didReceive(r.body)
        task.didFinish()
    }
}

/// One `markee-doc:` response, built off the main thread.
struct DocFileResponse {
    var status: Int
    var headers: [String: String]
    var body: Data

    static func text(_ status: Int, _ message: String, extra: [String: String] = [:]) -> DocFileResponse {
        DocFileResponse(status: status,
                        headers: ["Content-Type": "text/plain"].merging(extra) { $1 },
                        body: Data(message.utf8))
    }

    static func read(_ fileURL: URL, range: String?, cap: Int64, rangeCap: Int64) -> DocFileResponse {
        // O_NONBLOCK: opening a FIFO for reading would otherwise wait for a writer.
        let fd = open(fileURL.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            return errno == ENOENT || errno == ENOTDIR ? text(404, "Not found") : text(403, "Forbidden")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            return text(403, "Forbidden")
        }
        let size = Int64(info.st_size)
        var headers = [
            "Content-Type": mimeType(for: fileURL.pathExtension),
            "Accept-Ranges": "bytes",
        ]
        if let type = UTType(filenameExtension: fileURL.pathExtension), type.conforms(to: .image) {
            headers["Access-Control-Allow-Origin"] = DocSchemeHandler.exportOrigin
        }

        var status = 200
        var lower: Int64 = 0
        var upper = size - 1
        if let range, let parsed = parseByteRange(range, size: size) {
            guard let (a, b) = parsed else {
                return text(416, "Range Not Satisfiable", extra: ["Content-Range": "bytes */\(size)"])
            }
            // A client asking for an open-ended range takes what it gets.
            (status, lower, upper) = (206, a, min(b, a + rangeCap - 1))
            headers["Content-Range"] = "bytes \(lower)-\(upper)/\(size)"
        } else if size > cap {
            return text(413, "Too large")
        }
        let length = Int(max(0, upper - lower + 1))
        do {
            try handle.seek(toOffset: UInt64(lower))
            let body = length == 0 ? Data() : try handle.read(upToCount: length) ?? Data()
            headers["Content-Length"] = String(body.count)
            return DocFileResponse(status: status, headers: headers, body: body)
        } catch {
            return text(404, "Not found")
        }
    }
}

/// Parses a single `bytes=` range against a file of `size` bytes. Returns nil
/// when the header should be ignored (malformed, other unit, several ranges:
/// serve the whole file), `.some(nil)` when it can't be satisfied, otherwise
/// the inclusive bounds.
func parseByteRange(_ header: String, size: Int64) -> (Int64, Int64)?? {
    let value = header.trimmingCharacters(in: .whitespaces)
    guard value.lowercased().hasPrefix("bytes=") else { return nil }
    let spec = value.dropFirst("bytes=".count).trimmingCharacters(in: .whitespaces)
    guard !spec.contains(","), let dash = spec.firstIndex(of: "-") else { return nil }
    let first = spec[..<dash].trimmingCharacters(in: .whitespaces)
    let last = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)
    if first.isEmpty {
        guard let suffix = Int64(last) else { return nil }
        guard suffix > 0, size > 0 else { return .some(nil) }
        return .some((max(0, size - suffix), size - 1))
    }
    guard let start = Int64(first) else { return nil }
    let end: Int64
    if last.isEmpty {
        end = size - 1
    } else {
        guard let e = Int64(last), e >= start else { return nil }
        end = min(e, size - 1)
    }
    guard start < size else { return .some(nil) }
    return .some((start, end))
}

/// Resolve a request path against `root` and confirm the result stays inside.
/// Returns nil on any escape — `..`, symlinks pointing out, or boundary-attack
/// siblings (`/notes_sibling` against root `/notes`). Leading slashes are
/// stripped, so a leading-slash path is treated as relative to root (it does
/// not escape; a non-existent target simply 404s downstream).
///
/// `requestPath` must already be percent-DECODED (as `URL.path` is). It is not
/// decoded again: a second decode made a file literally named `100%25.png`
/// unreachable. Encoded traversal (`%2e%2e`, `%2F`) still arrives as `..`
/// segments, which are collapsed lexically BEFORE symlinks are resolved:
/// `resolvingSymlinksInPath` skips the last component of a path containing
/// `..`, so `x/../link-out` would otherwise pass. The check uses a trailing
/// slash so the sibling-dir attack is blocked; the exact-equal allowance covers
/// a request for the root itself.
public func resolveSandboxed(root: URL, requestPath: String) -> URL? {
    var path = requestPath
    while path.hasPrefix("/") { path.removeFirst() }
    let candidate = root.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
    let rootResolvedPath = root.resolvingSymlinksInPath().path
    let boundary = rootResolvedPath + "/"
    if candidate.path == rootResolvedPath { return candidate }
    if candidate.path.hasPrefix(boundary) { return candidate }
    return nil
}

public func mimeType(for ext: String) -> String {
    switch ext.lowercased() {
    case "html", "htm": return "text/html; charset=utf-8"
    case "js", "mjs": return "application/javascript; charset=utf-8"
    case "css": return "text/css; charset=utf-8"
    case "json": return "application/json; charset=utf-8"
    case "svg": return "image/svg+xml"
    case "png": return "image/png"
    case "jpg", "jpeg": return "image/jpeg"
    case "gif": return "image/gif"
    case "webp": return "image/webp"
    case "avif": return "image/avif"
    case "bmp": return "image/bmp"
    case "ico": return "image/x-icon"
    case "tif", "tiff": return "image/tiff"
    case "heic": return "image/heic"
    case "mp4": return "video/mp4"
    case "m4v": return "video/x-m4v"
    case "mov": return "video/quicktime"
    case "webm": return "video/webm"
    case "ogv": return "video/ogg"
    case "mp3": return "audio/mpeg"
    case "m4a": return "audio/mp4"
    case "aac": return "audio/aac"
    case "wav": return "audio/wav"
    case "ogg", "oga": return "audio/ogg"
    case "flac": return "audio/flac"
    case "pdf": return "application/pdf"
    case "woff": return "font/woff"
    case "woff2": return "font/woff2"
    case "ttf": return "font/ttf"
    case "otf": return "font/otf"
    case "txt": return "text/plain; charset=utf-8"
    case _ where MarkdownFile.isMarkdownExtension(ext): return "text/markdown; charset=utf-8"
    default: return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
    }
}
