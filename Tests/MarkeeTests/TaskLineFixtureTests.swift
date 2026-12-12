import XCTest
@testable import Markee

/// `Tests/fixtures/task-lines.json` lists sources and the task lines
/// render-core stamps in them; `Tests/render.test.js` checks the stamps
/// against it, and this checks `TaskToggle` accepts every one, so the JS
/// stamping and the Swift regex can't drift apart.
final class TaskLineFixtureTests: XCTestCase {
    private struct Case: Decodable {
        var name: String
        var source: String?
        var file: String?
        var lines: [Int]
    }

    private let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    func test_taskToggleAcceptsEveryStampedTaskLine() throws {
        let data = try Data(contentsOf: root.appendingPathComponent("Tests/fixtures/task-lines.json"))
        let cases = try JSONDecoder().decode([Case].self, from: data)
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let source: String
            if let file = c.file {
                source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            } else {
                source = try XCTUnwrap(c.source, c.name)
            }
            XCTAssertFalse(c.lines.isEmpty, c.name)
            for line in c.lines {
                for checked in [true, false] {
                    let out = TaskToggle.toggledText(source, matching: source, line: line, checked: checked)
                    XCTAssertNotNil(out, "\(c.name): line \(line) refused")
                    guard let out else { continue }
                    let before = source.components(separatedBy: "\n")
                    let after = out.components(separatedBy: "\n")
                    XCTAssertEqual(before.count, after.count, c.name)
                    for i in before.indices where i != line {
                        XCTAssertEqual(before[i], after[i], "\(c.name): line \(i) changed")
                    }
                    XCTAssertTrue(after[line].contains(checked ? "[x]" : "[ ]"), "\(c.name): line \(line)")
                }
            }
        }
    }
}
