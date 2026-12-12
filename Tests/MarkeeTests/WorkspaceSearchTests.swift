import XCTest
@testable import Markee

final class WorkspaceSearchTests: XCTestCase {
    private func u(_ s: String) -> URL { URL(fileURLWithPath: s) }

    func test_ranking_boostsFilenameMatchesAboveBodyMatches() {
        let candidates = [
            WorkspaceSearch.Candidate(url: u("/w/guide.md"), name: "guide.md",
                                      body: "nothing relevant here"),
            WorkspaceSearch.Candidate(url: u("/w/install.md"), name: "install.md",
                                      body: "run make to build"),
            WorkspaceSearch.Candidate(url: u("/w/notes.md"), name: "notes.md",
                                      body: "the install step matters"),
        ]
        let results = WorkspaceSearch.rank(query: "install", candidates: candidates, limit: 10)
        XCTAssertEqual(results.first?.url, u("/w/install.md"))   // filename match wins
        XCTAssertEqual(results.count, 2)                          // guide.md excluded
        XCTAssertEqual(results.last?.url, u("/w/notes.md"))       // body-only match last
    }

    func test_ranking_snippetIncludesMatch() {
        let c = [WorkspaceSearch.Candidate(url: u("/w/a.md"), name: "a.md",
                 body: "line one\nthe needle is here\nline three")]
        let r = WorkspaceSearch.rank(query: "needle", candidates: c, limit: 10)
        XCTAssertTrue(r.first?.snippet.contains("needle") ?? false)
    }

    func test_ranking_emptyQueryReturnsNothing() {
        let c = [WorkspaceSearch.Candidate(url: u("/w/a.md"), name: "a.md", body: "x")]
        XCTAssertTrue(WorkspaceSearch.rank(query: "  ", candidates: c, limit: 10).isEmpty)
    }

    func test_ranking_respectsLimit() {
        let c = (0..<20).map {
            WorkspaceSearch.Candidate(url: u("/w/\($0).md"), name: "\($0).md", body: "match")
        }
        XCTAssertEqual(WorkspaceSearch.rank(query: "match", candidates: c, limit: 5).count, 5)
    }

    func test_ranking_filenameMatchIgnoresExtension() {
        let c = [WorkspaceSearch.Candidate(url: u("/w/a.md"), name: "a.md", body: "x"),
                 WorkspaceSearch.Candidate(url: u("/w/markdown-tips.md"), name: "markdown-tips.md", body: "x")]
        XCTAssertTrue(WorkspaceSearch.rank(query: "md", candidates: c, limit: 10).isEmpty)
        XCTAssertEqual(WorkspaceSearch.rank(query: "mark", candidates: c, limit: 10).map(\.name), ["markdown-tips.md"])
    }

    func test_search_seesEditsAfterCaching() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("search-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("n.md")
        try "alpha".write(to: f, atomically: true, encoding: .utf8)
        XCTAssertEqual(WorkspaceSearch.search(query: "alpha", files: [f]).count, 1)
        try "beta".write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: f.path)
        XCTAssertEqual(WorkspaceSearch.search(query: "beta", files: [f]).count, 1)
        XCTAssertEqual(WorkspaceSearch.search(query: "alpha", files: [f]).count, 0)
    }
}

final class WorkspaceSearchCacheTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("search-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func file(_ name: String, _ body: String) throws -> URL {
        let f = dir.appendingPathComponent(name)
        try body.write(to: f, atomically: true, encoding: .utf8)
        return f
    }

    func test_queriesDoNotRefoldUnchangedFiles() throws {
        let files = try (0..<3).map { try file("f\($0).md", "Alpha Beta\nGamma \($0)") }
        let cache = WorkspaceSearch.BodyCache()
        _ = WorkspaceSearch.search(query: "alpha", files: files, cache: cache)
        XCTAssertEqual(cache.foldCount, 3)
        for q in ["beta", "gamma", "nothing", "a"] {
            _ = WorkspaceSearch.search(query: q, files: files, cache: cache)
        }
        XCTAssertEqual(cache.foldCount, 3, "each file version is case-folded once, not per query")

        try "Delta".write(to: files[1], atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)],
                                              ofItemAtPath: files[1].path)
        XCTAssertEqual(WorkspaceSearch.search(query: "delta", files: files, cache: cache).map(\.url), [files[1]])
        XCTAssertEqual(cache.foldCount, 4)
    }

    func test_sameModificationDateButNewSizeIsReread() throws {
        let f = try file("n.md", "alpha")
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: f.path)
        let cache = WorkspaceSearch.BodyCache()
        XCTAssertEqual(WorkspaceSearch.search(query: "alpha", files: [f], cache: cache).count, 1)
        try "alphabet soup".write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: f.path)
        XCTAssertEqual(WorkspaceSearch.search(query: "soup", files: [f], cache: cache).count, 1)
    }

    /// The walk keeps symlinked `.md` files; editing the file a link points
    /// at changes neither the link's date nor its size.
    func test_editToSymlinkTargetIsReread() throws {
        let target = try file("target.md", "alpha")
        let link = dir.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let cache = WorkspaceSearch.BodyCache()
        XCTAssertEqual(WorkspaceSearch.search(query: "alpha", files: [link], cache: cache).count, 1)
        try "alphabet soup".write(to: target, atomically: true, encoding: .utf8)
        XCTAssertEqual(WorkspaceSearch.search(query: "soup", files: [link], cache: cache).count, 1)
    }

    func test_evictsLeastRecentlyUsedPastByteBudget() throws {
        let a = try file("a.md", String(repeating: "a", count: 100))
        let b = try file("b.md", String(repeating: "b", count: 100))
        let c = try file("c.md", String(repeating: "c", count: 100))
        let cache = WorkspaceSearch.BodyCache(byteBudget: 600)   // room for two ~260-byte entries, not three
        _ = WorkspaceSearch.search(query: "x", files: [a, b], cache: cache)
        _ = WorkspaceSearch.search(query: "x", files: [a], cache: cache)      // a is now most recent
        _ = WorkspaceSearch.search(query: "x", files: [c], cache: cache)
        XCTAssertEqual(cache.cachedURLs, [a, c])
        XCTAssertLessThanOrEqual(cache.cachedBytes, 600)
        _ = WorkspaceSearch.search(query: "x", files: [a, c], cache: cache)
        XCTAssertEqual(cache.foldCount, 3, "a and c stayed cached; only b was dropped")
    }

    func test_fileLargerThanBudgetIsSearchedButNotKept() throws {
        let big = try file("big.md", String(repeating: "z", count: 400) + " needle")
        let cache = WorkspaceSearch.BodyCache(byteBudget: 100)
        XCTAssertEqual(WorkspaceSearch.search(query: "needle", files: [big], cache: cache).count, 1)
        XCTAssertTrue(cache.cachedURLs.isEmpty)
        XCTAssertEqual(cache.cachedBytes, 0)
    }

    func test_deletedFileIsDropped() throws {
        let f = try file("gone.md", "alpha")
        let cache = WorkspaceSearch.BodyCache()
        _ = WorkspaceSearch.search(query: "alpha", files: [f], cache: cache)
        XCTAssertEqual(cache.cachedURLs, [f])
        try FileManager.default.removeItem(at: f)
        XCTAssertTrue(WorkspaceSearch.search(query: "alpha", files: [f], cache: cache).isEmpty)
        XCTAssertTrue(cache.cachedURLs.isEmpty)
        XCTAssertEqual(cache.cachedBytes, 0)
    }

    /// The pre-cache algorithm, kept verbatim so ranking can't drift.
    private func referenceRank(query: String, candidates: [(URL, String)], limit: Int) -> [WorkspaceSearch.Result] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        var out: [WorkspaceSearch.Result] = []
        for (url, body) in candidates {
            let name = url.lastPathComponent
            let nameHit = (name as NSString).deletingPathExtension.lowercased().contains(q)
            let bodyLines = body.split(separator: "\n", omittingEmptySubsequences: false)
            var bodyHitLine: Substring? = nil
            for line in bodyLines where line.lowercased().contains(q) { bodyHitLine = line; break }
            guard nameHit || bodyHitLine != nil else { continue }
            let score = (nameHit ? 100 : 0) + (bodyHitLine != nil ? 10 : 0)
            let snippet = bodyHitLine.map { String($0).trimmingCharacters(in: .whitespaces) } ?? name
            out.append(WorkspaceSearch.Result(url: url, name: name, snippet: String(snippet.prefix(140)), score: score))
        }
        return Array(out.sorted {
            $0.score != $1.score ? $0.score > $1.score
                : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }.prefix(limit))
    }

    func test_cachedSearchRanksExactlyAsBefore() throws {
        let bodies: [(String, String)] = [
            ("crlf.md", "first line\r\nSecond Needle line\r\nthird"),
            ("turkish.md", "nothing\nİSTANBUL and Straße\n\n  indented NEEDLE  "),
            ("greek.md", "ΟΔΥΣΣΕΥΣ\nlast"),
            ("needle-name.md", "body\n"),
            ("empty.md", ""),
            ("combining.md", "e\u{301}cole\ncafe\u{301} needle"),
            ("lone-cr.md", "a\rneedle\rb"),
        ]
        let files = try bodies.map { try file($0.0, $0.1) }
        let raw = zip(files, bodies).map { ($0, $1.1) }
        let cache = WorkspaceSearch.BodyCache()
        for q in ["needle", "NEEDLE", "i̇stanbul", "straße", "ς", "οδυσσευσ", "é", "line", "\n", " ", "a\rneedle",
                  "second needle", "x", "café", "e", "ß"] {
            XCTAssertEqual(WorkspaceSearch.search(query: q, files: files, cache: cache),
                           referenceRank(query: q, candidates: raw, limit: 50), "query \(q.debugDescription)")
        }
    }
}
