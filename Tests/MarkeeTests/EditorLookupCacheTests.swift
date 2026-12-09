import XCTest
@testable import Markee

/// `resolveBinary`'s cache: a timeout is remembered only briefly, a "not found"
/// for longer, and opening Settings or changing the override re-checks misses.
final class EditorLookupCacheTests: XCTestCase {
    private var savedRunner: ((String, [String]) -> EditorLauncher.LookupOutcome)!
    private var savedClock: (() -> Date)!
    private var now = Date(timeIntervalSince1970: 1_000_000)
    private var calls: [String] = []
    private var outcome: EditorLauncher.LookupOutcome = .failed
    private let lock = NSLock()

    override func setUp() {
        super.setUp()
        savedRunner = EditorLauncher.lookupRunner
        savedClock = EditorLauncher.clock
        EditorLauncher.invalidateCache()
        EditorLauncher.clock = { [unowned self] in now }
        EditorLauncher.lookupRunner = { [unowned self] exe, args in
            lock.lock(); defer { lock.unlock() }
            calls.append(([exe] + args).joined(separator: " "))
            return outcome
        }
    }

    override func tearDown() {
        EditorLauncher.lookupRunner = savedRunner
        EditorLauncher.clock = savedClock
        EditorLauncher.invalidateCache()
        super.tearDown()
    }

    func test_timeoutIsCachedOnlyBriefly() {
        outcome = .timedOut
        XCTAssertNil(EditorLauncher.resolveBinary("fakeedit"))
        let firstCalls = calls.count
        outcome = .output("/opt/bin/fakeedit\n")
        now += EditorLauncher.timeoutCacheTTL - 1
        XCTAssertNil(EditorLauncher.resolveBinary("fakeedit"), "a slow shell shouldn't be re-run on every click")
        XCTAssertEqual(calls.count, firstCalls)
        now += 2
        XCTAssertEqual(EditorLauncher.resolveBinary("fakeedit"), "/opt/bin/fakeedit")
        XCTAssertLessThan(EditorLauncher.timeoutCacheTTL, EditorLauncher.negativeCacheTTL)
    }

    func test_notFoundIsCachedForItsTTLThenRetried() {
        outcome = .failed
        XCTAssertNil(EditorLauncher.resolveBinary("fakeedit"))
        let firstCalls = calls.count
        outcome = .output("/opt/bin/fakeedit\n")
        now += EditorLauncher.negativeCacheTTL - 1
        XCTAssertNil(EditorLauncher.resolveBinary("fakeedit"), "negative result should hold within its TTL")
        XCTAssertEqual(calls.count, firstCalls)
        now += 2
        XCTAssertEqual(EditorLauncher.resolveBinary("fakeedit"), "/opt/bin/fakeedit")
    }

    /// Open in Editor walks the candidates in order; missing ones ahead of the
    /// installed editor mustn't cost a login shell on each later click.
    func test_preferredEditorDoesNotReprobeMissingCandidatesSoon() throws {
        if let override = UserDefaults.standard.string(forKey: SettingsKey.editor), !override.isEmpty {
            throw XCTSkip("an editor override is set in this process's defaults")
        }
        EditorLauncher.lookupRunner = { [unowned self] exe, args in
            lock.lock(); defer { lock.unlock() }
            calls.append(([exe] + args).joined(separator: " "))
            return args.last?.hasSuffix("subl") == true ? .output("/opt/bin/subl\n") : .failed
        }
        XCTAssertEqual(EditorLauncher.preferredEditor()?.name, "subl")
        let n = calls.count
        now += 3600
        XCTAssertEqual(EditorLauncher.preferredEditor()?.name, "subl")
        XCTAssertEqual(calls.count, n)
    }

    /// Opening Settings re-checks only what wasn't found.
    func test_invalidateMissingKeepsFoundPaths() {
        outcome = .output("/opt/bin/fakeedit\n")
        XCTAssertEqual(EditorLauncher.resolveBinary("fakeedit"), "/opt/bin/fakeedit")
        outcome = .failed
        XCTAssertNil(EditorLauncher.resolveBinary("otheredit"))
        let n = calls.count
        EditorLauncher.invalidateMissing()
        XCTAssertEqual(EditorLauncher.resolveBinary("fakeedit"), "/opt/bin/fakeedit")
        XCTAssertEqual(calls.count, n, "a found path was looked up again")
        outcome = .output("/opt/bin/otheredit\n")
        XCTAssertEqual(EditorLauncher.resolveBinary("otheredit"), "/opt/bin/otheredit")
    }

    func test_positiveResultIsCached() {
        outcome = .output("/opt/bin/fakeedit\n")
        XCTAssertEqual(EditorLauncher.resolveBinary("fakeedit"), "/opt/bin/fakeedit")
        let n = calls.count
        now += 3600
        XCTAssertEqual(EditorLauncher.resolveBinary("fakeedit"), "/opt/bin/fakeedit")
        XCTAssertEqual(calls.count, n)
    }

    @MainActor
    func test_changingEditorOverrideClearsCache() {
        let suite = "EditorLookupCacheTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)

        outcome = .failed
        XCTAssertNil(EditorLauncher.resolveBinary("fakeedit"))
        outcome = .output("/opt/bin/fakeedit\n")
        store.editorOverride = "fakeedit"
        XCTAssertEqual(EditorLauncher.resolveBinary("fakeedit"), "/opt/bin/fakeedit")
    }

    func test_concurrentLookupsForTheSameNameShellOutOnce() {
        let gate = DispatchSemaphore(value: 0)
        EditorLauncher.lookupRunner = { [unowned self] exe, args in
            lock.lock(); calls.append(([exe] + args).joined(separator: " ")); lock.unlock()
            gate.wait()
            return .output("/opt/bin/fakeedit\n")
        }
        let group = DispatchGroup()
        var results = [String?](repeating: nil, count: 4)
        let resultsLock = NSLock()
        for i in 0..<4 {
            DispatchQueue.global().async(group: group) {
                let r = EditorLauncher.resolveBinary("fakeedit")
                resultsLock.lock(); results[i] = r; resultsLock.unlock()
            }
        }
        Thread.sleep(forTimeInterval: 0.2)
        for _ in 0..<4 { gate.signal() }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(results, Array(repeating: "/opt/bin/fakeedit", count: 4))
    }

    /// Invalidating while a lookup runs (Settings opening during warmCache)
    /// joins that lookup instead of starting a second login shell.
    func test_invalidateDuringLookupDoesNotStartASecondShell() {
        let gate = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        EditorLauncher.lookupRunner = { [unowned self] exe, args in
            lock.lock(); calls.append(([exe] + args).joined(separator: " ")); lock.unlock()
            started.signal()
            gate.wait()
            return .output("/opt/bin/fakeedit\n")
        }
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { _ = EditorLauncher.resolveBinary("fakeedit") }
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        EditorLauncher.invalidateCache()
        EditorLauncher.invalidateMissing()
        var joined: String?
        DispatchQueue.global().async(group: group) { joined = EditorLauncher.resolveBinary("fakeedit") }
        XCTAssertEqual(started.wait(timeout: .now() + 1), .timedOut, "a second lookup started")
        gate.signal(); gate.signal()
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(joined, "/opt/bin/fakeedit")
    }

    /// A lookup in flight when the cache is cleared mustn't store its result:
    /// a stale "not installed" would hide an editor installed meanwhile.
    func test_lookupInFlightDuringInvalidateDoesNotStoreItsResult() {
        let gate = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        var installed = false
        var first = true
        EditorLauncher.lookupRunner = { [unowned self] exe, args in
            lock.lock()
            calls.append(([exe] + args).joined(separator: " "))
            let blocks = first
            first = false
            lock.unlock()
            if blocks { started.signal(); gate.wait() }
            lock.lock(); defer { lock.unlock() }
            return installed ? .output("/opt/bin/fakeedit\n") : .failed
        }
        let group = DispatchGroup()
        var stale: String? = "unset"
        DispatchQueue.global().async(group: group) { stale = EditorLauncher.resolveBinary("fakeedit") }
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        EditorLauncher.invalidateCache()
        gate.signal()
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertNil(stale)
        lock.lock(); installed = true; lock.unlock()
        XCTAssertEqual(EditorLauncher.resolveBinary("fakeedit"), "/opt/bin/fakeedit")
    }
}

/// A lookup that times out must not leave its pipe's read end open (and a
/// GCD thread blocked on it) while a background child still holds stdout.
final class RunLookupResourceTests: XCTestCase {
    private func openFDCount() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
    }

    /// The read end closes asynchronously on the lookup's queue.
    private func assertFDsSettle(atMost limit: Int, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(1)
        while openFDCount() > limit, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertLessThanOrEqual(openFDCount(), limit, file: file, line: line)
    }

    func test_timedOutLookupsDoNotLeakThePipe() {
        _ = EditorLauncher.runLookup("/bin/sh", ["-c", "true"], timeout: 2)
        let before = openFDCount()
        for _ in 0..<6 {
            let start = Date()
            XCTAssertEqual(
                EditorLauncher.runLookup("/bin/sh", ["-c", "sleep 4 & sleep 4"], timeout: 0.2),
                .timedOut)
            XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        }
        assertFDsSettle(atMost: before + 1)
    }

    /// The shell exits but leaves a job holding stdout: the lookup still
    /// succeeds with what was printed, and the pipe is closed.
    func test_backgroundChildHoldingStdoutKeepsOutputAndDoesNotLeakThePipe() {
        _ = EditorLauncher.runLookup("/bin/sh", ["-c", "true"], timeout: 2)
        let before = openFDCount()
        for _ in 0..<3 {
            XCTAssertEqual(
                EditorLauncher.runLookup("/bin/sh", ["-c", "echo /x; sleep 4 &"], timeout: 2),
                .output("/x\n"))
        }
        assertFDsSettle(atMost: before + 1)
    }
}
