import XCTest
import WebKit
import MarkeeKit
@testable import Markee

@MainActor
final class PreviewControllerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkeePreviewControllerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: tempDir.path) {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    /// Posting a `scrollSection` message with an id updates `currentHeadingID`.
    func test_scrollSectionMessage_updatesCurrentHeadingID() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)

        XCTAssertNil(controller.currentHeadingID)

        send(controller, ["kind": "scrollSection", "id": "setup"])

        XCTAssertEqual(controller.currentHeadingID, "setup")
    }

    /// Closing a window must free its controller (and with it the WebContent
    /// process, FileWatcher and observers). Guards the script-handler cycle.
    func test_controllerDeallocatesWhenReleased() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        weak var weakController: PreviewController?
        autoreleasepool {
            let controller = PreviewController(fileURL: file)
            weakController = controller
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertNil(weakController)
    }

    /// Messages from an iframe or a non-template origin are ignored — the
    /// bridge can write files and the clipboard.
    func test_messagesFromUntrustedFramesAreIgnored() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        let body: [String: Any] = ["kind": "scrollSection", "id": "x"]

        send(controller, body, mainFrame: false)
        send(controller, body, frameURL: "https://evil.example/")

        XCTAssertNil(controller.currentHeadingID)
    }

    /// Deliver a bridge message as if from `frameURL` (the template's main
    /// frame by default).
    private func send(_ controller: PreviewController, _ body: [String: Any], mainFrame: Bool = true,
                      frameURL: String = "markee-app://app/template.html") {
        controller.receiveBridgeMessage(name: "markee", isMainFrame: mainFrame,
                                        frameURL: URL(string: frameURL), body: body)
    }

    private func toggle(_ controller: PreviewController, line: Int, checked: Bool) {
        send(controller, ["kind": "taskToggle", "line": line, "checked": checked])
    }

    func test_taskToggle_writesThroughSymlinkToTarget() throws {
        let real = tempDir.appendingPathComponent("real.md")
        let link = tempDir.appendingPathComponent("link.md")
        try "- [ ] a\n".write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let controller = PreviewController(fileURL: link)

        toggle(controller, line: 0, checked: true)

        XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), "- [x] a\n")
        let attrs = try FileManager.default.attributesOfItem(atPath: link.path)
        XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeSymbolicLink)
    }

    func test_taskToggle_keepsLegacyEncodingAndBOM() throws {
        let file = tempDir.appendingPathComponent("legacy.md")
        let cp1252 = Data([0x63, 0x61, 0x66, 0xE9, 0x0A]) + Data("- [ ] t\n".utf8)
        try cp1252.write(to: file)
        let controller = PreviewController(fileURL: file)
        toggle(controller, line: 1, checked: true)
        XCTAssertEqual(try Data(contentsOf: file), Data([0x63, 0x61, 0x66, 0xE9, 0x0A]) + Data("- [x] t\n".utf8))

        let bomFile = tempDir.appendingPathComponent("bom.md")
        let bom = Data([0xEF, 0xBB, 0xBF])
        try (bom + Data("- [ ] t\r\n".utf8)).write(to: bomFile)
        let bomController = PreviewController(fileURL: bomFile)
        toggle(bomController, line: 0, checked: true)
        XCTAssertEqual(try Data(contentsOf: bomFile), bom + Data("- [x] t\r\n".utf8))
        XCTAssertNil(bomController.errorBanner)
    }

    private func setXattr(_ path: String, _ name: String, _ value: Data) {
        _ = value.withUnsafeBytes { setxattr(path, name, $0.baseAddress, value.count, 0, 0) }
    }

    private func xattr(_ path: String, _ name: String) -> Data? {
        let len = getxattr(path, name, nil, 0, 0, 0)
        guard len >= 0 else { return nil }
        var data = Data(count: len)
        _ = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, len, 0, 0) }
        return data
    }

    func test_taskToggle_keepsXattrsFinderTagsAndMode() throws {
        let file = tempDir.appendingPathComponent("tagged.md")
        try "- [ ] a\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        let tags = try PropertyListSerialization.data(fromPropertyList: ["Red\n6"], format: .binary, options: 0)
        setXattr(file.path, "com.apple.metadata:_kMDItemUserTags", tags)
        setXattr(file.path, "com.example.markee", Data("kept".utf8))
        let controller = PreviewController(fileURL: file)

        toggle(controller, line: 0, checked: true)

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [x] a\n")
        XCTAssertEqual(xattr(file.path, "com.apple.metadata:_kMDItemUserTags"), tags, "Finder tags")
        XCTAssertEqual(xattr(file.path, "com.example.markee"), Data("kept".utf8), "custom xattr")
        let perms = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o640)
        XCTAssertNil(controller.errorBanner)
    }

    func test_taskToggle_keepsHardLinksInSync() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        let other = tempDir.appendingPathComponent("linked.md")
        try "- [ ] a\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.linkItem(at: file, to: other)
        let inode = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
        let controller = PreviewController(fileURL: file)

        toggle(controller, line: 0, checked: true)

        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), "- [x] a\n", "the other link sees the write")
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attrs[.systemFileNumber] as? Int, inode)
        XCTAssertEqual(attrs[.referenceCount] as? Int, 2)
        XCTAssertNil(controller.errorBanner)
    }

    func test_taskToggle_driftedLineLeavesFileUntouched() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# moved\n- [ ] a\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        toggle(controller, line: 0, checked: true)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "# moved\n- [ ] a\n")
    }

    /// An atomic write renames a temp file over the original, so a 0444 file
    /// in a writable folder would be silently replaced without a re-check.
    func test_taskToggle_refusesReadOnlyFileInWritableFolder() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "- [ ] a\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        let controller = PreviewController(fileURL: file)

        toggle(controller, line: 0, checked: true)

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [ ] a\n")
        let perms = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o444)
        XCTAssertEqual(controller.errorBanner, "Can't toggle task: doc.md is read-only.")
    }

    func test_taskToggle_refusesFileInUnwritableFolder() throws {
        let dir = tempDir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("doc.md")
        try "- [ ] a\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let controller = PreviewController(fileURL: file)

        toggle(controller, line: 0, checked: true)

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [ ] a\n")
        XCTAssertEqual(controller.errorBanner, "Can't toggle task: doc.md is read-only.")
    }

    func test_setWorkspaceRoot_rejectsFolderNotContainingDocument() throws {
        let docs = tempDir.appendingPathComponent("docs")
        let other = tempDir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let file = docs.appendingPathComponent("a.md")
        try "# A\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)

        XCTAssertFalse(controller.canSetWorkspaceRoot(other))
        XCTAssertTrue(controller.canSetWorkspaceRoot(docs))
        XCTAssertFalse(controller.setWorkspaceRoot(other))
        XCTAssertTrue(controller.setWorkspaceRoot(docs))
        XCTAssertEqual(controller.workspace.root.path, docs.standardizedFileURL.path)
        XCTAssertTrue(controller.workspace.wikiIndex.isEmpty)   // old root's index dropped
    }

    /// Navigation keeps addressing files through a symlinked workspace root, so
    /// docBase and history stay consistent with the root (and %-escapes decode).
    func test_navigate_keepsSymlinkedRootAndDecodesPath() throws {
        let real = tempDir.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "# A\n".write(to: real.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        try "# B\n".write(to: real.appendingPathComponent("b c.md"), atomically: true, encoding: .utf8)
        let link = tempDir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let controller = PreviewController(fileURL: link.appendingPathComponent("a.md"))

        send(controller, ["kind": "navigate", "path": "/b%20c.md"])

        XCTAssertEqual(controller.fileURL.path, link.appendingPathComponent("b c.md").standardizedFileURL.path)
        XCTAssertNil(controller.errorBanner)
    }

    /// Repeated WebContent crashes stop auto-reloading and surface a banner.
    func test_contentCrashLoopIsCapped() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        for _ in 0..<3 { controller.webViewWebContentProcessDidTerminate(controller.webView) }
        XCTAssertNil(controller.errorBanner)
        controller.webViewWebContentProcessDidTerminate(controller.webView)
        XCTAssertNotNil(controller.errorBanner)
    }

    /// Menu commands are broadcast to every window; a controller whose window
    /// isn't key (here: no window at all) must ignore them.
    func test_menuCommandsOnlyActInTheKeyWindow() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        NotificationCenter.default.post(name: .toggleOutline, object: nil)
        NotificationCenter.default.post(name: .findInPreview, object: nil)
        XCTAssertFalse(controller.showOutline)
        XCTAssertFalse(controller.showFindBar)
    }

    /// The positive side of the command table: in the key window every routed
    /// command reaches its handler.
    func test_menuCommandsDispatchInTheKeyWindow() async throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                               styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = controller.webView
        let zoomKey = "MarkeeZoomLevel"
        let savedZoom = UserDefaults.standard.object(forKey: zoomKey)
        defer { UserDefaults.standard.set(savedZoom, forKey: zoomKey) }
        UserDefaults.standard.set(1.0, forKey: zoomKey)

        for name: Notification.Name in [.toggleOutline, .toggleFloatOnTop, .findNext, .zoomIn] {
            NotificationCenter.default.post(name: name, object: nil)
        }
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(controller.showOutline)
        XCTAssertTrue(controller.pinState.floatOnTop)
        XCTAssertTrue(controller.showFindBar)          // ⌘G with no query reveals the bar
        XCTAssertEqual(UserDefaults.standard.double(forKey: zoomKey), 1.1)
        withExtendedLifetime(window) {}
    }

    /// A `scrollSection` with no id (null) clears `currentHeadingID`.
    func test_scrollSectionMessage_withNoID_clears() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        controller.currentHeadingID = "setup"

        send(controller, ["kind": "scrollSection"])

        XCTAssertNil(controller.currentHeadingID)
    }

    // MARK: - Quick Edit discard warnings

    private func makeDirty(_ controller: PreviewController) {
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": false])
    }

    func test_navigateBlockedWhenDirtyAndKept() throws {
        let a = tempDir.appendingPathComponent("a.md")
        let b = tempDir.appendingPathComponent("b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        try "# B\n".write(to: b, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: a)
        controller.openFromTree(b)
        makeDirty(controller)
        var asked = 0
        controller.discardPrompt = { asked += 1; return false }
        let canGoForward = controller.history.canGoForward

        controller.goBack()

        XCTAssertEqual(asked, 1)
        XCTAssertEqual(controller.fileURL, b)
        XCTAssertEqual(controller.history.canGoForward, canGoForward)
        XCTAssertTrue(controller.quickEdit.open)
    }

    func test_navigateProceedsWhenNotDirty() throws {
        let a = tempDir.appendingPathComponent("a.md")
        let b = tempDir.appendingPathComponent("b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        try "# B\n".write(to: b, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: a)
        controller.openFromTree(b)
        send(controller, ["kind": "editState", "open": true, "dirty": false, "focused": true])
        var asked = false
        controller.discardPrompt = { asked = true; return false }

        controller.goBack()

        XCTAssertFalse(asked)
        XCTAssertEqual(controller.fileURL, a)
    }

    func test_navigateDiscardsWhenConfirmed() throws {
        let a = tempDir.appendingPathComponent("a.md")
        let b = tempDir.appendingPathComponent("b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        try "# B\n".write(to: b, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: a)
        makeDirty(controller)
        var asked = 0
        controller.discardPrompt = { asked += 1; return true }

        controller.openFromTree(b)

        XCTAssertEqual(asked, 1)
        XCTAssertEqual(controller.fileURL, b)
        XCTAssertFalse(controller.quickEdit.open)
    }

    func test_reloadAsksWhenDirty() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        makeDirty(controller)
        var asked = 0
        controller.discardPrompt = { asked += 1; return false }

        controller.reload()

        XCTAssertEqual(asked, 1)
        XCTAssertTrue(controller.quickEdit.needsDiscardConfirmation)
    }

    func test_openFolderAsksWhenDirty() throws {
        let docs = tempDir.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let file = docs.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        let originalRoot = controller.workspace.root
        makeDirty(controller)
        var asked = 0
        controller.discardPrompt = { asked += 1; return false }

        XCTAssertFalse(controller.setWorkspaceRoot(tempDir))

        XCTAssertEqual(asked, 1)
        XCTAssertEqual(controller.workspace.root, originalRoot)
        XCTAssertTrue(controller.quickEdit.open)

        controller.discardPrompt = { asked += 1; return true }
        XCTAssertTrue(controller.setWorkspaceRoot(tempDir))
        XCTAssertEqual(asked, 2)
        XCTAssertFalse(controller.quickEdit.open)
    }

    // MARK: - Esc in a Quick Edit (discardRequest)

    private func jsCalls(_ controller: PreviewController) -> () -> [String] {
        var calls: [String] = []
        controller.onJSCall = { name, _ in calls.append(name) }
        return { calls }
    }

    func test_escOnDirtyEditAsksAndKeepRefocuses() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        makeDirty(controller)
        var asked = 0
        controller.discardPrompt = { asked += 1; return false }
        let calls = jsCalls(controller)

        send(controller, ["kind": "discardRequest"])

        XCTAssertEqual(asked, 1)
        XCTAssertEqual(calls(), ["focusQuickEdit"])
        XCTAssertTrue(controller.quickEdit.needsDiscardConfirmation)
    }

    func test_escOnDirtyEditDiscardsWhenConfirmed() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        makeDirty(controller)
        var asked = 0
        controller.discardPrompt = { asked += 1; return true }
        let calls = jsCalls(controller)

        send(controller, ["kind": "discardRequest"])

        XCTAssertEqual(asked, 1)
        XCTAssertTrue(calls().contains("cancelQuickEdit"))
        XCTAssertFalse(controller.quickEdit.open)
    }

    func test_escOnCleanEditCancelsWithoutAsking() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        send(controller, ["kind": "editState", "open": true, "dirty": false, "focused": true])
        var asked = 0
        controller.discardPrompt = { asked += 1; return false }
        let calls = jsCalls(controller)

        send(controller, ["kind": "discardRequest"])

        XCTAssertEqual(asked, 0)
        XCTAssertTrue(calls().contains("cancelQuickEdit"))
        XCTAssertFalse(controller.quickEdit.open)
    }

    func test_discardRequestWithNoEditOpenIsIgnored() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        var asked = 0
        controller.discardPrompt = { asked += 1; return true }
        let calls = jsCalls(controller)

        send(controller, ["kind": "discardRequest"])

        XCTAssertEqual(asked, 0)
        XCTAssertEqual(calls(), [])
    }

    func test_discardAlertDefaultsToKeepEditingAndNamesTheFile() {
        let alert = PreviewController.makeDiscardAlert(fileName: "notes.md")

        XCTAssertEqual(alert.buttons.first?.title, "Keep Editing")
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r")
        let discard = alert.buttons.first { $0.title == "Discard Changes" }
        XCTAssertEqual(discard?.hasDestructiveAction, true)
        XCTAssertNotEqual(discard?.keyEquivalent, "\r")
        XCTAssertNotEqual(discard?.keyEquivalent, "\u{1b}")
        XCTAssertEqual(discard?.tag, PreviewController.discardResponse.rawValue)
        XCTAssertTrue(alert.informativeText.contains("notes.md"))
    }

    func test_discardAlertEscKeepsEditingAndIgnoresHeldEsc() {
        typealias Key = PreviewController.DiscardAlertKey
        let esc: UInt16 = 53
        XCTAssertEqual(Key.decide(keyCode: esc, isARepeat: false, inAlert: true),
                       .stop(.alertFirstButtonReturn))
        XCTAssertNotEqual(Key.decide(keyCode: esc, isARepeat: false, inAlert: true),
                          .stop(PreviewController.discardResponse))
        XCTAssertEqual(Key.decide(keyCode: esc, isARepeat: true, inAlert: true), .swallow)
        XCTAssertEqual(Key.decide(keyCode: esc, isARepeat: false, inAlert: false), .passThrough)
        XCTAssertEqual(Key.decide(keyCode: 36, isARepeat: false, inAlert: true), .passThrough)
    }

    func test_liveRegistryDoesNotRetain() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        weak var weakController: PreviewController?
        var id: ObjectIdentifier?
        autoreleasepool {
            let controller = PreviewController(fileURL: file)
            weakController = controller
            id = ObjectIdentifier(controller)
            XCTAssertTrue(PreviewController.live.allObjects.contains { $0 === controller })
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertNil(weakController)
        XCTAssertFalse(PreviewController.live.allObjects.contains { ObjectIdentifier($0) == id })
    }

    // MARK: - Quick Edit save

    private func openEdit(_ controller: PreviewController) {
        send(controller, ["kind": "editState", "open": true, "dirty": true, "focused": true])
    }

    private func blockEdit(_ controller: PreviewController, _ start: Int, _ end: Int,
                           _ original: String, _ replacement: String) {
        send(controller, ["kind": "blockEdit", "start": start, "end": end,
                          "original": original, "replacement": replacement])
    }

    func test_blockEditAppliedOnceWhenSentTwice() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try Data("a\n\nb\n".utf8).write(to: file)
        let controller = PreviewController(fileURL: file)
        openEdit(controller)

        blockEdit(controller, 2, 3, "b", "b\nc")
        blockEdit(controller, 2, 3, "b", "b\nc")

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "a\n\nb\nc\n")
    }

    func test_blockEditIgnoredWithoutAnOpenEdit() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try Data("a\n\nb\n".utf8).write(to: file)
        let controller = PreviewController(fileURL: file)

        blockEdit(controller, 2, 3, "b", "z")

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "a\n\nb\n")
    }

    func test_blockEditUnencodableKeepsEditOpenAndFileUntouched() throws {
        let file = tempDir.appendingPathComponent("cp1252.md")
        let bytes = Data([0x63, 0x61, 0x66, 0xE9, 0x0A, 0x0A]) + Data("b\n".utf8)
        try bytes.write(to: file)
        let controller = PreviewController(fileURL: file)
        openEdit(controller)

        blockEdit(controller, 2, 3, "b", "b \u{1F600}")

        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertTrue(controller.quickEdit.open)
        XCTAssertNil(controller.errorBanner)
    }

    func test_blockEditKeepsUTF8BOM() throws {
        let file = tempDir.appendingPathComponent("bom.md")
        let bom = Data([0xEF, 0xBB, 0xBF])
        try (bom + Data("# T\r\n\r\nold \u{00E9}\r\n\r\nend\r\n".utf8)).write(to: file)
        let controller = PreviewController(fileURL: file)
        openEdit(controller)

        blockEdit(controller, 2, 3, "old \u{00E9}", "new \u{2192}\nline")

        XCTAssertEqual(try Data(contentsOf: file),
                       bom + Data("# T\r\n\r\nnew \u{2192}\r\nline\r\n\r\nend\r\n".utf8))
        XCTAssertNil(controller.errorBanner)
    }

    func test_blockEditKeepsUTF16AndBOM() throws {
        let file = tempDir.appendingPathComponent("utf16.md")
        let bom = Data([0xFF, 0xFE])
        let body = { (s: String) in s.data(using: .utf16LittleEndian)! }
        try (bom + body("# T\n\nold\n\nend\n")).write(to: file)
        let controller = PreviewController(fileURL: file)
        openEdit(controller)

        blockEdit(controller, 2, 3, "old", "new \u{2192}")

        XCTAssertEqual(try Data(contentsOf: file), bom + body("# T\n\nnew \u{2192}\n\nend\n"))
        XCTAssertNil(controller.errorBanner)
    }

    func test_blockEditKeepsLatin1Bytes() throws {
        let file = tempDir.appendingPathComponent("latin.md")
        // 0x81 is undefined in CP1252, so this decodes as ISO Latin-1.
        let head = Data([0x63, 0x81, 0xE9, 0x0A, 0x0A])
        try (head + Data("old\n\nend\n".utf8)).write(to: file)
        XCTAssertEqual(try readDecodedFile(at: file).encoding, .isoLatin1)
        let controller = PreviewController(fileURL: file)
        openEdit(controller)

        blockEdit(controller, 2, 3, "old", "na\u{00EF}ve")

        XCTAssertEqual(try Data(contentsOf: file),
                       head + Data([0x6E, 0x61, 0xEF, 0x76, 0x65, 0x0A, 0x0A]) + Data("end\n".utf8))
        XCTAssertNil(controller.errorBanner)
    }

    func test_closeGuardBlocksDirtyCloseAndForwardsOtherwise() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let original = StubWindowDelegate()
        window.delegate = original
        controller.guardClose(of: window)
        controller.guardClose(of: window)          // re-attach must not wrap itself

        makeDirty(controller)
        controller.discardPrompt = { false }
        window.performClose(nil)
        XCTAssertEqual(original.shouldCloseCalls, 0)
        XCTAssertFalse(original.willClose)

        send(controller, ["kind": "editState", "open": false, "dirty": false, "focused": false])
        window.setContentSize(NSSize(width: 300, height: 300))
        XCTAssertTrue(original.didResize)
        window.performClose(nil)
        XCTAssertEqual(original.shouldCloseCalls, 1)
        XCTAssertTrue(original.willClose)
    }

    // MARK: - Quick Edit follow-ups

    /// Records every `window.markee.<fn>` call the controller makes.
    private func recordJS(_ controller: PreviewController) -> () -> [(String, [Any])] {
        var calls: [(String, [Any])] = []
        controller.onJSCall = { calls.append(($0, $1)) }
        return { calls }
    }

    private func renderedSources(_ calls: [(String, [Any])]) -> [String] {
        calls.filter { $0.0 == "render" }.compactMap { ($0.1.first as? [String: Any])?["source"] as? String }
    }

    func test_takeContextBlockClearsAfterMenu() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "a\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        send(controller, ["kind": "contextBlock", "label": "Edit Paragraph", "editable": true, "line": 0])

        XCTAssertEqual(controller.takeContextBlock(), QuickEditContextBlock(label: "Edit Paragraph", editable: true, line: 0))
        XCTAssertNil(controller.takeContextBlock())
    }

    func test_canQuickEditTrueForWritableFile() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "a\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(PreviewController(fileURL: file).canQuickEdit)
    }

    func test_canQuickEditFalseForUnwritableFile() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "a\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        XCTAssertFalse(PreviewController(fileURL: file).canQuickEdit)
    }

    /// An atomic save needs to create its temp file in the folder, so a
    /// writable file in a 0555 folder can never be saved.
    func test_canQuickEditFalseWhenFolderUnwritable() throws {
        let dir = tempDir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("doc.md")
        try "a\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }

        let controller = PreviewController(fileURL: file)

        XCTAssertFalse(controller.isFileWritable)
        XCTAssertFalse(controller.canQuickEdit)
        XCTAssertFalse(controller.quickEditMenuEnabled)
    }

    /// The bundled support doc is writable on disk in a dev build but lives in
    /// the signed app bundle.
    func test_canQuickEditFalseInsideBundle() throws {
        let bundle = tempDir.appendingPathComponent("Fake.app")
        let resources = bundle.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let file = resources.appendingPathComponent("Support Markee.md")
        try "a\n".write(to: file, atomically: true, encoding: .utf8)

        let controller = PreviewController(fileURL: file, appBundleURL: bundle)

        XCTAssertFalse(controller.canQuickEdit)
        XCTAssertFalse(controller.isFileWritable)
    }

    func test_canQuickEditFollowsNavigation() throws {
        let a = tempDir.appendingPathComponent("a.md")
        let b = tempDir.appendingPathComponent("b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        try "# B\n".write(to: b, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: b.path)
        let controller = PreviewController(fileURL: a)
        XCTAssertTrue(controller.canQuickEdit)

        controller.openFromTree(b)
        XCTAssertFalse(controller.canQuickEdit)
        controller.goBack()
        XCTAssertTrue(controller.canQuickEdit)
    }

    /// An atomic write replaces even a 0444 file in a writable folder, so the
    /// save must re-check rather than rely on the write failing.
    func test_saveRefusedWhenFileBecameUnwritable() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try Data("a\n\nb\n".utf8).write(to: file)
        let controller = PreviewController(fileURL: file)
        let calls = recordJS(controller)
        openEdit(controller)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)

        blockEdit(controller, 2, 3, "b", "z")

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "a\n\nb\n")
        let resolves = calls().filter { $0.0 == "resolveQuickEdit" }
        XCTAssertEqual(resolves.count, 1)
        XCTAssertEqual((resolves.first?.1.first as? [String: Any])?["reason"] as? String, "write")
        XCTAssertTrue(controller.quickEdit.open)
        XCTAssertFalse(controller.canQuickEdit)
        XCTAssertEqual(controller.errorBanner, "Can't save: doc.md is read-only.")
    }

    /// The main-menu item is ⌘↩'s only route: a refused save must leave it
    /// enabled so the edit can be saved once permissions are fixed.
    func test_refusedSaveKeepsTheMenuItemAndSavesOnceWritableAgain() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try Data("a\n\nb\n".utf8).write(to: file)
        let controller = PreviewController(fileURL: file)
        let calls = recordJS(controller)
        openEdit(controller)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        blockEdit(controller, 2, 3, "b", "z")
        XCTAssertFalse(controller.canQuickEdit)
        XCTAssertTrue(controller.quickEditMenuEnabled)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        controller.performQuickEditCommand()
        XCTAssertEqual(calls().last?.0, "saveQuickEdit")
        blockEdit(controller, 2, 3, "b", "z")

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "a\n\nz\n")
        XCTAssertTrue(controller.canQuickEdit)
    }

    func test_menuItemFollowsWritabilityWhenNoEditIsOpen() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "a\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        let controller = PreviewController(fileURL: file)
        XCTAssertFalse(controller.quickEditMenuEnabled)
        openEdit(controller)
        XCTAssertTrue(controller.quickEditMenuEnabled)
    }

    func test_searchPaletteStaysOpenOnKeepEditing() throws {
        let a = tempDir.appendingPathComponent("a.md")
        let b = tempDir.appendingPathComponent("b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        try "# B\n".write(to: b, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: a)
        controller.showSearchPalette = true
        makeDirty(controller)
        controller.discardPrompt = { false }

        controller.chooseSearchResult(WorkspaceSearch.Result(url: b, name: "b.md", snippet: "", score: 1))

        XCTAssertTrue(controller.showSearchPalette)
        XCTAssertEqual(controller.fileURL, a)
    }

    /// A WebContent crash reloads the page with what's on disk now, not the
    /// text of the last render, and a later Quick Edit opens on that text.
    func test_crashReloadRendersCurrentDiskContent() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try Data("old\n".utf8).write(to: file)
        let controller = PreviewController(fileURL: file)
        let calls = recordJS(controller)
        try Data("new\n".utf8).write(to: file)

        controller.webViewWebContentProcessDidTerminate(controller.webView)
        send(controller, ["kind": "ready"])
        controller.performQuickEditCommand()

        XCTAssertEqual(renderedSources(calls()), ["new\n"])
        XCTAssertEqual(calls().first { $0.0 == "beginQuickEdit" }?.1.first as? String, "new\n")
    }

    /// Leaving a clean (unprompted) edit closes it in Swift, so the page's
    /// later editState(open: false) doesn't render the new document again.
    func test_leavingACleanEditRendersOnce() throws {
        let a = tempDir.appendingPathComponent("a.md")
        let b = tempDir.appendingPathComponent("b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        try "# B\n".write(to: b, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: a)
        send(controller, ["kind": "ready"])
        let calls = recordJS(controller)
        let closed: [String: Any] = ["kind": "editState", "open": false, "dirty": false, "focused": false]

        send(controller, ["kind": "editState", "open": true, "dirty": false, "focused": true])
        controller.openFromTree(b)
        XCTAssertFalse(controller.quickEdit.open)
        send(controller, closed)

        send(controller, ["kind": "editState", "open": true, "dirty": false, "focused": true])
        controller.reload()
        send(controller, closed)

        XCTAssertEqual(renderedSources(calls()), ["# B\n", "# B\n"])
        XCTAssertEqual(calls().filter { $0.0 == "cancelQuickEdit" }.count, 2)
    }

    private struct WriteFailure: Error, LocalizedError {
        var errorDescription: String? { "disk full" }
    }

    /// A write that fails after the edit was cleared for it must restore the
    /// edit, or every retry from the still-open page would be ignored.
    func test_failedSaveKeepsTheEditOpenAndRetryable() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try Data("a\n\nb\n".utf8).write(to: file)
        let controller = PreviewController(fileURL: file)
        let calls = recordJS(controller)
        openEdit(controller)
        controller.writeFile = { _, _ in throw WriteFailure() }

        blockEdit(controller, 2, 3, "b", "z")

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "a\n\nb\n")
        let resolves = calls().filter { $0.0 == "resolveQuickEdit" }
        XCTAssertEqual((resolves.last?.1.first as? [String: Any])?["reason"] as? String, "write")
        XCTAssertTrue(controller.quickEdit.open)
        XCTAssertEqual(controller.errorBanner, "Failed to save edit: disk full")

        controller.writeFile = writePreservingMetadata
        blockEdit(controller, 2, 3, "b", "z")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "a\n\nz\n")
    }

    func test_failedTaskToggleShowsTheFailure() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try Data("- [ ] a\n".utf8).write(to: file)
        let controller = PreviewController(fileURL: file)
        controller.writeFile = { _, _ in throw WriteFailure() }

        toggle(controller, line: 0, checked: true)

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [ ] a\n")
        XCTAssertEqual(controller.errorBanner, "Failed to toggle task: disk full")
    }

    /// Nothing on disk changed, so an open edit gets no "File changed on disk"
    /// notice (the banner explains); the clicked box is flipped back instead.
    func test_toggleRefusedForPermissionsDuringEditRaisesNoDiskNotice() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try Data("- [ ] a\n\nb\n".utf8).write(to: file)
        let controller = PreviewController(fileURL: file)
        send(controller, ["kind": "ready"])
        let calls = recordJS(controller)
        openEdit(controller)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)

        toggle(controller, line: 0, checked: true)

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "- [ ] a\n\nb\n")
        XCTAssertEqual(controller.errorBanner, "Can't toggle task: doc.md is read-only.")
        XCTAssertFalse(calls().contains { $0.0 == "noticeQuickEdit" })
        XCTAssertFalse(calls().contains { $0.0 == "render" }, "a re-render would take the open edit with it")
        let unflip = calls().first { $0.0 == "setTaskChecked" }
        XCTAssertEqual(unflip?.1.first as? Int, 0)
        XCTAssertEqual(unflip?.1.last as? Bool, false)
    }

    func test_toggleWriteFailureDuringEditRaisesNoDiskNotice() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try Data("- [x] a\n\nb\n".utf8).write(to: file)
        let controller = PreviewController(fileURL: file)
        send(controller, ["kind": "ready"])
        let calls = recordJS(controller)
        openEdit(controller)
        controller.writeFile = { _, _ in throw WriteFailure() }

        toggle(controller, line: 0, checked: false)

        XCTAssertEqual(controller.errorBanner, "Failed to toggle task: disk full")
        XCTAssertFalse(calls().contains { $0.0 == "noticeQuickEdit" })
        XCTAssertFalse(calls().contains { $0.0 == "render" })
        let unflip = calls().first { $0.0 == "setTaskChecked" }
        XCTAssertEqual(unflip?.1.last as? Bool, true)
    }

    func test_toggleRefusedForPermissionsReRendersWithoutAnEdit() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try Data("- [ ] a\n".utf8).write(to: file)
        let controller = PreviewController(fileURL: file)
        send(controller, ["kind": "ready"])
        let calls = recordJS(controller)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)

        toggle(controller, line: 0, checked: true)

        XCTAssertEqual(renderedSources(calls()), ["- [ ] a\n"])
        XCTAssertEqual(controller.errorBanner, "Can't toggle task: doc.md is read-only.")
    }

    /// A hard-linked file is rewritten in place, which needs no folder write.
    func test_hardLinkedFileInUnwritableFolderStaysWritable() throws {
        let dir = tempDir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("doc.md")
        try Data("- [ ] a\n".utf8).write(to: file)
        try FileManager.default.linkItem(at: file, to: tempDir.appendingPathComponent("other.md"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let controller = PreviewController(fileURL: file)

        XCTAssertTrue(controller.isFileWritable)
        XCTAssertTrue(controller.canQuickEdit)
        toggle(controller, line: 0, checked: true)

        XCTAssertEqual(try String(contentsOf: tempDir.appendingPathComponent("other.md"), encoding: .utf8),
                       "- [x] a\n")
        XCTAssertNil(controller.errorBanner)
    }

    /// The write lands next to the symlink's target, so that folder decides.
    func test_symlinkIntoUnwritableFolderIsRefused() throws {
        let dir = tempDir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let real = dir.appendingPathComponent("doc.md")
        try Data("- [ ] a\n".utf8).write(to: real)
        let link = tempDir.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let controller = PreviewController(fileURL: link)

        XCTAssertFalse(controller.isFileWritable)
        toggle(controller, line: 0, checked: true)

        XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), "- [ ] a\n")
        XCTAssertEqual(controller.errorBanner, "Can't toggle task: link.md is read-only.")
    }

    /// And the converse: a link in a locked folder to a file in a writable one.
    func test_symlinkFromUnwritableFolderIsWritable() throws {
        let dir = tempDir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let real = tempDir.appendingPathComponent("doc.md")
        try Data("- [ ] a\n".utf8).write(to: real)
        let link = dir.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let controller = PreviewController(fileURL: link)

        XCTAssertTrue(controller.isFileWritable)
        toggle(controller, line: 0, checked: true)

        XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), "- [x] a\n")
    }

    // MARK: - Write-back to a moved or deleted file

    func test_taskToggle_onDeletedFileSaysMovedOrDeleted() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "- [ ] a\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        try FileManager.default.removeItem(at: file)

        toggle(controller, line: 0, checked: true)

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(controller.errorBanner, "Can't toggle task: doc.md was moved or deleted.")
    }

    func test_taskToggle_onDeletedFileDuringEditSnapsTheBoxBack() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "- [ ] a\n\nb\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        send(controller, ["kind": "ready"])
        let calls = recordJS(controller)
        openEdit(controller)
        try FileManager.default.removeItem(at: file)

        toggle(controller, line: 0, checked: true)

        XCTAssertEqual(controller.errorBanner, "Can't toggle task: doc.md was moved or deleted.")
        XCTAssertFalse(calls().contains { $0.0 == "render" })
        XCTAssertFalse(calls().contains { $0.0 == "noticeQuickEdit" })
        let unflip = calls().first { $0.0 == "setTaskChecked" }
        XCTAssertEqual(unflip?.1.first as? Int, 0)
        XCTAssertEqual(unflip?.1.last as? Bool, false)
    }

    func test_quickEditSave_onDeletedFileSaysMovedOrDeleted() throws {
        let file = tempDir.appendingPathComponent("doc.md")
        try "a\n".write(to: file, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: file)
        makeDirty(controller)
        var resolved: [Any] = []
        controller.onJSCall = { name, args in if name == "resolveQuickEdit" { resolved = args } }
        try FileManager.default.removeItem(at: file)

        send(controller, ["kind": "blockEdit", "start": 0, "end": 1, "original": "a", "replacement": "b"])

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual((resolved.first as? [String: Any])?["reason"] as? String, "write")
        XCTAssertEqual(controller.errorBanner, "Can't save: doc.md was moved or deleted.")
        XCTAssertTrue(controller.quickEdit.open, "the edit stays open so the save can be retried")

        try "a\n".write(to: file, atomically: true, encoding: .utf8)
        resolved = []
        send(controller, ["kind": "blockEdit", "start": 0, "end": 1, "original": "a", "replacement": "b"])

        XCTAssertEqual((resolved.first as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "b\n")
    }

    // MARK: - Re-entrant discard prompt

    func test_secondEscWhileDiscardAlertIsUpDoesNotAskAgain() throws {
        for answer in [false, true] {
            let file = tempDir.appendingPathComponent("doc-\(answer).md")
            try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)
            let controller = PreviewController(fileURL: file)
            makeDirty(controller)
            let calls = jsCalls(controller)
            var asked = 0
            controller.discardPrompt = { [unowned self, unowned controller] in
                asked += 1
                if asked == 1 { self.send(controller, ["kind": "discardRequest"]) }
                return answer
            }

            send(controller, ["kind": "discardRequest"])

            XCTAssertEqual(asked, 1, "answer \(answer)")
            if answer {
                XCTAssertEqual(calls().filter { $0 == "cancelQuickEdit" }.count, 1)
                XCTAssertFalse(controller.quickEdit.open)
            } else {
                XCTAssertEqual(calls(), ["focusQuickEdit"])
                XCTAssertTrue(controller.quickEdit.needsDiscardConfirmation)
            }
        }
    }

    // MARK: - Navigation to an unreadable file

    func test_goBackToDeletedFileKeepsCurrentDocument() throws {
        let a = tempDir.appendingPathComponent("a.md")
        let b = tempDir.appendingPathComponent("b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        try "# B\n".write(to: b, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: a)
        controller.openFromTree(b)
        try FileManager.default.removeItem(at: a)

        controller.goBack()

        XCTAssertEqual(controller.fileURL, b)
        XCTAssertTrue(controller.history.canGoBack)
        XCTAssertFalse(controller.history.canGoForward)
        XCTAssertEqual(controller.history.current, b.standardizedFileURL)
        XCTAssertTrue(controller.errorBanner?.contains("a.md") ?? false, controller.errorBanner ?? "nil")
    }

    func test_goForwardToDeletedFileKeepsCurrentDocument() throws {
        let a = tempDir.appendingPathComponent("a.md")
        let b = tempDir.appendingPathComponent("b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        try "# B\n".write(to: b, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: a)
        controller.openFromTree(b)
        controller.goBack()
        try FileManager.default.removeItem(at: b)

        controller.goForward()

        XCTAssertEqual(controller.fileURL, a)
        XCTAssertTrue(controller.history.canGoForward)
        XCTAssertTrue(controller.errorBanner?.contains("b.md") ?? false, controller.errorBanner ?? "nil")
    }

    func test_treeOpenOfDeletedFileDoesNotAskToDiscardTheEdit() throws {
        let a = tempDir.appendingPathComponent("a.md")
        let b = tempDir.appendingPathComponent("b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: a)
        makeDirty(controller)
        var asked = 0
        controller.discardPrompt = { asked += 1; return true }

        controller.openFromTree(b)

        XCTAssertEqual(asked, 0)
        XCTAssertTrue(controller.quickEdit.needsDiscardConfirmation)
        XCTAssertEqual(controller.fileURL, a)
        XCTAssertFalse(controller.history.canGoBack)
    }

    /// The target is read again after the discard prompt: a save made while
    /// the alert was up must be what renders (and what toggles compare to).
    func test_navigateRendersTargetChangedWhileDiscardAlertWasUp() throws {
        let a = tempDir.appendingPathComponent("a.md")
        let b = tempDir.appendingPathComponent("b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        try "- [ ] old\n".write(to: b, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: a)
        send(controller, ["kind": "ready"])
        makeDirty(controller)
        controller.discardPrompt = {
            try? "- [ ] new\n".write(to: b, atomically: true, encoding: .utf8)
            return true
        }
        let calls = recordJS(controller)

        controller.openFromTree(b)

        XCTAssertEqual(controller.fileURL, b)
        XCTAssertEqual(renderedSources(calls()), ["- [ ] new\n"])
        toggle(controller, line: 0, checked: true)
        XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "- [x] new\n")
    }

    func test_searchResultForDeletedFileDoesNotAskToDiscardTheEdit() throws {
        let a = tempDir.appendingPathComponent("a.md")
        let b = tempDir.appendingPathComponent("b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: a)
        controller.showSearchPalette = true
        makeDirty(controller)
        var asked = 0
        controller.discardPrompt = { asked += 1; return true }

        controller.chooseSearchResult(WorkspaceSearch.Result(url: b, name: "b.md", snippet: "", score: 1))

        XCTAssertEqual(asked, 0)
        XCTAssertTrue(controller.quickEdit.needsDiscardConfirmation)
        XCTAssertEqual(controller.fileURL, a)
        XCTAssertFalse(controller.history.canGoBack)
        XCTAssertFalse(controller.showSearchPalette, "the banner must not sit behind the palette")
        XCTAssertTrue(controller.errorBanner?.contains("b.md") ?? false, controller.errorBanner ?? "nil")
    }

    func test_searchResultClosesPaletteOnceDiscarded() throws {
        let a = tempDir.appendingPathComponent("a.md")
        let b = tempDir.appendingPathComponent("b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        try "# B\n".write(to: b, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: a)
        controller.showSearchPalette = true
        controller.searchQuery = "b"
        makeDirty(controller)
        var asked = 0
        controller.discardPrompt = { asked += 1; return true }

        controller.chooseSearchResult(WorkspaceSearch.Result(url: b, name: "b.md", snippet: "", score: 1))

        XCTAssertEqual(asked, 1)
        XCTAssertEqual(controller.fileURL, b)
        XCTAssertFalse(controller.showSearchPalette)
        XCTAssertEqual(controller.searchQuery, "")
    }

    func test_goBackToDeletedFileDoesNotAskToDiscardTheEdit() throws {
        let a = tempDir.appendingPathComponent("a.md")
        let b = tempDir.appendingPathComponent("b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        try "# B\n".write(to: b, atomically: true, encoding: .utf8)
        let controller = PreviewController(fileURL: a)
        controller.openFromTree(b)
        makeDirty(controller)
        var asked = 0
        controller.discardPrompt = { asked += 1; return true }
        try FileManager.default.removeItem(at: a)

        controller.goBack()

        XCTAssertEqual(asked, 0)
        XCTAssertTrue(controller.quickEdit.needsDiscardConfirmation)
        XCTAssertEqual(controller.fileURL, b)
    }
}

private final class StubWindowDelegate: NSObject, NSWindowDelegate {
    var shouldCloseCalls = 0
    var willClose = false
    var didResize = false
    func windowShouldClose(_ sender: NSWindow) -> Bool { shouldCloseCalls += 1; return true }
    func windowWillClose(_ notification: Notification) { willClose = true }
    func windowDidResize(_ notification: Notification) { didResize = true }
}

private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}
