import XCTest
@testable import Markee

final class NavigationPolicyTests: XCTestCase {
    private let template = URL(string: "markee-app://app/template.html")!

    private func decide(_ s: String, main: Bool = true, link: Bool = true) -> NavigationDecision {
        NavigationPolicy.decide(url: URL(string: s)!, isMainFrame: main, isLinkActivated: link)
    }

    func test_templateLoadIsTheOnlyAllowedMainFrameLoad() {
        XCTAssertEqual(decide("markee-app://app/template.html", link: false), .allow)
        XCTAssertEqual(decide("markee-app://app/template.html#x", link: false), .allow)
        XCTAssertEqual(decide("markee-app://app/theme.css", link: false), .cancel)
        XCTAssertEqual(decide("markee-doc://doc/a.svg", link: false), .cancel)
        XCTAssertEqual(decide("https://evil.example/", link: false), .cancel)
        XCTAssertEqual(decide("about:blank", link: false), .cancel)
    }

    func test_clickedWorkspaceFilesOpenOutsideThePreview() {
        XCTAssertEqual(decide("markee-doc://doc/docs/arch.svg"),
                       .openWorkspaceFile(path: "/docs/arch.svg"))
        XCTAssertEqual(decide("markee-doc://doc/notes.md"), .cancel)
    }

    func test_everyDeclaredMarkdownExtensionIsKeptOutOfTheMainFrame() {
        for ext in ["md", "markdown", "mdown", "mkd", "mkdn", "mdwn", "mdtxt", "mdtext", "multimarkdown", "MDOWN"] {
            XCTAssertEqual(decide("markee-doc://doc/notes.\(ext)"), .cancel, ext)
        }
    }

    func test_externalAndBlockedSchemes() {
        let url = URL(string: "https://example.com")!
        XCTAssertEqual(decide("https://example.com"), .openExternally(url))
        XCTAssertEqual(decide("javascript:alert(1)"), .blockedScheme("javascript"))
        XCTAssertEqual(decide("file:///etc/passwd"), .blockedScheme("file"))
        XCTAssertEqual(decide("markee-app://app/template.html"), .cancel)
    }

    func test_subframesMayOnlyLoadAbout() {
        XCTAssertEqual(decide("about:blank", main: false, link: false), .allow)
        XCTAssertEqual(decide("markee-doc://doc/x.html", main: false, link: false), .cancel)
        XCTAssertEqual(decide("https://evil.example", main: false, link: false), .cancel)
    }

    func test_onlyViewableFileTypesOpenInTheirApp() {
        XCTAssertTrue(NavigationPolicy.isSafeToOpen(URL(fileURLWithPath: "/w/a.png")))
        XCTAssertTrue(NavigationPolicy.isSafeToOpen(URL(fileURLWithPath: "/w/a.pdf")))
        XCTAssertTrue(NavigationPolicy.isSafeToOpen(URL(fileURLWithPath: "/w/a.txt")))
        XCTAssertFalse(NavigationPolicy.isSafeToOpen(URL(fileURLWithPath: "/w/run.command")))
        XCTAssertFalse(NavigationPolicy.isSafeToOpen(URL(fileURLWithPath: "/w/run.sh")))
        XCTAssertFalse(NavigationPolicy.isSafeToOpen(URL(fileURLWithPath: "/w/Evil.app")))
        XCTAssertFalse(NavigationPolicy.isSafeToOpen(URL(fileURLWithPath: "/w/page.html")))
    }

    func test_viewableTypesThatCanCarryActiveContentAreRevealedInstead() {
        for name in ["d.svg", "d.svgz", "l.m3u", "l.m3u8", "l.pls", "t.csv", "t.tsv"] {
            XCTAssertFalse(NavigationPolicy.isSafeToOpen(URL(fileURLWithPath: "/w/" + name)), name)
        }
        for name in ["a.jpg", "a.gif", "a.mp3", "a.mp4", "a.log"] {
            XCTAssertTrue(NavigationPolicy.isSafeToOpen(URL(fileURLWithPath: "/w/" + name)), name)
        }
    }

    func test_locationAndInstallerTypesNeverOpen() {
        let names = ["a.webloc", "a.fileloc", "a.inetloc", "a.terminal", "a.mobileconfig",
                     "a.pkg", "a.dmg", "a.scpt", "a.workflow", "a.command", "a.app"]
        for name in names {
            XCTAssertFalse(NavigationPolicy.isSafeToOpen(URL(fileURLWithPath: "/w/" + name)), name)
        }
    }

    func test_isSameDocumentOnlyForFragmentChanges() {
        let page = URL(string: "markee-app://app/template.html")!
        XCTAssertTrue(NavigationPolicy.isSameDocument(URL(string: "markee-app://app/template.html#x")!, page))
        XCTAssertFalse(NavigationPolicy.isSameDocument(page, page), "a reload of the same URL is not same-document")
        XCTAssertFalse(NavigationPolicy.isSameDocument(URL(string: "markee-app://app/template.html#x")!, nil))
        XCTAssertFalse(NavigationPolicy.isSameDocument(URL(string: "markee-app://app/other.html#x")!, page))
    }

}
