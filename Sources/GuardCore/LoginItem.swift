import ServiceManagement

@MainActor
package final class LoginItem {
    package enum State: Equatable { case off, on, approval, unavailable }

    // A missing main-app entry must not disable the first registration.
    // Only an explicit user action can attempt registration, and the OS
    // must confirm the result before the menu shows it as enabled.
    package static func state(for status: SMAppService.Status) -> State {
        switch status {
        case .notRegistered, .notFound: return .off
        case .enabled: return .on
        case .requiresApproval: return .approval
        @unknown default: return .unavailable
        }
    }

    package private(set) var state: State
    package private(set) var busy: Bool
    package private(set) var error: String?

    private let read: () -> State
    private let register: () throws -> Void
    private let unregister: () async throws -> Void

    package init(
        read: @escaping () -> State,
        register: @escaping () throws -> Void,
        unregister: @escaping () async throws -> Void
    ) {
        self.read = read
        self.register = register
        self.unregister = unregister
        self.state = read()
        self.busy = false
        self.error = nil
    }

    /// Read-only. Keeps the last error until the OS state actually changes.
    package func refresh() {
        guard !busy else { return }
        let current = read()
        guard current != state else { return }
        state = current
        error = nil
    }

    package func toggle() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }

        // A stale click must not invert a state the user has not seen.
        let current = read()
        guard current == state else {
            state = current
            error = nil
            return
        }
        guard current != .unavailable else { return }

        error = nil
        let enabling = current == .off
        do {
            if enabling { try register() } else { try await unregister() }
        } catch {
            // An external approval or removal may race the request.
            // Report the API failure without contradicting the refreshed checkmark.
            state = read()
            self.error = "로그인 항목 변경 중 오류가 발생했어요. 현재 설정을 확인해 주세요."
            return
        }

        // Always display what the OS reports, never the requested value.
        state = read()
        if enabling {
            if state != .approval && state != .on {
                error = "로그인 시 실행을 켜지 못했어요."
            }
        } else if state != .off {
            error = "로그인 시 실행을 끄지 못했어요."
        }
    }
}
