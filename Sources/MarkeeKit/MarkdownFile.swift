import Foundation

/// The one definition of "is this file Markdown", for the file tree, search,
/// wiki-links and in-window link navigation. Must equal the
/// `public.filename-extension` list Info.plist declares for
/// `net.daringfireball.markdown` (and `MARKDOWN_EXTENSIONS` in util.js);
/// `MarkdownFileTests` and `Tests/util.test.js` enforce both.
public enum MarkdownFile {
    public static let extensions: Set<String> = [
        "md", "markdown", "mdown", "mkd", "mkdn", "mdwn", "mdtxt", "mdtext", "multimarkdown",
    ]

    public static func hasMarkdownExtension(_ url: URL) -> Bool {
        isMarkdownExtension(url.pathExtension)
    }

    public static func isMarkdownExtension(_ ext: String) -> Bool {
        extensions.contains(ext.lowercased())
    }
}
