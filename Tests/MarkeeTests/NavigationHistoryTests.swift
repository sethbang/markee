import XCTest
@testable import Markee

final class NavigationHistoryTests: XCTestCase {
    private func u(_ s: String) -> URL { URL(fileURLWithPath: s) }

    func test_pushAdvancesCurrentAndEnablesBack() {
        var h = NavigationHistory(initial: u("/a.md"))
        XCTAssertFalse(h.canGoBack)
        XCTAssertFalse(h.canGoForward)
        h.push(u("/b.md"))
        XCTAssertEqual(h.current, u("/b.md"))
        XCTAssertTrue(h.canGoBack)
        XCTAssertFalse(h.canGoForward)
    }

    func test_backThenForwardRestores() {
        var h = NavigationHistory(initial: u("/a.md"))
        h.push(u("/b.md"))
        XCTAssertEqual(h.back(), u("/a.md"))
        XCTAssertTrue(h.canGoForward)
        XCTAssertEqual(h.forward(), u("/b.md"))
        XCTAssertFalse(h.canGoForward)
    }

    func test_pushAfterBackTruncatesForwardStack() {
        var h = NavigationHistory(initial: u("/a.md"))
        h.push(u("/b.md"))
        _ = h.back()                 // at /a.md
        h.push(u("/c.md"))           // truncates /b.md
        XCTAssertEqual(h.current, u("/c.md"))
        XCTAssertFalse(h.canGoForward)
        XCTAssertEqual(h.back(), u("/a.md"))
    }

    func test_pushSameUrlIsNoOp() {
        var h = NavigationHistory(initial: u("/a.md"))
        h.push(u("/a.md"))
        XCTAssertFalse(h.canGoBack)
    }

    func test_backAtStartReturnsNil() {
        var h = NavigationHistory(initial: u("/a.md"))
        XCTAssertNil(h.back())
    }
}

final class NavigationHistoryReplacingTests: XCTestCase {
    private func u(_ s: String) -> URL { URL(fileURLWithPath: s) }

    func test_replacingRewritesEveryEntryAndKeepsThePosition() {
        var h = NavigationHistory(initial: u("/d/a.md"))
        h.push(u("/d/b.md"))
        h.push(u("/d/a.md"))
        h.push(u("/d/c.md"))
        _ = h.back()
        let r = h.replacing(u("/d/a.md"), with: u("/e/renamed.md"))
        XCTAssertEqual(r.stack, [u("/e/renamed.md"), u("/d/b.md"), u("/e/renamed.md"), u("/d/c.md")])
        XCTAssertEqual(r.index, h.index)
        XCTAssertEqual(r.current, u("/e/renamed.md"))
        XCTAssertTrue(r.canGoForward)
    }

    func test_replacingMatchesAnotherSpellingOfTheSamePath() {
        let name = "markee-hist-\(UUID().uuidString).md"
        let h = NavigationHistory(initial: u("/tmp/\(name)"))
        let r = h.replacing(u("/private/tmp/\(name)"), with: u("/tmp/new.md"))
        XCTAssertEqual(r.current, u("/tmp/new.md"))
    }

    func test_replacingLeavesOtherEntriesAlone() {
        var h = NavigationHistory(initial: u("/d/a.md"))
        h.push(u("/d/b.md"))
        let r = h.replacing(u("/d/zzz.md"), with: u("/d/new.md"))
        XCTAssertEqual(r.stack, h.stack)
    }
}
