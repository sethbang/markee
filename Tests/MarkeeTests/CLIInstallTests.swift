import XCTest
@testable import Markee

final class CLIInstallTests: XCTestCase {
    private let target = URL(fileURLWithPath: "/usr/local/bin/markee")

    /// Apple Silicon Macs without Intel Homebrew often have no /usr/local/bin,
    /// so the suggested command must create it before linking into it.
    func test_commandCreatesTheTargetFolderFirst() {
        let source = URL(fileURLWithPath: "/Applications/Markee.app/Contents/Resources/cli/markee")
        XCTAssertEqual(
            AppDelegate.cliInstallCommand(source: source, target: target),
            "sudo mkdir -p '/usr/local/bin' && "
                + "sudo ln -sf '/Applications/Markee.app/Contents/Resources/cli/markee' '/usr/local/bin/markee'")
    }

    func test_commandQuotesPathsForTheShell() {
        let source = URL(fileURLWithPath: "/Users/me/Apps $ \"x\"/it's/Markee.app/cli/markee")
        let cmd = AppDelegate.cliInstallCommand(source: source, target: target)
        XCTAssertTrue(cmd.hasSuffix(
            "sudo ln -sf '/Users/me/Apps $ \"x\"/it'\\''s/Markee.app/cli/markee' '/usr/local/bin/markee'"), cmd)
    }
}
