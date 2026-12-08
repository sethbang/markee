import AppKit
import WebKit
import XCTest
@testable import Markee

final class ContextMenuLayoutTests: XCTestCase {
    private func item(_ title: String, _ id: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let id { item.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifier" + id) }
        return item
    }

    /// The menu WebKit builds over a text selection (the 1.3.0 screenshot).
    private func selectionMenu() -> NSMenu {
        let menu = NSMenu()
        [item("Look Up", "LookUp"), item("Translate", "Translate"), item("Search with Google", "SearchWeb"),
         .separator(), item("Copy", "Copy"), item("Copy Link with Highlight", "CopyLinkWithHighlight"),
         .separator(), item("Share…", "ShareMenu"), .separator(), item("Speech", "SpeechMenu")]
            .forEach(menu.addItem)
        return menu
    }

    private func titles(_ menu: NSMenu) -> [String] {
        menu.items.map { $0.isSeparatorItem ? "—" : $0.title }
    }

    private func copyAs() -> NSMenuItem { item("Copy As") }

    func test_selectionMenu_editFirst_copyAsUnderCopy_deadItemsDropped() {
        let menu = selectionMenu()
        MarkeeWebView.arrange(menu, editItem: item("Edit List Item"), copyAsItem: copyAs(),
                              revealItem: item("Reveal in Finder"))
        XCTAssertEqual(titles(menu), [
            "Edit List Item", "—",
            "Look Up", "Translate", "Search with Google", "—",
            "Copy", "Copy As", "—",
            "Share…", "—",
            "Reveal in Finder",
        ])
    }

    func test_noEditItem_noLeadingSeparator() {
        let menu = selectionMenu()
        MarkeeWebView.arrange(menu, editItem: nil, copyAsItem: copyAs(), revealItem: item("Reveal in Finder"))
        XCTAssertEqual(titles(menu).first, "Look Up")
    }

    func test_menuWithoutCopy_appendsCopyAsBeforeReveal() {
        let menu = NSMenu()
        menu.addItem(item("Look Up", "LookUp"))
        MarkeeWebView.arrange(menu, editItem: item("Edit Paragraph"), copyAsItem: copyAs(),
                              revealItem: item("Reveal in Finder"))
        XCTAssertEqual(titles(menu), ["Edit Paragraph", "—", "Look Up", "—", "Copy As", "—", "Reveal in Finder"])
    }

    /// Reload swaps in a fresh template (blank preview, an open Quick Edit
    /// orphaned); open-in-new-window and download have no UI/download delegate.
    func test_reloadAndDeadLinkImageItemsDropped() {
        let menu = NSMenu()
        [item("Reload", "Reload"), .separator(),
         item("Open Link", "OpenLink"), item("Open Link in New Window", "OpenLinkInNewWindow"),
         item("Download Linked File", "DownloadLinkedFile"), item("Copy Link", "CopyLink"), .separator(),
         item("Open Image in New Window", "OpenImageInNewWindow"), item("Download Image", "DownloadImage"),
         item("Copy Image", "CopyImage"), .separator(),
         item("Open Frame in New Window", "OpenFrameInNewWindow"),
         item("Open Video in New Window", "OpenMediaInNewWindow"), item("Download Video", "DownloadMedia")]
            .forEach(menu.addItem)
        MarkeeWebView.arrange(menu, editItem: nil, copyAsItem: copyAs(), revealItem: item("Reveal in Finder"))
        XCTAssertEqual(titles(menu), ["Open Link", "Copy Link", "—", "Copy Image", "—",
                                      "Copy As", "—", "Reveal in Finder"])
    }

    func test_emptyMenu_hasNoStraySeparators() {
        let menu = NSMenu()
        MarkeeWebView.arrange(menu, editItem: nil, copyAsItem: copyAs(), revealItem: item("Reveal in Finder"))
        XCTAssertEqual(titles(menu), ["Copy As", "—", "Reveal in Finder"])
    }

    /// The fixtures above spell identifiers the way `MarkeeWebView` does, so
    /// they can't catch a typo or a WebKit rename; resolve WebKit's own
    /// exported `_WKMenuItemIdentifier*` constants instead.
    func test_identifiersMatchWebKitsExportedConstants() throws {
        let handle = try XCTUnwrap(dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_NOW))
        func webKitValue(_ suffix: String) -> String? {
            guard let symbol = dlsym(handle, "_WKMenuItemIdentifier" + suffix) else { return nil }
            return symbol.assumingMemoryBound(to: NSString.self).pointee as String
        }
        let dropped = ["CopyLinkWithHighlight", "SpeechMenu", "Reload",
                       "OpenLinkInNewWindow", "OpenImageInNewWindow", "OpenFrameInNewWindow",
                       "OpenMediaInNewWindow", "DownloadLinkedFile", "DownloadImage", "DownloadMedia"]
        let resolved = dropped.compactMap(webKitValue)
        XCTAssertEqual(resolved.count, dropped.count, "WebKit no longer exports one of \(dropped)")
        XCTAssertEqual(Set(resolved), MarkeeWebView.droppedIdentifiers)
        XCTAssertEqual(webKitValue("Copy"), MarkeeWebView.copyIdentifier)
    }
}
