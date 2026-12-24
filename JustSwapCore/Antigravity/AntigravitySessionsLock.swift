import Darwin
import Foundation
import Synchronization

/// The lock just swap and another app share, so one of them at a time stops, starts or types into
/// agy's sessions. just swap holds it exclusively; the kernel frees it when its holder dies.
/// just swap's own parts share one hold, so a manual pick takes over from an automatic switch at once.
public final class AntigravitySessionsLock: Sendable {
    struct Held {
        fileprivate let lock: AntigravitySessionsLock
        /// Another app had it first, so the sessions may have changed meanwhile.
        let waited: Bool

        func release() { lock.release() }
    }

    private let url: URL
    private let timeout: Duration
    private let hold = Mutex((fd: Int32(-1), users: 0))

    public init(url: URL, timeout: Duration = .seconds(20)) {
        self.url = url
        self.timeout = timeout
    }

    /// Another app can take the lock only once its file exists.
    public func create() {
        let fd = openFile()
        if fd >= 0 { close(fd) }
    }

    private func openFile() -> Int32 {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    }

    /// Nil when another app keeps it past the timeout.
    func acquire() async -> Held? {
        let fd = openFile()
        guard fd >= 0 else { return nil }
        let deadline = ContinuousClock.now + timeout
        var waited = false
        while !take(fd) {
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                close(fd)
                return nil
            }
            waited = true
            try? await Task.sleep(for: .milliseconds(100))
        }
        return Held(lock: self, waited: waited)
    }

    /// Joins the hold just swap already has, or takes the file's lock with `fd`.
    private func take(_ fd: Int32) -> Bool {
        hold.withLock { hold in
            if hold.users > 0 {
                close(fd)
            } else {
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return false }
                hold.fd = fd
            }
            hold.users += 1
            return true
        }
    }

    private func release() {
        hold.withLock { hold in
            hold.users -= 1
            if hold.users == 0 { close(hold.fd) }
        }
    }
}
