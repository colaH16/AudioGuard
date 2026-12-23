import Foundation
import Security

/// Single purpose XPC interface. Server chooses the console user, executable,
/// target, diagnostic paths, timeout and restart budget.
@objc(AGRecoveryService) public protocol RecoveryService {
    func negotiate(version: Int, reply: @escaping (Bool) -> Void)
    func heartbeat(automatic: Bool, diagnostic: Bool, generation: String,
                   reply: @escaping (String, String, String, Bool, Bool) -> Void)
    func suspend()
}

public enum Bridge {
    public static let client = "app.cola16.AudioGuard"
    public static let service = HelperLayout.label
    public static let probeIdentifier = client + ".probe"
    public static let installerIdentifier = client + ".installer"
    public static let protocolVersion = 1
    public static let root = URL(fileURLWithPath: "/Library/Application Support/AudioGuard", isDirectory: true)
    public static let probe = URL(fileURLWithPath: CommandLine.arguments[0])
        .standardizedFileURL.deletingLastPathComponent().appendingPathComponent("GuardProbe")
    public static var now: Double { ProcessInfo.processInfo.systemUptime }

    // Developer ID Application certificate and its Apple Developer ID CA.
    private static let developerID =
        "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists" +
        " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

    private static let signedTeam: String? = {
        var code: SecCode?
        var binary: SecStaticCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(developerID as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &binary) == errSecSuccess, let binary,
              let info = HelperLayout.hardenedSigningInformation(binary),
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String, validTeam(team) else { return nil }
        return team
    }()

    package static func teamID() -> String? { signedTeam }

    /// Teamless, development-signed and ad-hoc processes cannot opt into privileged IPC.
    public static func requirement(for peer: String) -> String? {
        guard let team = teamID() else { return nil }
        return requirement(for: peer, team: team)
    }

    package static func requirement(for peer: String, team: String) -> String? {
        guard validTeam(team), !peer.isEmpty, peer.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) ||
            $0 == 45 || $0 == 46
        }) else { return nil }
        return "\(developerID) and identifier \"\(peer)\" and certificate leaf[subject.OU] = \"\(team)\""
    }

    private static func validTeam(_ team: String) -> Bool {
        team.utf8.count == 10 && team.utf8.allSatisfy { (65...90).contains($0) || (48...57).contains($0) }
    }
}

/// A handshake belongs to one live connection. A rejected version or invalidated
/// peer cannot acquire a lease by retrying on that connection.
package struct ConnectionHandshake {
    private enum State { case pending, compatible, revoked }

    private var state: State = .pending

    package init() {}

    package mutating func negotiate(version: Int, eligible: Bool) -> Bool {
        guard state != .revoked, eligible, version == Bridge.protocolVersion else {
            revoke()
            return false
        }
        state = .compatible
        return true
    }

    package mutating func authorize(eligible: Bool) -> Bool {
        guard state == .compatible, eligible else {
            revoke()
            return false
        }
        return true
    }

    package mutating func revoke() { state = .revoked }
}
