import XCTest
@testable import GuardCore

final class HelperBootstrapTests: XCTestCase {
    let team = "A1B2C3D4E5"
    let digest = String(repeating: "a", count: 64)
    var hashes: [String: String] { Dictionary(uniqueKeysWithValues: HelperBootstrap.components.map { ($0, digest) }) }

    func testInstallStagesAllFilesBeforeRunningVerifiedCopy() throws {
        let bin = "/Users/tester's home/$(printf test)/AudioGuard.app/Contents/MacOS"
        let script = try XCTUnwrap(HelperBootstrap.command(action: .install, bin: bin, uid: 501,
                                                          team: team, hashes: hashes))
        let lines = script.split(separator: "\n")
        XCTAssertEqual(lines.filter { $0.contains("/usr/bin/codesign --verify --strict") }.count, 3)
        XCTAssertEqual(lines.filter { $0.hasPrefix("test ") && $0.contains(digest) }.count, 3)
        XCTAssertEqual(lines.filter { $0.contains("/usr/bin/sudo -n -u '#501' -- /bin/dd") }.count, 3)
        XCTAssertEqual(lines.filter { $0.contains(#"'if=/Users/tester'\''s home/$(printf test)"#) }.count, 3)
        XCTAssertTrue(script.hasSuffix(#""$d/GuardInstaller" install"#))
        XCTAssertFalse(script.contains("sudoers"))
        let parser = Process()
        parser.executableURL = URL(fileURLWithPath: "/bin/sh")
        parser.arguments = ["-n", "-c", script] // Parse only, never request authorization.
        try parser.run()
        parser.waitUntilExit()
        XCTAssertEqual(parser.terminationStatus, 0)
    }

    func testQuoteAdjacentToCombiningMarkIsStillEscaped() throws {
        let bin = "/Users/test'\u{301} folder/AudioGuard.app/Contents/MacOS"
        let script = try XCTUnwrap(HelperBootstrap.command(action: .remove, bin: bin, uid: 501,
                                                           team: team, hashes: hashes))
        let escaped = "'if=/Users/test'\\''\u{301} folder/AudioGuard.app/Contents/MacOS/GuardInstaller'"
        XCTAssertNotNil(script.range(of: escaped, options: .literal))
    }

    func testRemoveRequiresOnlyInstaller() throws {
        let command = try XCTUnwrap(HelperBootstrap.command(action: .remove, bin: "/Applications/Test",
            uid: 501, team: team, hashes: ["GuardInstaller": digest]))
        XCTAssertTrue(command.hasSuffix(#""$d/GuardInstaller" remove"#))
        XCTAssertFalse(command.contains("if=/Applications/Test/GuardService"))
        XCTAssertEqual(command.components(separatedBy: "/usr/bin/codesign").count, 2)
    }

    func testRejectsInvalidActionPathHashAndPrincipalBeforeAuthorization() {
        XCTAssertNil(HelperBootstrap.Action(rawValue: "install; true"))
        for path in ["relative", "/tmp/a\nb", "/\0"] {
            XCTAssertNil(HelperBootstrap.command(action: .install, bin: path, uid: 501, team: team, hashes: hashes))
        }
        for uid in [uid_t(0), 500, .max] {
            XCTAssertNil(HelperBootstrap.command(action: .install, bin: "/app", uid: uid, team: team, hashes: hashes))
        }
        XCTAssertNil(HelperBootstrap.command(action: .install, bin: "/app", uid: 501, team: "bad", hashes: hashes))
        var broken = hashes
        broken["GuardProbe"] = digest.dropLast() + "'"
        XCTAssertNil(HelperBootstrap.command(action: .install, bin: "/app", uid: 501, team: team, hashes: broken))
        broken["GuardProbe"] = nil
        XCTAssertNil(HelperBootstrap.command(action: .install, bin: "/app", uid: 501, team: team, hashes: broken))
    }
}
