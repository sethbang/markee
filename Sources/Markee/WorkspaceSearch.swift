import Foundation
import MarkeeKit

/// Full-text workspace search. `rank` is pure and tested; `search` reads files
/// off the main actor and applies it.
enum WorkspaceSearch {
    struct Candidate {
        let url: URL
        let name: String
        let body: String
        /// `body` split on "\n", for the snippet; slices share its storage.
        let lines: [Substring]
        /// `body` lowercased once and split the same way. Lowercasing maps
        /// scalar by scalar and never touches "\n", so these line up one to
        /// one with `lines`.
        let foldedLines: [Substring]

        init(url: URL, name: String, body: String) {
            self.url = url
            self.name = name
            self.body = body
            lines = body.split(separator: "\n", omittingEmptySubsequences: false)
            foldedLines = body.lowercased().split(separator: "\n", omittingEmptySubsequences: false)
        }
    }
    struct Result: Identifiable, Hashable {
        var id: URL { url }
        let url: URL
        let name: String
        let snippet: String
        let score: Int
    }

    /// Rank candidates for `query`. Filename matches (on the stem, so "md" or
    /// "mark" doesn't hit every file) score above body matches; results are
    /// capped at `limit`. Empty/whitespace query → no results.
    static func rank(query: String, candidates: [Candidate], limit: Int) -> [Result] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        var out: [Result] = []
        for c in candidates {
            let nameHit = (c.name as NSString).deletingPathExtension.lowercased().contains(q)
            let hitIndex = c.foldedLines.firstIndex { $0.contains(q) }
            guard nameHit || hitIndex != nil else { continue }
            let score = (nameHit ? 100 : 0) + (hitIndex != nil ? 10 : 0)
            let snippet = hitIndex.map { i in
                (i < c.lines.count ? String(c.lines[i]) : "").trimmingCharacters(in: .whitespaces)
            } ?? c.name
            out.append(Result(url: c.url, name: c.name,
                              snippet: String(snippet.prefix(140)), score: score))
        }
        return Array(out.sorted {
            $0.score != $1.score ? $0.score > $1.score
                : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }.prefix(limit))
    }

    /// The palette's highlighted row after an arrow key: clamped to the
    /// results (no wrap), and 0 when there are none.
    static func movedSelection(_ index: Int, by delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(min(index, count - 1) + delta, 0), count - 1)
    }

    /// At most this many files are read per query (the first N in path order);
    /// beyond that a workspace is too large for read-everything search.
    static let maxFilesRead = 2000

    /// Read up to `maxFilesRead` files and rank against `query`. Read and
    /// case-folded files are cached by modification date and size, so typing
    /// doesn't re-read or re-lowercase the workspace on every keystroke.
    static func search(query: String, files: [URL], limit: Int = 50,
                       cache: BodyCache = sharedCache) -> [Result] {
        let candidates = files.prefix(maxFilesRead).compactMap { cache.candidate(for: $0) }
        return rank(query: query, candidates: candidates, limit: limit)
    }

    typealias BodyCache = WorkspaceBodyCache
    static let sharedCache = BodyCache()
}

/// Case-folded file bodies keyed by URL, invalidated by modification date
/// and size, and bounded by an LRU byte budget shared by every window.
final class WorkspaceBodyCache: @unchecked Sendable {
    private struct Version: Equatable { let modified: Date; let size: Int }
    private final class Entry {
        let url: URL
        let version: Version
        let candidate: WorkspaceSearch.Candidate
        let cost: Int
        var newer: Entry?
        weak var older: Entry?
        init(url: URL, version: Version, candidate: WorkspaceSearch.Candidate, cost: Int) {
            self.url = url; self.version = version; self.candidate = candidate; self.cost = cost
        }
    }

    private let byteBudget: Int
    private let lock = NSLock()
    private var entries: [URL: Entry] = [:]
    private var oldest: Entry?
    private weak var newest: Entry?
    private var bytes = 0
    private var folds = 0

    init(byteBudget: Int = 64 << 20) { self.byteBudget = byteBudget }

    /// How many file versions have been read and case-folded.
    var foldCount: Int { lock.lock(); defer { lock.unlock() }; return folds }
    var cachedBytes: Int { lock.lock(); defer { lock.unlock() }; return bytes }
    /// Least recently used first.
    var cachedURLs: [URL] {
        lock.lock(); defer { lock.unlock() }
        var out: [URL] = []
        var e = oldest
        while let cur = e { out.append(cur.url); e = cur.newer }
        return out
    }

    func candidate(for url: URL) -> WorkspaceSearch.Candidate? {
        // FileManager, not URL.resourceValues: the latter caches on the URL
        // instance, and the same URLs are reused across queries. Resolved
        // first: attributesOfItem describes a symlink itself, whose date and
        // size don't change when the file it points at is edited.
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        let version = Version(modified: attrs?[.modificationDate] as? Date ?? .distantPast,
                              size: (attrs?[.size] as? NSNumber)?.intValue ?? -1)
        lock.lock()
        if let hit = entries[url] {
            if hit.version == version {
                touch(hit)
                lock.unlock()
                return hit.candidate
            }
            remove(hit)
        }
        lock.unlock()
        guard attrs != nil, let body = try? readFileWithFallback(at: url) else { return nil }
        let candidate = WorkspaceSearch.Candidate(url: url, name: url.lastPathComponent, body: body)
        let cost = body.utf8.count * 2
            + (candidate.lines.count + candidate.foldedLines.count) * MemoryLayout<Substring>.stride
        lock.lock()
        defer { lock.unlock() }
        folds += 1
        if let raced = entries[url] { remove(raced) }
        guard cost <= byteBudget else { return candidate }
        let entry = Entry(url: url, version: version, candidate: candidate, cost: cost)
        entries[url] = entry
        append(entry)
        bytes += cost
        while bytes > byteBudget, let victim = oldest { remove(victim) }
        return candidate
    }

    private func append(_ e: Entry) {
        e.older = newest
        e.newer = nil
        if let n = newest { n.newer = e } else { oldest = e }
        newest = e
    }

    private func unlink(_ e: Entry) {
        if let o = e.older { o.newer = e.newer } else { oldest = e.newer }
        if let n = e.newer { n.older = e.older } else { newest = e.older }
        e.newer = nil
        e.older = nil
    }

    private func touch(_ e: Entry) {
        guard newest !== e else { return }
        unlink(e)
        append(e)
    }

    private func remove(_ e: Entry) {
        unlink(e)
        entries[e.url] = nil
        bytes -= e.cost
    }
}
