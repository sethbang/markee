import Foundation
import MarkeeKit

/// Owns the workspace root and the indexes derived from it (file tree, the
/// `.md` name → URL map used by the file sidebar / search / wiki-links).
/// Pure inference helpers are `static` so they unit-test without an instance.
@MainActor
final class WorkspaceModel: ObservableObject {
    @Published private(set) var root: URL
    @Published private(set) var fileTree: [FileNode] = [] { didSet { rowsCache = nil } }
    /// Ids of the expanded folders in the file tree. Folders start collapsed (a
    /// messy Downloads folder fully expanded is unnavigable); the open file's
    /// folders are revealed. Lives here so it survives sidebar-mode switches.
    @Published var expandedFolders: Set<String> = [] {
        didSet { if expandedFolders != oldValue { rowsCache = nil } }
    }
    /// `visibleRows` of the current tree and expansion, built on first read:
    /// the sidebar body re-runs on updates that change neither.
    var displayedRows: [FileTreeItem] {
        if let rowsCache { return rowsCache }
        let rows = Self.visibleRows(fileTree, expanded: expandedFolders)
        rowsCache = rows
        displayedRowsBuilds += 1
        return rows
    }
    private var rowsCache: [FileTreeItem]?

    /// Expands `fileURL`'s folders, adding (never removing) so navigating
    /// keeps any folders the user opened. Publishes nothing when they're
    /// already open: every publish re-runs the file tree's body.
    func reveal(_ fileURL: URL) {
        let ids = Self.folderIDsRevealing(fileURL, root: root)
        if !expandedFolders.isSuperset(of: ids) { expandedFolders.formUnion(ids) }
    }
    /// Times `displayedRows` was rebuilt (test hook).
    private(set) var displayedRowsBuilds = 0
    /// stem (lowercased filename, no extension) → resolvable markee-doc:// URL.
    private(set) var wikiIndex: [String: String] = [:]
    /// Every `.md`/`.markdown` file under root, absolute URLs, for search.
    private(set) var markdownFiles: [URL] = []

    private let enumerationQueue = DispatchQueue(label: "com.markee.workspace.enum", qos: .userInitiated)
    /// Called on the main thread after each (re)build assigns the @Published data.
    var onIndexUpdated: (() -> Void)?

    /// Monotonic seconds; injectable so freshness tests need no sleeps.
    private let now: () -> TimeInterval
    /// Walks started over this model's lifetime (test hook).
    private(set) var walkCount = 0
    var isIdle: Bool { !rebuildInFlight && !rebuildPending }

    init(documentURL: URL, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.root = WorkspaceModel.inferRoot(for: documentURL)
        self.now = now
        rebuild()
    }

    /// Walk up: git root (nearest ancestor with `.git`) → nearest ancestor
    /// containing more than one `.md` → the file's own directory.
    ///
    /// The walk never reaches the home folder, any ancestor of it, or `/`: the
    /// root is the `markee-doc://` serving boundary and the enumeration scope,
    /// so a dotfiles `~/.git` (or a few notes in `~`) must not widen it to the
    /// whole home tree. Those cases fall back to the file's own directory.
    /// `nonisolated` (pure, no main-actor state) so tests and `init` can call it.
    nonisolated static func inferRoot(
        for file: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        let start = file.deletingLastPathComponent().standardizedFileURL
        let fm = FileManager.default
        let homePath = home.standardizedFileURL.path

        // Candidate roots, nearest first, stopping before a forbidden one.
        var candidates: [URL] = []
        var dir = start
        while !isForbiddenRoot(dir.path, homePath: homePath) {
            candidates.append(dir)
            // Standardize so the filesystem root terminates the walk: Foundation's
            // URL("/").deletingLastPathComponent() yields "/..", which the bare
            // path-equality guard never catches — standardizing collapses it to "/".
            let parent = dir.deletingLastPathComponent().standardizedFileURL
            if parent.path == dir.path { break }
            dir = parent
        }

        if let git = candidates.first(where: { fm.fileExists(atPath: $0.appendingPathComponent(".git").path) }) {
            return git
        }
        if let docs = candidates.first(where: { markdownCount(in: $0, fm: fm) > 1 }) {
            return docs
        }
        return start
    }

    /// `/`, the home folder, and every ancestor of home are never inferred.
    nonisolated static func isForbiddenRoot(_ path: String, homePath: String) -> Bool {
        path == "/" || path == homePath || homePath.hasPrefix(path.hasSuffix("/") ? path : path + "/")
    }

    nonisolated private static func markdownCount(in dir: URL, fm: FileManager) -> Int {
        let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return items.filter { isMarkdown($0) }.count
    }

    nonisolated static func isMarkdown(_ url: URL) -> Bool {
        MarkdownFile.hasMarkdownExtension(url)
    }

    /// `<base href>` for a document: `markee-doc://doc/<docDir-relative-to-root>/`.
    nonisolated static func docBase(for file: URL, root: URL) -> String {
        let dir = file.deletingLastPathComponent().standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        let scheme = DocSchemeHandler.scheme
        guard dir != rootPath else { return "\(scheme)://doc/" }
        if dir.hasPrefix(rootPath + "/") {
            let rel = String(dir.dropFirst(rootPath.count + 1))
            return "\(scheme)://doc/\(encodePath(rel))/"
        }
        // Document outside root: unreachable, since every render first re-infers
        // a root that doesn't `contains` the file; bare base as a fallback.
        return "\(scheme)://doc/"
    }

    /// Whether `file` lies under `root`, spelled as `docBase` compares them.
    nonisolated static func contains(_ file: URL, root: URL) -> Bool {
        let dir = file.deletingLastPathComponent().standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        return dir == rootPath || dir.hasPrefix(rootPath == "/" ? "/" : rootPath + "/")
    }

    /// Percent-encode each component of a root-relative path for a
    /// `markee-doc://` URL, so `#`, `?` and `%` in names (`C# notes/`) don't
    /// truncate or corrupt it.
    nonisolated static func encodePath(_ relative: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/;")
        return relative.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
            .joined(separator: "/")
    }

    /// Drops the previous root's indexes immediately so nothing (wiki-links,
    /// search) resolves against them while the new walk runs.
    func setRoot(_ url: URL) {
        self.root = url.standardizedFileURL
        markdownFiles = []
        wikiIndex = [:]
        fileTree = []
        expandedFolders = []
        lastWalkStart = nil
        rebuild()
    }

    /// Rebuild unless a walk is already running or the last one for this root
    /// started under `freshness` ago. For the Files tab and ⌘P, which would
    /// otherwise re-walk the whole root on every show; anything that knows the
    /// tree changed (rename-follow, Open Folder) calls `rebuild()`.
    func refreshIfStale() {
        guard isIdle else { return }
        if let start = lastWalkStart, now() - start < Self.freshness { return }
        rebuild()
    }

    /// Re-enumerate the workspace off-main, then publish on main. Always walks
    /// (coalesced: one in flight plus one pending). A result whose root no
    /// longer matches is dropped.
    func rebuild() {
        // Coalesce: while a walk is in flight, just note that another is wanted.
        guard !rebuildInFlight else { rebuildPending = true; return }
        rebuildInFlight = true
        walkCount += 1
        let root = self.root
        let started = now()
        enumerationQueue.async { [weak self] in
            let r = WorkspaceModel.enumerate(root: root)
            DispatchQueue.main.async {
                guard let self else { return }
                self.rebuildInFlight = false
                if self.root.standardizedFileURL == root.standardizedFileURL {
                    self.lastWalkStart = started
                    self.markdownFiles = r.files
                    self.wikiIndex = r.wikiIndex
                    self.fileTree = r.tree
                    self.onIndexUpdated?()
                }
                if self.rebuildPending {
                    self.rebuildPending = false
                    self.rebuild()
                }
            }
        }
    }
    private var rebuildInFlight = false
    private var lastWalkStart: TimeInterval?
    private var rebuildPending = false

    /// Dependency/build directories that hold no docs worth indexing. (Hidden
    /// directories — `.git`, `.venv`, … — are already skipped.)
    nonisolated static let skippedDirectories: Set<String> = [
        "node_modules", "bower_components", ".build", "build", "dist", "DerivedData", ".next",
        "Pods", "Carthage", "target", "vendor", "venv", "__pycache__", "site-packages",
    ]
    /// Bounds on one walk: `maxEntries` counts every entry visited (Markdown or
    /// not, folders included), so a root full of generated files stops early.
    nonisolated static let maxDepth = 12
    nonisolated static let maxFiles = 5000
    nonisolated static let maxEntries = 200_000
    /// How long a finished walk is reused by the Files tab and ⌘P.
    nonisolated static let freshness: TimeInterval = 5

    /// Pure walk: every `.md` under `root` (heavy build dirs skipped, bounded by
    /// `maxDepth`/`maxFiles`/`maxEntries`), the `stem → markee-doc:// url` index, and the
    /// file tree. `nonisolated` so it runs on the enumeration queue and is
    /// unit-testable.
    ///
    /// A forbidden root (home, its ancestors, `/` — reachable only for a file
    /// sitting directly in one of them) is walked one level deep, never recursively.
    nonisolated static func enumerate(
        root: URL,
        maxFiles: Int = maxFiles,
        maxEntries: Int = maxEntries,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> WorkspaceIndex {
        let fm = FileManager.default
        let rootPath = root.standardizedFileURL.path
        let depthLimit = isForbiddenRoot(rootPath, homePath: home.standardizedFileURL.path) ? 1 : maxDepth
        var files: [URL] = []
        var visited = 0
        var index: [String: String] = [:]
        if let en = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            for case let url as URL in en {
                visited += 1
                if visited > maxEntries { break }
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    if skippedDirectories.contains(url.lastPathComponent) || en.level >= depthLimit {
                        en.skipDescendants()
                    }
                    continue
                }
                if files.count >= maxFiles { break }
                guard isMarkdown(url) else { continue }
                files.append(url.standardizedFileURL)
            }
        }
        let sorted = files.sorted { $0.path < $1.path }
        // Same-stem files (`docs/readme.md` vs `docs/api/readme.md`): the
        // shallowest wins, ties broken by path — independent of walk order.
        let byDepth = sorted.sorted {
            let (a, b) = ($0.pathComponents.count, $1.pathComponents.count)
            return a != b ? a < b : $0.path < $1.path
        }
        for file in byDepth where file.path.hasPrefix(rootPath + "/") {
            let stem = file.deletingPathExtension().lastPathComponent.lowercased()
            guard index[stem] == nil else { continue }
            let rel = String(file.path.dropFirst(rootPath.count + 1))
            index[stem] = "\(DocSchemeHandler.scheme)://doc/\(encodePath(rel))"
        }
        return WorkspaceIndex(files: sorted, wikiIndex: index,
                              tree: buildTree(root: root, files: sorted), visited: visited)
    }

    /// Build a folder/file tree containing only the directories that lead to a
    /// markdown file. Folders sort before files; both alphabetical. Recurses by
    /// grouping files on their next path component under `dir`.
    nonisolated static func buildTree(root: URL, files: [URL]) -> [FileNode] {
        let dir = root.standardizedFileURL
        let prefix = dir.path + "/"
        let entries: [TreeEntry] = files.compactMap { file in
            let url = file.standardizedFileURL
            let path = url.path
            guard path.hasPrefix(prefix) else { return nil }
            return TreeEntry(url: url, path: path, rest: path.dropFirst(prefix.count))
        }
        return childrenOf(dir: dir, entries: entries)
    }

    /// Ids of the folder nodes between `root` and `file` (outermost first): the
    /// only folders the file tree expands on its own. Empty for a file at the
    /// root or outside it.
    nonisolated static func folderIDsRevealing(_ file: URL, root: URL) -> [String] {
        let rootPath = root.standardizedFileURL.path
        var ids: [String] = []
        var dir = file.standardizedFileURL.deletingLastPathComponent()
        while dir.path.hasPrefix(rootPath + "/") {
            ids.insert(dir.path, at: 0)
            dir = dir.deletingLastPathComponent()
        }
        return ids
    }

    /// Every folder node's id in `tree`, at any depth (Expand All).
    nonisolated static func allFolderIDs(in tree: [FileNode]) -> Set<String> {
        var ids: Set<String> = []
        for node in tree where node.isDirectory {
            ids.insert(node.id)
            ids.formUnion(allFolderIDs(in: node.children))
        }
        return ids
    }

    /// The tree flattened to the rows currently on display (pre-order, with
    /// depth), skipping collapsed folders' subtrees. The sidebar renders this
    /// in one LazyVStack so only on-screen rows are built: nesting row views
    /// built an expanded folder's whole subtree eagerly, freezing Expand All
    /// on large folders.
    nonisolated static func visibleRows(_ tree: [FileNode], expanded: Set<String>) -> [FileTreeItem] {
        var rows: [FileTreeItem] = []
        func visit(_ nodes: [FileNode], depth: Int) {
            for node in nodes {
                rows.append(FileTreeItem(node: node, depth: depth))
                if node.isDirectory && expanded.contains(node.id) { visit(node.children, depth: depth + 1) }
            }
        }
        visit(tree, depth: 0)
        return rows
    }

    /// A file under the directory being grouped: `rest` is its path below
    /// that directory, a slice of `path` (computed once per file).
    private struct TreeEntry {
        let url: URL
        let path: String
        let rest: Substring
    }

    /// One pass per tree level: each file is bucketed by its next path
    /// component, so a file is visited once per folder above it rather than
    /// once per sibling folder.
    nonisolated private static func childrenOf(dir: URL, entries: [TreeEntry]) -> [FileNode] {
        var fileNodes: [FileNode] = []
        var subdirs: [Substring: [TreeEntry]] = [:]
        for e in entries {
            if let slash = e.rest.firstIndex(of: "/") {
                let name = e.rest[e.rest.startIndex..<slash]
                subdirs[name, default: []].append(
                    TreeEntry(url: e.url, path: e.path, rest: e.rest[e.rest.index(after: slash)...]))
            } else {
                fileNodes.append(FileNode(id: e.path, name: String(e.rest), url: e.url,
                                          isDirectory: false, children: []))
            }
        }
        let dirNodes: [FileNode] = subdirs.map { name, under in
            let sub = dir.appendingPathComponent(String(name))
            return FileNode(id: sub.path, name: String(name), url: sub, isDirectory: true,
                            children: childrenOf(dir: sub, entries: under))
        }
        let dirs = dirNodes.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let fs = fileNodes.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return dirs + fs   // folders before files
    }
}

/// The three derived indexes a single workspace walk produces.
struct WorkspaceIndex {
    let files: [URL]
    let wikiIndex: [String: String]
    let tree: [FileNode]
    /// Entries the enumerator yielded, Markdown or not: at most `maxEntries`
    /// processed, plus the one that stopped the walk.
    let visited: Int
}

/// One visible row of the flattened file tree.
struct FileTreeItem: Identifiable {
    let node: FileNode
    let depth: Int
    var id: String { node.id }
}

/// One node in the workspace file tree.
struct FileNode: Identifiable, Hashable {
    let id: String          // absolute path
    let name: String
    let url: URL
    let isDirectory: Bool
    var children: [FileNode]
}
