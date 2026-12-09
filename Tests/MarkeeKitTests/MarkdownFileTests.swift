import XCTest
@testable import MarkeeKit

final class MarkdownFileTests: XCTestCase {
    private let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources", isDirectory: true)

    private func plist(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: resources.appendingPathComponent(name))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    func test_extensionsEqualInfoPlistsDeclaredMarkdownExtensions() throws {
        let info = try plist("Info.plist")
        let types = (info["UTImportedTypeDeclarations"] as? [[String: Any]] ?? [])
            + (info["UTExportedTypeDeclarations"] as? [[String: Any]] ?? [])
        let markdown = try XCTUnwrap(types.first { $0["UTTypeIdentifier"] as? String == "net.daringfireball.markdown" })
        let tags = try XCTUnwrap(markdown["UTTypeTagSpecification"] as? [String: Any])
        let declared = try XCTUnwrap(tags["public.filename-extension"] as? [String])
        XCTAssertEqual(Set(declared), MarkdownFile.extensions)
        XCTAssertEqual(declared.count, MarkdownFile.extensions.count, "no duplicates in Info.plist")
    }

    func test_quickLookExtensionsClaimTheMarkdownTypeNotLooseExtensions() throws {
        for name in ["QuickLookPreview-Info.plist", "QuickLookThumbnail-Info.plist"] {
            let ext = try XCTUnwrap(try plist(name)["NSExtension"] as? [String: Any], name)
            let attrs = try XCTUnwrap(ext["NSExtensionAttributes"] as? [String: Any], name)
            XCTAssertEqual(attrs["QLSupportedContentTypes"] as? [String], ["net.daringfireball.markdown"], name)
        }
    }

    func test_matchingIsCaseInsensitiveAndExact() {
        XCTAssertTrue(MarkdownFile.hasMarkdownExtension(URL(fileURLWithPath: "/a/b.MDown")))
        XCTAssertTrue(MarkdownFile.isMarkdownExtension("MultiMarkdown"))
        XCTAssertFalse(MarkdownFile.hasMarkdownExtension(URL(fileURLWithPath: "/a/b.mdx")))
        XCTAssertFalse(MarkdownFile.hasMarkdownExtension(URL(fileURLWithPath: "/a/md")))
    }

    func test_everyMarkdownExtensionIsServedAsMarkdown() {
        for ext in MarkdownFile.extensions {
            XCTAssertEqual(mimeType(for: ext.uppercased()), "text/markdown; charset=utf-8", ext)
        }
    }
}
