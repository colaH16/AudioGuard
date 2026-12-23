import Foundation
import GuardCore

final class Endpoint: NSObject, RecoveryService {
    let id = UUID()
    let uid: uid_t
    let sessions: Sessions
    private weak var connection: NSXPCConnection?
    private let lock = NSLock()
    private var handshake = ConnectionHandshake()

    init(uid: uid_t, sessions: Sessions, connection: NSXPCConnection) {
        self.uid = uid
        self.sessions = sessions
        self.connection = connection
    }

    private var eligible: Bool {
        uid >= 501 && PlatformState.consoleUID() == uid && PlatformState.isUnlocked()
    }

    func negotiate(version: Int, reply: @escaping (Bool) -> Void) {
        let accepted = lock.withLock {
            let accepted = handshake.negotiate(version: version, eligible: eligible)
            if !accepted { sessions.end(id) }
            return accepted
        }
        reply(accepted)
    }

    func heartbeat(automatic: Bool, diagnostic: Bool, generation: String,
                   reply: @escaping (String, String, String, Bool, Bool) -> Void) {
        let snapshot: Snapshot? = lock.withLock {
            let validGeneration = generation.utf8.count == 36 && UUID(uuidString: generation) != nil
            guard handshake.authorize(eligible: validGeneration && eligible) else {
                sessions.end(id)
                return nil
            }
            return sessions.beat(uid: uid, connection: id, generation: generation,
                                 automatic: automatic, diagnostic: diagnostic)
        }
        guard let snapshot else {
            reply("도우미 연결 확인 대기 · 자동 복구 보류", "", "", false, false)
            connection?.invalidate()
            return
        }
        reply(snapshot.text, snapshot.event, snapshot.warning, snapshot.cancellable, snapshot.verifying)
    }

    func suspend() {
        lock.withLock { sessions.end(id) }
    }

    func revoke() {
        lock.withLock {
            handshake.revoke()
            sessions.end(id)
        }
    }
}

final class Server: NSObject, NSXPCListenerDelegate {
    let sessions = Sessions()
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let uid = connection.effectiveUserIdentifier
        guard uid >= 501, uid == PlatformState.consoleUID(),
              let requirement = Bridge.requirement(for: Bridge.client) else { return false }
        connection.setCodeSigningRequirement(requirement)
        let endpoint = Endpoint(uid: uid, sessions: sessions, connection: connection)
        connection.exportedInterface = NSXPCInterface(with: RecoveryService.self)
        connection.exportedObject = endpoint
        connection.invalidationHandler = { endpoint.revoke() }
        connection.interruptionHandler = { endpoint.revoke() }
        connection.resume()
        return true
    }
}
