import Foundation
import Security

package enum HelperLayout {
    package static let directory = "/Library/PrivilegedHelperTools/app.cola16.AudioGuard"
    package static let plist = "/Library/LaunchDaemons/app.cola16.AudioGuard.recovery.plist"
    package static let label = "app.cola16.AudioGuard.recovery"
    package static let servicePath = directory + "/GuardService"
    package static let probePath = directory + "/GuardProbe"

    /// The caller separately validates filesystem ownership before trusting installed paths.
    package static func verified(_ path: String, identifier: String) -> Bool {
        guard let rule = Bridge.requirement(for: identifier) else { return false }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { return false }
        return hardenedSigningInformation(code) != nil
    }

    package static func hardenedSigningInformation(_ code: SecStaticCode) -> [String: Any]? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let result = information as? [String: Any],
              let flags = result[kSecCodeInfoFlags as String] as? NSNumber,
              isHardened(flags.uint32Value) else { return nil }
        return result
    }

    package static func isHardened(_ flags: UInt32) -> Bool {
        let runtime: UInt32 = 0x10000 // CodeDirectory CS_RUNTIME
        let adhoc: UInt32 = 0x0002 // CodeDirectory CS_ADHOC
        return flags & runtime != 0 && flags & adhoc == 0
    }
}
