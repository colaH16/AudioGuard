import Foundation
import GuardCore

enum HelperAuthorization {
    /// Invoked only after an explicit confirmation in the menu. Never run at
    /// startup, on reconnect, or from a Homebrew lifecycle hook.
    @MainActor static func run(_ action: String, completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = perform(action)
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func perform(_ action: String) -> Bool {
        let app = Bundle.main
        guard let operation = HelperBootstrap.Action(rawValue: action),
              let team = Bridge.teamID(), let executable = app.executableURL,
              HelperLayout.verified(app.bundlePath, identifier: Bridge.client) else { return false }
        let hashes = Dictionary(uniqueKeysWithValues: HelperBootstrap.components.map {
            ($0, app.infoDictionary?[$0 + "SHA256"] as? String ?? "")
        })
        guard let command = HelperBootstrap.command(action: operation,
                bin: executable.deletingLastPathComponent().path, uid: getuid(), team: team,
                hashes: hashes) else { return false }

        // Pass the command as a value, never interpolate it into AppleScript.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", """
            on run argv
                do shell script (item 1 of argv) with administrator privileges
            end run
            """, command]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationReason == .exit && process.terminationStatus == 0
    }
}
