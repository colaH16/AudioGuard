import Foundation
import Security

/// Single purpose XPC interface. Server chooses the console user, executable,
/// target, diagnostic paths, timeout and restart budget.
@objc(AGRecoveryService) public protocol RecoveryService {
    func heartbeat(automatic: Bool, diagnostic: Bool, generation: String,
                   reply: @escaping (String, String, String, Bool, Bool) -> Void)
    func suspend()
}

public enum Bridge {
    public static let client = "app.cola16.AudioGuard"
    public static let service = client + ".service"
    public static let root = URL(fileURLWithPath: "/Library/Application Support/AudioGuard", isDirectory: true)
    public static let probe = URL(fileURLWithPath: CommandLine.arguments[0])
        .standardizedFileURL.deletingLastPathComponent().appendingPathComponent("GuardProbe")
    public static var now: Double { ProcessInfo.processInfo.systemUptime }

    /// Teamless and ad-hoc processes cannot opt into privileged IPC.
    public static func requirement(for peer: String) -> String? {
        var code: SecCode?
        var binary: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &binary) == errSecSuccess, let binary,
              SecCodeCopySigningInformation(binary, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else { return nil }
        return "anchor apple generic and identifier \"\(peer)\" and certificate leaf[subject.OU] = \"\(team)\""
    }
}
