import Foundation

/// Pure checkbox rewrite behind task-list write-back.
enum TaskToggle {
    /// A task item's marker line: optional indent and blockquote `>`s, a bullet
    /// or `1.`/`1)` ordinal, then `[ ]`/`[x]`. Must accept every line
    /// render-core stamps as a task (`data-line`), and nothing else:
    /// `TaskLineFixtureTests` runs it over the stamps recorded in
    /// `Tests/fixtures/task-lines.json`, which `Tests/render.test.js` checks.
    private static let regex = try? NSRegularExpression(
        pattern: "^(\\s*(?:>\\s*)*(?:[-+*]|\\d+[.)])\\s+\\[)([ xX])(\\].*)$")

    /// Flip the checkbox on 0-indexed `line` of `text`. Returns nil — write
    /// nothing — if the line is out of range or no longer a task item (the file
    /// drifted between click and write), or if `text` has a lone "\r":
    /// markdown-it counts it as a line break, so `line` would index the wrong
    /// line (Quick Edit's `hasLoneCR` refuses the same sources).
    ///
    /// Line endings are preserved: split on "\n" only, so a CRLF line keeps its
    /// trailing "\r", and rejoin on "\n".
    static func toggledText(_ text: String, line: Int, checked: Bool) -> String? {
        taskLine(text, line: line).map { rewrite($0, line: line, checked: checked) }
    }

    /// `toggledText`, but also nil unless `line` of `text` equals the same
    /// line of `rendered` — the source the page's `data-line`s came from —
    /// apart from the mark. A task line that merely still matches the regex
    /// may be a different task shifted into place by an outside edit. The mark
    /// is ignored because Markee's own toggle lands on disk before the
    /// re-render that refreshes `rendered`.
    static func toggledText(_ text: String, matching rendered: String, line: Int, checked: Bool) -> String? {
        guard let current = taskLine(text, line: line),
              let expected = taskLine(rendered, line: line),
              current.prefix == expected.prefix, current.suffix == expected.suffix,
              current.cr == expected.cr else { return nil }
        return rewrite(current, line: line, checked: checked)
    }

    private struct TaskLine {
        var lines: [String]
        var prefix: String
        var suffix: String
        var cr: String
    }

    private static func rewrite(_ task: TaskLine, line: Int, checked: Bool) -> String {
        var lines = task.lines
        lines[line] = task.prefix + (checked ? "x" : " ") + task.suffix + task.cr
        return lines.joined(separator: "\n")
    }

    /// The one definition of "the task line around its mark": `text`'s lines
    /// and that line's text before and after the mark plus its trailing `\r`.
    /// Nil if the line is out of range or not a task, or if `text` has a lone
    /// "\r" (its `data-line`s then don't index a "\n" split).
    private static func taskLine(_ text: String, line: Int) -> TaskLine? {
        guard !hasLoneCR(text), let regex else { return nil }
        let lines = text.components(separatedBy: "\n")
        guard line >= 0, line < lines.count else { return nil }
        let raw = lines[line]
        let cr = raw.hasSuffix("\r") ? "\r" : ""
        let body = cr.isEmpty ? raw : String(raw.dropLast())
        guard let match = regex.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)) else {
            return nil
        }
        let nsBody = body as NSString
        return TaskLine(lines: lines, prefix: nsBody.substring(with: match.range(at: 1)),
                        suffix: nsBody.substring(with: match.range(at: 3)), cr: cr)
    }

    static func hasLoneCR(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        return scalars.indices.contains { scalars[$0] == "\r" && ($0 + 1 == scalars.count || scalars[$0 + 1] != "\n") }
    }
}
