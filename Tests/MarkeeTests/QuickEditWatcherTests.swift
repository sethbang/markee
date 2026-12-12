import XCTest
@testable import Markee

/// The live FileWatcher behind a PreviewController (no WebKit page needed):
/// which disk changes count toward the "re-renders watched" stat.
@MainActor
final class QuickEditWatcherTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkeeQuickEditWatcherTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private var rerenders: Int { UsageTracker.shared.stats.rerendersWatched }

    private func send(_ controller: PreviewController, _ body: [String: Any]) {
        controller.receiveBridgeMessage(name: "markee", isMainFrame: true,
                                        frameURL: URL(string: "markee-app://app/template.html"), body: body)
    }

    private func poll(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    /// Polls (no fixed sleep) until the controller's watcher is settled on the
    /// file and any change it already handed to the main queue has run.
    private func waitUntilWatching(_ controller: PreviewController, _ file: URL,
                                   line: UInt = #line) async {
        var ready = false
        for _ in 0..<3 {
            guard await poll({ controller.watcher?.isSettled(on: file) ?? false }) else { break }
            await drainMainQueue()
            if controller.watcher?.isSettled(on: file) ?? false { ready = true; break }
        }
        XCTAssertTrue(ready, "watcher never settled on \(file.lastPathComponent)", line: line)
    }

    /// Runs `action`, waits for the watcher event it causes, then for the
    /// watcher to settle, and returns every handled event in order (true:
    /// Markee's own write). Waiting out the whole burst, not a fixed time, is
    /// what makes the "nothing happened" assertions after it mean something:
    /// `consumeSelfWrite` matches once, so a second event for one own write
    /// would read as an outside change.
    @discardableResult
    private func watcherEvents(_ controller: PreviewController, line: UInt = #line,
                               after action: () throws -> Void) async rethrows -> [Bool] {
        var seen: [Bool] = []
        controller.onWatcherChange = { own in seen.append(own) }
        defer { controller.onWatcherChange = nil }
        try action()
        let fired = await poll { !seen.isEmpty }
        XCTAssertTrue(fired, "the watcher never reported the change", line: line)
        await waitUntilWatching(controller, controller.fileURL, line: line)
        return seen
    }

    private func makeController(_ text: String, hardLinkedAs link: String? = nil)
        async throws -> (PreviewController, URL) {
        let file = tempDir.appendingPathComponent("doc.md")
        try Data(text.utf8).write(to: file)
        if let link { try FileManager.default.linkItem(at: file, to: tempDir.appendingPathComponent(link)) }
        let controller = PreviewController(fileURL: file)
        await waitUntilWatching(controller, file)
        return (controller, file)
    }

    func test_ownWriteDoesNotCountAsRerender() async throws {
        let (controller, file) = try await makeController("- [ ] a\n\nb\n")
        var rendered: [String] = []
        send(controller, ["kind": "ready"])
        controller.onJSCall = { fn, args in
            if fn == "render", let source = (args.first as? [String: Any])?["source"] as? String {
                rendered.append(source)
            }
        }
        let before = rerenders

        let toggled = await watcherEvents(controller) {
            send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
        }
        XCTAssertEqual(toggled, [true])
        XCTAssertEqual(rerenders, before, "task toggle's own write")
        XCTAssertEqual(rendered.last, "- [x] a\n\nb\n", "own write still re-renders")

        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])
        let saved = await watcherEvents(controller) {
            send(controller, ["kind": "blockEdit", "start": 2, "end": 3, "original": "b", "replacement": "c"])
        }
        XCTAssertEqual(saved, [true])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [x] a\n\nc\n")
        XCTAssertEqual(rerenders, before, "Quick Edit's own write")

        let outside = try await watcherEvents(controller) {
            try Data("outside\n".utf8).write(to: file, options: .atomic)
        }
        XCTAssertEqual(outside, [false])
        XCTAssertEqual(rerenders, before + 1, "an outside save still counts")
        withExtendedLifetime(controller) {}
    }

    func test_rerenderNotCountedWhilePaused() async throws {
        let (controller, file) = try await makeController("a\n")
        send(controller, ["kind": "ready"])
        var calls: [String] = []
        controller.onJSCall = { fn, _ in calls.append(fn) }
        let before = rerenders
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])

        let own = try await watcherEvents(controller) {
            try Data("outside\n".utf8).write(to: file, options: .atomic)
        }

        XCTAssertEqual(own, [false])
        XCTAssertEqual(calls, ["noticeQuickEdit"], "seen and noticed, but not rendered")
        XCTAssertEqual(rerenders, before)
        withExtendedLifetime(controller) {}
    }

    /// Re-renders pause while an edit is open, so the page's task lines go
    /// stale after an outside edit: a click must not tick the shifted line.
    func test_taskToggleAfterOutsideShiftDuringEditWritesNothing() async throws {
        let (controller, file) = try await makeController("- [ ] a\n- [ ] b\n- [ ] c\n")
        send(controller, ["kind": "ready"])
        var calls: [String] = []
        var resets: [[Any]] = []
        controller.onJSCall = { fn, args in
            calls.append(fn)
            if fn == "setTaskChecked" { resets.append(args) }
        }
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])
        let shifted = "- [ ] new\n- [ ] a\n- [ ] b\n- [ ] c\n"
        try await watcherEvents(controller) {
            try Data(shifted.utf8).write(to: file, options: .atomic)
        }
        XCTAssertTrue(calls.contains("noticeQuickEdit"), "the outside change raises the notice")
        calls.removeAll()

        send(controller, ["kind": "taskToggle", "line": 1, "checked": true])

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), shifted)
        XCTAssertEqual(calls, ["setTaskChecked"],
                       "only the clicked box snaps back: no write, watcher event, render or second notice")
        XCTAssertEqual(resets.first?.first as? Int, 1)
        XCTAssertEqual(resets.first?.last as? Bool, false)
        withExtendedLifetime(controller) {}
    }

    func test_taskToggleSurvivesAnUnrelatedOutsideEditDuringEdit() async throws {
        let (controller, file) = try await makeController("- [ ] a\n- [ ] b\n")
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])
        try await watcherEvents(controller) {
            try Data("- [ ] a\n- [ ] b\nappended\n".utf8).write(to: file, options: .atomic)
        }

        send(controller, ["kind": "taskToggle", "line": 1, "checked": true])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [ ] a\n- [x] b\nappended\n")
        withExtendedLifetime(controller) {}
    }

    /// A box ticked outside the open edit is Markee's own write: the page
    /// already shows it, so it must not read as an outside change.
    func test_ownTaskToggleDuringEditRaisesNoDiskNotice() async throws {
        let (controller, file) = try await makeController("- [ ] a\n\nb\n")
        send(controller, ["kind": "ready"])
        var calls: [String] = []
        controller.onJSCall = { fn, _ in calls.append(fn) }
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])

        let own = await watcherEvents(controller) {
            send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
        }

        XCTAssertEqual(own, [true])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [x] a\n\nb\n")
        XCTAssertFalse(calls.contains("noticeQuickEdit"), "own write is not a disk change")
        XCTAssertFalse(calls.contains("render"), "a re-render would take the open edit with it")

        try await watcherEvents(controller) {
            try Data("outside\n".utf8).write(to: file, options: .atomic)
        }
        XCTAssertTrue(calls.contains("noticeQuickEdit"), "an outside change still raises the notice")
        XCTAssertFalse(calls.contains("render"))
        withExtendedLifetime(controller) {}
    }

    /// A hard-linked file is rewritten in place rather than replaced; the
    /// watcher must still read that as Markee's own write.
    func test_ownWritesToHardLinkedFileAreNotOutsideChanges() async throws {
        let (controller, file) = try await makeController("- [ ] a\n\nb\n", hardLinkedAs: "linked.md")
        send(controller, ["kind": "ready"])
        var calls: [String] = []
        var rendered: [String] = []
        controller.onJSCall = { fn, args in
            calls.append(fn)
            if fn == "render", let source = (args.first as? [String: Any])?["source"] as? String {
                rendered.append(source)
            }
        }
        let before = rerenders

        let toggled = await watcherEvents(controller) {
            send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
        }
        XCTAssertEqual(toggled, [true])
        XCTAssertEqual(rerenders, before, "task toggle's own write")
        XCTAssertEqual(rendered.last, "- [x] a\n\nb\n", "the in-place write still reaches the watcher")

        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])
        calls.removeAll()
        let untoggled = await watcherEvents(controller) {
            send(controller, ["kind": "taskToggle", "line": 0, "checked": false])
        }
        XCTAssertEqual(untoggled, [true])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [ ] a\n\nb\n")
        XCTAssertFalse(calls.contains("noticeQuickEdit"), "own write is not a disk change")

        let saved = await watcherEvents(controller) {
            send(controller, ["kind": "blockEdit", "start": 2, "end": 3, "original": "b", "replacement": "c"])
        }
        XCTAssertEqual(saved, [true])
        XCTAssertEqual(try String(contentsOf: tempDir.appendingPathComponent("linked.md"), encoding: .utf8),
                       "- [ ] a\n\nc\n")
        XCTAssertEqual(rerenders, before, "Quick Edit's own write")
        withExtendedLifetime(controller) {}
    }

    func test_shorteningSaveToHardLinkedFileTruncatesWithoutNotice() async throws {
        let (controller, file) = try await makeController("a\n\na long paragraph that the edit will shrink\n",
                                                          hardLinkedAs: "linked.md")
        let other = tempDir.appendingPathComponent("linked.md")
        send(controller, ["kind": "ready"])
        var calls: [String] = []
        controller.onJSCall = { fn, _ in calls.append(fn) }
        let before = rerenders
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])

        let own = await watcherEvents(controller) {
            send(controller, ["kind": "blockEdit", "start": 2, "end": 3,
                              "original": "a long paragraph that the edit will shrink", "replacement": "s"])
        }

        XCTAssertEqual(own, [true])

        XCTAssertEqual(try Data(contentsOf: file), Data("a\n\ns\n".utf8))
        XCTAssertEqual(try Data(contentsOf: other), Data("a\n\ns\n".utf8))
        XCTAssertFalse(calls.contains("noticeQuickEdit"))
        XCTAssertEqual(rerenders, before)
        withExtendedLifetime(controller) {}
    }

    func test_repeatedOwnTogglesDuringEditRaiseNoDiskNotice() async throws {
        let (controller, file) = try await makeController("- [ ] a\n- [ ] b\n\nc\n")
        send(controller, ["kind": "ready"])
        var calls: [String] = []
        controller.onJSCall = { fn, _ in calls.append(fn) }
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])

        for (line, checked) in [(0, true), (0, false), (1, true)] {
            let own = await watcherEvents(controller) {
                send(controller, ["kind": "taskToggle", "line": line, "checked": checked])
            }
            XCTAssertEqual(own, [true], "toggle of line \(line) to \(checked)")
        }

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [ ] a\n- [x] b\n\nc\n")
        XCTAssertFalse(calls.contains("noticeQuickEdit"))
        withExtendedLifetime(controller) {}
    }

    /// An outside save landing right on top of Markee's own write must not
    /// hide behind it.
    func test_outsideChangeRightAfterOwnToggleDuringEditRaisesNotice() async throws {
        let (controller, file) = try await makeController("- [ ] a\n")
        send(controller, ["kind": "ready"])
        var calls: [String] = []
        controller.onJSCall = { fn, _ in calls.append(fn) }
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])

        try await watcherEvents(controller) {
            send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
            try Data("outside\n".utf8).write(to: file, options: .atomic)
        }

        XCTAssertTrue(calls.contains("noticeQuickEdit"))
        withExtendedLifetime(controller) {}
    }

    /// The page flips the box before Markee's own write re-renders it, so a
    /// quick second click on the same task must still write.
    func test_rapidDoubleToggleWritesBoth() async throws {
        let (controller, file) = try await makeController("- [ ] a\n")
        send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
        send(controller, ["kind": "taskToggle", "line": 0, "checked": false])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [ ] a\n")
        send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [x] a\n")
        withExtendedLifetime(controller) {}
    }

    private func countRenders(_ controller: PreviewController) -> () -> Int {
        var count = 0
        controller.onJSCall = { fn, _ in if fn == "render" { count += 1 } }
        return { count }
    }

    func test_quickEditSaveRendersOnce() async throws {
        let (controller, file) = try await makeController("a\n\nb\n")
        send(controller, ["kind": "ready"])
        let renders = countRenders(controller)
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])

        let saved = await watcherEvents(controller) {
            send(controller, ["kind": "blockEdit", "start": 2, "end": 3, "original": "b", "replacement": "c"])
        }

        XCTAssertEqual(saved, [true])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "a\n\nc\n")
        XCTAssertEqual(renders(), 1, "the save and its own watcher event render once between them")
        withExtendedLifetime(controller) {}
    }

    func test_attributeOnlyChangeDoesNotRerender() async throws {
        let (controller, file) = try await makeController("a\n")
        send(controller, ["kind": "ready"])
        let renders = countRenders(controller)
        let before = rerenders

        try await watcherEvents(controller) {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)],
                                                  ofItemAtPath: file.path)
        }

        XCTAssertEqual(renders(), 0, "a touch leaves the bytes the page shows")
        XCTAssertEqual(rerenders, before, "and is no re-render watched")
        withExtendedLifetime(controller) {}
    }

    func test_identicalRewriteDoesNotRerender() async throws {
        let (controller, file) = try await makeController("a\n")
        send(controller, ["kind": "ready"])
        let renders = countRenders(controller)

        try await watcherEvents(controller) {
            try Data("a\n".utf8).write(to: file, options: .atomic)
        }
        XCTAssertEqual(renders(), 0)

        try await watcherEvents(controller) {
            try Data("b\n".utf8).write(to: file, options: .atomic)
        }
        XCTAssertEqual(renders(), 1, "a real change still renders")
        withExtendedLifetime(controller) {}
    }

    /// The click already flipped the box in the page, so a refusal must
    /// rebuild it from disk even though the bytes match the last render.
    func test_refusedTaskToggleRerendersUnchangedBytes() async throws {
        let (controller, file) = try await makeController("- [ ] a\n")
        send(controller, ["kind": "ready"])
        try await watcherEvents(controller) {
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        let renders = countRenders(controller)

        send(controller, ["kind": "taskToggle", "line": 0, "checked": true])

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [ ] a\n")
        XCTAssertEqual(renders(), 1)
        withExtendedLifetime(controller) {}
    }

    /// The click flipped the box in the page, so an outside revert to the
    /// last rendered bytes must still render to snap it back.
    func test_outsideRevertRightAfterOwnToggleRerenders() async throws {
        let (controller, file) = try await makeController("- [ ] a\n")
        send(controller, ["kind": "ready"])
        var rendered: [String] = []
        controller.onJSCall = { fn, args in
            if fn == "render", let source = (args.first as? [String: Any])?["source"] as? String {
                rendered.append(source)
            }
        }

        try await watcherEvents(controller) {
            send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
            try Data("- [ ] a\n".utf8).write(to: file, options: .atomic)
        }

        XCTAssertEqual(rendered.last, "- [ ] a\n")
        withExtendedLifetime(controller) {}
    }

    /// The page's error banner replaced what it showed, so the next load
    /// must render even when the bytes are unchanged.
    func test_unchangedBytesRerenderAfterPageError() async throws {
        let (controller, file) = try await makeController("a\n")
        send(controller, ["kind": "ready"])
        send(controller, ["kind": "error", "message": "boom"])
        let renders = countRenders(controller)

        try await watcherEvents(controller) {
            try Data("a\n".utf8).write(to: file, options: .atomic)
        }

        XCTAssertEqual(renders(), 1)
        withExtendedLifetime(controller) {}
    }

    func test_manualReloadRerendersUnchangedBytes() async throws {
        let (controller, _) = try await makeController("a\n")
        send(controller, ["kind": "ready"])
        let renders = countRenders(controller)
        controller.reload()
        XCTAssertEqual(renders(), 1)
        withExtendedLifetime(controller) {}
    }

    /// A template reload (crash recovery) gets a blank page, so its render
    /// can't be skipped as a repeat of the old page's last one.
    func test_freshTemplateRendersUnchangedBytes() async throws {
        let (controller, file) = try await makeController("a\n")
        send(controller, ["kind": "ready"])
        let renders = countRenders(controller)
        send(controller, ["kind": "ready"])
        XCTAssertEqual(renders(), 1)

        try await watcherEvents(controller) {
            try Data("a\n".utf8).write(to: file, options: .atomic)
        }
        XCTAssertEqual(renders(), 1)
        withExtendedLifetime(controller) {}
    }

    /// A write Markee made in one document can't excuse an outside change to
    /// the next one from the "re-renders watched" count.
    func test_navigateForgetsTheLastSelfWrite() async throws {
        let (controller, a) = try await makeController("- [ ] t\n")
        let b = tempDir.appendingPathComponent("b.md")
        try Data("# B\n".utf8).write(to: b)
        send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
        let written = try Data(contentsOf: a)
        controller.openFromTree(b)
        await waitUntilWatching(controller, b)
        let before = rerenders

        let own = try await watcherEvents(controller) {
            try written.write(to: b, options: .atomic)
        }

        XCTAssertEqual(own, [false])
        XCTAssertEqual(rerenders, before + 1)
        withExtendedLifetime(controller) {}
    }

    // MARK: - Wiki index payload

    private func wikiPayloads(_ controller: PreviewController) -> () -> [[String: String]?] {
        var payloads: [[String: String]?] = []
        controller.onJSCall = { fn, args in
            guard fn == "render", let payload = args.first as? [String: Any] else { return }
            payloads.append(payload.keys.contains("wikiIndex")
                ? (payload["wikiIndex"] as? [String: String] ?? [:]) : nil)
        }
        return { payloads }
    }

    /// A workspace (a `.git` root) with `doc.md` and `other.md`, the page
    /// ready and the index-ready render landed.
    private struct IndexedController {
        let controller: PreviewController
        let file: URL
        let payloads: () -> [[String: String]?]
    }

    private func makeIndexedController() async throws -> IndexedController {
        try FileManager.default.createDirectory(at: tempDir.appendingPathComponent(".git"),
                                                withIntermediateDirectories: true)
        try Data("# Other\n".utf8).write(to: tempDir.appendingPathComponent("other.md"))
        let (controller, file) = try await makeController("See [[other]].\n")
        let payloads = wikiPayloads(controller)
        send(controller, ["kind": "ready"])
        let indexed = await poll { payloads().last??["other"] != nil }
        XCTAssertTrue(indexed, "the page never received the populated index")
        return IndexedController(controller: controller, file: file, payloads: payloads)
    }

    func test_unchangedWikiIndexIsNotResentOnEveryRender() async throws {
        let indexed = try await makeIndexedController()
        let controller = indexed.controller
        let file = indexed.file
        let payloads = indexed.payloads
        let baseline = payloads().count

        for n in 1...3 {
            try await watcherEvents(controller) {
                try Data("See [[other]] \(n).\n".utf8).write(to: file, options: .atomic)
            }
        }

        let later = Array(payloads().dropFirst(baseline))
        XCTAssertEqual(later.count, 3, "each outside save still renders")
        XCTAssertEqual(later.compactMap { $0 }.count, 0, "the unchanged index is not encoded again")
        withExtendedLifetime(controller) {}
    }

    func test_freshPageAlwaysGetsTheFullWikiIndex() async throws {
        let indexed = try await makeIndexedController()
        let controller = indexed.controller
        let payloads = indexed.payloads
        let index = controller.workspace.wikiIndex

        send(controller, ["kind": "ready"])   // reloaded behind our back
        XCTAssertEqual(payloads().last ?? nil, index)

        controller.webViewWebContentProcessDidTerminate(controller.webView)
        send(controller, ["kind": "ready"])
        XCTAssertEqual(payloads().last ?? nil, index, "crash recovery's fresh page")
        withExtendedLifetime(controller) {}
    }

    /// A failed render may have left the page without the index it was sent,
    /// so the next render carries it again.
    func test_failedRenderResendsTheWikiIndex() async throws {
        let indexed = try await makeIndexedController()
        let controller = indexed.controller
        let file = indexed.file
        let payloads = indexed.payloads
        let index = controller.workspace.wikiIndex
        var failNext = true
        controller.jsError = { fn in
            guard fn == "render", failNext else { return nil }
            failNext = false
            return URLError(.unknown)
        }

        try await watcherEvents(controller) {
            try Data("See [[other]] 1.\n".utf8).write(to: file, options: .atomic)
        }
        XCTAssertFalse(failNext, "the render failed")
        try await watcherEvents(controller) {
            try Data("See [[other]] 2.\n".utf8).write(to: file, options: .atomic)
        }

        XCTAssertEqual(payloads().last ?? nil, index)
        withExtendedLifetime(controller) {}
    }

    /// A failed render may have left the old page up, so the same inputs
    /// render again rather than being skipped as already shown.
    func test_failedRenderIsNotSkippedAsUnchanged() async throws {
        let (controller, file) = try await makeController("a\n")
        send(controller, ["kind": "ready"])
        controller.jsError = { $0 == "render" ? URLError(.unknown) : nil }
        try await watcherEvents(controller) {
            try Data("b\n".utf8).write(to: file, options: .atomic)
        }
        controller.jsError = nil
        let renders = countRenders(controller)

        try await watcherEvents(controller) {
            try Data("b\n".utf8).write(to: file, options: .atomic)
        }

        XCTAssertEqual(renders(), 1)
        withExtendedLifetime(controller) {}
    }

    func test_changedWikiIndexRidesTheNextRender() async throws {
        let indexed = try await makeIndexedController()
        let controller = indexed.controller
        let file = indexed.file
        let payloads = indexed.payloads
        try Data("# Third\n".utf8).write(to: tempDir.appendingPathComponent("third.md"))
        controller.workspace.rebuild()
        let rebuilt = await poll { controller.workspace.wikiIndex["third"] != nil }
        XCTAssertTrue(rebuilt)

        try await watcherEvents(controller) {
            try Data("changed\n".utf8).write(to: file, options: .atomic)
        }

        XCTAssertEqual(payloads().last ?? nil, controller.workspace.wikiIndex)
        withExtendedLifetime(controller) {}
    }
}
