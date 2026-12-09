import Foundation

/// Files above this are refused by the Quick Look preview, so the system's
/// plain-text preview takes over instead of a long render.
public let quickLookPreviewMaxBytes = 10 * 1024 * 1024

public enum QuickLookPreviewError: Error, Equatable {
    case fileTooLarge(bytes: Int)
}

/// Read `url` (at most `maxBytes`) and hand the decoded text to `render`, all
/// within `seconds`. Throws `QuickLookPreviewError.fileTooLarge` without
/// rendering an oversized file, and `TimeoutError` at the deadline even if
/// `render` never returns, so the extension can fail the preview rather than
/// leave Finder's spinner up.
public func renderQuickLookPreview(
    of url: URL,
    seconds: Double = 10,
    maxBytes: Int = quickLookPreviewMaxBytes,
    render: @escaping @Sendable (String) async throws -> Void
) async throws {
    try await withTimeout(seconds: seconds) {
        let source = try readQuickLookSource(at: url, maxBytes: maxBytes)
        try Task.checkCancellation()
        try await render(source)
    }
}

func readQuickLookSource(at url: URL, maxBytes: Int) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
    if data.count > maxBytes {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? data.count
        throw QuickLookPreviewError.fileTooLarge(bytes: size)
    }
    return decodeText(data).text
}
