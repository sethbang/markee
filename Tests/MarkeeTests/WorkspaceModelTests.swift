import Combine
import XCTest
@testable import Markee

final class WorkspaceModelTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ws-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }
    private func touch(_ rel: String) throws -> URL {
        let u = tmp.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: u)
        return u
    }

    func test_inferRoot_prefersGitRoot() throws {
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let doc = try touch("docs/guide.md")
        let root = WorkspaceModel.inferRoot(for: doc)
        XCTAssertEqual(root.standardizedFileURL.path, tmp.standardizedFileURL.path)
    }

    func test_inferRoot_nearestAncestorWithMultipleMarkdown() throws {
        let doc = try touch("notes/a.md")
        _ = try touch("notes/b.md")
        let root = WorkspaceModel.inferRoot(for: doc)
        XCTAssertEqual(root.standardizedFileURL.path,
                       tmp.appendingPathComponent("notes").standardizedFileURL.path)
    }

    func test_inferRoot_singleFileFallsBackToOwnDir() throws {
        let doc = try touch("lonely/only.md")
        let root = WorkspaceModel.inferRoot(for: doc)
        XCTAssertEqual(root.standardizedFileURL.path,
                       tmp.appendingPathComponent("lonely").standardizedFileURL.path)
    }

    func test_isMarkdown_acceptsEveryDeclaredExtensionCaseInsensitively() {
        for ext in ["md", "markdown", "mdown", "mkd", "mkdn", "mdwn", "mdtxt", "mdtext", "multimarkdown", "Mdown", "MD"] {
            XCTAssertTrue(WorkspaceModel.isMarkdown(URL(fileURLWithPath: "/w/a.\(ext)")), ext)
        }
        for ext in ["txt", "html", "mdx", ""] {
            XCTAssertFalse(WorkspaceModel.isMarkdown(URL(fileURLWithPath: "/w/a.\(ext)")), ext)
        }
    }

    func test_docBase_atRoot_isBare() {
        let root = URL(fileURLWithPath: "/repo")
        XCTAssertEqual(WorkspaceModel.docBase(for: URL(fileURLWithPath: "/repo/README.md"), root: root),
                       "markee-doc://doc/")
    }

    func test_docBase_inSubdir_isRootRelative() {
        let root = URL(fileURLWithPath: "/repo")
        XCTAssertEqual(WorkspaceModel.docBase(for: URL(fileURLWithPath: "/repo/docs/api/ref.md"), root: root),
                       "markee-doc://doc/docs/api/")
    }

    func test_pathsWithURLMetacharactersArePercentEncoded() throws {
        _ = try touch("C# notes/50% off?.md")
        let r = WorkspaceModel.enumerate(root: tmp.standardizedFileURL)
        let href = try XCTUnwrap(r.wikiIndex["50% off?"])
        XCTAssertEqual(href, "markee-doc://doc/C%23%20notes/50%25%20off%3F.md")
        XCTAssertEqual(URL(string: href)?.path, "/C# notes/50% off?.md")
        XCTAssertEqual(WorkspaceModel.docBase(for: URL(fileURLWithPath: "/repo/C# notes/x.md"),
                                              root: URL(fileURLWithPath: "/repo")),
                       "markee-doc://doc/C%23%20notes/")
    }

    func test_sameStemResolvesToShallowestFile() throws {
        _ = try touch("docs/api/readme.md")
        _ = try touch("docs/readme.md")
        _ = try touch("z/readme.md")
        let r = WorkspaceModel.enumerate(root: tmp.standardizedFileURL)
        XCTAssertEqual(r.wikiIndex["readme"], "markee-doc://doc/docs/readme.md")
    }

    func test_enumerate_indexesMarkdownSkipsHeavyDirsBuildsTree() throws {
        _ = try touch("docs/guide.md")
        _ = try touch("docs/api/ref.md")
        _ = try touch("README.md")
        _ = try touch("docs/logo.png")               // non-markdown ignored
        _ = try touch("node_modules/pkg/readme.md")  // heavy dir → skipped
        let root = tmp.standardizedFileURL

        let r = WorkspaceModel.enumerate(root: root)
        XCTAssertEqual(r.files.count, 3)             // node_modules excluded
        XCTAssertEqual(r.wikiIndex["ref"], "markee-doc://doc/docs/api/ref.md")
        XCTAssertEqual(r.wikiIndex["readme"], "markee-doc://doc/README.md")
        // Tree top level: docs/ before README.md (folders first, alphabetical)
        XCTAssertEqual(r.tree.first?.name, "docs")
        XCTAssertTrue(r.tree.first?.isDirectory ?? false)
    }

    /// The file tree starts collapsed except for the open file's folders, and
    /// those ids must match the directory nodes `buildTree` produces.
    func test_revealedFolderIDsMatchTreeNodesOfTheOpenFile() throws {
        let file = try touch("docs/api/ref.md")
        _ = try touch("other/x.md")
        let root = tmp.standardizedFileURL
        let tree = WorkspaceModel.buildTree(root: root, files: [file, root.appendingPathComponent("other/x.md")])
        let docs = try XCTUnwrap(tree.first { $0.name == "docs" })
        let api = try XCTUnwrap(docs.children.first { $0.name == "api" })

        let ids = WorkspaceModel.folderIDsRevealing(file, root: root)
        XCTAssertEqual(ids, [docs.id, api.id])
        XCTAssertTrue(WorkspaceModel.folderIDsRevealing(root.appendingPathComponent("top.md"), root: root).isEmpty)
        XCTAssertTrue(WorkspaceModel.folderIDsRevealing(URL(fileURLWithPath: "/elsewhere/a/b.md"), root: root).isEmpty)
    }

    func test_allFolderIDsCollectsEveryNestedFolder() throws {
        let root = tmp.standardizedFileURL
        let files = ["a/b/c/x.md", "a/y.md", "d/z.md", "top.md"].map { root.appendingPathComponent($0) }
        let ids = WorkspaceModel.allFolderIDs(in: WorkspaceModel.buildTree(root: root, files: files))
        XCTAssertEqual(ids, Set(["a", "a/b", "a/b/c", "d"].map { root.appendingPathComponent($0).path }))
    }

    /// The sidebar renders this flat list lazily; collapsed folders' subtrees
    /// are never visited.
    func test_visibleRowsFlattenOnlyExpandedFolders() throws {
        let root = tmp.standardizedFileURL
        let files = ["a/b/x.md", "a/y.md", "d/z.md", "top.md"].map { root.appendingPathComponent($0) }
        let tree = WorkspaceModel.buildTree(root: root, files: files)
        let a = root.appendingPathComponent("a").path

        let collapsed = WorkspaceModel.visibleRows(tree, expanded: [])
        XCTAssertEqual(collapsed.map(\.node.name), ["a", "d", "top.md"])
        XCTAssertEqual(collapsed.map(\.depth), [0, 0, 0])

        let open = WorkspaceModel.visibleRows(tree, expanded: [a])
        XCTAssertEqual(open.map(\.node.name), ["a", "b", "y.md", "d", "top.md"])
        XCTAssertEqual(open.map(\.depth), [0, 1, 1, 0, 0])

        let all = WorkspaceModel.visibleRows(tree, expanded: WorkspaceModel.allFolderIDs(in: tree))
        XCTAssertEqual(all.map(\.node.name), ["a", "b", "x.md", "y.md", "d", "z.md", "top.md"])
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
    }

    /// The sidebar body re-runs on unrelated updates; the flat row list is
    /// rebuilt only when the tree or the expanded set actually changes.
    @MainActor
    func test_displayedRowsAreCachedUntilTreeOrExpansionChanges() throws {
        let doc = try touch("a/b/x.md")
        _ = try touch("a/y.md")
        _ = try touch("top.md")
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let model = WorkspaceModel(documentURL: doc)
        let deadline = Date().addingTimeInterval(20)
        while (!model.isIdle || model.fileTree.isEmpty) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(model.fileTree.isEmpty, "workspace walk never finished")

        let builds = model.displayedRowsBuilds
        XCTAssertEqual(model.displayedRows.map(\.node.name), ["a", "top.md"])
        _ = model.displayedRows
        _ = model.displayedRows
        XCTAssertEqual(model.displayedRowsBuilds, builds + 1)

        model.expandedFolders = model.expandedFolders
        _ = model.displayedRows
        XCTAssertEqual(model.displayedRowsBuilds, builds + 1, "an unchanged expansion set must not rebuild")

        let a = model.fileTree[0].id
        model.expandedFolders.insert(a)
        XCTAssertEqual(model.displayedRows.map(\.node.name), ["a", "b", "y.md", "top.md"])
        XCTAssertEqual(model.displayedRows.map(\.depth), [0, 1, 1, 0])
        XCTAssertEqual(model.displayedRowsBuilds, builds + 2)

        model.setRoot(tmp)
        XCTAssertTrue(model.displayedRows.isEmpty)
        XCTAssertEqual(model.displayedRowsBuilds, builds + 3)
    }

    /// Every publish re-runs the file tree's body, so revealing a file whose
    /// folders are already open publishes nothing.
    @MainActor
    func test_revealPublishesOnlyWhenItOpensAFolder() throws {
        let doc = try touch("a/b/x.md")
        _ = try touch("top.md")
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let model = WorkspaceModel(documentURL: doc)
        let deadline = Date().addingTimeInterval(20)
        while (!model.isIdle || model.fileTree.isEmpty) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(model.fileTree.isEmpty, "workspace walk never finished")
        var publishes = 0
        let sink = model.objectWillChange.sink { publishes += 1 }
        defer { sink.cancel() }
        let file = model.root.appendingPathComponent("a/b/x.md")

        model.reveal(file)
        XCTAssertEqual(publishes, 1)
        XCTAssertEqual(model.expandedFolders, Set(WorkspaceModel.folderIDsRevealing(file, root: model.root)))
        model.reveal(file)
        model.reveal(model.root.appendingPathComponent("top.md"))
        XCTAssertEqual(publishes, 1, "nothing new to open")

        model.expandedFolders = []
        model.expandedFolders.insert(model.root.appendingPathComponent("a").path)
        let before = publishes
        model.reveal(file)
        XCTAssertEqual(publishes, before + 1, "keeps a and adds a/b")
        XCTAssertEqual(model.expandedFolders.count, 2)
    }

    /// `buildTree` groups in one pass per level; it must build exactly the
    /// tree the filter-per-folder version did.
    func test_buildTreeMatchesFilterPerFolderReference() {
        let root = URL(fileURLWithPath: "/w")
        let rels = ["top.md", "B.md", "a.md", "docs/x.md", "docs/api/ref.md", "docs/api/v2/deep.md",
                    "Docs2/y.md", "docs-extra/z.md", "z/zz/zzz/q.md", "z/a.md", "émoji/ü.md"]
        let files = rels.map { root.appendingPathComponent($0) }
            + [URL(fileURLWithPath: "/elsewhere/out.md"), URL(fileURLWithPath: "/wx/near.md")]
        XCTAssertEqual(WorkspaceModel.buildTree(root: root, files: files),
                       referenceTree(dir: root, files: files))
        XCTAssertEqual(WorkspaceModel.buildTree(root: root, files: files.reversed()),
                       referenceTree(dir: root, files: files))
    }

    private func referenceTree(dir: URL, files: [URL]) -> [FileNode] {
        let prefix = dir.path + "/"
        let under = files.filter { $0.path.hasPrefix(prefix) }
        var fileNodes: [FileNode] = []
        var subdirNames: Set<String> = []
        for f in under {
            let rest = String(f.path.dropFirst(prefix.count))
            if let slash = rest.firstIndex(of: "/") {
                subdirNames.insert(String(rest[rest.startIndex..<slash]))
            } else {
                fileNodes.append(FileNode(id: f.path, name: rest, url: f, isDirectory: false, children: []))
            }
        }
        let dirNodes: [FileNode] = subdirNames.map { name in
            let sub = dir.appendingPathComponent(name)
            return FileNode(id: sub.path, name: name, url: sub, isDirectory: true,
                            children: referenceTree(dir: sub, files: under))
        }
        let byName: (FileNode, FileNode) -> Bool = {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return dirNodes.sorted(by: byName) + fileNodes.sorted(by: byName)
    }

    @MainActor
    func test_changingRootCollapsesTheTree() throws {
        let file = try touch("a/doc.md")
        let model = WorkspaceModel(documentURL: file)
        model.expandedFolders = ["/somewhere"]
        model.setRoot(tmp)
        XCTAssertTrue(model.expandedFolders.isEmpty)
    }
}

final class WorkspaceRootBoundTests: XCTestCase {
    private var tmp: URL!
    private var home: URL!

    override func setUpWithError() throws {
        tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wsb-" + UUID().uuidString).standardizedFileURL
        home = tmp.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }
    private func touch(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
    }

    /// A dotfiles repo at ~ must not make the whole home tree the workspace.
    func test_homeGitRepoIsNeverTheRoot() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let doc = home.appendingPathComponent("Downloads/x/readme.md")
        try touch(doc)
        XCTAssertEqual(WorkspaceModel.inferRoot(for: doc, home: home).path,
                       home.appendingPathComponent("Downloads/x").path)
    }

    func test_homeWithSeveralNotesIsNeverTheRoot() throws {
        try touch(home.appendingPathComponent("a.md"))
        try touch(home.appendingPathComponent("b.md"))
        let doc = home.appendingPathComponent("sub/only.md")
        try touch(doc)
        XCTAssertEqual(WorkspaceModel.inferRoot(for: doc, home: home).path,
                       home.appendingPathComponent("sub").path)
    }

    func test_fileDirectlyInHomeFallsBackToHomeItself() throws {
        let doc = home.appendingPathComponent("note.md")
        try touch(doc)
        XCTAssertEqual(WorkspaceModel.inferRoot(for: doc, home: home).path, home.path)
    }

    func test_repoInsideHomeIsStillFound() throws {
        let repo = home.appendingPathComponent("Code/proj")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let doc = repo.appendingPathComponent("docs/guide.md")
        try touch(doc)
        XCTAssertEqual(WorkspaceModel.inferRoot(for: doc, home: home).path, repo.path)
    }

    func test_forbiddenRootIsEnumeratedShallowly() throws {
        try touch(home.appendingPathComponent("top.md"))
        try touch(home.appendingPathComponent("Documents/deep.md"))
        let r = WorkspaceModel.enumerate(root: home, home: home)
        XCTAssertEqual(r.files.map(\.lastPathComponent), ["top.md"])
    }

    func test_forbiddenRoots() {
        XCTAssertTrue(WorkspaceModel.isForbiddenRoot("/", homePath: "/Users/me"))
        XCTAssertTrue(WorkspaceModel.isForbiddenRoot("/Users", homePath: "/Users/me"))
        XCTAssertTrue(WorkspaceModel.isForbiddenRoot("/Users/me", homePath: "/Users/me"))
        XCTAssertFalse(WorkspaceModel.isForbiddenRoot("/Users/me/Code", homePath: "/Users/me"))
        XCTAssertFalse(WorkspaceModel.isForbiddenRoot("/Users/mex", homePath: "/Users/me"))
        XCTAssertFalse(WorkspaceModel.isForbiddenRoot("/Volumes/Docs", homePath: "/Users/me"))
    }

    func test_enumerateHonorsFileCapAndSkipSet() throws {
        for i in 0..<5 { try touch(tmp.appendingPathComponent("w/n\(i).md")) }
        try touch(tmp.appendingPathComponent("w/Pods/x/readme.md"))
        try touch(tmp.appendingPathComponent("w/target/doc.md"))
        let root = tmp.appendingPathComponent("w")
        XCTAssertEqual(WorkspaceModel.enumerate(root: root).files.count, 5)
        XCTAssertEqual(WorkspaceModel.enumerate(root: root, maxFiles: 3).files.count, 3)
    }

    /// The bound counts every entry visited, not only Markdown found: a root
    /// full of generated non-Markdown files must still stop the walk.
    func test_enumerateStopsAfterMaxEntriesVisited() throws {
        let root = tmp.appendingPathComponent("big")
        for i in 0..<40 { try touch(root.appendingPathComponent("gen/f\(i).txt")) }
        try touch(root.appendingPathComponent("readme.md"))
        let r = WorkspaceModel.enumerate(root: root, maxEntries: 10)
        XCTAssertEqual(r.visited, 11, "10 processed, then the 11th stops the walk")
        XCTAssertGreaterThan(WorkspaceModel.enumerate(root: root).visited, 40)
    }

    /// A folder is always visited before what's inside it, so the only
    /// Markdown file at the bottom of a chain of folders is entry 9: a cap
    /// of 5 never collects it.
    func test_maxEntriesStopsTheWalkBeforeLaterMarkdown() throws {
        let root = tmp.appendingPathComponent("chain")
        let deep = (1...8).map { "d\($0)" }.joined(separator: "/") + "/readme.md"
        try touch(root.appendingPathComponent(deep))
        XCTAssertEqual(WorkspaceModel.enumerate(root: root).files.count, 1)
        XCTAssertTrue(WorkspaceModel.enumerate(root: root, maxEntries: 5).files.isEmpty)
    }
}

/// Walk counts, never timings: showing the Files tab and ⌘P reuse a recent
/// walk; Open Folder walks once; a stale or forced refresh still walks.
@MainActor
final class WorkspaceRefreshTests: XCTestCase {
    private var tmp: URL!
    private var clock: TimeInterval = 1000

    override func setUpWithError() throws {
        tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wsr-" + UUID().uuidString).standardizedFileURL
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent(".git"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }
    private func write(_ rel: String) throws -> URL {
        let u = tmp.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "# x\n".write(to: u, atomically: true, encoding: .utf8)
        return u
    }
    private func waitIdle(_ model: WorkspaceModel, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(10)
        while !model.isIdle && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(model.isIdle, "workspace walk never finished", file: file, line: line)
    }
    private func controller() throws -> PreviewController {
        let doc = try write("doc.md")
        let c = PreviewController(fileURL: doc, workspaceClock: { [unowned self] in self.clock })
        waitIdle(c.workspace)
        return c
    }

    func test_filesTabAndPaletteReuseARecentWalk() throws {
        let c = try controller()
        let before = c.workspace.walkCount
        c.sidebarMode = .files
        waitIdle(c.workspace)
        c.sidebarMode = .outline
        c.sidebarMode = .files
        c.sidebarMode = .files
        c.openSearchPalette()
        c.openSearchPalette()
        waitIdle(c.workspace)
        XCTAssertEqual(c.workspace.walkCount - before, 0)
    }

    func test_openFolderWalksOnce() throws {
        let c = try controller()
        let before = c.workspace.walkCount
        XCTAssertTrue(c.setWorkspaceRoot(tmp))
        c.sidebarMode = .files
        waitIdle(c.workspace)
        XCTAssertEqual(c.workspace.walkCount - before, 1)
    }

    func test_staleIndexIsRewalkedAndPicksUpNewFiles() throws {
        let c = try controller()
        _ = try write("notes/added.md")
        clock += WorkspaceModel.freshness + 1
        let before = c.workspace.walkCount
        c.openSearchPalette()
        waitIdle(c.workspace)
        XCTAssertEqual(c.workspace.walkCount - before, 1)
        XCTAssertTrue(c.workspace.markdownFiles.contains { $0.lastPathComponent == "added.md" })

        _ = try write("more.md")
        clock += WorkspaceModel.freshness + 1
        c.sidebarMode = .outline
        c.sidebarMode = .files
        waitIdle(c.workspace)
        XCTAssertEqual(c.workspace.walkCount - before, 2)
        XCTAssertTrue(c.workspace.markdownFiles.contains { $0.lastPathComponent == "more.md" })
    }

    /// Rename-follow and other forced rebuilds ignore freshness.
    func test_forcedRebuildWalksEvenWhenFresh() throws {
        let c = try controller()
        _ = try write("fresh.md")
        let before = c.workspace.walkCount
        c.workspace.rebuild()
        waitIdle(c.workspace)
        XCTAssertEqual(c.workspace.walkCount - before, 1)
        XCTAssertTrue(c.workspace.markdownFiles.contains { $0.lastPathComponent == "fresh.md" })
    }

    func test_renameFollowRewalksEvenWhenFresh() throws {
        let c = try controller()
        c.renameFollowDelay = 0
        let moved = tmp.appendingPathComponent("renamed.md")
        try FileManager.default.moveItem(at: c.fileURL, to: moved)
        let before = c.workspace.walkCount
        c.documentMoved(to: moved)
        waitIdle(c.workspace)
        XCTAssertEqual(c.workspace.walkCount - before, 1)
        XCTAssertEqual(c.workspace.markdownFiles.map(\.lastPathComponent), ["renamed.md"])
    }
}
