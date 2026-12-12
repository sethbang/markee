import Foundation
import MarkeeKit

/// Whether a window follows its document to the URL SwiftUI reports after a
/// rename or move. The decision (`shouldFollow`) is pure, its file-system
/// queries injected; the path normaliser (`pathKey`/`samePath`) reads the
/// disk to resolve symlinked folders.
enum RenameFollow {
    struct FileIdentity: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    struct FileSystem {
        var exists: (URL) -> Bool
        var identity: (URL) -> FileIdentity?

        static var live: FileSystem {
            FileSystem(
                exists: { FileManager.default.fileExists(atPath: $0.path) },
                identity: { url in
                    guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path),
                          let device = (attrs[.systemNumber] as? NSNumber)?.uint64Value,
                          let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value else { return nil }
                    return FileIdentity(device: device, inode: inode)
                })
        }
    }

    /// One spelling per path, even for one that no longer exists (the old
    /// path after a rename): the nearest existing folder above it is resolved
    /// and the rest appended, so `/tmp/x.md` and `/private/tmp/x.md` compare
    /// equal either way.
    static func pathKey(_ url: URL) -> String {
        let file = url.standardizedFileURL
        var folder = file.deletingLastPathComponent()
        var rest = [file.lastPathComponent]
        while !FileManager.default.fileExists(atPath: folder.path), folder.path != "/" {
            rest.insert(folder.lastPathComponent, at: 0)
            folder = folder.deletingLastPathComponent().standardizedFileURL
        }
        let resolved = rest.reduce(folder.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }
        return resolved.standardizedFileURL.path
    }

    static func samePath(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.path == b.standardizedFileURL.path || pathKey(a) == pathKey(b)
    }

    static func isInTrash(_ url: URL) -> Bool {
        url.standardizedFileURL.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    /// Follow only a Markdown file that exists outside the Trash, and only
    /// if the old path is gone or still the same file (a case-only rename on
    /// a case-insensitive volume). An old path holding another file is an
    /// editor's backup-rename save, whose document stays where it was.
    static func shouldFollow(from old: URL, to new: URL, fs: FileSystem) -> Bool {
        guard MarkdownFile.hasMarkdownExtension(new), !isInTrash(new), fs.exists(new) else { return false }
        guard fs.exists(old) else { return true }
        guard let was = fs.identity(old), let now = fs.identity(new) else { return false }
        return was == now
    }
}
