import Foundation
import Darwin
import GuardCore

struct SystemLaunchd: LaunchControl {
    private func run(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.environment = [:]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit else { throw InstallError("launchctl was killed") }
        return process.terminationStatus
    }

    func isLoaded(_ label: String) throws -> Bool {
        let status = try run(["print", "system/" + label])
        if status == 0 { return true }
        if status == 113 { return false } // Service not found.
        throw InstallError("launchctl print failed (\(status))")
    }

    func bootstrap(_ plist: String) throws {
        let status = try run(["bootstrap", "system", plist])
        guard status == 0 else { throw InstallError("launchctl bootstrap failed (\(status))") }
    }

    func bootout(_ label: String) throws {
        let status = try run(["bootout", "system/" + label])
        for _ in 0..<50 {
            if try !isLoaded(label) { return }
            usleep(100_000)
        }
        throw InstallError("launchctl bootout did not stop \(label) (\(status))")
    }
}

func stagingDirectory() throws -> String {
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(getpid(), &buffer, UInt32(buffer.count)) > 0 else {
        throw InstallError("Cannot determine executable path")
    }
    let path = String(cString: buffer) as NSString
    let stage = path.deletingLastPathComponent
    guard path.lastPathComponent == "GuardInstaller",
          stage.hasPrefix("/private/var/root/AudioGuard."),
          (stage as NSString).deletingLastPathComponent == "/private/var/root" else {
        throw InstallError("GuardInstaller must run from a private root staging directory")
    }
    return stage
}

do {
    guard getuid() == 0, geteuid() == 0 else { throw InstallError("GuardInstaller must run as root") }
    guard CommandLine.arguments.count == 2, ["install", "remove"].contains(CommandLine.arguments[1]) else {
        throw InstallError("Usage: GuardInstaller install|remove")
    }
    umask(0o077)
    // An interrupted terminal must not abandon a transaction halfway through.
    for number in [SIGINT, SIGTERM, SIGHUP, SIGPIPE] { signal(number, SIG_IGN) }
    let transaction = InstallTransaction(
        stage: try stagingDirectory(), directory: HelperLayout.directory, plist: HelperLayout.plist,
        owner: 0, group: 0, launchd: SystemLaunchd(),
        verify: { HelperLayout.verified($0, identifier: $1) },
        requireSafeACL: { try IncidentStore.requireSafeAncestorACL($0) })
    if CommandLine.arguments[1] == "install" { try transaction.install() } else { try transaction.remove() }
} catch {
    try? FileHandle.standardError.write(contentsOf: Data("GuardInstaller: \(error)\n".utf8))
    exit(1)
}
