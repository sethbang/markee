import AppKit
import Combine
import CryptoKit
import Foundation

/// Local-only usage counters for the support drawer. File paths are stored as
/// salted SHA-256 prefixes, never in the clear; nothing here is ever
/// transmitted. Defaults + clock are injected for tests.
@MainActor
final class UsageTracker: ObservableObject {
    static let shared = UsageTracker()

    @Published private(set) var stats: UsageStats = .zero

    private let defaults: UserDefaults
    private let now: () -> Date

    // Beyond this many distinct docs we stop storing hashes and just bump an
    // overflow counter; re-opens of a post-cap doc may over-count. Fine for a
    // display-only vanity stat, and keeps the defaults array bounded.
    static let maxStoredHashes = 5000

    private enum Keys {
        static let documentHashes = "usage.documentHashes"
        static let documentOverflow = "usage.documentOverflow"
        static let rerenders = "usage.rerenders"
        static let boxesChecked = "usage.boxesChecked"
        static let activeDays = "usage.activeDays"
        static let lastActiveDay = "usage.lastActiveDay"
        static let salt = "usage.salt"
    }

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
         notificationCenter: NotificationCenter = .default) {
        self.defaults = defaults
        self.now = now
        self.notificationCenter = notificationCenter
        self.stats = snapshot()
        // Markee keeps running with no windows for days at a time, so a launch
        // alone undercounts days of use; activation is recorded too.
        activationObserver = notificationCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recordActiveDay() }
        }
    }

    deinit {
        activationObserver.map(notificationCenter.removeObserver)
    }

    private let notificationCenter: NotificationCenter
    private var activationObserver: NSObjectProtocol?

    func snapshot() -> UsageStats {
        let stored = (defaults.stringArray(forKey: Keys.documentHashes) ?? []).count
        return UsageStats(
            documentsPreviewed: stored + defaults.integer(forKey: Keys.documentOverflow),
            rerendersWatched: defaults.integer(forKey: Keys.rerenders),
            activeDays: defaults.integer(forKey: Keys.activeDays),
            boxesChecked: defaults.integer(forKey: Keys.boxesChecked))
    }

    func recordDocumentOpened(_ url: URL) {
        let h = hash(url.standardizedFileURL.path)
        var hashes = defaults.stringArray(forKey: Keys.documentHashes) ?? []
        let newDay = bumpActiveDay()
        guard !hashes.contains(h) else {
            if newDay { stats = snapshot() }
            return
        }
        if hashes.count >= Self.maxStoredHashes {
            defaults.set(defaults.integer(forKey: Keys.documentOverflow) + 1, forKey: Keys.documentOverflow)
        } else {
            hashes.append(h)
            defaults.set(hashes, forKey: Keys.documentHashes)
        }
        stats = snapshot()
    }

    func recordRerender() {
        bumpActiveDay()
        defaults.set(defaults.integer(forKey: Keys.rerenders) + 1, forKey: Keys.rerenders)
        stats = snapshot()
    }

    func recordBoxChecked() {
        bumpActiveDay()
        defaults.set(defaults.integer(forKey: Keys.boxesChecked) + 1, forKey: Keys.boxesChecked)
        stats = snapshot()
    }

    func recordActiveDay() {
        if bumpActiveDay() { stats = snapshot() }
    }

    /// Previewing beside a frontmost editor never activates Markee, so every
    /// recorded use also counts the day. True when today is newly counted.
    @discardableResult
    private func bumpActiveDay() -> Bool {
        let today = dayString(now())
        guard defaults.string(forKey: Keys.lastActiveDay) != today else { return false }
        defaults.set(defaults.integer(forKey: Keys.activeDays) + 1, forKey: Keys.activeDays)
        defaults.set(today, forKey: Keys.lastActiveDay)
        return true
    }

    // MARK: - Helpers

    /// Per-install random salt, so stored hashes can't be matched against a
    /// precomputed table or across installs. It lives in the same defaults
    /// domain, so it doesn't stop someone with access to this Mac's preferences
    /// from testing a guessed path — the hashes only avoid storing paths in the
    /// clear. Truncated to 64 bits: enough to count distinct documents.
    private func salt() -> String {
        if let s = defaults.string(forKey: Keys.salt) { return s }
        let s = UUID().uuidString
        defaults.set(s, forKey: Keys.salt)
        return s
    }

    private func hash(_ path: String) -> String {
        let digest = SHA256.hash(data: Data((salt() + path).utf8))
        return String(digest.compactMap { String(format: "%02x", $0) }.joined().prefix(16))
    }

    private func dayString(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
