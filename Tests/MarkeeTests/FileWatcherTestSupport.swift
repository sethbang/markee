import Foundation
@testable import Markee

func fileInode(of url: URL) -> UInt64? {
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    return (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value
}

extension FileWatcher {
    /// Open on `url`'s current inode with no debounced change or reattach
    /// scheduled: the one readiness check every watcher test polls for.
    /// A change already handed to the main queue may still be queued there.
    func isSettled(on url: URL) -> Bool {
        guard let watched = watchedInode, watched == fileInode(of: url) else { return false }
        return !hasPendingChange && !hasPendingReattach
    }
}
