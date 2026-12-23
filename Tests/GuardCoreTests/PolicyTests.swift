import Foundation
import XCTest
@testable import GuardCore

final class PolicyTests: XCTestCase {
    private let original = ServiceIdentity(pid: 101, start: 1_000)
    private let replacement = ServiceIdentity(pid: 102, start: 2_000)

    // AC-001, AC-011: an initial timeout must never arm automatic recovery.
    func testUnarmedTimeoutNotifiesOnceEvenWhenRecoveryIsEnabled() {
        for enabled in [false, true] {
            var detector = Detector()
            XCTAssertEqual(detector.feed(.timeout, at: 3, enabled: enabled), .unarmed)
            XCTAssertEqual(detector.feed(.timeout, at: 8, enabled: enabled), .none)
            XCTAssertEqual(detector.feed(.timeout, at: 13, enabled: enabled), .none)
            XCTAssertFalse(detector.armed)
        }
    }

    // AC-001: disabled recovery includes both detection-only mode and pause.
    func testDisabledRecoveryNotifiesOnceWithoutWarningOrVerification() {
        var detector = Detector()
        XCTAssertEqual(detector.feed(.devices(1), at: 0, enabled: false), .none)
        XCTAssertTrue(detector.armed)
        XCTAssertEqual(detector.feed(.timeout, at: 5, enabled: false), .none)
        XCTAssertEqual(detector.feed(.timeout, at: 10, enabled: false), .none)
        XCTAssertEqual(detector.feed(.timeout, at: 15, enabled: false), .notify)
        XCTAssertEqual(detector.feed(.timeout, at: 20, enabled: false), .none)
        XCTAssertEqual(detector.feed(.timeout, at: 25, enabled: true), .none)
    }

    // AC-002, AC-005: non-timeout results break the consecutive series.
    func testResponsiveOrInvalidResultBreaksTimeoutSeries() {
        for interruption: ProbeResult in [.devices(1), .devices(0), .invalid, .unreaped] {
            var detector = Detector()
            XCTAssertEqual(detector.feed(.devices(1), at: 0, enabled: true), .none)
            XCTAssertEqual(detector.feed(.timeout, at: 5, enabled: true), .none)
            XCTAssertEqual(detector.feed(.timeout, at: 10, enabled: true), .warn)
            XCTAssertEqual(detector.feed(interruption, at: 15, enabled: true), .none)
            XCTAssertEqual(detector.feed(.timeout, at: 20, enabled: true), .none)
            XCTAssertEqual(detector.feed(.timeout, at: 25, enabled: true), .warn)
            XCTAssertEqual(detector.feed(.timeout, at: 30, enabled: true), .verify)
        }
    }

    // AC-003, AC-011: the first positive result arms immediately.
    func testArmedDetectorWarnsThenRequestsOneVerification() {
        var detector = Detector()
        XCTAssertEqual(detector.feed(.devices(2), at: 0, enabled: true), .none)
        XCTAssertTrue(detector.armed)
        XCTAssertEqual(detector.feed(.timeout, at: 5, enabled: true), .none)
        XCTAssertEqual(detector.feed(.timeout, at: 10, enabled: true), .warn)
        XCTAssertEqual(detector.feed(.timeout, at: 15, enabled: true), .verify)
        XCTAssertEqual(detector.feed(.timeout, at: 20, enabled: true), .none)
    }

    // AC-004: cancellation persists for this incident until health is observed.
    func testCancellationSurvivesInvalidProbeUntilPositiveResult() {
        var detector = Detector()
        XCTAssertEqual(detector.feed(.devices(1), at: 0, enabled: true), .none)
        XCTAssertEqual(detector.feed(.timeout, at: 5, enabled: true), .none)
        XCTAssertEqual(detector.feed(.timeout, at: 10, enabled: true), .warn)
        detector.cancel()
        XCTAssertEqual(detector.feed(.timeout, at: 15, enabled: true), .none)
        XCTAssertEqual(detector.feed(.invalid, at: 20, enabled: true), .none)
        for time in [25.0, 30.0, 35.0] {
            XCTAssertEqual(detector.feed(.timeout, at: time, enabled: true), .none)
        }
        XCTAssertEqual(detector.feed(.devices(1), at: 40, enabled: true), .none)
        XCTAssertEqual(detector.feed(.timeout, at: 45, enabled: true), .none)
        XCTAssertEqual(detector.feed(.timeout, at: 50, enabled: true), .warn)
        XCTAssertEqual(detector.feed(.timeout, at: 55, enabled: true), .verify)
    }

    // AC-005: a wake or hardware-change reset clears arming and ignores grace-period probes.
    func testDetectorResetIgnoresGracePeriodAndRequiresFreshHealth() {
        var detector = Detector()
        XCTAssertEqual(detector.feed(.devices(1), at: 0, enabled: true), .none)
        XCTAssertEqual(detector.feed(.timeout, at: 5, enabled: true), .none)
        detector.reset(at: 10)
        XCTAssertFalse(detector.armed)
        XCTAssertEqual(detector.feed(.devices(1), at: 15, enabled: true), .none)
        XCTAssertEqual(detector.feed(.timeout, at: 39, enabled: true), .none)
        XCTAssertEqual(detector.feed(.timeout, at: 40, enabled: true), .unarmed)
        XCTAssertEqual(detector.feed(.devices(1), at: 45, enabled: true), .none)
        XCTAssertTrue(detector.armed)
        XCTAssertEqual(detector.feed(.timeout, at: 50, enabled: true), .none)
    }

    // AC-002, AC-003: unrelated timeouts must not accumulate across a missed interval.
    func testTimeoutSeriesBreaksAfterGapOrClockReversal() {
        for nextTime in [19.0, 9.0] {
            var detector = Detector()
            XCTAssertEqual(detector.feed(.devices(1), at: 0, enabled: true), .none)
            XCTAssertEqual(detector.feed(.timeout, at: 5, enabled: true), .none)
            XCTAssertEqual(detector.feed(.timeout, at: 10, enabled: true), .warn)
            XCTAssertEqual(detector.feed(.timeout, at: nextTime, enabled: true), .none)
            XCTAssertEqual(detector.feed(.timeout, at: nextTime + 5, enabled: true), .warn)
        }
    }

    // AC-003, AC-008: diagnostics are best-effort and intent precedes the signal.
    func testSignalOccursOnceForOriginalIdentityAfterCaptureAndIntent() {
        func run(signalSucceeds: Bool) {
            var calls: [String] = []
            let outcome = Recovery.execute(
                initial: original, owner: 501, boot: "boot", incident: "incident",
                clock: { 20 }, eligible: { true }, identify: { self.original },
                capture: { calls.append("capture") },
                control: { calls.append("control"); return true },
                confirm: { calls.append("confirm"); return .timeout },
                persist: {
                    XCTAssertEqual($0, Attempt(
                        target: self.original, owner: 501, incident: "incident", boot: "boot", now: 20
                    ))
                    calls.append("persist")
                },
                signal: {
                    XCTAssertEqual($0, self.original)
                    calls.append("signal")
                    return signalSucceeds
                }
            )
            XCTAssertEqual(outcome, .attempted(signalSucceeds))
            XCTAssertEqual(calls, ["capture", "control", "confirm", "control", "persist", "signal"])
        }

        run(signalSucceeds: true)
        run(signalSucceeds: false)
    }

    // AC-004: each eligibility or identity checkpoint independently blocks the signal.
    func testRecoveryRechecksEligibilityAndIdentityAtEveryCheckpoint() {
        for failingCheck in 1...6 {
            for invalidateIdentity in [false, true] {
                var eligibilityChecks = 0
                var identityChecks = 0
                var saved = 0
                let outcome = Recovery.execute(
                    initial: original, owner: 501, boot: "boot", incident: nil,
                    clock: { 20 },
                    eligible: {
                        eligibilityChecks += 1
                        return invalidateIdentity || eligibilityChecks != failingCheck
                    },
                    identify: {
                        identityChecks += 1
                        return invalidateIdentity && identityChecks == failingCheck ? self.replacement : self.original
                    },
                    capture: {}, control: { true }, confirm: { .timeout },
                    persist: { _ in saved += 1 },
                    signal: { _ in XCTFail("Unexpected signal"); return false }
                )
                XCTAssertEqual(outcome, .cancelled, "Checkpoint \(failingCheck)")
                XCTAssertEqual(saved, failingCheck == 6 ? 1 : 0, "Checkpoint \(failingCheck)")
            }
        }
    }

    // AC-004: an unknown identity or a failed independent check cannot authorize recovery.
    func testUnknownIdentityAndFailedIndependentChecksCancelRecovery() {
        for badControl: Int? in [1, 2, nil] {
            for finalResult: ProbeResult in [.devices(1), .devices(0), .invalid, .unreaped] {
                var controlChecks = 0
                let outcome = Recovery.execute(
                    initial: original, owner: 501, boot: "boot", incident: nil,
                    clock: { 20 }, eligible: { true }, identify: { self.original },
                    capture: {},
                    control: { controlChecks += 1; return controlChecks != badControl },
                    confirm: { badControl == 2 ? .timeout : finalResult },
                    persist: { _ in XCTFail("Unexpected persistence") },
                    signal: { _ in XCTFail("Unexpected signal"); return false }
                )
                XCTAssertEqual(outcome, .cancelled)
                XCTAssertEqual(controlChecks, badControl == 2 ? 2 : 1)
            }
        }

        XCTAssertEqual(Recovery.execute(
            initial: original, owner: 501, boot: "boot", incident: nil,
            clock: { 20 }, eligible: { true }, identify: { nil },
            capture: { XCTFail("Unexpected capture") },
            control: { XCTFail("Unexpected control check"); return false },
            confirm: { XCTFail("Unexpected final probe"); return .timeout },
            persist: { _ in XCTFail("Unexpected persistence") },
            signal: { _ in XCTFail("Unexpected signal"); return false }
        ), .cancelled)
    }

    // AC-003: disk failure must never allow the signal.
    func testStorageFailurePreventsSignal() {
        struct StorageFailure: Error {}
        XCTAssertEqual(Recovery.execute(
            initial: original, owner: 501, boot: "boot", incident: nil,
            clock: { 20 }, eligible: { true }, identify: { self.original },
            capture: {}, control: { true }, confirm: { .timeout },
            persist: { _ in throw StorageFailure() },
            signal: { _ in XCTFail("Unexpected signal"); return false }
        ), .storageError)
    }

    // AC-006: two spaced positive results on the same new instance recover only once.
    func testRecoveryRequiresConsecutivePositiveResultsOnSameNewInstance() {
        var attempt = Attempt(target: original, owner: 501, incident: nil, boot: "boot", now: 0)
        let anotherInstance = ServiceIdentity(pid: replacement.pid, start: replacement.start + 1)
        XCTAssertEqual(attempt.observe(.devices(1), service: original, now: 90), .waiting)
        XCTAssertEqual(attempt.observe(.devices(1), service: replacement, now: 100), .waiting)
        XCTAssertEqual(attempt.observe(.devices(0), service: replacement, now: 110), .waiting)
        XCTAssertEqual(attempt.observe(.devices(1), service: replacement, now: 120), .waiting)
        XCTAssertEqual(attempt.observe(.devices(1), service: anotherInstance, now: 130), .waiting)
        XCTAssertEqual(attempt.observe(.devices(1), service: anotherInstance, now: 140), .recovered)
        XCTAssertEqual(attempt.observe(.devices(1), service: anotherInstance, now: 150), .waiting)
    }

    // AC-007: persistent attempt records enforce the lock across relaunch and reboot.
    func testUnrecoveredAttemptTimesOutOnceAndRemainsLockedAcrossRestarts() throws {
        var attempt = Attempt(target: original, owner: 501, incident: "incident", boot: "boot", now: 100)
        XCTAssertFalse(attempt.permitsNext(at: 220))
        XCTAssertEqual(attempt.expire(now: 279), .waiting)
        XCTAssertEqual(attempt.expire(now: 280), .failed)
        let persisted = try JSONEncoder().encode(attempt)
        attempt = try JSONDecoder().decode(Attempt.self, from: persisted)
        attempt.reconcile(boot: "boot", now: 290)
        XCTAssertEqual(attempt.started, 100)
        XCTAssertEqual(attempt.expire(now: 300), .waiting)
        XCTAssertFalse(attempt.permitsNext(at: 300))

        attempt.reconcile(boot: "reboot", now: 10)
        XCTAssertEqual(attempt.started, 10)
        XCTAssertEqual(attempt.boot, "reboot")
        XCTAssertTrue(attempt.reportedFailure)
        XCTAssertFalse(attempt.permitsNext(at: 1_000))
        XCTAssertEqual(attempt.observe(.devices(1), service: replacement, now: 100), .waiting)
        XCTAssertEqual(attempt.observe(.devices(1), service: replacement, now: 110), .recovered)
        XCTAssertFalse(attempt.permitsNext(at: 129))
        XCTAssertTrue(attempt.permitsNext(at: 130))
    }

    // AC-007: a partial success from another boot cannot count as a new boot's first success.
    func testRebootDiscardsPendingRecoveryObservation() {
        var attempt = Attempt(target: original, owner: 501, incident: nil, boot: "boot", now: 0)
        XCTAssertEqual(attempt.observe(.devices(1), service: replacement, now: 90), .waiting)
        attempt.reconcile(boot: "reboot", now: 95)
        XCTAssertEqual(attempt.observe(.devices(1), service: replacement, now: 100), .waiting)
        XCTAssertEqual(attempt.observe(.devices(1), service: replacement, now: 110), .recovered)
    }

    // AC-012: the fourth incident is eligible by the same recovery and cooldown conditions.
    func testFourthRecoveredIncidentIsNotSubjectToDailyLimit() {
        var current = original
        var previous: Attempt?
        for index in 0..<4 {
            let now = Double(index * 120)
            if let previous {
                XCTAssertFalse(previous.permitsNext(at: now - 1))
                XCTAssertTrue(previous.permitsNext(at: now))
            }
            let replacement = ServiceIdentity(pid: current.pid + 1, start: current.start + 1)
            var signalCount = 0
            let outcome = Recovery.execute(
                initial: current, owner: 501, boot: "boot", incident: nil,
                clock: { now }, eligible: { previous?.permitsNext(at: now) ?? true },
                identify: { current }, capture: {}, control: { true }, confirm: { .timeout },
                persist: {
                    XCTAssertEqual($0.target, current)
                    // Model persistence without changing the pre-signal eligibility check.
                    XCTAssertEqual($0.started, now)
                },
                signal: { _ in signalCount += 1; return true }
            )
            XCTAssertEqual(outcome, .attempted(true))
            XCTAssertEqual(signalCount, 1)

            var attempt = Attempt(target: current, owner: 501, incident: nil, boot: "boot", now: now)
            XCTAssertFalse(attempt.permitsNext(at: now + 120))
            XCTAssertEqual(attempt.observe(.devices(1), service: replacement, now: now + 90), .waiting)
            XCTAssertEqual(attempt.observe(.devices(1), service: replacement, now: now + 100), .recovered)
            previous = attempt
            current = replacement
        }
    }
}
