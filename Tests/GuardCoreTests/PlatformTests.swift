import Foundation
import XCTest
@testable import GuardCore

final class PlatformTests: XCTestCase {
    func testServiceIdentityIncludesStartTime() throws {
        let original = ServiceIdentity(pid: 1234, start: 5_000_001)
        let later = ServiceIdentity(pid: 1234, start: 5_000_002)

        XCTAssertNotEqual(original, later)
        let data = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(ServiceIdentity.self, from: data), original)
    }

    func testRequiresOneLoggedInConsoleSessionForExpectedUser() {
        let uid: UInt32 = 501
        let active: [String: Any] = [
            "kCGSSessionUserIDKey": NSNumber(value: uid),
            "kCGSSessionOnConsoleKey": true,
            "kCGSessionLoginDoneKey": true
        ]
        let background: [String: Any] = [
            "kCGSSessionUserIDKey": NSNumber(value: uid + 1),
            "kCGSSessionOnConsoleKey": false,
            "kCGSessionLoginDoneKey": true
        ]

        XCTAssertTrue(PlatformState.hasActiveSession(for: uid, in: [active, background]))
        XCTAssertFalse(PlatformState.hasActiveSession(for: uid + 1, in: [active, background]))
        XCTAssertFalse(PlatformState.hasActiveSession(for: uid, in: [active, active]))
        XCTAssertFalse(PlatformState.hasActiveSession(for: uid, in: [background]))
        XCTAssertFalse(PlatformState.hasActiveSession(for: uid, in: []))

        var incomplete = active
        incomplete.removeValue(forKey: "kCGSessionLoginDoneKey")
        XCTAssertFalse(PlatformState.hasActiveSession(for: uid, in: [incomplete]))

        var locked = active
        locked["CGSSessionScreenIsLocked"] = true
        XCTAssertFalse(PlatformState.hasActiveSession(for: uid, in: [locked]))
    }
}
