import Darwin
import Foundation

/// Only open in a private, trusted directory. Interrupted writes and corrupt
/// state are distinct from an empty first installation.
public struct Journal {
    public let directory: URL
    private var url: URL { directory.appendingPathComponent("attempt.json") }
    public init(directory: URL) throws {
        self.directory = directory
        if mkdir(directory.path, 0o700) != 0 && errno != EEXIST { throw POSIXError(.EACCES) }
        var st = stat()
        guard lstat(directory.path, &st) == 0, st.st_uid == geteuid(),
              st.st_mode & S_IFMT == S_IFDIR, st.st_mode & 0o077 == 0 else { throw POSIXError(.EPERM) }
    }
    public func load() throws -> Attempt? {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(.EIO)
        }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
              st.st_uid == geteuid(), st.st_mode & 0o077 == 0, st.st_size < 8192
        else { throw POSIXError(.EPERM) }
        let entry = try JSONDecoder().decode(Attempt.self, from: Data(contentsOf: url))
        guard entry.target.pid > 1, entry.owner > 0, entry.started.isFinite, entry.started >= 0,
              !entry.boot.isEmpty else { throw POSIXError(.EINVAL) }
        return entry
    }
    /// Only call when the same worker knows the syscall was never reached.
    /// A crash before this point leaves the conservative lock in place.
    public func undoUnsent(_ intent: Attempt, previous: Attempt?) throws {
        guard try load() == intent else { throw POSIXError(.EINVAL) }
        if let previous { try store(previous); return }
        guard unlink(url.path) == 0 else { throw POSIXError(.EIO) }
    }

    public func store(_ state: Attempt) throws {
        let data = try JSONEncoder().encode(state)
        let tmp = directory.appendingPathComponent(UUID().uuidString)
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        defer { close(fd); unlink(tmp.path) }
        let count = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard count == data.count, fsync(fd) == 0, rename(tmp.path, url.path) == 0 else {
            throw POSIXError(.EIO)
        }
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dir >= 0 else { throw POSIXError(.EIO) }
        defer { close(dir) }
        guard fsync(dir) == 0, try load() == state else { throw POSIXError(.EIO) }
    }
}
