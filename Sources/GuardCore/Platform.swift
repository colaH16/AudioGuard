import Darwin
import Foundation
import IOKit
import SystemConfiguration

public struct ServiceIdentity: Codable, Equatable, Sendable {
    public let pid: Int32
    public let start: UInt64

    public init(pid: Int32, start: UInt64) {
        self.pid = pid
        self.start = start
    }

    public static func current() -> ServiceIdentity? {
        guard let account = getpwnam("_coreaudiod") else { return nil }
        let uid = account.pointee.pw_uid
        guard uid != 0, let first = findService(uid: uid), findService(uid: uid) == first else {
            return nil
        }
        return first
    }

    private static func findService(uid: uid_t) -> ServiceIdentity? {
        let filter = UInt32(PROC_UID_ONLY)
        let stride = MemoryLayout<pid_t>.stride
        let estimate = Int(proc_listpids(filter, uid, nil, 0))
        guard estimate > 0, estimate <= Int(Int32.max) - 32 * stride else { return nil }

        var pids = [pid_t](repeating: 0, count: estimate / stride + 32)
        let size = pids.withUnsafeMutableBytes { buffer in
            Int(proc_listpids(filter, uid, buffer.baseAddress, Int32(buffer.count)))
        }
        guard size > 0, size < pids.count * stride, size.isMultiple(of: stride) else {
            return nil
        }

        var service: ServiceIdentity?
        for pid in pids.prefix(size / stride) where pid > 1 {

            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            let length = path.withUnsafeMutableBytes { buffer in
                proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
            }
            guard length > 0, path.contains(0) else {
                return nil
            }
            guard String(cString: path) == "/usr/sbin/coreaudiod" else { continue }
            guard service == nil, let before = processIdentity(pid: pid, uid: uid) else { return nil }
            service = before
        }
        return service
    }

    private static func processIdentity(pid: pid_t, uid: uid_t) -> ServiceIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid), info.pbi_ppid == 1,
              info.pbi_uid == uid, info.pbi_ruid == uid, info.pbi_svuid == uid,
              info.pbi_start_tvsec > 0, info.pbi_start_tvusec < 1_000_000 else { return nil }
        let (seconds, overflow) = info.pbi_start_tvsec.multipliedReportingOverflow(by: 1_000_000)
        guard !overflow, seconds <= UInt64.max - info.pbi_start_tvusec else { return nil }
        return ServiceIdentity(pid: pid, start: seconds + info.pbi_start_tvusec)
    }
}

public enum PlatformState {
    public static func consoleUID() -> uid_t? {
        var uid: uid_t = 0
        guard let user = SCDynamicStoreCopyConsoleUser(nil, &uid, nil),
              (user as String) != "loginwindow", uid > 0, uid != uid_t.max else { return nil }
        return uid
    }

    public static func isUnlocked() -> Bool {
        guard let console = consoleUID() else { return false }
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }

        func property(_ key: CFString) -> CFTypeRef? {
            IORegistryEntryCreateCFProperty(root, key, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }

        // A system LaunchDaemon does not necessarily have a Quartz GUI session.
        guard property("IOConsoleLocked" as CFString) as? Bool == false,
              let sessions = property("IOConsoleUsers" as CFString) as? [[String: Any]],
              hasActiveSession(for: console, in: sessions) else { return false }
        return consoleUID() == console && property("IOConsoleLocked" as CFString) as? Bool == false
    }

    static func hasActiveSession(for uid: uid_t, in sessions: [[String: Any]]) -> Bool {
        let active = sessions.filter { $0["kCGSSessionOnConsoleKey"] as? Bool == true }
        guard active.count == 1, let session = active.first,
              let sessionUID = session["kCGSSessionUserIDKey"] as? NSNumber,
              sessionUID.uint64Value == UInt64(uid),
              session["kCGSessionLoginDoneKey"] as? Bool == true else { return false }
        if let locked = session["CGSSessionScreenIsLocked"] {
            return locked as? Bool == false
        }
        return true
    }

    public static func hardwareChangeStamp() -> UInt64? {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS,
              iterator != 0 else { return nil }
        defer { IOObjectRelease(iterator) }

        var devices = [UInt64]()
        while true {
            let device = IOIteratorNext(iterator)
            if device == 0 { break }
            defer { IOObjectRelease(device) }
            var entryID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(device, &entryID) == KERN_SUCCESS else { return nil }
            devices.append(entryID)
        }
        guard IOIteratorIsValid(iterator) != 0 else { return nil }

        // Registry entry IDs change when USB devices are removed or reattached.
        return devices.sorted().reduce(14_695_981_039_346_656_037) { (stamp, entryID) in
            (stamp ^ entryID) &* 1_099_511_628_211
        }
    }
}
