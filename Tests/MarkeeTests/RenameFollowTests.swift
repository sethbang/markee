import XCTest
@testable import Markee

final class RenameFollowTests: XCTestCase {
    private func u(_ s: String) -> URL { URL(fileURLWithPath: s) }
    private let same = RenameFollow.FileIdentity(device: 1, inode: 42)
    private let other = RenameFollow.FileIdentity(device: 1, inode: 7)

    private func fs(_ files: [String: RenameFollow.FileIdentity]) -> RenameFollow.FileSystem {
        RenameFollow.FileSystem(exists: { files[$0.path] != nil }, identity: { files[$0.path] })
    }

    func test_followsAPlainRename() {
        XCTAssertTrue(RenameFollow.shouldFollow(from: u("/d/a.md"), to: u("/d/b.md"), fs: fs(["/d/b.md": same])))
    }

    func test_followsAMoveToAnotherFolder() {
        XCTAssertTrue(RenameFollow.shouldFollow(from: u("/d/a.md"), to: u("/e/f/a.markdown"), fs: fs(["/e/f/a.markdown": same])))
    }

    func test_refusesANonMarkdownTarget() {
        XCTAssertFalse(RenameFollow.shouldFollow(from: u("/d/a.md"), to: u("/d/a.md~"), fs: fs(["/d/a.md~": same])))
        XCTAssertFalse(RenameFollow.shouldFollow(from: u("/d/a.md"), to: u("/d/a.txt"), fs: fs(["/d/a.txt": same])))
    }

    func test_refusesAMoveToTheTrash() {
        XCTAssertFalse(RenameFollow.shouldFollow(from: u("/Users/me/a.md"), to: u("/Users/me/.Trash/a.md"),
                                                 fs: fs(["/Users/me/.Trash/a.md": same])))
        XCTAssertFalse(RenameFollow.shouldFollow(from: u("/Volumes/X/a.md"), to: u("/Volumes/X/.Trashes/501/a.md"),
                                                 fs: fs(["/Volumes/X/.Trashes/501/a.md": same])))
    }

    func test_refusesWhenTheOldPathReappearsAsAnotherFile() {
        // An editor's backup-rename save: a.md → a.md.bak (here a Markdown
        // name), then a fresh a.md is written in its place.
        XCTAssertFalse(RenameFollow.shouldFollow(from: u("/d/a.md"), to: u("/d/a.bak.md"),
                                                 fs: fs(["/d/a.md": other, "/d/a.bak.md": same])))
    }

    func test_followsACaseOnlyRenameWhereTheOldPathIsTheSameFile() {
        XCTAssertTrue(RenameFollow.shouldFollow(from: u("/d/Notes.md"), to: u("/d/notes.md"),
                                                fs: fs(["/d/Notes.md": same, "/d/notes.md": same])))
    }

    func test_refusesWhenTheOldPathExistsButCannotBeIdentified() {
        let fs = RenameFollow.FileSystem(exists: { _ in true }, identity: { _ in nil })
        XCTAssertFalse(RenameFollow.shouldFollow(from: u("/d/a.md"), to: u("/d/b.md"), fs: fs))
    }

    func test_refusesAMissingTarget() {
        XCTAssertFalse(RenameFollow.shouldFollow(from: u("/d/a.md"), to: u("/d/b.md"), fs: fs([:])))
    }

    func test_samePathSeesThroughSymlinkedFoldersEvenForAMissingFile() {
        let name = "markee-missing-\(UUID().uuidString).md"
        XCTAssertTrue(RenameFollow.samePath(u("/tmp/\(name)"), u("/private/tmp/\(name)")))
        XCTAssertTrue(RenameFollow.samePath(u("/tmp/x/../\(name)"), u("/tmp/\(name)")))
        XCTAssertFalse(RenameFollow.samePath(u("/tmp/\(name)"), u("/tmp/other.md")))
        // A whole missing folder (the old path after a folder rename).
        XCTAssertTrue(RenameFollow.samePath(u("/tmp/gone-\(name)/sub/a.md"), u("/private/tmp/gone-\(name)/sub/a.md")))
    }

    func test_liveFileSystemIdentifiesTheSameFileThroughAnotherName() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("RenameFollow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.md"), b = dir.appendingPathComponent("b.md")
        try Data("x".utf8).write(to: a)
        try FileManager.default.linkItem(at: a, to: b)
        let live = RenameFollow.FileSystem.live
        XCTAssertTrue(live.exists(a))
        XCTAssertNotNil(live.identity(a))
        XCTAssertEqual(live.identity(a), live.identity(b))
        try Data("y".utf8).write(to: dir.appendingPathComponent("c.md"))
        XCTAssertNotEqual(live.identity(a), live.identity(dir.appendingPathComponent("c.md")))
        XCTAssertFalse(live.exists(dir.appendingPathComponent("gone.md")))
    }
}
