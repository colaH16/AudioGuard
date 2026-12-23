import Foundation
import GuardCore
import Security

/// Refuse to execute child code out of a movable development tree or an
/// ad-hoc signed bundle. This gate is independent of the XPC peer check.
enum Installation {
    static let bin = "/Applications/AudioGuard.app/Contents/MacOS"
    static func trusted() -> Bool {
        guard getuid() == 0, geteuid() == 0,
              URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path == bin + "/GuardService",
              Bridge.probe.path == bin + "/GuardProbe",
              let rule = Bridge.requirement(for: Bridge.client + ".probe") else { return false }
        for path in ["/Applications/AudioGuard.app", "/Applications/AudioGuard.app/Contents", bin, bin + "/GuardService", bin + "/GuardProbe"] {
            var st = stat()
            let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
            let fd = open(normalized, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            guard fstat(fd, &st) == 0, st.st_uid == 0, st.st_mode & 0o022 == 0,
                  st.st_mode & S_IFMT == (path.hasPrefix(bin + "/") ? S_IFREG : S_IFDIR),
                  (try? IncidentStore.requireSafeAncestorACL(fd)) != nil else { return false }
        }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecStaticCodeCreateWithPath(Bridge.probe as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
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
