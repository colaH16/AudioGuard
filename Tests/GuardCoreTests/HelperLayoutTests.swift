import Security
import XCTest
@testable import GuardCore

final class HelperLayoutTests: XCTestCase {
    // AC-018: the administrator service and probe have fixed paths outside the app bundle.
    func testDetachedPathsAndIdentifiers() {
        XCTAssertEqual(HelperLayout.directory, "/Library/PrivilegedHelperTools/app.cola16.AudioGuard")
        XCTAssertEqual(HelperLayout.servicePath, HelperLayout.directory + "/GuardService")
        XCTAssertEqual(HelperLayout.probePath, HelperLayout.directory + "/GuardProbe")
        XCTAssertEqual(HelperLayout.plist, "/Library/LaunchDaemons/" + HelperLayout.label + ".plist")
        XCTAssertEqual(Bridge.service, "app.cola16.AudioGuard.recovery")
        XCTAssertEqual(Bridge.service, HelperLayout.label)
        XCTAssertEqual(Bridge.probeIdentifier, Bridge.client + ".probe")
        XCTAssertEqual(Bridge.installerIdentifier, Bridge.client + ".installer")
    }

    // AC-019: the code requirement must pin the Developer ID channel, peer identifier and team.
    func testPinnedDeveloperIDRequirementCompiles() throws {
        let rule = try XCTUnwrap(Bridge.requirement(for: Bridge.service, team: "A1B2C3D4E5"))
        XCTAssertTrue(rule.contains("anchor apple generic"))
        XCTAssertTrue(rule.contains("certificate 1[field.1.2.840.113635.100.6.2.6] exists"))
        XCTAssertTrue(rule.contains("certificate leaf[field.1.2.840.113635.100.6.1.13] exists"))
        XCTAssertTrue(rule.contains("identifier \"app.cola16.AudioGuard.recovery\""))
        XCTAssertTrue(rule.contains("certificate leaf[subject.OU] = \"A1B2C3D4E5\""))
        var requirement: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(rule as CFString, [], &requirement), errSecSuccess)
        XCTAssertNotNil(requirement)
    }

    func testRequirementRejectsMalformedIdentifierAndTeam() {
        XCTAssertNil(Bridge.requirement(for: "app.\" or true", team: "A1B2C3D4E5"))
        XCTAssertNil(Bridge.requirement(for: "", team: "A1B2C3D4E5"))
        XCTAssertNil(Bridge.requirement(for: Bridge.service, team: "A1B2C3D4E5\n"))
        XCTAssertNil(Bridge.requirement(for: Bridge.service, team: "a1B2C3D4E5"))
        XCTAssertNil(Bridge.requirement(for: Bridge.service, team: "A1B2"))
    }

    func testRuntimeFlagsRejectAdHocAndUnhardenedCode() {
        XCTAssertTrue(HelperLayout.isHardened(0x10000))
        XCTAssertFalse(HelperLayout.isHardened(0))
        XCTAssertFalse(HelperLayout.isHardened(0x2))
        XCTAssertFalse(HelperLayout.isHardened(0x10002))
    }

    // AC-019: each new connection must negotiate for itself before it can renew a lease.
    func testHeartbeatRequiresSuccessfulHandshakeOnSameConnection() {
        var first = ConnectionHandshake()
        var second = ConnectionHandshake()
        XCTAssertTrue(first.negotiate(version: Bridge.protocolVersion, eligible: true))
        XCTAssertTrue(first.authorize(eligible: true))
        XCTAssertFalse(second.authorize(eligible: true))
        XCTAssertFalse(second.negotiate(version: Bridge.protocolVersion, eligible: true))
    }

    func testVersionMismatchRevokesActiveConnection() {
        for version in [Bridge.protocolVersion - 1, Bridge.protocolVersion + 1] {
            var handshake = ConnectionHandshake()
            XCTAssertTrue(handshake.negotiate(version: Bridge.protocolVersion, eligible: true))
            XCTAssertFalse(handshake.negotiate(version: version, eligible: true))
            XCTAssertFalse(handshake.authorize(eligible: true))
            XCTAssertFalse(handshake.negotiate(version: Bridge.protocolVersion, eligible: true))
        }
    }

    func testIneligibleOrDisconnectedPeerCannotReacquireLease() {
        var inactive = ConnectionHandshake()
        XCTAssertFalse(inactive.negotiate(version: Bridge.protocolVersion, eligible: false))
        XCTAssertFalse(inactive.authorize(eligible: true))

        var sessionChanged = ConnectionHandshake()
        XCTAssertTrue(sessionChanged.negotiate(version: Bridge.protocolVersion, eligible: true))
        XCTAssertFalse(sessionChanged.authorize(eligible: false))
        XCTAssertFalse(sessionChanged.authorize(eligible: true))

        var disconnected = ConnectionHandshake()
        XCTAssertTrue(disconnected.negotiate(version: Bridge.protocolVersion, eligible: true))
        disconnected.revoke()
        XCTAssertFalse(disconnected.authorize(eligible: true))
        XCTAssertFalse(disconnected.negotiate(version: Bridge.protocolVersion, eligible: true))
    }
}
