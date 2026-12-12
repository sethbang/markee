import XCTest
@testable import Markee

/// A renamed or moved document: SwiftUI hands the window the new URL
/// (`documentMoved(to:)`), and the controller follows it with real files and
/// its live FileWatcher (no WebKit page; renders are observed via `onJSCall`).
@MainActor
final class RenameFollowControllerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkeeRenameFollow-\(UUID().uuidString)")
        // A .git pins the inferred workspace root to the test folder.
        try FileManager.default.createDirectory(at: tempDir.appendingPathComponent(".git"),
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private final class Calls {
        var renders: [[String: Any]] = []
        var notices = 0
    }

    private func send(_ controller: PreviewController, _ body: [String: Any]) {
        controller.receiveBridgeMessage(name: "markee", isMainFrame: true,
                                        frameURL: URL(string: "markee-app://app/template.html"), body: body)
    }

    private func settle(_ ms: Int = 900) async {
        try? await Task.sleep(for: .milliseconds(ms))
    }

    private func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func open(_ file: URL, calls: Calls) async -> PreviewController {
        let controller = PreviewController(fileURL: file)
        controller.renameFollowDelay = 0
        await settle()
        send(controller, ["kind": "ready"])
        controller.onJSCall = { fn, args in
            if fn == "render", let payload = args.first as? [String: Any] { calls.renders.append(payload) }
            if fn == "noticeQuickEdit" { calls.notices += 1 }
        }
        return controller
    }

    private func path(_ url: URL) -> String { RenameFollow.pathKey(url) }

    func test_renameFollowsTheOpenFileWithoutNavigating() async throws {
        let a = tempDir.appendingPathComponent("a.md"), b = tempDir.appendingPathComponent("b.md")
        try write("# A\n", a)
        let calls = Calls()
        let controller = await open(a, calls: calls)
        let documents = UsageTracker.shared.stats.documentsPreviewed
        let rerenders = UsageTracker.shared.stats.rerendersWatched

        try FileManager.default.moveItem(at: a, to: b)
        controller.documentMoved(to: b)

        XCTAssertEqual(path(controller.fileURL), path(b))
        XCTAssertEqual(path(controller.documentURL), path(b))
        XCTAssertEqual(controller.history.stack.map(path), [path(b)])
        XCTAssertFalse(controller.canGoBack)
        XCTAssertEqual(calls.renders.last?["source"] as? String, "# A\n")
        XCTAssertNil(calls.renders.last?["navigated"], "a rename is not a navigation")
        XCTAssertEqual(calls.renders.last?["fileName"] as? String, "b.md")

        await settle(1600)   // a cancelled watcher queues nothing; see the stale-callback tests
        XCTAssertNil(controller.errorBanner)

        try Data("# B2\n".utf8).write(to: b, options: .atomic)
        await settle()
        XCTAssertEqual(calls.renders.last?["source"] as? String, "# B2\n", "the watcher follows the new path")
        XCTAssertNil(controller.errorBanner)
        XCTAssertEqual(UsageTracker.shared.stats.documentsPreviewed, documents, "a rename is not a new document")
        XCTAssertEqual(UsageTracker.shared.stats.rerendersWatched, rerenders + 1, "only the outside save counts")
        withExtendedLifetime(controller) {}
    }

    func test_anotherSpellingOfTheSameFileChangesNothing() async throws {
        let real = tempDir.appendingPathComponent("real", isDirectory: true)
        let link = tempDir.appendingPathComponent("link")
        let a = real.appendingPathComponent("a.md")
        try write("# A\n", a)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let calls = Calls()
        let controller = await open(a, calls: calls)
        let rendersBefore = calls.renders.count

        controller.documentMoved(to: link.appendingPathComponent("a.md"))

        XCTAssertEqual(controller.fileURL, a)
        XCTAssertEqual(calls.renders.count, rendersBefore)
        withExtendedLifetime(controller) {}
    }

    func test_renameReportedThroughASymlinkedFolderIsFollowed() async throws {
        let real = tempDir.appendingPathComponent("real", isDirectory: true)
        let link = tempDir.appendingPathComponent("link")
        let a = real.appendingPathComponent("a.md")
        try write("# A\n", a)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let calls = Calls()
        let controller = await open(a, calls: calls)

        try FileManager.default.moveItem(at: a, to: real.appendingPathComponent("b.md"))
        controller.documentMoved(to: link.appendingPathComponent("b.md"))

        XCTAssertEqual(path(controller.fileURL), path(real.appendingPathComponent("b.md")))
        // Re-spelled through the workspace root, so docBase stays relative to it.
        XCTAssertEqual(calls.renders.last?["docBase"] as? String, "markee-doc://doc/real/")
        withExtendedLifetime(controller) {}
    }

    func test_navigatedWindowKeepsShowingItsFile() async throws {
        let a = tempDir.appendingPathComponent("a.md"), b = tempDir.appendingPathComponent("b.md")
        let a2 = tempDir.appendingPathComponent("a2.md")
        try write("# A\n", a)
        try write("# B\n", b)
        let calls = Calls()
        let controller = await open(a, calls: calls)
        controller.openFromTree(b)
        let stack = controller.history.stack
        let rendersBefore = calls.renders.count

        try FileManager.default.moveItem(at: a, to: a2)
        controller.documentMoved(to: a2)

        XCTAssertEqual(controller.fileURL, b)
        XCTAssertEqual(path(controller.documentURL), path(a2))
        XCTAssertEqual(controller.history.stack, stack)
        XCTAssertEqual(calls.renders.count, rendersBefore)
        withExtendedLifetime(controller) {}
    }

    func test_openQuickEditSurvivesARenameAndSavesToTheNewPath() async throws {
        let a = tempDir.appendingPathComponent("a.md"), c = tempDir.appendingPathComponent("c.md")
        try write("a\n\nb\n", a)
        let calls = Calls()
        let controller = await open(a, calls: calls)
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])
        let rendersBefore = calls.renders.count
        let rerenders = UsageTracker.shared.stats.rerendersWatched

        try FileManager.default.moveItem(at: a, to: c)
        controller.documentMoved(to: c)
        await settle(1600)

        XCTAssertTrue(controller.quickEdit.open)
        XCTAssertEqual(path(controller.fileURL), path(c))
        XCTAssertEqual(calls.renders.count, rendersBefore, "the open edit's page is left alone")
        XCTAssertEqual(calls.notices, 0, "a rename is no disk change")
        XCTAssertNil(controller.errorBanner)

        send(controller, ["kind": "blockEdit", "start": 2, "end": 3, "original": "b", "replacement": "z"])
        await settle()
        XCTAssertEqual(try String(contentsOf: c, encoding: .utf8), "a\n\nz\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
        XCTAssertEqual(calls.notices, 0)
        XCTAssertEqual(UsageTracker.shared.stats.rerendersWatched, rerenders)
        XCTAssertNil(controller.errorBanner)
        withExtendedLifetime(controller) {}
    }

    func test_moveWithinAndOutOfTheWorkspaceKeepsDocBaseRight() async throws {
        let project = tempDir.appendingPathComponent("project", isDirectory: true)
        let a = project.appendingPathComponent("a.md")
        try write("# A\n", a)
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let calls = Calls()
        let controller = await open(a, calls: calls)
        XCTAssertEqual(path(controller.workspace.root), path(project))

        let inside = project.appendingPathComponent("notes/a.md")
        try FileManager.default.createDirectory(at: inside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: a, to: inside)
        controller.documentMoved(to: inside)
        XCTAssertEqual(path(controller.workspace.root), path(project))
        XCTAssertEqual(calls.renders.last?["docBase"] as? String, "markee-doc://doc/notes/")

        let other = tempDir.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let outside = other.appendingPathComponent("sub/a.md")
        try FileManager.default.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: inside, to: outside)
        controller.documentMoved(to: outside)
        XCTAssertEqual(path(controller.workspace.root), path(other))
        XCTAssertEqual(path(controller.fileURL), path(outside))
        XCTAssertEqual(calls.renders.last?["docBase"] as? String, "markee-doc://doc/sub/")
        withExtendedLifetime(controller) {}
    }

    /// Blocks main while the old watcher queues its callbacks there, then
    /// follows: what was queued before the swap must be dropped.
    private func moveAfterOldWatcherQueued(_ controller: PreviewController, _ from: URL, _ to: URL,
                                           sleep seconds: TimeInterval, before: () throws -> Void = {}) throws {
        try before()
        try FileManager.default.moveItem(at: from, to: to)
        Thread.sleep(forTimeInterval: seconds)
        controller.documentMoved(to: to)
    }

    func test_oldWatchersQueuedMissingReportIsDropped() async throws {
        let a = tempDir.appendingPathComponent("a.md"), b = tempDir.appendingPathComponent("b.md")
        try write("# A\n", a)
        let controller = await open(a, calls: Calls())

        try moveAfterOldWatcherQueued(controller, a, b, sleep: 1.6)
        await settle(300)

        XCTAssertEqual(path(controller.fileURL), path(b))
        XCTAssertNil(controller.errorBanner, "the old watcher's queued missing report is stale")
        withExtendedLifetime(controller) {}
    }

    func test_oldWatchersQueuedChangeIsDropped() async throws {
        let a = tempDir.appendingPathComponent("a.md"), b = tempDir.appendingPathComponent("b.md")
        try write("# A\n", a)
        let calls = Calls()
        let controller = await open(a, calls: calls)
        let rerenders = UsageTracker.shared.stats.rerendersWatched

        try moveAfterOldWatcherQueued(controller, a, b, sleep: 0.4) {
            let handle = try FileHandle(forWritingTo: a)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("x\n".utf8))
            try handle.close()
            Thread.sleep(forTimeInterval: 0.4)
        }
        let rendersAfterFollow = calls.renders.count
        await settle(300)

        XCTAssertEqual(path(controller.fileURL), path(b))
        XCTAssertEqual(calls.renders.count, rendersAfterFollow, "the old watcher's queued change is stale")
        XCTAssertEqual(UsageTracker.shared.stats.rerendersWatched, rerenders)
        withExtendedLifetime(controller) {}
    }

    /// SwiftUI can report the move after the old watcher already said the file
    /// was gone. With an edit open nothing re-renders, so only the follow
    /// itself can clear that banner.
    func test_lateFollowClearsTheMissingBannerButNoOther() async throws {
        let a = tempDir.appendingPathComponent("a.md"), b = tempDir.appendingPathComponent("b.md")
        let c = tempDir.appendingPathComponent("c.md")
        try write("# A\n", a)
        let controller = await open(a, calls: Calls())
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])

        try FileManager.default.moveItem(at: a, to: b)
        for _ in 0..<50 where controller.errorBanner == nil { await settle(100) }
        XCTAssertEqual(controller.errorBanner, "a.md was moved or deleted. Markee will reload it if it reappears.")
        controller.documentMoved(to: b)
        XCTAssertNil(controller.errorBanner)

        controller.errorBanner = "Couldn't save b.md"
        try FileManager.default.moveItem(at: b, to: c)
        controller.documentMoved(to: c)
        XCTAssertEqual(controller.errorBanner, "Couldn't save b.md")
        XCTAssertTrue(controller.quickEdit.open)
        withExtendedLifetime(controller) {}
    }

    private func makeRepo(_ name: String) throws -> URL {
        let dir = tempDir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".git"), withIntermediateDirectories: true)
        return dir
    }

    func test_historyAfterAMoveOutOfTheWorkspaceRendersAgainstTheRightRoot() async throws {
        let project = try makeRepo("project"), other = try makeRepo("other")
        let a = project.appendingPathComponent("a.md"), x = project.appendingPathComponent("docs/x.md")
        try write("# A\n", a)
        try write("# X\n", x)
        let calls = Calls()
        let controller = await open(a, calls: calls)
        controller.openFromTree(x)
        controller.goBack()

        let moved = other.appendingPathComponent("sub/a.md")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: a, to: moved)
        controller.documentMoved(to: moved)
        XCTAssertEqual(path(controller.workspace.root), path(other))
        XCTAssertTrue(controller.canGoForward, "history is kept")

        controller.goForward()
        XCTAssertEqual(path(controller.fileURL), path(x))
        XCTAssertEqual(path(controller.workspace.root), path(project))
        XCTAssertEqual(calls.renders.last?["source"] as? String, "# X\n")
        XCTAssertEqual(calls.renders.last?["docBase"] as? String, "markee-doc://doc/docs/")

        controller.goBack()
        XCTAssertEqual(path(controller.fileURL), path(moved))
        XCTAssertEqual(path(controller.workspace.root), path(other))
        XCTAssertEqual(calls.renders.last?["docBase"] as? String, "markee-doc://doc/sub/")
        withExtendedLifetime(controller) {}
    }

    /// The open edit's page keeps its old links, so the root they resolve
    /// against moves only with the re-render that closes the edit.
    func test_moveOutOfTheWorkspaceDuringAnEditKeepsTheRootUntilItCloses() async throws {
        let project = try makeRepo("project"), other = try makeRepo("other")
        let a = project.appendingPathComponent("docs/a.md")
        try write("# A\n", a)
        let calls = Calls()
        let controller = await open(a, calls: calls)
        send(controller, ["kind": "editState", "open": true, "dirty": false, "focused": true])
        let rendersBefore = calls.renders.count

        let moved = other.appendingPathComponent("sub/a.md")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: a, to: moved)
        controller.documentMoved(to: moved)
        XCTAssertEqual(path(controller.fileURL), path(moved))
        XCTAssertEqual(path(controller.workspace.root), path(project), "the page's links still name the old root")
        XCTAssertEqual(calls.renders.count, rendersBefore)

        send(controller, ["kind": "editState", "open": false, "dirty": false, "focused": false])
        XCTAssertEqual(path(controller.workspace.root), path(other))
        XCTAssertEqual(calls.renders.last?["docBase"] as? String, "markee-doc://doc/sub/")
        withExtendedLifetime(controller) {}
    }

    func test_moveToANonMarkdownNameIsNotFollowed() async throws {
        let a = tempDir.appendingPathComponent("a.md"), bak = tempDir.appendingPathComponent("a.md~")
        try write("# A\n", a)
        let calls = Calls()
        let controller = await open(a, calls: calls)

        try FileManager.default.moveItem(at: a, to: bak)
        controller.documentMoved(to: bak)

        XCTAssertEqual(controller.fileURL, a)
        XCTAssertEqual(path(controller.documentURL), path(bak))
        withExtendedLifetime(controller) {}
    }

    /// An editor's backup-rename save: the document is renamed aside, then a
    /// fresh file is written at its path. The window keeps the original path.
    func test_backupRenameSaveIsNotFollowed() async throws {
        let a = tempDir.appendingPathComponent("a.md"), bak = tempDir.appendingPathComponent("a.bak.md")
        try write("# A\n", a)
        let calls = Calls()
        let controller = await open(a, calls: calls)
        controller.renameFollowDelay = 0.3

        try FileManager.default.moveItem(at: a, to: bak)
        controller.documentMoved(to: bak)
        try write("# A2\n", a)
        await settle()

        XCTAssertEqual(controller.fileURL, a)
        XCTAssertEqual(calls.renders.last?["source"] as? String, "# A2\n")
        XCTAssertNil(controller.errorBanner)
        withExtendedLifetime(controller) {}
    }

    func test_delayedFollowChainsRenamesAndSkipsAWindowThatNavigatedAway() async throws {
        let a = tempDir.appendingPathComponent("a.md"), b = tempDir.appendingPathComponent("b.md")
        let c = tempDir.appendingPathComponent("c.md"), other = tempDir.appendingPathComponent("other.md")
        try write("# A\n", a)
        try write("# O\n", other)
        let calls = Calls()
        let controller = await open(a, calls: calls)
        controller.renameFollowDelay = 0.05

        try FileManager.default.moveItem(at: a, to: b)
        controller.documentMoved(to: b)
        try FileManager.default.moveItem(at: b, to: c)
        controller.documentMoved(to: c)
        XCTAssertEqual(controller.fileURL, a, "nothing follows before the delay")
        await settle(300)
        XCTAssertEqual(path(controller.fileURL), path(c))
        XCTAssertEqual(controller.history.stack.map(path), [path(c)])

        let d = tempDir.appendingPathComponent("d.md")
        try FileManager.default.moveItem(at: c, to: d)
        controller.documentMoved(to: d)
        controller.openFromTree(other)
        await settle(300)
        XCTAssertEqual(controller.fileURL, other, "navigating during the delay cancels the follow")
        withExtendedLifetime(controller) {}
    }
}
