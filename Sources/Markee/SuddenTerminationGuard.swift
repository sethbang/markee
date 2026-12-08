import Foundation

/// Holds off sudden termination while a window has an unsaved Quick Edit:
/// Info.plist opts into it, and a logout/restart kill would skip the
/// discard prompt in `applicationShouldTerminate`. Each guard contributes at
/// most one disable to the process-wide counter, and gives it back on deinit.
final class SuddenTerminationGuard {
    private let disable: () -> Void
    private let enable: () -> Void
    private(set) var isHeld = false

    init(disable: @escaping () -> Void = { ProcessInfo.processInfo.disableSuddenTermination() },
         enable: @escaping () -> Void = { ProcessInfo.processInfo.enableSuddenTermination() }) {
        self.disable = disable
        self.enable = enable
    }

    func setHeld(_ held: Bool) {
        guard held != isHeld else { return }
        isHeld = held
        if held { disable() } else { enable() }
    }

    deinit {
        if isHeld { enable() }
    }
}
