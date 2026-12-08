import Foundation

/// Launch work that hits extensions or the network (library refresh, source list reload) waits
/// here until Home has loaded its shelves, so the first screen fills in without competing for
/// extension calls. The gate opens on its own after a short timeout, and stays open afterwards.
@MainActor
enum MCStartupGate {
    private static var opened = false
    private static var waiters: [CheckedContinuation<Void, Never>] = []
    private static var timeoutScheduled = false
    private static let timeout: Duration = .seconds(20)

    static var isOpen: Bool { opened }

    static func open() {
        guard !opened else { return }
        opened = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }

    /// Returns once Home has settled (or the timeout passed).
    static func wait() async {
        guard !opened else { return }
        if !timeoutScheduled {
            timeoutScheduled = true
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                open()
            }
        }
        await withCheckedContinuation { waiters.append($0) }
    }
}
