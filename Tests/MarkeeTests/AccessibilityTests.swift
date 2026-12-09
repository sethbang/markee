import XCTest
import AppKit
@testable import Markee

final class SearchSelectionTests: XCTestCase {
    func test_moveClampsToResults() {
        XCTAssertEqual(WorkspaceSearch.movedSelection(0, by: 1, count: 3), 1)
        XCTAssertEqual(WorkspaceSearch.movedSelection(2, by: 1, count: 3), 2)
        XCTAssertEqual(WorkspaceSearch.movedSelection(0, by: -1, count: 3), 0)
        XCTAssertEqual(WorkspaceSearch.movedSelection(1, by: -1, count: 3), 0)
    }

    func test_staleIndexIsPulledBackIntoRange() {
        XCTAssertEqual(WorkspaceSearch.movedSelection(7, by: 1, count: 3), 2)
        XCTAssertEqual(WorkspaceSearch.movedSelection(7, by: -1, count: 3), 1)
    }

    func test_noResultsKeepsZero() {
        XCTAssertEqual(WorkspaceSearch.movedSelection(0, by: 1, count: 0), 0)
        XCTAssertEqual(WorkspaceSearch.movedSelection(3, by: -1, count: 0), 0)
    }

    func test_arrowsStepOnlyWhenThereAreResults() {
        XCTAssertEqual(SearchPaletteKeys.step(keyCode: 125, modifiers: [], composing: false, resultCount: 2), 1)
        XCTAssertEqual(SearchPaletteKeys.step(keyCode: 126, modifiers: [], composing: false, resultCount: 2), -1)
        XCTAssertNil(SearchPaletteKeys.step(keyCode: 125, modifiers: [], composing: false, resultCount: 0),
                     "no results: the field keeps its native caret move")
        XCTAssertNil(SearchPaletteKeys.step(keyCode: 126, modifiers: [], composing: false, resultCount: 0))
    }

    func test_arrowsPassThroughWithModifiersOrComposition() {
        XCTAssertNil(SearchPaletteKeys.step(keyCode: 125, modifiers: .shift, composing: false, resultCount: 2))
        XCTAssertNil(SearchPaletteKeys.step(keyCode: 125, modifiers: .command, composing: false, resultCount: 2))
        XCTAssertNil(SearchPaletteKeys.step(keyCode: 125, modifiers: [], composing: true, resultCount: 2))
        XCTAssertNil(SearchPaletteKeys.step(keyCode: 36, modifiers: [], composing: false, resultCount: 2))
        XCTAssertEqual(SearchPaletteKeys.step(keyCode: 125, modifiers: [.numericPad, .function],
                                              composing: false, resultCount: 2), 1)
    }
}

final class ReleaseNotesTextTests: XCTestCase {
    func test_stripsMarkdownAndKeepsLines() {
        let md = "### Added\n- **Quick Edit** (⌘↩): edit [a block](https://x.example/a) in place.\n* Faster `render`.\n"
        XCTAssertEqual(Updater.plainReleaseNotes(md, limit: 500),
                       "Added\n• Quick Edit (⌘↩): edit a block in place.\n• Faster render.")
    }

    func test_collapsesBlankRunsAndKeepsNumberedItems() {
        let md = "## Fixed\n\n\n\n1. One _thing_\n2. Another\n"
        XCTAssertEqual(Updater.plainReleaseNotes(md, limit: 500), "Fixed\n\n1. One thing\n2. Another")
    }

    func test_truncatesOnALineBoundaryWithEllipsis() {
        let md = "- aaaaaaaaaa\n- bbbbbbbbbb\n- cccccccccc"
        XCTAssertEqual(Updater.plainReleaseNotes(md, limit: 30), "• aaaaaaaaaa\n• bbbbbbbbbb\n…")
    }

    func test_cutsAnOverlongFirstLineAtAWord() {
        let md = "See [CHANGELOG.md](https://example.com/c) for details about everything in this release."
        XCTAssertEqual(Updater.plainReleaseNotes(md, limit: 30), "See CHANGELOG.md for details…")
    }

    func test_joinsHardWrappedItemsAndKeepsNesting() {
        let md = "### Added\n- **Quick Edit** (⌘↩): select text and **fix it\n  in place**. See [the\n  docs](https://x.example).\n  - **Edit List**: whole list.\n\nA wrapped\nparagraph.\n"
        XCTAssertEqual(Updater.plainReleaseNotes(md, limit: 500),
                       "Added\n• Quick Edit (⌘↩): select text and fix it in place. See the docs.\n  • Edit List: whole list.\n\nA wrapped paragraph.")
    }

    func test_emptyNotesStayEmpty() {
        XCTAssertEqual(Updater.plainReleaseNotes("  \n\n", limit: 500), "")
    }
}

@MainActor
final class SettingsEditorCommitTests: XCTestCase {
    private func makeStore() -> SettingsStore {
        let defaults = UserDefaults(suiteName: "markee.settings.editorcommit.test")!
        defaults.removePersistentDomain(forName: "markee.settings.editorcommit.test")
        return SettingsStore(defaults: defaults)
    }

    func test_commitStoresTrimmedCommand() {
        let store = makeStore()
        XCTAssertNil(store.commitEditorCommand("  zed "))
        XCTAssertEqual(store.editorOverride, "zed")
    }

    func test_commitRefusesAPathAndKeepsThePreviousValue() {
        let store = makeStore()
        store.editorOverride = "code"
        XCTAssertNotNil(store.commitEditorCommand("/bin/sh -c x"))
        XCTAssertEqual(store.editorOverride, "code")
    }
}

final class FileTreeAccessibilityTests: XCTestCase {
    func test_foldersReportExpansionAndFilesReportNothing() {
        XCTAssertEqual(FileTreeAccessibility.value(isDirectory: true, isExpanded: true), "expanded")
        XCTAssertEqual(FileTreeAccessibility.value(isDirectory: true, isExpanded: false), "collapsed")
        XCTAssertNil(FileTreeAccessibility.value(isDirectory: false, isExpanded: false))
    }
}

@MainActor
final class PreviewControllerAccessibilityTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkeeA11yTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeController() throws -> PreviewController {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        return PreviewController(fileURL: file)
    }

    // MARK: R063

    func test_newErrorBannerIsAnnouncedOnce() throws {
        let controller = try makeController()
        var announced: [String] = []
        controller.onAnnounce = { announced.append($0) }

        controller.errorBanner = "Couldn't read doc.md"
        controller.errorBanner = "Couldn't read doc.md"
        controller.errorBanner = nil
        controller.errorBanner = "Export failed"

        XCTAssertEqual(announced, ["Couldn't read doc.md", "Export failed"])
    }

    // MARK: R064

    func test_newResultsResetTheSelection() throws {
        let controller = try makeController()
        controller.searchResults = results(["a", "b", "c"])
        controller.moveSearchSelection(by: 1)
        controller.moveSearchSelection(by: 1)
        XCTAssertEqual(controller.searchSelection, 2)

        controller.searchResults = results(["d", "e"])
        XCTAssertEqual(controller.searchSelection, 0)
    }

    func test_returnOpensTheSelectedResult() throws {
        let controller = try makeController()
        let second = tempDir.appendingPathComponent("second.md")
        try "# Two\n".write(to: second, atomically: true, encoding: .utf8)
        controller.showSearchPalette = true
        controller.searchResults = [
            .init(url: tempDir.appendingPathComponent("doc.md"), name: "doc.md", snippet: "", score: 1),
            .init(url: second, name: "second.md", snippet: "", score: 1),
        ]
        controller.moveSearchSelection(by: 1)

        controller.chooseSelectedSearchResult()

        XCTAssertEqual(controller.fileURL.standardizedFileURL, second.standardizedFileURL)
        XCTAssertFalse(controller.showSearchPalette)
    }

    private func results(_ names: [String]) -> [WorkspaceSearch.Result] {
        names.map { .init(url: tempDir.appendingPathComponent("\($0).md"), name: "\($0).md", snippet: "", score: 1) }
    }

    // MARK: R066

    func test_useSelectionForFindAsksThePageForItsSelection() throws {
        let controller = try makeController()
        var calls: [String] = []
        controller.onJSCall = { name, _ in calls.append(name) }

        controller.useSelectionForFind()

        XCTAssertEqual(calls, ["selectedText"])
    }

    func test_selectionSeedsTheFindBarAndFindPasteboard() throws {
        let controller = try makeController()
        let pasteboard = NSPasteboard(name: .init("markee-test-find-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        controller.findPasteboard = pasteboard
        var calls: [(String, [Any])] = []
        controller.onJSCall = { calls.append(($0, $1)) }

        controller.seedFind(fromSelection: "  needle \n")

        XCTAssertEqual(controller.findQuery, "needle")
        XCTAssertTrue(controller.showFindBar)
        XCTAssertEqual(pasteboard.string(forType: .string), "needle")
        XCTAssertEqual(calls.map(\.0), ["find"])
        XCTAssertEqual(calls.first?.1.first as? String, "needle")
    }

    func test_pageSelectionReachesTheFindBar() throws {
        let controller = try makeController()
        let pasteboard = NSPasteboard(name: .init("markee-test-find-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        controller.findPasteboard = pasteboard
        var calls: [String] = []
        controller.onJSCall = { name, _ in calls.append(name) }
        controller.jsResult = { $0 == "selectedText" ? " picked " : nil }

        controller.useSelectionForFind()

        XCTAssertEqual(controller.findQuery, "picked")
        XCTAssertTrue(controller.showFindBar)
        XCTAssertEqual(pasteboard.string(forType: .string), "picked")
        XCTAssertEqual(calls, ["selectedText", "find"])
    }

    func test_openBarWithANewQueryLeavesTheSearchToTheBar() throws {
        let controller = try makeController()
        let pasteboard = NSPasteboard(name: .init("markee-test-find-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        controller.findPasteboard = pasteboard
        controller.showFindBar = true
        controller.findQuery = "old"
        var calls: [String] = []
        controller.onJSCall = { name, _ in calls.append(name) }

        controller.seedFind(fromSelection: "new")

        XCTAssertEqual(controller.findQuery, "new")
        XCTAssertEqual(pasteboard.string(forType: .string), "new")
        XCTAssertEqual(calls, [], "the mounted FindBar searches on the query change")
    }

    func test_openBarWithTheSameQuerySearchesAgain() throws {
        let controller = try makeController()
        let pasteboard = NSPasteboard(name: .init("markee-test-find-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        controller.findPasteboard = pasteboard
        controller.showFindBar = true
        controller.findQuery = "same"
        var calls: [(String, [Any])] = []
        controller.onJSCall = { calls.append(($0, $1)) }

        controller.seedFind(fromSelection: "same")

        XCTAssertEqual(calls.map(\.0), ["find"], "no query change, so the bar won't search by itself")
        XCTAssertEqual(calls.first?.1.first as? String, "same")
    }

    func test_emptySelectionLeavesFindAlone() throws {
        let controller = try makeController()
        let pasteboard = NSPasteboard(name: .init("markee-test-find-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        controller.findPasteboard = pasteboard
        pasteboard.clearContents()
        pasteboard.setString("previous", forType: .string)
        controller.findQuery = "kept"
        var calls: [String] = []
        controller.onJSCall = { name, _ in calls.append(name) }

        controller.seedFind(fromSelection: " \n ")

        XCTAssertEqual(controller.findQuery, "kept")
        XCTAssertFalse(controller.showFindBar)
        XCTAssertEqual(pasteboard.string(forType: .string), "previous")
        XCTAssertEqual(calls, [])
    }
}
