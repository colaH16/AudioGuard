import XCTest
@testable import GuardCore

final class NoticeStoreTests: XCTestCase {
    private let timeoutStatus = "장치 조회 무응답 · 재시작하지 않았어요"
    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private let day: TimeInterval = 24 * 60 * 60
    private var suite = ""
    private var defaults: UserDefaults!
    private var store: NoticeStore { NoticeStore(defaults: defaults) }

    override func setUpWithError() throws {
        suite = "NoticeStoreTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
    }

    func testReadsAndWritesExistingKeys() {
        defaults.set(start, forKey: "AudioGuard.unacknowledgedRecoveryDate")
        XCTAssertEqual(store.pending(now: start), PendingNotice(recoveryFailed: false, timeout: false))
        defaults.set(true, forKey: "AudioGuard.signalFailed")
        XCTAssertEqual(store.pending(now: start), PendingNotice(recoveryFailed: true, timeout: false))

        store.recordRecovery(failed: false, now: start + 1)
        XCTAssertEqual(defaults.object(forKey: "AudioGuard.unacknowledgedRecoveryDate") as? Date, start + 1)
        XCTAssertEqual(defaults.object(forKey: "AudioGuard.signalFailed") as? Bool, false)
    }

    func testSingleTypes() {
        XCTAssertTrue(store.pending(now: start).isEmpty)
        store.recordTimeout(now: start)
        XCTAssertEqual(store.pending(now: start), PendingNotice(recoveryFailed: nil, timeout: true))
        store.acknowledge()
        store.recordRecovery(failed: false, now: start)
        XCTAssertEqual(store.pending(now: start), PendingNotice(recoveryFailed: false, timeout: false))
        XCTAssertFalse(store.pending(now: start).isEmpty)
    }

    func testCoexistAcrossRelaunchAndAcknowledgeClearsBoth() throws {
        store.recordRecovery(failed: true, now: start)
        store.recordTimeout(now: start)
        let relaunched = NoticeStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(relaunched.pending(now: start), PendingNotice(recoveryFailed: true, timeout: true))
        relaunched.acknowledge()
        XCTAssertTrue(store.pending(now: start).isEmpty)
    }

    func testRecoveryExpiresIndependentlyAndIsPruned() {
        store.recordRecovery(failed: true, now: start)
        store.recordTimeout(now: start + day)
        XCTAssertEqual(store.pending(now: start + 7 * day - 1).recoveryFailed, true)
        XCTAssertEqual(store.pending(now: start + 7 * day), PendingNotice(recoveryFailed: nil, timeout: true))
        XCTAssertNil(defaults.object(forKey: "AudioGuard.unacknowledgedRecoveryDate"))
        XCTAssertNil(defaults.object(forKey: "AudioGuard.signalFailed"))
        XCTAssertTrue(store.pending(now: start + 8 * day).isEmpty)
    }

    func testTimeoutExpiresIndependently() {
        store.recordTimeout(now: start)
        store.recordRecovery(failed: false, now: start + day)
        XCTAssertEqual(store.pending(now: start + 7 * day), PendingNotice(recoveryFailed: false, timeout: false))
    }

    func testWarningPresentation() {
        XCTAssertEqual(warn("", timeoutStatus), .none)
        XCTAssertEqual(warn("a", timeoutStatus), .timeoutPanel)
        XCTAssertEqual(warn("a", timeoutStatus, automatic: true), .none)
        XCTAssertEqual(warn("b", timeoutStatus, automatic: true), .small)
        XCTAssertEqual(warn("c", "unrelated"), .small)
        XCTAssertEqual(warn("d", timeoutStatus + " "), .small)
    }

    func testTokenPersistsAcrossEmptyAcknowledgeAndRelaunch() throws {
        XCTAssertEqual(warn("a", timeoutStatus), .timeoutPanel)
        XCTAssertEqual(warn("", timeoutStatus), .none)
        store.acknowledge()
        XCTAssertEqual(warn("a", timeoutStatus), .none)
        let relaunched = NoticeStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(relaunched.helperWarning(token: "a", status: timeoutStatus, automaticEnabled: false), .none)
        XCTAssertEqual(relaunched.helperWarning(token: "b", status: timeoutStatus, automaticEnabled: false), .timeoutPanel)
    }

    func testOnlyConfirmedDetectionWarningRecordsAPanel() {
        for (n, status) in ["초기 조회 무응답 · 자동 복구 보류",
                            "조회 지연 · 계속되면 자동 복구합니다",
                            "재확인 후 복구 취소"].enumerated() {
            XCTAssertEqual(warn(String(n), status), .small)
        }
        XCTAssertEqual(warn("", "", automatic: true), .none)
        XCTAssertEqual(warn("protected", timeoutStatus, automatic: true), .small)
        XCTAssertEqual(warn("protected", timeoutStatus), .none)
        XCTAssertTrue(store.pending().isEmpty)
        XCTAssertEqual(warn("confirmed", timeoutStatus), .timeoutPanel)
        XCTAssertEqual(warn("confirmed", "감지 중"), .none)
        XCTAssertTrue(store.pending().timeout)
        store.acknowledge()
        XCTAssertEqual(warn("confirmed", timeoutStatus), .none)
        XCTAssertTrue(store.pending().isEmpty)
    }

    func testPausedTimeoutDeliveredAfterResuming() throws {
        try verifyFirstSnapshotAfterSwitch(fromAutomatic: false)
    }

    func testProtectionTimeoutDeliveredAfterPausing() throws {
        try verifyFirstSnapshotAfterSwitch(fromAutomatic: true)
    }

    private func verifyFirstSnapshotAfterSwitch(fromAutomatic previous: Bool) throws {
        let sessions = Sessions { 0 }
        func beat(_ automatic: Bool) -> Snapshot {
            sessions.beat(uid: 501, connection: UUID(), generation: UUID().uuidString,
                          automatic: automatic, diagnostic: true)
        }
        let initial = beat(previous)
        XCTAssertEqual(warn(initial.warning, initial.text, automatic: previous), .none)
        let lease = try XCTUnwrap(sessions.current)
        sessions.report(lease, text: timeoutStatus, warn: true)
        sessions.end(lease.connection)
        let first = beat(!previous)
        let relaunched = NoticeStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(relaunched.helperWarning(token: first.warning, status: first.text,
                                               automaticEnabled: !previous),
                       previous ? .small : .timeoutPanel)
        XCTAssertEqual(relaunched.pending().timeout, !previous)
        relaunched.acknowledge()
        XCTAssertEqual(warn(first.warning, first.text, automatic: !previous), .none)
        sessions.report(try XCTUnwrap(sessions.current), text: timeoutStatus, warn: true)
        let next = beat(!previous)
        XCTAssertEqual(warn(next.warning, next.text, automatic: !previous), previous ? .timeoutPanel : .small)
        XCTAssertEqual(store.pending().timeout, previous)
    }

    private func warn(_ token: String, _ status: String, automatic: Bool = false) -> WarningPresentation {
        store.helperWarning(token: token, status: status, automaticEnabled: automatic)
    }
}
