import Foundation

package struct Lease: Equatable {
    package let uid: uid_t
    package let connection: UUID
    package let generation: String
    package let automatic: Bool
    package let diagnostic: Bool
    package let epoch: UUID
}

package struct Snapshot {
    package var text = "정상 응답 확인 중"
    package var event = ""
    package var warning = ""
    package var cancellable = false
    package var verifying = false
}

/// The worker may block inside a probe. IPC invalidation and cancellation must not
/// queue behind that probe. The lease is deliberately short and includes sleep.
package final class Sessions: @unchecked Sendable {
    private let lock = NSLock()
    private var lease: Lease?
    private var expires: UInt64 = 0
    private var result = Snapshot()
    private var lastOwner: uid_t?
    private let time: () -> UInt64
    package init(time: @escaping () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }) {
        self.time = time
    }
    private var ticks: UInt64 { time() }

    package func beat(uid: uid_t, connection: UUID, generation: String, automatic: Bool, diagnostic: Bool) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let now = ticks
        if lastOwner != uid { result = Snapshot(); lastOwner = uid }
        if now >= expires || lease?.uid != uid || lease?.connection != connection || lease?.generation != generation ||
            lease?.automatic != automatic || lease?.diagnostic != diagnostic {
            lease = Lease(uid: uid, connection: connection, generation: generation,
                          automatic: automatic, diagnostic: diagnostic, epoch: UUID())
            result.cancellable = false
        }
        expires = now + 2_500_000_000
        return result
    }

    package func end(_ token: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if lease?.connection == token { lease = nil }
    }

    package var current: Lease? {
        lock.lock()
        defer { lock.unlock() }
        return ticks < expires ? lease : nil
    }

    package func report(_ session: Lease, text: String, warn: Bool = false, event: String? = nil,
                cancel: Bool = false, verifying: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        guard lastOwner == session.uid else { return }
        if let event { result.event = event }
        guard lease == session else { return }
        result.text = text
        if warn { result.warning = UUID().uuidString }
        result.cancellable = cancel
        result.verifying = verifying
    }
}
