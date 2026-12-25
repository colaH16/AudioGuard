import Darwin
import Foundation

public enum IncidentStoreError: Error { case unsafePath, invalidInput, unknownIncident, system(Int32) }

/// Private/ holds root-only records and raw samples. Diagnostics/<uid>/ holds redacted copies that
/// stay root-owned and are readable by that uid through an ACL. Published files are never read back.
/// All methods except capture must be called from one serial worker.
public final class IncidentStore {
    private struct IncidentRecord: Codable {
        let id: String, uid: uid_t, timestamp: Double, sequence: Int
        var status: String, count: Int, published: Bool
    }

    private static let retention: TimeInterval = 7 * 86_400
    private static let maxDumps = 5
    private static let maxSampleBytes = 32 << 20
    private static let safeModules: Set<String> = [
        "dyld", "libdispatch.dylib", "libobjc.A.dylib", "libc++.1.dylib", "libc++abi.dylib", "CoreFoundation",
        "Foundation", "CoreAudio", "AudioToolbox", "AudioToolboxCore", "AudioUnit", "AVFAudio", "caulk",
        "coreaudiod", "IOKit", "AppKit", "HIToolbox", "QuartzCore", "Accelerate", "vDSP", "Security"
    ]

    private let privateFD: Int32
    private let publicFD: Int32
    private let privatePath: String
    private let sampler = ProbeRunner()
    private var lastSequence = 0

    public init(base: URL) throws {
        let root = base.absoluteURL
        guard root.isFileURL, root.path.hasPrefix("/"), !root.pathComponents.contains("..") else {
            throw IncidentStoreError.unsafePath
        }
        try Self.checkAncestors(of: root)
        if mkdir(root.path, 0o755) != 0, errno != EEXIST { throw IncidentStoreError.system(errno) }
        let baseFD = try Self.openDirectory(AT_FDCWD, root.path)
        defer { close(baseFD) }
        try Self.requireEmptyACL(baseFD)
        privatePath = root.path + "/Private"
        let privateDir = try Self.openDirectory(baseFD, "Private", mode: 0o700, privateContents: true)
        do { publicFD = try Self.openDirectory(baseFD, "Diagnostics", mode: 0o711) } catch {
            close(privateDir)
            throw error
        }
        privateFD = privateDir
        let names = try Self.list(privateFD)
        for name in names where name.hasPrefix(".tmp-") || name.hasSuffix(".partial") {
            try Self.remove(privateFD, name)
        }
        if names.contains("sequence") {
            let data = try Self.readPrivate(privateFD, "sequence", limit: 64)
            lastSequence = Int(String(decoding: data, as: UTF8.self)) ?? 0
        }
        lastSequence = max(0, lastSequence, try loadRecords(names).map(\.sequence).max() ?? 0)
    }

    deinit { close(privateFD); close(publicFD) }

    public func begin(uid: uid_t, now: Date) throws -> String {
        let id = UUID().uuidString
        guard lastSequence < Int.max, now.timeIntervalSince1970.isFinite else {
            throw IncidentStoreError.invalidInput
        }
        let next = lastSequence + 1
        try Self.writeAtomic(privateFD, "sequence", Data(String(next).utf8), mode: 0o600)
        lastSequence = next
        try save(IncidentRecord(id: id, uid: uid, timestamp: now.timeIntervalSince1970, sequence: next,
                                status: "started", count: 0, published: false))
        return id
    }

    /// Blocks for at most about 6 seconds. The caller must already have verified pid.
    public func capture(id: String, uid: uid_t, pid: Int32, now: Date) -> Bool {
        guard pid > 1, (try? record(id, uid, now)) != nil,
              let service = ServiceIdentity.current(), service.pid == pid else { return false }
        if Self.exists(privateFD, id + ".sample") { return true }
        let partial = id + "." + UUID().uuidString + ".partial"
        defer { try? Self.remove(privateFD, partial) }
        guard sampler.sample(pid, to: privatePath + "/" + partial),
              ServiceIdentity.current() == service else { return false }

        let fd = openat(privateFD, partial, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_size > 0, info.st_size <= off_t(Self.maxSampleBytes),
              fchmod(fd, 0o600) == 0 else { return false }
        return renameat(privateFD, partial, privateFD, id + ".sample") == 0
    }

    public func publish(id: String, uid: uid_t, status: String, count: Int, now: Date) throws {
        guard count >= 0, status.range(of: #"\A[A-Za-z0-9_ .\-]{1,64}\z"#, options: .regularExpression) != nil else {
            throw IncidentStoreError.invalidInput
        }
        var entry = try record(id, uid, now)
        entry.status = status
        entry.count = count
        entry.published = true
        try save(entry)
        try publishFiles(entry)
    }

    public func prune(now: Date) throws {
        let names = try Self.list(privateFD)
        let cutoff = now.timeIntervalSince1970 - Self.retention
        let live = try loadRecords(names).filter { $0.timestamp > cutoff }
        let liveIDs = Set(live.map(\.id))
        let present = Set(names)
        let dumps = live.filter { present.contains($0.id + ".sample") }.sorted { $0.sequence > $1.sequence }
        let kept = Set(dumps.prefix(Self.maxDumps).map(\.id))
        func keep(_ name: String, dumpSuffix: String) -> Bool {
            if name.hasSuffix(".json") { return liveIDs.contains(String(name.dropLast(5))) }
            return name.hasSuffix(dumpSuffix) && kept.contains(String(name.dropLast(dumpSuffix.count)))
        }
        // Remove public copies first so an interrupted prune can be retried from the private records.
        for directory in try Self.list(publicFD) where uid_t(directory) != nil {
            let fd = try Self.openDirectory(publicFD, directory)
            defer { close(fd) }
            for name in try Self.list(fd) where !keep(name, dumpSuffix: ".txt") { try Self.remove(fd, name) }
        }
        for name in names where name != "sequence" && !name.hasSuffix(".partial") && !keep(name, dumpSuffix: ".sample") {
            try Self.remove(privateFD, name)
        }
        for entry in dumps.dropFirst(Self.maxDumps) where entry.published { try publishFiles(entry) }
    }

    // MARK: Records

    private func record(_ id: String, _ uid: uid_t, _ now: Date) throws -> IncidentRecord {
        guard UUID(uuidString: id)?.uuidString == id else { throw IncidentStoreError.invalidInput }
        let data = try Self.readPrivate(privateFD, id + ".json", limit: 65_536)
        guard let entry = try? JSONDecoder().decode(IncidentRecord.self, from: data), entry.id == id, entry.uid == uid,
              now.timeIntervalSince1970 - entry.timestamp < Self.retention else { throw IncidentStoreError.unknownIncident }
        return entry
    }

    private func loadRecords(_ names: [String]) throws -> [IncidentRecord] {
        try names.filter { $0.hasSuffix(".json") }.compactMap { name in
            let data = try Self.readPrivate(privateFD, name, limit: 65_536)
            guard let entry = try? JSONDecoder().decode(IncidentRecord.self, from: data) else { return nil }
            return entry.id + ".json" == name ? entry : nil
        }
    }

    private func save(_ entry: IncidentRecord) throws {
        try Self.writeAtomic(privateFD, entry.id + ".json", try JSONEncoder().encode(entry), mode: 0o600)
    }

    private func publishFiles(_ entry: IncidentRecord) throws {
        let fd = try Self.openDirectory(publicFD, String(entry.uid), mode: 0o700, reader: entry.uid)
        defer { close(fd) }
        var captured = Self.exists(fd, entry.id + ".txt")
        if !captured, let raw = try? Self.readPrivate(privateFD, entry.id + ".sample", limit: Self.maxSampleBytes),
           let text = Self.redact(raw) {
            try Self.writeAtomic(fd, entry.id + ".txt", Data(text.utf8), mode: 0o400, reader: entry.uid)
            captured = true
        }
        let json: [String: Any] = ["id": entry.id, "timestamp": entry.timestamp, "sequence": entry.sequence,
                                   "status": entry.status, "count": entry.count, "captured": captured]
        let data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        try Self.writeAtomic(fd, entry.id + ".json", data, mode: 0o400, reader: entry.uid)
    }

    /// Rebuilds the call graph from allow-listed fields only; nothing else in the sample is copied.
    /// Output is capped at 50,000 lines and 8 MiB of UTF-8, counting every LF and the truncation footer.
    static func redact(_ data: Data) -> String? {
        let maxLines = 50_000, maxBytes = 8 * 1024 * 1024
        let footer = "[truncated]"
        let footerBytes = footer.utf8.count + 1
        let frame = #/^([ +!:|]*)([0-9]+) (.+?) +\(in ([^)]+)\)/#
        let thread = #/^[ +!:|]*[0-9]+ Thread_/#
        let symbolPattern = #"\A[A-Za-z_$~+\-\[][A-Za-z0-9_$:~<>,.*&()\[\] +\-]{0,199}\z"#
        var output: [String] = [], inGraph = false, threads = 0, frames = 0, bytes = 0
        String(decoding: data, as: UTF8.self).enumerateLines { line, stop in
            if line.hasPrefix("Call graph:") { inGraph = true; return }
            guard inGraph else { return }
            if line.hasPrefix("Total number in stack") {
                stop = true
                return
            }
            guard line.utf8.count <= 4_096 else { return }
            let rendered: String
            let isFrame: Bool
            if line.prefixMatch(of: thread) != nil {
                threads += 1
                rendered = "Thread \(threads)"
                isFrame = false
            } else if let match = line.prefixMatch(of: frame) {
                let module = String(match.4), symbol = String(match.3)
                let trusted = safeModules.contains(module) || module.range(
                    of: #"\Alibsystem_[a-z_]{1,32}\.dylib\z"#, options: .regularExpression) != nil
                let clean = trusted && symbol.range(of: symbolPattern, options: .regularExpression) != nil
                    && symbol.range(of: "[0-9]{6,}|0x", options: .regularExpression) == nil
                let indent = String(repeating: " ", count: min(match.1.count / 2, 64))
                rendered = "\(indent)\(match.2) \(clean ? symbol : "<redacted>") (\(trusted ? module : "other"))"
                isFrame = true
            } else {
                return
            }

            let lineBytes = rendered.utf8.count + 1
            if output.count >= maxLines || bytes + lineBytes > maxBytes {
                // Drop retained lines only as needed to fit the footer inside both limits.
                while output.count >= maxLines || bytes + footerBytes > maxBytes,
                      let removed = output.popLast() {
                    bytes -= removed.utf8.count + 1
                    // Frame lines start with a space or digit, never "Thread ".
                    if !removed.hasPrefix("Thread ") { frames -= 1 }
                }
                output.append(footer)
                stop = true
                return
            }
            output.append(rendered)
            bytes += lineBytes
            if isFrame { frames += 1 }
        }
        return frames > 0 ? output.joined(separator: "\n") + "\n" : nil
    }

    // MARK: Descriptor-relative file access

    private static func checkAncestors(of url: URL) throws {
        var parent = url
        repeat {
            parent = parent.deletingLastPathComponent()
            let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw IncidentStoreError.system(errno) }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == 0 || info.st_uid == geteuid() else { throw IncidentStoreError.unsafePath }
            if info.st_mode & 0o022 != 0 {
                // A non-root test store may live beneath the system's sticky temporary directory.
                guard geteuid() != 0, info.st_uid == 0, info.st_mode & S_ISVTX != 0 else {
                    throw IncidentStoreError.unsafePath
                }
            }
            try requireSafeAncestorACL(fd)
        } while parent.path != "/"
    }

    public static func requireSafeAncestorACL(_ fd: Int32) throws {
        guard let acl = acl_get_fd(fd) else {
            guard errno == ENOENT else { throw IncidentStoreError.system(errno) }
            return
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let mutation: [acl_perm_t] = [
            ACL_ADD_FILE, ACL_APPEND_DATA, ACL_DELETE_CHILD, ACL_DELETE, ACL_WRITE_ATTRIBUTES,
            ACL_WRITE_EXTATTRIBUTES, ACL_WRITE_SECURITY, ACL_CHANGE_OWNER
        ]
        var entry: acl_entry_t?
        var index = Int32(ACL_FIRST_ENTRY.rawValue)
        while acl_get_entry(acl, index, &entry) == 0 {
            index = Int32(ACL_NEXT_ENTRY.rawValue)
            var tag = ACL_UNDEFINED_TAG
            guard let entry, acl_get_tag_type(entry, &tag) == 0 else {
                throw IncidentStoreError.unsafePath
            }
            if tag == ACL_EXTENDED_ALLOW {
                var permissions: acl_permset_t?
                guard acl_get_permset(entry, &permissions) == 0, let permissions,
                      mutation.allSatisfy({ acl_get_perm_np(permissions, $0) == 0 }) else {
                    throw IncidentStoreError.unsafePath
                }
            }
        }
    }

    private static func openDirectory(_ parent: Int32, _ name: String, mode: mode_t? = nil,
                                      reader: uid_t? = nil, privateContents: Bool = false) throws -> Int32 {
        if mode != nil, mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw IncidentStoreError.system(errno) }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw IncidentStoreError.system(errno) }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
                  info.st_mode & 0o022 == 0 else { throw IncidentStoreError.unsafePath }
            if privateContents {
                guard info.st_mode & 0o077 == 0 else { throw IncidentStoreError.unsafePath }
                try requireEmptyACL(fd)
            }
            if let mode {
                guard fchmod(fd, mode) == 0 else { throw IncidentStoreError.system(errno) }
                try setACL(fd, reader: reader, directory: true)
            }
            return fd
        } catch { close(fd); throw error }
    }

    private static func readPrivate(_ dir: Int32, _ name: String, limit: Int) throws -> Data {
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw IncidentStoreError.system(errno) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o077 == 0, info.st_size <= off_t(limit) else { throw IncidentStoreError.unsafePath }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw IncidentStoreError.unsafePath }
        return data
    }

    private static func writeAtomic(_ dir: Int32, _ name: String, _ data: Data, mode: mode_t, reader: uid_t? = nil) throws {
        let temporary = ".tmp-" + UUID().uuidString
        let fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw IncidentStoreError.system(errno) }
        defer { close(fd) }
        do {
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
            try setACL(fd, reader: reader, directory: false)
            guard fchmod(fd, mode) == 0, fsync(fd) == 0, renameat(dir, temporary, dir, name) == 0 else {
                throw IncidentStoreError.system(errno)
            }
        } catch { unlinkat(dir, temporary, 0); throw error }
    }

    private static func exists(_ dir: Int32, _ name: String) -> Bool {
        var info = stat()
        return fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    private static func remove(_ dir: Int32, _ name: String) throws {
        if unlinkat(dir, name, 0) != 0, errno != ENOENT { throw IncidentStoreError.system(errno) }
    }

    private static func list(_ dir: Int32) throws -> [String] {
        let fd = openat(dir, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw IncidentStoreError.system(errno) }
        guard let stream = fdopendir(fd) else { close(fd); throw IncidentStoreError.system(errno) }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 1_024) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }

    private static func requireEmptyACL(_ fd: Int32) throws {
        guard let acl = acl_get_fd(fd) else {
            guard errno == ENOENT else { throw IncidentStoreError.system(errno) }
            return
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        if acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == 0 {
            throw IncidentStoreError.unsafePath
        }
    }

    /// Replaces the ACL on a file we own: read-only access for reader, or no entries when reader is nil.
    private static func setACL(_ fd: Int32, reader: uid_t?, directory: Bool) throws {
        var acl: acl_t? = acl_init(1)
        defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
        guard acl != nil else { throw IncidentStoreError.system(errno) }
        if let reader, reader != geteuid() {
            typealias UUIDLookup = @convention(c) (uid_t, UnsafeMutablePointer<UInt8>) -> Int32
            var entry: acl_entry_t?, permissions: acl_permset_t?
            var uuid = [UInt8](repeating: 0, count: 16)
            guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "mbr_uid_to_uuid"),
                  unsafeBitCast(address, to: UUIDLookup.self)(reader, &uuid) == 0,
                  acl_create_entry(&acl, &entry) == 0, let item = entry,
                  acl_set_tag_type(item, ACL_EXTENDED_ALLOW) == 0, acl_set_qualifier(item, &uuid) == 0,
                  acl_get_permset(item, &permissions) == 0, let set = permissions,
                  acl_add_perm(set, ACL_READ_DATA) == 0, acl_add_perm(set, ACL_READ_ATTRIBUTES) == 0,
                  !directory || acl_add_perm(set, ACL_EXECUTE) == 0,
                  acl_set_permset(item, set) == 0 else { throw IncidentStoreError.system(errno) }
        }
        guard acl_set_fd(fd, acl) == 0 else { throw IncidentStoreError.system(errno) }
    }
}
