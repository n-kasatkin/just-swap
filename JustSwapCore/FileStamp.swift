import Darwin
import Foundation

/// Tells whether a file changed without opening it.
public struct FileStamp: Equatable, Sendable {
    public let file: UInt64
    public let size: UInt64
    public let modified: Date

    public init?(_ path: String) {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        file = info.st_ino
        size = UInt64(info.st_size)
        modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
    }
}
