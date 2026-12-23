import Foundation
import GuardCore
import Darwin

/// This gate is independent of the XPC peer check. Check each component from
/// its already opened parent so a symlink at any ancestor cannot be traversed.
enum Installation {
    static func trusted() -> Bool {
        guard getuid() == 0, geteuid() == 0,
              runningPath() == HelperLayout.servicePath,
              Bridge.probe.path == HelperLayout.probePath,
              trustedFile(HelperLayout.plist, executable: false),
              trustedFile(HelperLayout.servicePath, executable: true),
              trustedFile(HelperLayout.probePath, executable: true) else { return false }
        return HelperLayout.verified(HelperLayout.servicePath, identifier: Bridge.service)
            && HelperLayout.verified(HelperLayout.probePath, identifier: Bridge.probeIdentifier)
    }

    private static func runningPath() -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let count = path.withUnsafeMutableBytes { buffer in
            proc_pidpath(getpid(), buffer.baseAddress, UInt32(buffer.count))
        }
        guard count > 0, path.contains(0) else { return nil }
        return String(validatingUTF8: path)
    }

    private static func trustedFile(_ path: String, executable: Bool) -> Bool {
        let components = path.split(separator: "/")
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard safe(fd, directory: true, executable: false) else { return false }

        for (index, name) in components.enumerated() {
            let directory = index < components.count - 1
            let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (directory ? O_DIRECTORY : 0)
            let next = openat(fd, String(name), flags)
            guard next >= 0 else { return false }
            close(fd)
            fd = next
            guard safe(fd, directory: directory, executable: !directory && executable) else { return false }
        }
        return true
    }

    private static func safe(_ fd: Int32, directory: Bool, executable: Bool) -> Bool {
        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_uid == 0, info.st_mode & 0o022 == 0,
              info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || (info.st_nlink == 1 && info.st_mode & 0o7000 == 0),
              !executable || (info.st_mode & 0o100 != 0),
              (try? IncidentStore.requireSafeAncestorACL(fd)) != nil else { return false }
        return true
    }
}

func bootIdentity() -> String? {
    var bytes = [CChar](repeating: 0, count: 64)
    var size = bytes.count
    guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0,
          let id = UUID(uuidString: String(cString: bytes)) else { return nil }
    return id.uuidString
}

guard Installation.trusted(), let boot = bootIdentity() else { exit(77) }
let server = Server()
let listener = NSXPCListener(machServiceName: Bridge.service)
listener.delegate = server
do {
    let store = try IncidentStore(base: Bridge.root)
    let journal = try Journal(directory: Bridge.root.appendingPathComponent("State"))
    let monitor = try Monitor(sessions: server.sessions, journal: journal, store: store, boot: boot)
    listener.resume()
    monitor.run()
    dispatchMain()
} catch {
    // Unknown or malformed persistent state must never arm a fresh monitor.
    exit(78)
}
