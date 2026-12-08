import Foundation

/// Replaces `target`'s contents with `data` without losing what the user
/// attached to the file. `Data.write(.atomic)` renames a fresh inode over it,
/// dropping xattrs (Finder tags among them) and splitting hard links.
func writePreservingMetadata(_ data: Data, to target: URL) throws {
    if rewritesInPlace(target) {
        // Any replacement is a new inode the other links never see, so a
        // hard-linked file is rewritten in place (not atomic, by choice).
        // Write before truncating so a watcher read never sees it empty.
        let handle = try FileHandle(forWritingTo: target)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.truncate(atOffset: UInt64(data.count))
        try handle.synchronize()
        return
    }
    let fm = FileManager.default
    let scratch = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                             appropriateFor: target, create: true)
    defer { try? fm.removeItem(at: scratch) }
    let temp = scratch.appendingPathComponent(target.lastPathComponent)
    try data.write(to: temp)
    _ = try fm.replaceItemAt(target, withItemAt: temp)
}

/// Whether `writePreservingMetadata` rewrites `target` in place (it is hard
/// linked) rather than swapping in a file made beside it, which also needs
/// the folder to be writable.
func rewritesInPlace(_ target: URL) -> Bool {
    var info = stat()
    return lstat(target.path, &info) == 0 && info.st_nlink > 1
}
