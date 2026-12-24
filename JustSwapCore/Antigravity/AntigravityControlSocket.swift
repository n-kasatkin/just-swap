import Darwin
import Foundation

/// just swap's local control socket: one JSON line in, one out, for this macOS user alone.
public final class AntigravityControlSocket {
    private let url: URL
    private let source: any DispatchSourceRead

    public static var defaultURL: URL { SupervisorLock.defaultDirectory.appendingPathComponent("control.sock") }

    /// Throws when another running just swap answers there.
    public init(url: URL = AntigravityControlSocket.defaultURL, owner: uid_t = getuid(),
                answer: @escaping @Sendable (Data) async -> Data) throws {
        let fd = try Self.listen(at: url)
        let places = DispatchSemaphore(value: 8)
        self.url = url
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            while true {
                let peer = accept(fd, nil, nil)
                guard peer >= 0 else { return }
                var uid = uid_t.max, gid = gid_t.max
                guard getpeereid(peer, &uid, &gid) == 0, uid == owner, places.wait(timeout: .now()) == .success else {
                    close(peer)
                    continue
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    Self.serve(peer, answer) {
                        close(peer)
                        places.signal()
                    }
                }
            }
        }
        source.setCancelHandler { close(fd) }
        source.activate()
    }

    deinit { stop() }

    public func stop() {
        guard !source.isCancelled else { return }
        unlink(url.path)
        source.cancel()
    }

    private static func listen(at url: URL) throws -> Int32 {
        func failure(_ code: Int32 = errno) -> POSIXError { POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard chmod(directory.path, 0o700) == 0 else { throw failure() }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(url.path.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw failure(ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            path.withUnsafeBytes { bytes.copyMemory(from: $0) }
        }
        func with(_ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
        }

        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { throw failure() }
        let taken = with { connect(probe, $0, $1) } == 0
        close(probe)
        guard !taken else { throw failure(EADDRINUSE) }
        unlink(url.path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw failure() }
        // Nobody connects before `listen`, so the socket is never open with wider rights.
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              with({ bind(fd, $0, $1) }) == 0, chmod(url.path, 0o600) == 0, Darwin.listen(fd, 8) == 0 else {
            let error = failure()
            close(fd)
            throw error
        }
        return fd
    }

    /// A client has 5 s to send its whole line and 5 s to take the whole answer.
    private static func serve(_ peer: Int32, _ answer: @escaping @Sendable (Data) async -> Data,
                              end: @escaping @Sendable () -> Void) {
        _ = fcntl(peer, F_SETFL, O_NONBLOCK)
        _ = fcntl(peer, F_SETFD, FD_CLOEXEC)
        _ = fcntl(peer, F_SETNOSIGPIPE, 1)

        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = DispatchTime.now() + 5
        while !line.contains(0x0A), line.count < 65_536, ready(peer, POLLIN, by: deadline) {
            let count = read(peer, &buffer, buffer.count)
            guard count > 0 else { break }
            line.append(contentsOf: buffer[..<count])
        }
        line = line.prefix { $0 != 0x0A }
        guard !line.isEmpty else { return end() }
        Task { [line] in
            let reply = await answer(line) + Data("\n".utf8)
            DispatchQueue.global(qos: .userInitiated).async {
                var rest = reply[...]
                let deadline = DispatchTime.now() + 5
                while !rest.isEmpty, ready(peer, POLLOUT, by: deadline) {
                    let count = rest.withUnsafeBytes { write(peer, $0.baseAddress, $0.count) }
                    guard count > 0 else { break }
                    rest = rest.dropFirst(count)
                }
                end()
            }
        }
    }

    private static func ready(_ peer: Int32, _ event: Int32, by deadline: DispatchTime) -> Bool {
        var wait = pollfd(fd: peer, events: Int16(event), revents: 0)
        let now = DispatchTime.now()
        guard now < deadline else { return false }
        return poll(&wait, 1, Int32((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000)) > 0
    }
}
