import XCTest
@testable import Markee

/// An unsaved Quick Edit must hold off sudden termination (logout/restart
/// would otherwise kill the app past the discard prompt), with each window's
/// disable/enable calls strictly balanced.
@MainActor
final class SuddenTerminationGuardTests: XCTestCase {
    private var tempDir: URL!
    /// Net disables: what this test has added to the process-wide counter.
    private var disabled = 0

    override func setUpWithError() throws {
        disabled = 0
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkeeSuddenTerminationTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func makeGuard() -> SuddenTerminationGuard {
        SuddenTerminationGuard(disable: { [unowned self] in disabled += 1 },
                               enable: { [unowned self] in disabled -= 1 })
    }

    private func makeController() throws -> PreviewController {
        let file = tempDir.appendingPathComponent("doc.md")
        try "a\n\nb\n".write(to: file, atomically: true, encoding: .utf8)
        return PreviewController(fileURL: file, suddenTermination: makeGuard())
    }

    private func editState(_ controller: PreviewController, open: Bool, dirty: Bool) {
        controller.receiveBridgeMessage(
            name: "markee", isMainFrame: true, frameURL: URL(string: "markee-app://app/template.html"),
            body: ["kind": "editState", "open": open, "dirty": dirty, "focused": true])
    }

    func test_guardCountsOnceAndReleasesOnDeinit() {
        var guardian: SuddenTerminationGuard? = makeGuard()
        guardian?.setHeld(true)
        guardian?.setHeld(true)
        XCTAssertEqual(disabled, 1)
        guardian?.setHeld(false)
        guardian?.setHeld(false)
        XCTAssertEqual(disabled, 0)
        guardian?.setHeld(true)
        guardian = nil
        XCTAssertEqual(disabled, 0, "deinit while held gives the disable back")
    }

    func test_dirtyEditDisablesUntilCleanThenClosed() throws {
        let controller = try makeController()
        editState(controller, open: true, dirty: false)
        XCTAssertEqual(disabled, 0, "a clean edit loses nothing")
        editState(controller, open: true, dirty: true)
        editState(controller, open: true, dirty: true)
        XCTAssertEqual(disabled, 1, "repeated dirty reports count once")
        editState(controller, open: true, dirty: false)
        XCTAssertEqual(disabled, 0)
        editState(controller, open: true, dirty: true)
        editState(controller, open: false, dirty: false)
        XCTAssertEqual(disabled, 0)
    }

    func test_discardConfirmedReleases() throws {
        let controller = try makeController()
        controller.discardPrompt = { true }
        editState(controller, open: true, dirty: true)
        XCTAssertEqual(disabled, 1)
        XCTAssertTrue(controller.confirmDiscardQuickEdit())
        XCTAssertEqual(disabled, 0)
    }

    /// A template reload (anything but `reloadTemplateAndRerender`) leaves a
    /// fresh page with no edit; its `ready` must clear the orphaned edit,
    /// give the disable back and re-render what's on disk.
    func test_unexpectedReadyClearsOrphanedEditAndRerenders() throws {
        let controller = try makeController()
        let template = URL(string: "markee-app://app/template.html")
        controller.receiveBridgeMessage(name: "markee", isMainFrame: true, frameURL: template,
                                        body: ["kind": "ready"])
        editState(controller, open: true, dirty: true)
        XCTAssertEqual(disabled, 1)
        let file = tempDir.appendingPathComponent("doc.md")
        try "changed\n".write(to: file, atomically: true, encoding: .utf8)
        var rendered: [String] = []
        controller.onJSCall = { fn, args in
            if fn == "render", let source = (args.first as? [String: Any])?["source"] as? String {
                rendered.append(source)
            }
        }

        controller.receiveBridgeMessage(name: "markee", isMainFrame: true, frameURL: template,
                                        body: ["kind": "ready"])

        XCTAssertFalse(controller.quickEdit.open)
        XCTAssertEqual(disabled, 0)
        XCTAssertEqual(rendered, ["changed\n"])
    }

    /// Past the crash cap the page stays dead, and the edit died with it:
    /// nothing may keep asking about it or holding off logout.
    func test_crashCapClearsTheLostEdit() throws {
        let controller = try makeController()
        for _ in 0..<3 { controller.webViewWebContentProcessDidTerminate(controller.webView) }
        editState(controller, open: true, dirty: true)
        XCTAssertEqual(disabled, 1)
        var asked = 0
        controller.discardPrompt = { asked += 1; return false }

        controller.webViewWebContentProcessDidTerminate(controller.webView)

        XCTAssertNotNil(controller.errorBanner)
        XCTAssertFalse(controller.quickEdit.open)
        XCTAssertEqual(disabled, 0)
        XCTAssertTrue(controller.confirmDiscardQuickEdit())
        XCTAssertEqual(asked, 0)
    }

    func test_controllerDeinitWhileDirtyReleases() throws {
        weak var weakController: PreviewController?
        try autoreleasepool {
            let controller = try makeController()
            weakController = controller
            editState(controller, open: true, dirty: true)
            XCTAssertEqual(disabled, 1)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertNil(weakController)
        XCTAssertEqual(disabled, 0)
    }
}
