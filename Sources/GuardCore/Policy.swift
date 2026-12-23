import Foundation

/// Values are elapsed seconds on a monotonic clock. No wall times enter live detection.
public struct Detector {
    public enum Action: Equatable {
        case none, unarmed, warn, notify, verify
    }
    public private(set) var armed = false
    private var failures = 0
    private var notified = false
    private var suppressed = false
    private var earliest: Double = 0
    private var lastTimeout: Double?
    public init() {}

    public mutating func reset(at now: Double, grace: Double = 30) {
        self = Detector()
        earliest = now + grace
    }

    public mutating func cancel() {
        if failures > 0 { suppressed = true }
    }

    public mutating func feed(_ result: ProbeResult, at now: Double, enabled: Bool) -> Action {
        guard now >= earliest else { return .none }
        if case .devices(let n) = result, n > 0 {
            self = Detector()
            armed = true
            return .none
        }
        guard result == .timeout else {
            failures = 0
            lastTimeout = nil
            return .none
        }
        if let previous = lastTimeout, now - previous > 8 || now < previous {
            failures = 0
        }
        lastTimeout = now
        failures = min(3, failures + 1)
        if !armed {
            guard !notified else { return .none }
            notified = true
            return .unarmed
        }
        if suppressed || notified { return .none }
        if failures == 2 && enabled { return .warn }
        if failures >= 3 {
            notified = true
            return enabled ? .verify : .notify
        }
        return .none
    }
}

/// Protect the service across client/daemon relaunches. Reboot uncertainty restarts
/// the protection interval conservatively. Even after 180s a failed attempt stays locked.
public struct Attempt: Codable, Equatable, Sendable {
    public let target: ServiceIdentity
    public let owner: uid_t
    public let incident: String?
    public private(set) var boot: String
    public private(set) var started: Double
    public private(set) var signalAccepted: Bool?
    public mutating func recordSignal(_ accepted: Bool) { signalAccepted = accepted }
    public private(set) var recovered = false
    public private(set) var reportedFailure = false
    private var lastSuccess: Double?
    private var candidate: ServiceIdentity?

    public init(target: ServiceIdentity, owner: uid_t, incident: String?, boot: String, now: Double) {
        self.target = target
        self.owner = owner
        self.incident = incident
        self.boot = boot
        started = now
    }

    public mutating func reconcile(boot newBoot: String, now: Double) {
        if boot != newBoot || now < started {
            started = now
            boot = newBoot
            lastSuccess = nil
            candidate = nil
        }
    }

    public func permitsNext(at now: Double) -> Bool {
        recovered && now - started >= 120
    }

    public enum Observation: Equatable { case waiting, failed, recovered }
    public mutating func observe(_ result: ProbeResult, service: ServiceIdentity?, now: Double) -> Observation {
        guard !recovered else { return .waiting }
        if let current = service, current.pid != target.pid, case .devices(let n) = result, n > 0 {
            if candidate == current, let first = lastSuccess,
               now - first >= 9, now - first <= 16 {
                recovered = true
                return .recovered
            }
            candidate = current
            lastSuccess = now
        } else {
            candidate = nil
            lastSuccess = nil
        }
        return expire(now: now)
    }
    public mutating func expire(now: Double) -> Observation {
        if !reportedFailure && !recovered && now - started >= 180 {
            reportedFailure = true
            return .failed
        }
        return .waiting
    }
}

/// No API accepts an arbitrary PID, path or signal from a client.
/// Capture is best effort, while recording intent is mandatory.
public enum Recovery {
    public enum Outcome: Equatable { case cancelled, storageError, attempted(Bool) }
    public static func execute(
        initial: ServiceIdentity, owner: uid_t, boot: String, incident: String?,
        clock: () -> Double, eligible: () -> Bool, identify: () -> ServiceIdentity?,
        capture: () -> Void, control: () -> Bool, confirm: () -> ProbeResult,
        persist: (Attempt) throws -> Void, signal: (ServiceIdentity) -> Bool
    ) -> Outcome {
        func valid() -> Bool { eligible() && identify() == initial }
        guard valid() else { return .cancelled }
        capture()
        guard valid(), control(), valid(), confirm() == .timeout, valid(), control(), valid()
        else { return .cancelled }
        do {
            try persist(Attempt(target: initial, owner: owner, incident: incident, boot: boot, now: clock()))
        } catch { return .storageError }
        // Never roll back an ambiguous intent on process death.
        guard valid() else { return .cancelled }
        return .attempted(signal(initial))
    }
}
