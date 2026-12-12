import Foundation

/// Back/forward stack of document URLs. Value type — the authoritative
/// model behind the titlebar chevrons and ⌘[/⌘]. Pure except `replacing`,
/// which compares paths through `RenameFollow.samePath` (reads the disk).
struct NavigationHistory {
    private(set) var stack: [URL]
    private(set) var index: Int

    init(initial: URL) {
        self.stack = [initial.standardizedFileURL]
        self.index = 0
    }

    var current: URL { stack[index] }
    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index < stack.count - 1 }

    /// Append `url`, truncating any forward entries. No-op if it equals current.
    mutating func push(_ url: URL) {
        let u = url.standardizedFileURL
        if u == stack[index] { return }
        if index < stack.count - 1 { stack.removeSubrange((index + 1)...) }
        stack.append(u)
        index = stack.count - 1
    }

    mutating func back() -> URL? {
        guard canGoBack else { return nil }
        index -= 1
        return stack[index]
    }

    mutating func forward() -> URL? {
        guard canGoForward else { return nil }
        index += 1
        return stack[index]
    }
}

extension NavigationHistory {
    /// Every entry naming `old` (any spelling) now names `new`; the position
    /// is unchanged. A renamed document stays reachable by Back/Forward.
    /// Touches the disk: `samePath` resolves symlinked folders.
    func replacing(_ old: URL, with new: URL) -> NavigationHistory {
        var copy = self
        let moved = new.standardizedFileURL
        copy.stack = stack.map { RenameFollow.samePath($0, old) ? moved : $0 }
        return copy
    }
}
