import Darwin
import Foundation

enum UsageStore {
    static func update(
        in directory: URL? = UsageSnapshot.directory, _ update: (inout UsageSnapshot) -> Void
    ) throws -> UsageSnapshot {
        try withLock("usage.lock", in: directory) { directory in
            let saved = UsageSnapshot.load(in: directory)
            var snapshot = saved ?? UsageSnapshot()
            update(&snapshot)
            if snapshot != saved { try snapshot.save(in: directory) }
            return snapshot
        }
    }

    static func withLock<T>(
        _ name: String, in directory: URL? = UsageSnapshot.directory, _ work: (URL) throws -> T
    ) throws -> T {
        guard let directory else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let fd = open(directory.appending(path: name).path, O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_RDWR, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) == -1 {
            guard errno == EINTR else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        return try work(directory)
    }
}
