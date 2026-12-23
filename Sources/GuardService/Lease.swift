import Foundation
import GuardCore

final class Endpoint: NSObject, RecoveryService {
    let id = UUID()
    let uid: uid_t
    let sessions: Sessions
    init(uid: uid_t, sessions: Sessions) {
        self.uid = uid
        self.sessions = sessions
    }
    func heartbeat(automatic: Bool, diagnostic: Bool, generation: String,
                   reply: @escaping (String, String, String, Bool, Bool) -> Void) {
        guard generation.utf8.count == 36, UUID(uuidString: generation) != nil,
              uid >= 501, PlatformState.consoleUID() == uid else {
            suspend()
            reply("활성 사용자 확인 대기", "", "", false, false)
            return
        }
        let s = sessions.beat(uid: uid, connection: id, generation: generation,
                              automatic: automatic, diagnostic: diagnostic)
        reply(s.text, s.event, s.warning, s.cancellable, s.verifying)
    }
    func suspend() { sessions.end(id) }
}

final class Server: NSObject, NSXPCListenerDelegate {
    let sessions = Sessions()
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let uid = connection.effectiveUserIdentifier
        guard uid >= 501, uid == PlatformState.consoleUID(),
              let requirement = Bridge.requirement(for: Bridge.client) else { return false }
        connection.setCodeSigningRequirement(requirement)
        let endpoint = Endpoint(uid: uid, sessions: sessions)
        connection.exportedInterface = NSXPCInterface(with: RecoveryService.self)
        connection.exportedObject = endpoint
        connection.invalidationHandler = { endpoint.suspend() }
        connection.interruptionHandler = { endpoint.suspend() }
        connection.resume()
        return true
    }
}
