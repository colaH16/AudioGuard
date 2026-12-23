import Foundation
import GuardCore

/// One serial worker for the whole machine. UI can revoke its lease concurrently.
final class Monitor {
    let sessions: Sessions
    let journal: Journal
    let store: IncidentStore
    let boot: String
    private let queue = DispatchQueue(label: "AudioGuard.service.monitor", qos: .utility)
    private let runner = ProbeRunner()
    private var active: Lease?
    private var next = 0.0
    private var lastTick = 0.0
    private var maintenance = 0.0
    private var detector = Detector()
    private var attempt: Attempt?
    private var target: ServiceIdentity?
    private var hardware: UInt64?
    private var count: Int?
    private var blocked = false
    private var stableAfter = 0.0

    init(sessions: Sessions, journal: Journal, store: IncidentStore, boot: String) throws {
        self.sessions = sessions
        self.journal = journal
        self.store = store
        self.boot = boot
        attempt = try journal.load()
        if var saved = attempt {
            saved.reconcile(boot: boot, now: Bridge.now)
            if saved != attempt { try journal.store(saved); attempt = saved }
        }
    }

    func run() {
        queue.async { [self] in
            tick()
            let delay = max(0.1, min(1.0, next - Bridge.now))
            queue.asyncAfter(deadline: .now() + delay) { self.run() }
        }
    }

    private func reset(grace: Double = 30) {
        let now = Bridge.now
        stableAfter = max(stableAfter, now + grace)
        detector.reset(at: now, grace: stableAfter - now)
        target = nil
        count = nil
    }

    private func tick() {
        let now = Bridge.now
        if now >= maintenance {
            try? store.prune(now: Date())
            maintenance = now + 3600
        }
        guard let session = sessions.current, session.uid == PlatformState.consoleUID() else {
            if active != nil { reset(); active = nil }
            next = now + 0.5
            return
        }
        if active != session {
            reset(grace: lastTick == 0 ? 0 : 30)
            active = session
            next = now
        }
        if blocked { sessions.report(session, text: "시도 기록 오류 · 자동 복구 중단"); next = now + 5; return }
        guard now >= next else { return }
        if lastTick > 0 && now - lastTick > 25 { reset() }
        lastTick = now
        let verifying = attempt?.recovered == false
        next = now + (verifying ? 10 : 5)
        guard let stamp = PlatformState.hardwareChangeStamp() else {
            reset()
            sessions.report(session, text: "장치 변경 확인 불가 · 복구 보류")
            return
        }
        if let hardware, hardware != stamp { reset() }
        hardware = stamp
        let before = ServiceIdentity.current()
        let result = query(session)
        guard sessions.current == session, PlatformState.consoleUID() == session.uid,
              PlatformState.hardwareChangeStamp() == stamp else { reset(); return }
        let after = ServiceIdentity.current()
        if var prior = attempt, !prior.recovered {
            let observedAt = Bridge.now
            let expired = observedAt - prior.started > 180 && prior.expire(now: observedAt) == .failed
            let observation: Attempt.Observation = expired ? .failed :
                prior.observe(result, service: before == after ? after : nil, now: observedAt)
            do {
                if prior != attempt { try journal.store(prior); attempt = prior }
            } catch { blocked = true; return }
            switch observation {
            case .recovered:
                if case let .devices(total) = result {
                    publish(prior, "recovered", total)
                    sessions.report(session, text: "장치 조회 응답 회복 · \(total)개 · 실제 소리 미확인", warn: true)
                }
                reset(grace: 0)
                next = now + 5
            case .failed:
                publish(prior, "unconfirmed", 0)
                sessions.report(session, text: "180초 내 복구 확인 실패 · 재시도 차단", warn: true)
            case .waiting:
                let phase: String
                if prior.reportedFailure { phase = "복구 확인 실패 · 재시도 차단" }
                else if prior.signalAccepted == false { phase = "재시작 요청 실패 · 재시도 차단" }
                else if prior.signalAccepted == nil { phase = "이전 요청 결과 불명 · 응답 확인 중" }
                else { phase = "재시작 후 응답 확인 중" }
                sessions.report(session, text: phase, verifying: true)
            }
            return
        }
        guard let identity = after, before == identity else {
            reset()
            sessions.report(session, text: "서비스 식별 불가 · 자동 복구 보류")
            return
        }
        if let target, target != identity { reset() }
        if case .devices(0) = result { reset() }
        target = after
        if case .devices(let total) = result, total > 0 {
            if let count, count != total { reset() }
            count = total
        }
        guard Bridge.now >= stableAfter else { sessions.report(session, text: "환경 변경 후 안정화 중"); return }
        let armed = session.automatic && (attempt?.permitsNext(at: now) ?? true) && after != nil
        switch detector.feed(result, at: now, enabled: armed) {
        case .unarmed: sessions.report(session, text: "초기 조회 무응답 · 자동 복구 보류", warn: true)
        case .warn: sessions.report(session, text: "조회 지연 · 계속되면 자동 복구합니다", warn: true, cancel: true)
        case .notify: sessions.report(session, text: "장치 조회 무응답 · 재시작하지 않았어요", warn: true)
        case .verify:
            guard let service = after else { return }
            recover(session, service, stamp)
            next = Bridge.now + (attempt?.recovered == false ? 10 : 5)
        case .none:
            if case let .devices(n) = result, n > 0 {
                let mode = armed ? "자동 복구 준비" : "감지 중"
                sessions.report(session, text: "\(mode) · 장치 \(n)개")
            } else if result != .timeout {
                sessions.report(session, text: "조회 결과 불확실 · 자동 복구 보류")
            }
        }
    }

    private func query(_ session: Lease, control: Bool = false) -> ProbeResult {
        guard Installation.trusted() else { return .invalid }
        let uid = String(session.uid)
        // launchctl selects the login bootstrap domain. GuardProbe drops
        // credentials and verifies the active UID before contacting CoreAudio.
        var args = ["asuser", uid, Bridge.probe.path, "--drop", uid]
        if control { args.append("--control") }
        return runner.run(executable: URL(fileURLWithPath: "/bin/launchctl"),
                          arguments: args, timeout: control ? 1 : 3)
    }

    private func publish(_ entry: Attempt, _ state: String, _ total: Int) {
        if let id = entry.incident {
            try? store.publish(id: id, uid: entry.owner, status: state, count: total, now: Date())
        }
    }

    private func recover(_ session: Lease, _ service: ServiceIdentity, _ stamp: UInt64) {
        let uid = session.uid
        guard session.automatic, Installation.trusted(), PlatformState.isUnlocked(),
              sessions.current == session, ServiceIdentity.current() == service else {
            sessions.report(session, text: "사용자 또는 대상 확인 불가 · 복구 보류", warn: true)
            return
        }
        let id = try? store.begin(uid: uid, now: Date())
        let token = id ?? UUID().uuidString
        sessions.report(session, text: "마지막 응답 확인 중", cancel: true)
        let started = Bridge.now
        let previous = attempt
        let outcome = Recovery.execute(
            initial: service, owner: uid, boot: boot, incident: id, clock: { Bridge.now },
            eligible: { [self] in
                sessions.current == session && Bridge.now - started < 12 &&
                PlatformState.consoleUID() == uid && PlatformState.isUnlocked() &&
                PlatformState.hardwareChangeStamp() == stamp
            }, identify: ServiceIdentity.current,
            capture: { [self] in
                if session.diagnostic, let id {
                    _ = store.capture(id: id, uid: uid, pid: service.pid, now: Date())
                }
            }, control: { self.query(session, control: true) == .devices(1) },
            confirm: { self.query(session) },
            persist: { [self] entry in try journal.store(entry); attempt = entry },
            signal: { [self] expected in
                guard ServiceIdentity.current() == expected, sessions.current == session else { return false }
                return kill(expected.pid, SIGKILL) == 0
            })
        var state: String
        switch outcome {
        case .cancelled:
            if let intent = attempt, intent != previous {
                do {
                    try journal.undoUnsent(intent, previous: previous)
                    attempt = previous
                } catch { blocked = true }
            }
            state = "cancelled"
            sessions.report(session, text: "재확인 후 복구 취소")
        case .storageError:
            state = "journal_error"
            blocked = true
            sessions.report(session, text: "시도 기록 실패 · 자동 복구 중단", warn: true)
        case .attempted(let sent):
            state = sent ? "requested" : "signal_failed"
            if var recorded = attempt {
                recorded.recordSignal(sent)
                attempt = recorded
                // Failure here leaves the already durable, locked intent in place.
                try? journal.store(recorded)
            }
            sessions.report(session, text: sent ? "재시작 요청 · 응답 확인 중" : "재시작 요청 실패",
                            event: sent ? token : "failed:" + token, verifying: true)
        }
        if let id { try? store.publish(id: id, uid: uid, status: state, count: count ?? 0, now: Date()) }
        try? store.prune(now: Date())
    }
}
