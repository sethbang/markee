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

    /// Long enough for an atomic save's reattach (0.15 s) and any second event.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(900))
    }

    private func makeController(_ text: String) async throws -> (PreviewController, URL) {
        let file = tempDir.appendingPathComponent("doc.md")
        try Data(text.utf8).write(to: file)
        let controller = PreviewController(fileURL: file)
        await settle()           // watcher attached, initial events drained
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

        send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
        await settle()
        XCTAssertEqual(rerenders, before, "task toggle's own write")
        XCTAssertEqual(rendered.last, "- [x] a\n\nb\n", "own write still re-renders")

        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])
        send(controller, ["kind": "blockEdit", "start": 2, "end": 3, "original": "b", "replacement": "c"])
        await settle()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [x] a\n\nc\n")
        XCTAssertEqual(rerenders, before, "Quick Edit's own write")

        try Data("outside\n".utf8).write(to: file, options: .atomic)
        await settle()
        XCTAssertEqual(rerenders, before + 1, "an outside save still counts")
        withExtendedLifetime(controller) {}
    }

    func test_rerenderNotCountedWhilePaused() async throws {
        let (controller, file) = try await makeController("a\n")
        let before = rerenders
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])

        try Data("outside\n".utf8).write(to: file, options: .atomic)
        await settle()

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
        try Data(shifted.utf8).write(to: file, options: .atomic)
        await settle()
        XCTAssertTrue(calls.contains("noticeQuickEdit"), "the outside change raises the notice")
        calls.removeAll()

        send(controller, ["kind": "taskToggle", "line": 1, "checked": true])
        await settle()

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
        try Data("- [ ] a\n- [ ] b\nappended\n".utf8).write(to: file, options: .atomic)
        await settle()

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

        send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
        await settle()

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [x] a\n\nb\n")
        XCTAssertFalse(calls.contains("noticeQuickEdit"), "own write is not a disk change")
        XCTAssertFalse(calls.contains("render"), "a re-render would take the open edit with it")

        try Data("outside\n".utf8).write(to: file, options: .atomic)
        await settle()
        XCTAssertTrue(calls.contains("noticeQuickEdit"), "an outside change still raises the notice")
        XCTAssertFalse(calls.contains("render"))
        withExtendedLifetime(controller) {}
    }

    /// A hard-linked file is rewritten in place rather than replaced; the
    /// watcher must still read that as Markee's own write.
    func test_ownWritesToHardLinkedFileAreNotOutsideChanges() async throws {
        let (controller, file) = try await makeController("- [ ] a\n\nb\n")
        try FileManager.default.linkItem(at: file, to: tempDir.appendingPathComponent("linked.md"))
        await settle()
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

        send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
        await settle()
        XCTAssertEqual(rerenders, before, "task toggle's own write")
        XCTAssertEqual(rendered.last, "- [x] a\n\nb\n", "the in-place write still reaches the watcher")

        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])
        calls.removeAll()
        send(controller, ["kind": "taskToggle", "line": 0, "checked": false])
        await settle()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [ ] a\n\nb\n")
        XCTAssertFalse(calls.contains("noticeQuickEdit"), "own write is not a disk change")

        send(controller, ["kind": "blockEdit", "start": 2, "end": 3, "original": "b", "replacement": "c"])
        await settle()
        XCTAssertEqual(try String(contentsOf: tempDir.appendingPathComponent("linked.md"), encoding: .utf8),
                       "- [ ] a\n\nc\n")
        XCTAssertEqual(rerenders, before, "Quick Edit's own write")
        withExtendedLifetime(controller) {}
    }

    func test_shorteningSaveToHardLinkedFileTruncatesWithoutNotice() async throws {
        let (controller, file) = try await makeController("a\n\na long paragraph that the edit will shrink\n")
        let other = tempDir.appendingPathComponent("linked.md")
        try FileManager.default.linkItem(at: file, to: other)
        await settle()
        send(controller, ["kind": "ready"])
        var calls: [String] = []
        controller.onJSCall = { fn, _ in calls.append(fn) }
        let before = rerenders
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])

        send(controller, ["kind": "blockEdit", "start": 2, "end": 3,
                          "original": "a long paragraph that the edit will shrink", "replacement": "s"])
        await settle()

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

        send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
        await settle()
        send(controller, ["kind": "taskToggle", "line": 0, "checked": false])
        await settle()
        send(controller, ["kind": "taskToggle", "line": 1, "checked": true])
        await settle()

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

        send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
        try Data("outside\n".utf8).write(to: file, options: .atomic)
        await settle()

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

    /// A write Markee made in one document can't excuse an outside change to
    /// the next one from the "re-renders watched" count.
    func test_navigateForgetsTheLastSelfWrite() async throws {
        let (controller, a) = try await makeController("- [ ] t\n")
        let b = tempDir.appendingPathComponent("b.md")
        try Data("# B\n".utf8).write(to: b)
        send(controller, ["kind": "taskToggle", "line": 0, "checked": true])
        let written = try Data(contentsOf: a)
        controller.openFromTree(b)
        await settle()
        let before = rerenders

        try written.write(to: b, options: .atomic)
        await settle()

        XCTAssertEqual(rerenders, before + 1)
        withExtendedLifetime(controller) {}
    }
}
