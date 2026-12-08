import XCTest
@testable import Markee

final class TaskToggleTests: XCTestCase {
    func test_checksAndUnchecks() {
        XCTAssertEqual(TaskToggle.toggledText("- [ ] a\n- [ ] b\n", line: 1, checked: true), "- [ ] a\n- [x] b\n")
        XCTAssertEqual(TaskToggle.toggledText("* [X] a", line: 0, checked: false), "* [ ] a")
    }

    func test_preservesCRLFOnEveryLine() {
        let src = "---\r\na: 1\r\n---\r\n- [ ] a\r\n- [ ] b\r\n"
        XCTAssertEqual(TaskToggle.toggledText(src, line: 4, checked: true),
                       "---\r\na: 1\r\n---\r\n- [ ] a\r\n- [x] b\r\n")
    }

    func test_acceptsEveryMarkerRenderCoreStamps() {
        XCTAssertEqual(TaskToggle.toggledText("1. [ ] a", line: 0, checked: true), "1. [x] a")
        XCTAssertEqual(TaskToggle.toggledText("2) [ ] a", line: 0, checked: true), "2) [x] a")
        XCTAssertEqual(TaskToggle.toggledText("> - [ ] q", line: 0, checked: true), "> - [x] q")
        XCTAssertEqual(TaskToggle.toggledText("> > + [ ] q", line: 0, checked: true), "> > + [x] q")
        XCTAssertEqual(TaskToggle.toggledText("    - [ ] nested", line: 0, checked: true), "    - [x] nested")
    }

    /// The file drifted between click and write: refuse rather than clobber.
    func test_bailsOnDriftedOrOutOfRangeLines() {
        XCTAssertNil(TaskToggle.toggledText("plain text\n- [ ] a", line: 0, checked: true))
        XCTAssertNil(TaskToggle.toggledText("- [ ] a", line: 5, checked: true))
        XCTAssertNil(TaskToggle.toggledText("- [ ] a", line: -1, checked: true))
        XCTAssertNil(TaskToggle.toggledText("- [?] a", line: 0, checked: true))
    }

    /// markdown-it counts a lone "\r" as a line break, so render-core stamps
    /// item "a" here as data-line 3 — which "\n"-splitting maps to "b".
    func test_refusesSourceWithLoneCR() {
        let src = "intro\rmore\n\n- [ ] a\n- [ ] b\n- [ ] c\n"
        XCTAssertNil(TaskToggle.toggledText(src, line: 3, checked: true))
        XCTAssertNil(TaskToggle.toggledText("- [ ] a\r- [ ] b\r\n", line: 0, checked: true))
        XCTAssertNil(TaskToggle.toggledText("- [ ] a\n- [ ] b\r", line: 0, checked: true))
    }

    /// The page's data-lines come from `rendered`; a different task shifted
    /// onto that line by an outside edit must not be ticked.
    func test_matchingRefusesALineThatDiffersFromTheRenderedSource() {
        let rendered = "- [ ] a\n- [ ] b\n"
        XCTAssertNil(TaskToggle.toggledText("- [ ] new\n- [ ] a\n- [ ] b\n", matching: rendered, line: 1, checked: true))
        XCTAssertNil(TaskToggle.toggledText("- [ ] a\n- [ ] b\r\n", matching: rendered, line: 1, checked: true))
        XCTAssertNil(TaskToggle.toggledText("- [ ] a\n- [ ] b\n- [ ] c\n", matching: rendered, line: 2, checked: true))
        XCTAssertNil(TaskToggle.toggledText("- [ ] a\n* [ ] b\n", matching: rendered, line: 1, checked: true))
    }

    func test_matchingIgnoresOnlyTheMark() {
        let rendered = "- [ ] a\n- [ ] b\n"
        XCTAssertEqual(TaskToggle.toggledText("- [ ] a\n- [x] b\n", matching: rendered, line: 1, checked: false),
                       "- [ ] a\n- [ ] b\n")
        XCTAssertEqual(TaskToggle.toggledText("- [ ] a\n- [ ] b\nmore\n", matching: rendered, line: 0, checked: true),
                       "- [x] a\n- [ ] b\nmore\n")
    }

    /// markdown-it counts the rendered source's lone CR as a line break, so its
    /// `data-line`s don't index a "\n" split of it, even once the disk text
    /// has lost the CR.
    func test_matchingRefusesARenderedSourceWithALoneCR() {
        let rendered = "intro\rmore\n\n- [ ] a\n- [ ] b\n"
        XCTAssertNil(TaskToggle.toggledText("intro more\n\n- [ ] a\n- [ ] b\n", matching: rendered,
                                            line: 3, checked: true))
    }
}
