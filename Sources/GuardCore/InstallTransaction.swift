import Foundation
import Darwin

package struct InstallError: Error, CustomStringConvertible {
    package let description: String
    package init(_ description: String) { self.description = description }
}

package protocol LaunchControl {
    func isLoaded(_ label: String) throws -> Bool
    func bootstrap(_ plist: String) throws
    /// Returns once the job is gone; an already absent job is not an error.
    func bootout(_ label: String) throws
}

/// Paths are trusted only after every ancestor is proven unwritable by other users.
package struct InstallTransaction {
    private static let legacyLabel = "app.cola16.AudioGuard.service"
    private static let installer = (name: "GuardInstaller", id: Bridge.installerIdentifier)
    private static let payload = [
        (name: "GuardService", id: Bridge.service), (name: "GuardProbe", id: Bridge.probeIdentifier)
    ]
    private let stage, directory, plist: String
    private let owner: uid_t
    private let group: gid_t
    private let launchd: any LaunchControl
    private let verify: (String, String) -> Bool
    private let requireSafeACL: (Int32) throws -> Void
    private var newDirectory: String { directory + ".new" }
    private var newPlist: String { plist + ".new" }

    package init(stage: String, directory: String, plist: String, owner: uid_t, group: gid_t,
                 launchd: any LaunchControl, verify: @escaping (String, String) -> Bool,
                 requireSafeACL: @escaping (Int32) throws -> Void) {
        self.stage = stage; self.directory = directory; self.plist = plist
        self.owner = owner; self.group = group; self.launchd = launchd
        self.verify = verify; self.requireSafeACL = requireSafeACL
    }

    package func install() throws {
        try validateStage([Self.installer] + Self.payload)
        try serialized {
            try require(!launchd.isLoaded(Self.legacyLabel), "Old service \(Self.legacyLabel) is active")
            try recoverAndValidate()
            // Preparation failures leave a healthy existing installation untouched.
            do { try prepare() } catch {
                try? discardNew()
                throw error
            }
            try commit()
            // The new service is live; the next run retries any incomplete cleanup.
            try? discard(newDirectory)
        }
    }

    package func remove() throws {
        try validateStage([Self.installer])
        try serialized {
            try recoverAndValidate()
            try stop()
            try unlinkFile(plist)
            // Remove the whole live directory from its active name before
            // unlinking children. A later transaction can finish a partial cleanup.
            if try exists(directory) { try move(directory, newDirectory) }
            try discard(newDirectory)
        }
    }

    private func commit() throws {
        let wasLoaded = try launchd.isLoaded(HelperLayout.label)
        let updating = try exists(directory)
        var placedNew = false, placedPlist = false
        try stop()
        do {
            // One atomic exchange leaves a complete payload at the live
            // path even if the machine loses power during an update.
            try move(newDirectory, directory, exchange: updating)
            placedNew = true
            if try !exists(plist) { try move(newPlist, plist); placedPlist = true }
            try validateInstalled()
            try launchd.bootstrap(plist)
            try require(launchd.isLoaded(HelperLayout.label), "Service did not load")
        } catch {
            // Never replace binaries under a job that failed to stop.
            try stop()
            if placedPlist { try unlinkFile(plist) }
            if placedNew { try move(directory, newDirectory, exchange: updating) }
            try discardNew()
            if wasLoaded {
                try validateInstalled()
                try launchd.bootstrap(plist)
                try require(launchd.isLoaded(HelperLayout.label), "Previous service did not reload")
            }
            throw error
        }
    }

    private func prepare() throws {
        try posix(mkdir(newDirectory, 0o700), "create \(newDirectory)")
        for item in Self.payload {
            try withItem(stage + "/" + item.name, directory: false) { source, _ in
                try create(newDirectory + "/" + item.name, mode: 0o755) { target in
                    try posix(fcopyfile(source, target, nil, copyfile_flags_t(COPYFILE_DATA)), "copy \(item.name)")
                }
            }
        }
        try posix(chown(newDirectory, owner, group), "chown \(newDirectory)")
        try posix(chmod(newDirectory, 0o755), "chmod \(newDirectory)")
        try validateDirectory(newDirectory, signed: true)
        guard try !exists(plist) else { return } // Already validated as identical.
        let data = try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
        try create(newPlist, mode: 0o644) { target in
            try FileHandle(fileDescriptor: target, closeOnDealloc: false).write(contentsOf: data)
        }
    }

    private var job: [String: Any] {
        ["Label": HelperLayout.label, "Program": directory + "/GuardService",
         "MachServices": [HelperLayout.label: true]]
    }

    private func serialized(_ body: () throws -> Void) throws {
        try requireSafeAncestors(of: plist)
        let parent = (directory as NSString).deletingLastPathComponent
        try requireSafeAncestors(of: parent)
        if try !exists(parent) {
            try posix(mkdir(parent, 0o755), "create \(parent)")
            try posix(chown(parent, owner, group), "chown \(parent)")
            try posix(chmod(parent, 0o1755), "chmod \(parent)")
        }
        try requireSafeAncestors(of: directory)
        // A private persistent lock file prevents unprivileged users from holding the lock.
        let path = directory + ".lock"
        let fd = try posix(open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY, 0o600), "open \(path)")
        defer { close(fd) }
        _ = try inspect(fd, path, directory: false)
        try posix(fchmod(fd, 0o600), "chmod \(path)")
        try posix(flock(fd, LOCK_EX | LOCK_NB), "acquire installer lock")
        try body()
    }

    private func recoverAndValidate() throws {
        try validateInstalled()
        if try launchd.isLoaded(HelperLayout.label) {
            try require(exists(plist) && exists(directory), "Unexpected loaded service")
        }
        try discardNew()
    }

    private func validateStage(_ items: [(name: String, id: String)]) throws {
        try require(getuid() == owner && geteuid() == owner, "Must run as uid \(owner)")
        try requireSafeAncestors(of: stage)
        try withItem(stage, directory: true) { _, info in
            try require(info.st_mode & 0o7777 == 0o700, "Staging directory must have mode 0700")
        }
        for item in items { try validateFile(stage + "/" + item.name, id: item.id) }
    }

    private func validateInstalled() throws {
        if try exists(directory) { try validateDirectory(directory, signed: true) }
        guard try exists(plist) else { return }
        try withItem(plist, directory: false) { fd, info in
            try require(info.st_size > 0 && info.st_size < 65_536, "Invalid plist size")
            let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 65_536) ?? Data()
            let found = try PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary
            try require(found?.isEqual(to: job) == true, "Unrecognized launchd plist at \(plist)")
        }
    }

    private func validateDirectory(_ path: String, signed: Bool) throws {
        try withItem(path, directory: true) { _, _ in }
        let names = try FileManager.default.contentsOfDirectory(atPath: path)
        if signed {
            try require(names.count == Self.payload.count, "Incomplete helper installation")
        }
        for name in names {
            guard let item = Self.payload.first(where: { $0.name == name }) else {
                throw InstallError("Unrecognized item \(path)/\(name)")
            }
            try validateFile(path + "/" + name, id: signed ? item.id : nil)
        }
    }

    private func validateFile(_ path: String, id: String?) throws {
        try withItem(path, directory: false) { _, _ in }
        if let id { try require(verify(path, id), "Untrusted signature: \(path)") }
    }

    private func stop() throws {
        if try launchd.isLoaded(HelperLayout.label) { try launchd.bootout(HelperLayout.label) }
        try require(!launchd.isLoaded(HelperLayout.label), "Service is still active")
    }

    private func discardNew() throws {
        try discard(newDirectory)
        try unlinkFile(newPlist)
    }

    /// Deletes only known payload names; anything unexpected aborts before deletion.
    private func discard(_ path: String) throws {
        guard try exists(path) else { return }
        try validateDirectory(path, signed: false)
        for item in Self.payload { try unlinkFile(path + "/" + item.name) }
        try posix(rmdir(path), "remove \(path)")
    }

    private func unlinkFile(_ path: String) throws {
        guard try exists(path) else { return }
        try validateFile(path, id: nil)
        try posix(unlink(path), "remove \(path)")
    }

    private func move(_ source: String, _ target: String, exchange: Bool = false) throws {
        try posix(renamex_np(source, target, UInt32(exchange ? RENAME_SWAP : RENAME_EXCL)), "move \(source)")
    }

    private func create(_ path: String, mode: mode_t, _ body: (Int32) throws -> Void) throws {
        let fd = try posix(open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600), "create \(path)")
        defer { close(fd) }
        try body(fd)
        try posix(fchown(fd, owner, group), "chown \(path)")
        try posix(fchmod(fd, mode), "chmod \(path)")
        try posix(fsync(fd), "sync \(path)")
        _ = try inspect(fd, path, directory: false)
    }

    private func withItem(_ path: String, directory: Bool, _ body: (Int32, stat) throws -> Void) throws {
        let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY | (directory ? O_DIRECTORY : 0)
        let fd = try posix(open(path, flags), "open \(path)")
        defer { close(fd) }
        try body(fd, inspect(fd, path, directory: directory))
    }

    private func inspect(_ fd: Int32, _ path: String, directory: Bool) throws -> stat {
        var info = stat()
        try posix(fstat(fd, &info), "inspect \(path)")
        try require(info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG), "Wrong file type: \(path)")
        try require(info.st_uid == owner && info.st_gid == group, "Wrong owner: \(path)")
        try require(info.st_mode & (directory ? 0o022 : 0o7022) == 0, "Unsafe mode: \(path)")
        try require(directory || info.st_nlink == 1, "Hard-linked file: \(path)")
        try requireSafeACL(fd)
        return info
    }

    private func requireSafeAncestors(of path: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        try require(path.hasPrefix("/") && parts.allSatisfy { !["", ".", ".."].contains($0) }, "Unsafe path: \(path)")
        for count in 0..<parts.count {
            let ancestor = "/" + parts.prefix(count).joined(separator: "/")
            let fd = try posix(open(ancestor, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY), "open \(ancestor)")
            defer { close(fd) }
            var info = stat()
            try posix(fstat(fd, &info), "inspect \(ancestor)")
            // Only non-root test fixtures may be inside a sticky system temp directory.
            try require((info.st_uid == 0 || info.st_uid == owner)
                && (info.st_mode & 0o022 == 0 || (owner != 0 && info.st_uid == 0 && info.st_mode & 0o1000 != 0)), "Unsafe ancestor: \(ancestor)")
            try requireSafeACL(fd)
        }
    }

    private func exists(_ path: String) throws -> Bool {
        var info = stat()
        if lstat(path, &info) == 0 { return true }
        let code = errno
        try require(code == ENOENT, "Cannot inspect \(path): \(String(cString: strerror(code)))")
        return false
    }

    private func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        guard condition else { throw InstallError(message()) }
    }

    @discardableResult
    private func posix(_ result: Int32, _ operation: @autoclosure () -> String) throws -> Int32 {
        let code = errno
        guard result >= 0 else { throw InstallError("Cannot \(operation()): \(String(cString: strerror(code)))") }
        return result
    }
}
