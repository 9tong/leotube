import AppKit

/// Tells whether a "play" from outside the app has to be ignored because the
/// Mac is asleep or has just woken.
///
/// Right after the Mac wakes, WebKit gives the page's media session a "play"
/// of its own, about 0.4 s in, and a paused song started playing on every
/// wake; nobody presses Play that fast after opening the lid.
///
/// A wake can come in steps: plugging in a charger lights the screen for two
/// seconds and drops back into a dark wake, and opening the lid later turns
/// that dark wake into a full one without moving the kernel's wake time;
/// WebKit sends its "play" again at each step. So the play is also ignored
/// from the moment macOS tells apps it is going to sleep until 5 s after it
/// tells them it woke. (Apps hear "will sleep" when the Mac goes to sleep or
/// drops from a full wake back into a dark wake, and "did wake" when it wakes
/// fully, so a dark wake counts as asleep.)
@MainActor
final class WakeGuard {
    enum Hold: Equatable {
        case asleep
        /// Seconds since the Mac woke.
        case justWoke(TimeInterval)
    }

    /// How long after the Mac wakes a "play" from outside is ignored.
    static let holdTime: TimeInterval = 5

    private(set) var asleep = false
    private(set) var wokeAt: Date?
    /// The kernel's wake time: set before any app runs again, dark wakes
    /// included.
    var kernelWake: () -> Date?
    private var observers: [NSObjectProtocol] = []

    init(center: NotificationCenter = NSWorkspace.shared.notificationCenter,
         kernelWake: @escaping () -> Date? = WakeGuard.readKernelWake) {
        self.kernelWake = kernelWake
        func on(_ name: Notification.Name, _ action: @escaping @MainActor (WakeGuard) -> Void) -> NSObjectProtocol {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            }
        }
        observers = [
            on(NSWorkspace.willSleepNotification) { $0.asleep = true },
            on(NSWorkspace.didWakeNotification) { $0.woke() },
            // In case "did wake" is ever missed, the screens waking ends it too.
            on(NSWorkspace.screensDidWakeNotification) { if $0.asleep { $0.woke() } },
        ]
    }

    private func woke() {
        asleep = false
        wokeAt = Date()
    }

    /// Why a play from outside the app would be ignored right now; nil when it
    /// goes through.
    func hold(at now: Date = .now) -> Hold? {
        if asleep { return .asleep }
        guard let woke = [kernelWake(), wokeAt].compactMap({ $0 }).max() else { return nil }
        let since = now.timeIntervalSince(woke)
        return since < Self.holdTime ? .justWoke(since) : nil
    }

    nonisolated static func readKernelWake() -> Date? {
        var t = timeval(), size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.waketime", &t, &size, nil, 0) == 0, t.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000)
    }
}
