import Foundation

/// No root process opens the user's input files. Each reader drops back to the
/// requesting user. The installer starts only from a new root-private directory
/// after verifying both signed identity and the app's sealed component hashes.
package enum HelperBootstrap {
    package enum Action: String { case install, remove }
    package static let components = ["GuardInstaller", "GuardProbe", "GuardService"]

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''", options: .literal) + "'"
    }

    package static func command(action: Action, bin: String, uid: uid_t, team: String,
                                hashes: [String: String]) -> String? {
        guard uid >= 501, uid != .max, bin.hasPrefix("/"), bin.utf8.count < 1024,
              !bin.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              team.utf8.count == 10, team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil
        else { return nil }
        let identifiers = ["GuardInstaller": Bridge.installerIdentifier,
                           "GuardProbe": Bridge.probeIdentifier, "GuardService": Bridge.service]
        var script = #"""
        set -eu
        umask 077
        cd /
        d=$(/usr/bin/mktemp -d /private/var/root/AudioGuard.XXXXXXXX)
        trap '/bin/rm -f "$d/GuardInstaller" "$d/GuardService" "$d/GuardProbe"; /bin/rmdir "$d"' EXIT

        """#
        for name in components where action == .install || name == "GuardInstaller" {
            guard let identifier = identifiers[name], let hash = hashes[name], hash.utf8.count == 64,
                  hash.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { return nil }
            guard let rule = Bridge.requirement(for: identifier, team: team) else { return nil }
            script += """
            /usr/bin/sudo -n -u '#\(uid)' -- /bin/dd \(quote("if=" + bin + "/" + name)) bs=65536 count=256 > "$d/\(name)" 2>/dev/null
            actual=$(/usr/bin/openssl dgst -sha256 -r < "$d/\(name)")
            test "${actual%% *}" = '\(hash)'
            /bin/chmod 700 "$d/\(name)"
            /usr/bin/codesign --verify --strict -R=\(quote(rule)) "$d/\(name)"

            """
        }
        return script + "/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin \"$d/GuardInstaller\" \(action.rawValue)"
    }
}
