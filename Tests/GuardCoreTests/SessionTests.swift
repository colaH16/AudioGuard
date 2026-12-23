import Foundation
import XCTest
@testable import GuardCore

final class SessionTests: XCTestCase {
    // AC-004, AC-005: renewal, expiry and a stale disconnect cannot revive a lease.
    func testLeaseExpiryAndConnectionReplacement() throws {
        var t: UInt64 = 0
        let sessions = Sessions { t }
        let connection = UUID()
        func beat(_ token: UUID) {
            _ = sessions.beat(uid: 501, connection: token, generation: "a", automatic: true, diagnostic: true)
        }
        beat(connection)
        let initial = try XCTUnwrap(sessions.current)
        t = 2_000_000_000
        beat(connection)
        XCTAssertEqual(initial, sessions.current)
        t += 2_500_000_000
        XCTAssertNil(sessions.current)
        beat(connection)
        XCTAssertNotEqual(initial, sessions.current)
        let next = UUID()
        beat(next)
        sessions.end(connection)
        XCTAssertEqual(sessions.current?.connection, next)
        sessions.end(next)
        XCTAssertNil(sessions.current)
    }

    // AC-003, AC-004: an in-flight confirmation is invalid if the user cancels.
    func testCancelDuringFinalQuery() throws {
        let sessions = Sessions()
        let key = UUID()
        _ = sessions.beat(uid: 501, connection: key, generation: "1", automatic: true, diagnostic: true)
        let lease = try XCTUnwrap(sessions.current)
        let target = ServiceIdentity(pid: 42, start: 5)
        let result = Recovery.execute(initial: target, owner: 501, boot: "a", incident: nil,
            clock: { 0 }, eligible: { sessions.current == lease }, identify: { target },
            capture: {}, control: { true }, confirm: {
                _ = sessions.beat(uid: 501, connection: key, generation: "2", automatic: false, diagnostic: true)
                return .timeout
            }, persist: { _ in XCTFail("unexpected intent") },
            signal: { _ in XCTFail("unexpected request"); return false })
        XCTAssertEqual(result, .cancelled)
    }

    // AC-013, AC-014: a new active user cannot see a prior user's alert.
    func testSessionIsolation() throws {
        let sessions = Sessions()
        let connection = UUID()
        func read(_ uid: uid_t) -> Snapshot {
            sessions.beat(uid: uid, connection: connection, generation: "1", automatic: true, diagnostic: false)
        }
        _ = read(501)
        let old = try XCTUnwrap(sessions.current)
        sessions.report(old, text: "attempt", warn: true, event: "token", cancel: true)
        XCTAssertEqual(read(501).event, "token")
        XCTAssertEqual(read(502).event, "")
        sessions.report(old, text: "old", warn: true, event: "old")
        let next = read(502)
        XCTAssertTrue(next.event.isEmpty && next.warning.isEmpty)
        XCTAssertFalse(next.cancellable)
        XCTAssertNotEqual(next.text, "old")
    }

    // AC-006: process start time alone must not satisfy the new-PID condition.
    func testSamePIDDoesNotProveRecovery() {
        var attempt = Attempt(target: .init(pid: 44, start: 1), owner: 501, incident: nil, boot: "a", now: 0)
        for time in [90.0, 100, 110] {
            XCTAssertEqual(attempt.observe(.devices(2), service: .init(pid: 44, start: 2), now: time), .waiting)
        }
        XCTAssertFalse(attempt.permitsNext(at: 120))
    }

    // AC-004, AC-007, AC-009: only a provably unsent request can be rolled back.
    func testUnsentIntentRollbackAndRejectionState() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let journal = try Journal(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = ServiceIdentity(pid: 333, start: 1)
        var intent = Attempt(target: target, owner: 501, incident: "test", boot: "boot", now: 10)
        try journal.store(intent)
        try journal.undoUnsent(intent, previous: nil)
        XCTAssertNil(try journal.load())
        try journal.store(intent)
        let original = intent
        intent.recordSignal(false)
        try journal.store(intent)
        XCTAssertThrowsError(try journal.undoUnsent(original, previous: nil))
        XCTAssertEqual(try journal.load()?.signalAccepted, false)
        XCTAssertEqual(try journal.load()?.permitsNext(at: 500), false)
    }
}
