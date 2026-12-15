import AppKit

/// DeskKit has no use for the pointer's moves away from its windows. Up to 1.0.13 it was regularly
/// sent every move anywhere on screen (a few percent of a core with a game's fast mouse), addressed
/// to other apps' windows, as its Dock copies asked for the pointer's moves from the background; they
/// no longer do. This notes that state in the log if it ever comes back, with the window the moves
/// are addressed to, at most once every 10 minutes.
@MainActor
final class StrayMoveGuard {
    /// Whether something that legitimately follows the pointer everywhere is open (the picker).
    var isFollowingPointer: () -> Bool = { false }

    /// This many moves away from DeskKit's windows within `span` seconds is the stray state:
    /// a mouse moving for a couple of seconds, which DeskKit should never hear about.
    nonisolated static let limit = 150
    nonisolated static let span: TimeInterval = 3

    /// Counts moves in stretches of `span` seconds; true on the move that reaches `limit`.
    struct Counter {
        private var count = 0
        private var since = -TimeInterval.infinity

        mutating func add(at now: TimeInterval) -> Bool {
            if now - since > StrayMoveGuard.span {
                since = now
                count = 0
            }
            count += 1
            return count == StrayMoveGuard.limit
        }
    }

    private var monitor: Any?
    private var strays = Counter()
    private var loggedAt = -TimeInterval.infinity
    private static let logInterval: TimeInterval = 600

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            self?.check(event)
            return event
        }
    }

    private func check(_ event: NSEvent) {
        // An open menu tracks the pointer everywhere, as does the picker.
        if RunLoop.current.currentMode == .eventTracking || isFollowingPointer() { return }
        let point = NSEvent.mouseLocation
        if NSApp.windows.contains(where: { $0.isVisible && $0.frame.insetBy(dx: -4, dy: -4).contains(point) }) { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard strays.add(at: now) else { return }

        let target = NSApp.window(withWindowNumber: event.windowNumber).map { "\(type(of: $0)) \(event.windowNumber)" } ?? "window \(event.windowNumber), not DeskKit's"
        let key = NSApp.keyWindow.map { "\(type(of: $0))" } ?? "none"
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        let visible = NSApp.windows.filter(\.isVisible).map { "\(type(of: $0))" }.joined(separator: ", ")
        // Neither building the windows again nor restarting stopped it (and restarting flashed the
        // displays): it's only noted, at most once every 10 minutes.
        guard now - loggedAt >= Self.logInterval else { return }
        loggedAt = now
        appLog.error("""
            Getting every mouse move (\(Self.limit, privacy: .public) away from DeskKit's windows in \(Int(Self.span), privacy: .public) s), \
            addressed to \(target, privacy: .public); key window: \(key, privacy: .public), active: \(NSApp.isActive, privacy: .public), \
            in front: \(front, privacy: .public), visible: \(visible, privacy: .public)
            """)
    }
}
