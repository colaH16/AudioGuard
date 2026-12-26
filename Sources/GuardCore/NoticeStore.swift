import Foundation

package enum WarningPresentation: Equatable { case none, small, timeoutPanel }

package struct PendingNotice: Equatable {
    /// nil: no recovery, false: recovery attempted, true: recovery failed.
    package let recoveryFailed: Bool?
    package let timeout: Bool
    package var isEmpty: Bool { recoveryFailed == nil && !timeout }
}

package struct NoticeStore {
    private enum Key {
        // Existing keys: names and value types must not change.
        static let recoveryDate = "AudioGuard.unacknowledgedRecoveryDate"
        static let signalFailed = "AudioGuard.signalFailed"
        static let timeoutDate = "AudioGuard.unacknowledgedTimeoutDate"
        static let previousMode = "AudioGuard.lastHelperAutomatic"
        static let warningToken = "AudioGuard.lastWarningToken"
    }

    private static let lifetime: TimeInterval = 7 * 24 * 60 * 60
    /// Stable v1 helper status; matched exactly.
    private static let timeoutStatus = "장치 조회 무응답 · 재시작하지 않았어요"

    private let defaults: UserDefaults

    package init(defaults: UserDefaults) { self.defaults = defaults }

    package func recordRecovery(failed: Bool, now: Date = Date()) {
        defaults.set(failed, forKey: Key.signalFailed)
        defaults.set(now, forKey: Key.recoveryDate)
    }

    package func recordTimeout(now: Date = Date()) {
        defaults.set(now, forKey: Key.timeoutDate)
    }

    /// Returns unexpired notices and prunes expired ones.
    package func pending(now: Date = Date()) -> PendingNotice {
        let hasRecovery = isLive(Key.recoveryDate, now: now)
        let hasTimeout = isLive(Key.timeoutDate, now: now)
        return PendingNotice(
            recoveryFailed: hasRecovery ? defaults.bool(forKey: Key.signalFailed) : nil,
            timeout: hasTimeout
        )
    }

    /// Clears both notices; the warning token is kept so old warnings stay quiet.
    package func acknowledge() {
        clearRecovery()
        defaults.removeObject(forKey: Key.timeoutDate)
    }

    package func helperWarning(token: String, status: String, automaticEnabled: Bool) -> WarningPresentation {
        // A v1 heartbeat renews the lease but returns the last report for this UID.
        // A warning in the first reply after a switch belongs to the previous mode.
        let previousMode = defaults.object(forKey: Key.previousMode) as? Bool
        defer {
            if previousMode != automaticEnabled {
                defaults.set(automaticEnabled, forKey: Key.previousMode)
            }
        }
        guard !token.isEmpty, token != defaults.string(forKey: Key.warningToken) else { return .none }
        let timeout = !(previousMode ?? automaticEnabled) && status == Self.timeoutStatus
        // Save the pending notice before marking its heartbeat as consumed.
        if timeout { recordTimeout() }
        defaults.set(token, forKey: Key.warningToken)
        return timeout ? .timeoutPanel : .small
    }

    private func isLive(_ key: String, now: Date) -> Bool {
        guard let date = defaults.object(forKey: key) as? Date else { return false }
        if now.timeIntervalSince(date) < Self.lifetime { return true }
        if key == Key.recoveryDate { clearRecovery() }
        else { defaults.removeObject(forKey: key) }
        return false
    }

    private func clearRecovery() {
        defaults.removeObject(forKey: Key.recoveryDate)
        defaults.removeObject(forKey: Key.signalFailed)
    }
}
