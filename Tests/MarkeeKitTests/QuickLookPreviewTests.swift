import XCTest
@testable import MarkeeKit

final class QuickLookPreviewTests: XCTestCase {
    private func tempFile(_ contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ql-\(UUID().uuidString).md")
        try Data(contents.utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func test_rendersSourceWithinBudget() async throws {
        let url = try tempFile("# Hi\n")
        let seen = Box()
        try await renderQuickLookPreview(of: url, seconds: 1, maxBytes: 1024) { source in
            seen.value = source
        }
        XCTAssertEqual(seen.value, "# Hi\n")
    }

    /// A render that never finishes must fail the preview at the deadline so
    /// Quick Look falls back instead of spinning.
    func test_slowRenderTimesOutAtDeadline() async throws {
        let url = try tempFile("# Hi\n")
        let start = Date()
        do {
            try await renderQuickLookPreview(of: url, seconds: 0.2, maxBytes: 1024) { _ in
                usleep(2_000_000)
            }
            XCTFail("expected a timeout")
        } catch {
            XCTAssertTrue(error is TimeoutError, "got \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
    }

    func test_oversizedFileIsRefusedWithoutRendering() async throws {
        let url = try tempFile(String(repeating: "x", count: 2048))
        let rendered = Box()
        do {
            try await renderQuickLookPreview(of: url, seconds: 1, maxBytes: 1024) { source in
                rendered.value = source
            }
            XCTFail("expected the file to be refused")
        } catch let error as QuickLookPreviewError {
            XCTAssertEqual(error, .fileTooLarge(bytes: 2048))
        }
        XCTAssertNil(rendered.value)
    }

    func test_fileOfExactlyTheCapRenders() async throws {
        let text = String(repeating: "x", count: 1024)
        let url = try tempFile(text)
        let seen = Box()
        try await renderQuickLookPreview(of: url, seconds: 1, maxBytes: 1024) { seen.value = $0 }
        XCTAssertEqual(seen.value, text)
    }

    func test_fileOneByteOverTheCapIsRefused() async throws {
        let url = try tempFile(String(repeating: "x", count: 1025))
        let rendered = Box()
        do {
            try await renderQuickLookPreview(of: url, seconds: 1, maxBytes: 1024) { rendered.value = $0 }
            XCTFail("expected the file to be refused")
        } catch let error as QuickLookPreviewError {
            XCTAssertEqual(error, .fileTooLarge(bytes: 1025))
        }
        XCTAssertNil(rendered.value)
    }

    func test_defaultSizeCapIsTenMegabytes() {
        XCTAssertEqual(quickLookPreviewMaxBytes, 10 * 1024 * 1024)
    }
}

private final class Box: @unchecked Sendable {
    var value: String?
}
