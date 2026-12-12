import XCTest
@testable import Markee

final class FileWatcherTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkeeFileWatcherTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: tempDir.path) {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func appendInPlace(_ text: String, to url: URL) {
        let fd = open(url.path, O_WRONLY | O_APPEND)
        XCTAssertGreaterThanOrEqual(fd, 0)
        text.withCString { ptr in _ = write(fd, ptr, strlen(ptr)) }
        close(fd)
    }

    /// Polls (no fixed sleep) until the watcher is settled on `url` and any
    /// change already handed to the main queue has run.
    private func waitUntilSettled(
        _ watcher: FileWatcher, on url: URL, timeout: TimeInterval = 10,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if watcher.isSettled(on: url) {
                let drained = XCTestExpectation(description: "main queue drained")
                DispatchQueue.main.async { drained.fulfill() }
                wait(for: [drained], timeout: timeout)
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("watcher never settled on \(url.lastPathComponent)", file: file, line: line)
    }

    /// A delete (not a save) is reported once; the file coming back reloads.
    func test_deletedFileIsReportedThenRecovered() throws {
        let file = tempDir.appendingPathComponent("gone.md")
        try "x\n".write(to: file, atomically: false, encoding: .utf8)

        let missing = XCTestExpectation(description: "missing reported")
        let back = XCTestExpectation(description: "change fired after reappearing")
        back.assertForOverFulfill = false
        let watcher = FileWatcher(url: file, onMissing: { missing.fulfill() }, onChange: { back.fulfill() })
        defer { watcher.cancel() }

        waitUntilSettled(watcher, on: file)
        try FileManager.default.removeItem(at: file)
        wait(for: [missing], timeout: 3)
        try "y\n".write(to: file, atomically: false, encoding: .utf8)
        wait(for: [back], timeout: 4)
    }

    /// Watcher fires when the file is written to in place.
    func test_inPlaceWriteFiresCallback() throws {
        let file = tempDir.appendingPathComponent("a.md")
        try "initial\n".write(to: file, atomically: false, encoding: .utf8)

        let expectation = XCTestExpectation(description: "in-place write triggers callback")
        let watcher = FileWatcher(url: file) {
            expectation.fulfill()
        }
        defer { watcher.cancel() }

        waitUntilSettled(watcher, on: file)
        appendInPlace("more\n", to: file)

        wait(for: [expectation], timeout: 5)
    }

    /// Atomic-save pattern: write to a temp file, rename it over the target.
    /// The watcher must re-attach to the new inode and fire afterward, and
    /// the new inode's source must deliver later writes (the reattach itself
    /// fires unconditionally, so the first callback alone proves nothing).
    func test_atomicRenameFiresCallbackAfterReattach() throws {
        let file = tempDir.appendingPathComponent("b.md")
        try "v1\n".write(to: file, atomically: false, encoding: .utf8)

        var current = XCTestExpectation(description: "atomic save triggers callback")
        current.assertForOverFulfill = false
        let saved = current
        let watcher = FileWatcher(url: file) {
            current.fulfill()
        }
        defer { watcher.cancel() }

        waitUntilSettled(watcher, on: file)
        let oldInode = try XCTUnwrap(watcher.watchedInode)

        // Atomic save: write to temp, rename over the target
        let tmp = tempDir.appendingPathComponent("b.md.tmp")
        try "v2\n".write(to: tmp, atomically: false, encoding: .utf8)
        var resulting: NSURL? = nil
        try FileManager.default.replaceItem(
            at: file, withItemAt: tmp,
            backupItemName: nil, options: [], resultingItemURL: &resulting
        )

        wait(for: [saved], timeout: 5)
        waitUntilSettled(watcher, on: file)
        XCTAssertNotEqual(watcher.watchedInode, oldInode, "still watching the replaced inode")

        let later = XCTestExpectation(description: "write after reattach triggers callback")
        later.assertForOverFulfill = false
        current = later
        appendInPlace("v3\n", to: file)
        wait(for: [later], timeout: 5)
    }

    /// Delete the file, recreate at the same path — the watcher should re-attach
    /// and fire on the new file's creation.
    func test_deleteThenRecreateFires() throws {
        let file = tempDir.appendingPathComponent("c.md")
        try "v1\n".write(to: file, atomically: false, encoding: .utf8)

        let expectation = XCTestExpectation(description: "recreate triggers callback")
        expectation.assertForOverFulfill = false
        let watcher = FileWatcher(url: file) {
            expectation.fulfill()
        }
        defer { watcher.cancel() }

        waitUntilSettled(watcher, on: file)

        try FileManager.default.removeItem(at: file)
        try "v2\n".write(to: file, atomically: false, encoding: .utf8)

        wait(for: [expectation], timeout: 5)
        waitUntilSettled(watcher, on: file)
    }

    /// A path that exists but can't be opened backs off instead of spinning:
    /// at most one change fires (when the watcher gives up on a quick
    /// recovery), and it recovers and fires once the file is readable again.
    func test_unreadableFileBacksOffThenRecovers() throws {
        let file = tempDir.appendingPathComponent("locked.md")
        try "x\n".write(to: file, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        XCTAssertLessThan(open(file.path, O_EVTONLY), 0, "test needs open(O_EVTONLY) to fail")

        var fires = 0
        var recovered: XCTestExpectation?
        let watcher = FileWatcher(url: file, onChange: {
            fires += 1
            recovered?.fulfill()
        })
        defer { watcher.cancel() }

        let window = XCTestExpectation(description: "bounded observation window")
        window.isInverted = true
        wait(for: [window], timeout: 1.5)
        XCTAssertLessThanOrEqual(fires, 1, "watcher fired \(fires) times for an unreadable file")

        // Under load the single give-up fire can land after the window; wait
        // for it so it can't stand in for the recovery fire below.
        let deadline = Date().addingTimeInterval(5)
        while fires == 0, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(fires, 1, "expected exactly one give-up fire")
        let firesBeforeRecovery = fires

        let back = XCTestExpectation(description: "change fired after becoming readable")
        back.assertForOverFulfill = false
        recovered = back
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        wait(for: [back], timeout: 5)
        XCTAssertGreaterThan(fires, firesBeforeRecovery)
    }

    /// Cancel must be safe to call multiple times and after deinit.
    func test_cancelIsIdempotent() throws {
        let file = tempDir.appendingPathComponent("d.md")
        try "v1\n".write(to: file, atomically: false, encoding: .utf8)
        let watcher = FileWatcher(url: file, onChange: {})
        watcher.cancel()
        watcher.cancel()
    }
}
