import XCTest
@testable import Markee

final class AppVersionTests: XCTestCase {
    func test_parsesDottedNumbers() {
        XCTAssertEqual(AppVersion("0.4.0")?.components, [0, 4, 0])
    }

    func test_toleratesLeadingV() {
        XCTAssertEqual(AppVersion("v1.2.3")?.components, [1, 2, 3])
    }

    func test_dropsPrereleaseSuffix() {
        XCTAssertEqual(AppVersion("0.5.0-beta")?.components, [0, 5, 0])
    }

    func test_newerComparesGreater() {
        XCTAssertTrue(AppVersion("0.5.0")! > AppVersion("0.4.0")!)
        XCTAssertTrue(AppVersion("0.4.1")! > AppVersion("0.4.0")!)
        XCTAssertTrue(AppVersion("1.0.0")! > AppVersion("0.9.9")!)
    }

    func test_missingTrailingComponentsTreatedAsZero() {
        XCTAssertEqual(AppVersion("0.4"), AppVersion("0.4.0"))
        XCTAssertFalse(AppVersion("0.4")! > AppVersion("0.4.0")!)
    }

    func test_rejectsNonNumeric() {
        XCTAssertNil(AppVersion("not-a-version"))
        XCTAssertNil(AppVersion(""))
        XCTAssertNil(AppVersion("1.x.0"))
    }
}

final class GitHubReleaseTests: XCTestCase {
    private func payload(includeZip: Bool) -> Data {
        let asset = includeZip
            ? """
              { "name": "Markee.app.zip",
                "browser_download_url": "https://example.com/dl/Markee.app.zip" }
              """
            : """
              { "name": "SomethingElse.txt",
                "browser_download_url": "https://example.com/dl/other.txt" }
              """
        return Data("""
        {
          "tag_name": "v0.5.0",
          "html_url": "https://github.com/sethbang/markee/releases/tag/v0.5.0",
          "body": "Release notes here.",
          "assets": [ \(asset) ]
        }
        """.utf8)
    }

    func test_parsesValidPayload() {
        let release = GitHubRelease(json: payload(includeZip: true))
        XCTAssertNotNil(release)
        XCTAssertEqual(release?.tagName, "v0.5.0")
        XCTAssertEqual(release?.version, AppVersion("0.5.0"))
        XCTAssertEqual(release?.zipURL.absoluteString, "https://example.com/dl/Markee.app.zip")
        XCTAssertEqual(release?.notes, "Release notes here.")
        XCTAssertEqual(release?.pageURL.absoluteString,
                       "https://github.com/sethbang/markee/releases/tag/v0.5.0")
    }

    func test_nilWhenZipAssetMissing() {
        XCTAssertNil(GitHubRelease(json: payload(includeZip: false)))
    }

    func test_nilWhenMalformedJSON() {
        XCTAssertNil(GitHubRelease(json: Data("not json".utf8)))
    }

    func test_notesEmptyWhenBodyMissing() {
        let json = Data("""
        {
          "tag_name": "v0.5.0",
          "html_url": "https://github.com/sethbang/markee/releases/tag/v0.5.0",
          "assets": [
            { "name": "Markee.app.zip",
              "browser_download_url": "https://example.com/dl/Markee.app.zip" }
          ]
        }
        """.utf8)
        let release = GitHubRelease(json: json)
        XCTAssertNotNil(release)
        XCTAssertEqual(release?.notes, "")
    }
}

/// Staged-bundle validation: the gate between a downloaded zip and replacing
/// the running app.
final class StagedBundleValidationTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MarkeeStagedBundle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// A minimal Markee.app; ad-hoc signed when `sign` is set.
    private func makeBundle(id: String = "com.markee.test", version: String = "2.0.0", sign: Bool) throws -> URL {
        let app = dir.appendingPathComponent("Markee.app")
        let macos = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"),
                                         to: macos.appendingPathComponent("Markee"))
        let plist: NSDictionary = [
            "CFBundleIdentifier": id,
            "CFBundleExecutable": "Markee",
            "CFBundleShortVersionString": version,
            "CFBundlePackageType": "APPL",
        ]
        plist.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true)
        if sign {
            try Updater.runProcess("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        }
        return app
    }

    func test_productionRequirementRejectsAdHocBundle() throws {
        let app = try makeBundle(id: "com.markee.preview", sign: true)
        XCTAssertThrowsError(try Updater.validateStagedBundle(app, expectedVersion: AppVersion("2.0.0")!))
    }

    /// Guards the production requirement string itself: a real Developer-ID
    /// release must pass, or every user's update would be refused.
    func test_productionRequirementAcceptsSignedRelease() throws {
        let installed = URL(fileURLWithPath: "/Applications/Markee.app")
        guard let info = NSDictionary(contentsOf: installed.appendingPathComponent("Contents/Info.plist")),
              let v = info["CFBundleShortVersionString"] as? String, let version = AppVersion(v),
              (try? Updater.runProcess("/usr/bin/codesign", ["--verify", "-R=anchor apple generic", installed.path])) != nil
        else { throw XCTSkip("no Developer-ID-signed Markee in /Applications") }
        XCTAssertNoThrow(try Updater.validateStagedBundle(installed, expectedVersion: version))
    }

    func test_unsignedBundleIsRejected() throws {
        let app = try makeBundle(sign: false)
        XCTAssertThrowsError(try Updater.validateStagedBundle(
            app, expectedVersion: AppVersion("2.0.0")!,
            bundleID: "com.markee.test", requirement: #"identifier "com.markee.test""#))
    }

    func test_signedBundleMatchingRequirementIsAccepted() throws {
        let app = try makeBundle(sign: true)
        XCTAssertNoThrow(try Updater.validateStagedBundle(
            app, expectedVersion: AppVersion("2.0.0")!,
            bundleID: "com.markee.test", requirement: #"identifier "com.markee.test""#))
    }

    func test_versionOrBundleIDMismatchIsRejected() throws {
        let app = try makeBundle(sign: true)
        let req = #"identifier "com.markee.test""#
        XCTAssertThrowsError(try Updater.validateStagedBundle(
            app, expectedVersion: AppVersion("2.0.1")!, bundleID: "com.markee.test", requirement: req))
        XCTAssertThrowsError(try Updater.validateStagedBundle(
            app, expectedVersion: AppVersion("2.0.0")!, bundleID: "com.other", requirement: req))
    }

    /// Tampering after signing must fail strict validation.
    func test_modifiedSignedBundleIsRejected() throws {
        let app = try makeBundle(sign: true)
        let plistURL = app.appendingPathComponent("Contents/Info.plist")
        let plist = NSMutableDictionary(contentsOf: plistURL)!
        plist["Injected"] = "yes"
        plist.write(to: plistURL, atomically: true)
        XCTAssertThrowsError(try Updater.validateStagedBundle(
            app, expectedVersion: AppVersion("2.0.0")!,
            bundleID: "com.markee.test", requirement: #"identifier "com.markee.test""#))
    }
}

/// The bash swap helper, run for real against temp directories (relaunch
/// stubbed with /usr/bin/true, PID of an already-exited process).
final class SwapScriptTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("MarkeeSwap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func deadPID() throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try p.run(); p.waitUntilExit()
        return String(p.processIdentifier)
    }

    private func runSwap(new: URL, dest: URL) throws -> Int32 {
        let script = dir.appendingPathComponent("swap.sh")
        try Updater.swapScript.write(to: script, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [script.path, try deadPID(), new.path, dest.path, "/usr/bin/true"]
        try p.run(); p.waitUntilExit()
        return p.terminationStatus
    }

    private func makeApp(_ url: URL, marker: String) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try marker.write(to: url.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
    }

    func test_swapReplacesInstalledAppAndCleansUp() throws {
        let staging = dir.appendingPathComponent("staging")
        let new = staging.appendingPathComponent("Markee.app")
        let dest = dir.appendingPathComponent("Applications/Markee.app")
        try makeApp(new, marker: "new")
        try makeApp(dest, marker: "old")

        XCTAssertEqual(try runSwap(new: new, dest: dest), 0)
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("marker"), encoding: .utf8), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path + ".old"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func test_failedCopyRestoresPreviousVersion() throws {
        let dest = dir.appendingPathComponent("Applications/Markee.app")
        try makeApp(dest, marker: "old")
        let missing = dir.appendingPathComponent("nope/Markee.app")

        XCTAssertEqual(try runSwap(new: missing, dest: dest), 1)
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("marker"), encoding: .utf8), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path + ".old"))
    }
}

@MainActor
final class InstallFlowTests: XCTestCase {
    private final class FakeProgress: UpdateProgressReporting {
        let log: (String) -> Void
        init(log: @escaping (String) -> Void) { self.log = log }
        func setMessage(_ text: String) { log("message:\(text)") }
        func close() { log("closeProgress") }
    }

    private let release = GitHubRelease(json: Data("""
        {"tag_name":"v99.0.0","html_url":"https://example.com/r",
         "assets":[{"name":"Markee.app.zip","browser_download_url":"https://example.com/z"}]}
        """.utf8))!
    private let staged = URL(fileURLWithPath: "/tmp/markee-update-x/Markee.app")
    private var events: [String] = []

    private struct StubFailure: LocalizedError {
        var errorDescription: String? { "stub failure" }
    }

    private func steps(confirm: [Bool] = [true, true],
                       downloadThrows: Bool = false,
                       launchThrows: Bool = false) -> Updater.InstallSteps {
        var answers = confirm
        return Updater.InstallSteps(
            confirmDiscardEdits: { [unowned self] in
                events.append("confirm")
                guard !answers.isEmpty else {
                    XCTFail("unexpected confirm")
                    return false
                }
                return answers.removeFirst()
            },
            showProgress: { [unowned self] in
                events.append("showProgress")
                return FakeProgress { [unowned self] in events.append($0) }
            },
            downloadAndStage: { [unowned self] _ in
                events.append("download")
                if downloadThrows { throw StubFailure() }
                return staged
            },
            launchHelper: { [unowned self] _ in
                events.append("launchHelper")
                if launchThrows { throw StubFailure() }
                return { [unowned self] in events.append("stopHelper") }
            },
            removeStaged: { [unowned self] _ in events.append("removeStaged") },
            terminate: { [unowned self] in events.append("terminate") })
    }

    func test_keepEditingBeforeDownloadDoesNothing() async {
        let outcome = await Updater.performInstall(release, steps: steps(confirm: [false]))
        XCTAssertEqual(outcome, .keptEditing)
        XCTAssertEqual(events, ["confirm"])
    }

    /// The stub `terminate` returns, as `NSApp.terminate` does when a quit is
    /// cancelled: the panel must close and the waiting helper must not linger.
    func test_cancelledQuitStopsHelperAndClosesPanel() async {
        let outcome = await Updater.performInstall(release, steps: steps())
        XCTAssertEqual(outcome, .quitCancelled)
        XCTAssertEqual(events.first, "confirm")
        XCTAssertEqual(Array(events.suffix(4)), ["terminate", "stopHelper", "removeStaged", "closeProgress"])
    }

    func test_keepEditingAfterDownloadDiscardsStagedCopy() async {
        let outcome = await Updater.performInstall(release, steps: steps(confirm: [true, false]))
        XCTAssertEqual(outcome, .keptEditing)
        XCTAssertFalse(events.contains("launchHelper"))
        XCTAssertFalse(events.contains("terminate"))
        XCTAssertEqual(Array(events.suffix(2)), ["removeStaged", "closeProgress"])
    }

    func test_confirmsAgainBeforeLaunchingHelper() async throws {
        _ = await Updater.performInstall(release, steps: steps())
        let download = try XCTUnwrap(events.firstIndex(of: "download"))
        let launch = try XCTUnwrap(events.firstIndex(of: "launchHelper"))
        XCTAssertLessThan(download, launch)
        XCTAssertTrue(events[download..<launch].contains("confirm"))
    }

    func test_downloadFailureClosesPanelAndNeverQuits() async {
        let outcome = await Updater.performInstall(release, steps: steps(downloadThrows: true))
        XCTAssertEqual(outcome, .failed("stub failure"))
        XCTAssertFalse(events.contains("launchHelper"))
        XCTAssertFalse(events.contains("terminate"))
        XCTAssertFalse(events.contains("removeStaged"))
        XCTAssertEqual(events.last, "closeProgress")
    }

    func test_helperLaunchFailureRemovesStagedCopyAndClosesPanel() async {
        let outcome = await Updater.performInstall(release, steps: steps(launchThrows: true))
        XCTAssertEqual(outcome, .failed("stub failure"))
        XCTAssertFalse(events.contains("terminate"))
        XCTAssertEqual(Array(events.suffix(2)), ["removeStaged", "closeProgress"])
    }

    /// The live step deletes the per-download folder, never its parent.
    func test_removeStagingDirectoryDeletesOnlyTheDownloadFolder() throws {
        let parent = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MarkeeStagingTests-\(UUID().uuidString)")
        let staging = parent.appendingPathComponent("markee-update-x")
        let bundle = staging.appendingPathComponent("Markee.app")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }

        Updater.removeStagingDirectory(of: bundle)

        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: parent.path))
    }
}
