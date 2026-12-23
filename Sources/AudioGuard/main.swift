import AppKit
import Darwin
import GuardCore

@MainActor
private final class Coordinator: NSObject, NSApplicationDelegate {
    private enum Preference {
        static let paused = "AudioGuard.paused"
        static let diagnostic = "AudioGuard.diagnostic"
        static let automatic = "AudioGuard.automatic"
        static let incident = "AudioGuard.lastRecoveryToken"
    }

    private let defaults = UserDefaults.standard
    private let signingRequirement = Bridge.requirement(for: Bridge.service)
    private let probeQueue = DispatchQueue(label: "AudioGuard.localProbe", qos: .utility)
    private let runner = ProbeRunner()
    private var ui: GuardUI?
    private var singleton: Int32 = -1
    private var timer: Timer?
    private var connection: NSXPCConnection?
    private var connectionID: UUID?
    private var request: UUID?
    private var sentAt: Double = 0
    private var generation = UUID()
    private var active = false
    private var sleeping = false
    private var sessionInactive = false
    private var stopping = false
    private enum ConnectionPhase { case disconnected, negotiating, ready }
    private enum HelperAction: String { case install, remove }

    private var phase: ConnectionPhase = .disconnected
    private var negotiationDeadline: Double = 0
    private var hadLease = false
    private var helperPresent = false
    private var nextPresenceCheck: Double = 0
    private var nextConnectionAttempt: Double = 0
    private var retryDelay: Double = 2
    private var helperAction: HelperAction?
    private var helperIssue = ""
    private var daemonManaged: Bool { phase == .ready }
    private var canCancel = false
    private var warningToken = ""
    private var status = "감시를 시작하는 중"
    private var operationError = ""
    private var local = Detector()
    private var localBusy = false
    private var localUnreaped = false
    private var nextProbe: Double = 0
    private var localHardware: UInt64?
    private var localDeviceCount: Int?

    private var paused: Bool { defaults.bool(forKey: Preference.paused) }
    private var diagnostic: Bool { defaults.bool(forKey: Preference.diagnostic) }
    private var automatic: Bool { defaults.bool(forKey: Preference.automatic) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: [Preference.diagnostic: true, Preference.automatic: true])
        guard takeInstanceLock() else {
            NSApp.terminate(nil)
            return
        }
        let ui = GuardUI()
        self.ui = ui
        ui.onPause = { [weak self] in self?.change(Preference.paused, to: $0) }
        ui.onDiagnostic = { [weak self] in self?.change(Preference.diagnostic, to: $0) }
        ui.onAutomatic = { [weak self] in self?.change(Preference.automatic, to: $0) }
        ui.onCancel = { [weak self] in self?.renewGeneration() }
        ui.onInstall = { [weak self] in self?.manageHelper(.install) }
        ui.onUninstall = { [weak self] in self?.manageHelper(.remove) }
        ui.onQuit = { NSApp.terminate(nil) }

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(resigned), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(resumed), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(screenChanged), name: .init("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(screenChanged), name: .init("com.apple.screenIsUnlocked"), object: nil)
        let tick = Timer(timeInterval: 0.6, target: self, selector: #selector(poll), userInfo: nil, repeats: true)
        timer = tick
        RunLoop.main.add(tick, forMode: .common)
        // A previous instance may have exited while its last daemon heartbeat was live.
        nextProbe = Bridge.now + 8
        poll()
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopping = true
        disconnect()
        timer?.invalidate()
        timer = nil
        if singleton >= 0 { close(singleton) }
    }

    private func takeInstanceLock() -> Bool {
        guard let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return false
        }
        let path = cache.appendingPathComponent(Bridge.client + ".lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return false
        }
        singleton = fd
        return true
    }

    private func change(_ key: String, to value: Bool) {
        defaults.set(value, forKey: key)
        renewGeneration()
    }

    private func renewGeneration() {
        generation = UUID()
        canCancel = false
        if hadLease {
            disconnect()
            nextConnectionAttempt = Bridge.now
        }
        poll()
    }

    @objc private func willSleep() {
        sleeping = true
        becameInactive()
    }

    @objc private func didWake() {
        sleeping = false
        resetLocal(grace: 30)
        status = "잠자기 복귀 후 오디오 장치가 안정되기를 기다리는 중"
        renewGeneration()
    }

    @objc private func resigned() {
        sessionInactive = true
        becameInactive()
    }

    @objc private func resumed() {
        sessionInactive = false
        poll()
    }

    @objc private func screenChanged() { poll() }

    private func becameInactive() {
        active = false
        generation = UUID()
        canCancel = false
        disconnect()
        resetLocal(grace: 30)
        status = "활성 사용자 세션을 기다리는 중"
        refresh()
    }

    private func resetLocal(grace: Double) {
        local.reset(at: Bridge.now, grace: grace)
        localHardware = nil
        localDeviceCount = nil
        nextProbe = Bridge.now + grace
    }

    @objc private func poll() {
        guard !stopping else { return }
        let now = Bridge.now
        updateHelperPresence(at: now)
        guard !sleeping, !sessionInactive,
              PlatformState.consoleUID() == getuid(), PlatformState.isUnlocked() else {
            if active { becameInactive() }
            else {
                status = "활성 사용자 세션을 기다리는 중"
                refresh()
            }
            return
        }
        if !active {
            active = true
            generation = UUID()
            canCancel = false
        }
        if helperPresent, helperAction == nil, signingRequirement != nil {
            switch phase {
            case .disconnected:
                if now >= nextConnectionAttempt { connect() }
            case .negotiating:
                if now >= negotiationDeadline { connectionLost() }
            case .ready:
                if request != nil, now - sentAt > 2 { connectionLost() }
            }
        }
        if daemonManaged {
            if localUnreaped { beginLocalProbe(reapOnly: true) }
            if !localBusy && !localUnreaped { heartbeat() }
        } else {
            beginLocalProbe(reapOnly: false)
        }
        refresh()
    }

    private func updateHelperPresence(at now: Double) {
        guard now >= nextPresenceCheck else { return }
        nextPresenceCheck = now + 2
        let present = FileManager.default.fileExists(atPath: HelperLayout.plist)
        guard present != helperPresent else { return }
        helperPresent = present
        disconnect()
        helperIssue = ""
        retryDelay = 2
        nextConnectionAttempt = now
    }

    private func heartbeat() {
        guard request == nil, let connection, let id = connectionID else { return }
        let token = UUID()
        let current = generation
        request = token
        sentAt = Bridge.now
        let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connectionID == id, self.request == token else { return }
                self.connectionLost()
            }
        }
        guard let service = proxy as? RecoveryService else {
            connectionLost()
            return
        }
        hadLease = true
        service.heartbeat(automatic: !paused && automatic, diagnostic: diagnostic, generation: current.uuidString) {
            [weak self] status, incident, warning, canCancel, verifying in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connectionID == id, self.request == token,
                      self.generation == current, self.active, !self.stopping else { return }
                guard Bridge.now - self.sentAt <= 2 else {
                    self.connectionLost()
                    return
                }
                self.request = nil
                self.retryDelay = 2
                self.helperIssue = ""
                self.status = status
                self.canCancel = canCancel && self.automatic && !self.paused
                if !incident.isEmpty, incident != self.defaults.string(forKey: Preference.incident) {
                    self.ui?.presentRecovery(failed: incident.hasPrefix("failed:"))
                    self.defaults.set(incident, forKey: Preference.incident)
                }
                if !warning.isEmpty, warning != self.warningToken {
                    self.warningToken = warning
                    self.ui?.alert(status)
                }
                if verifying, status.isEmpty { self.status = "복구 확인 중" }
                self.refresh()
            }
        }
    }

    private func connect() {
        guard let signingRequirement else { return }
        let id = UUID()
        let connection = NSXPCConnection(machServiceName: Bridge.service, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: RecoveryService.self)
        connection.setCodeSigningRequirement(signingRequirement)
        let lost: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connectionID == id else { return }
                self.connectionLost()
            }
        }
        connection.interruptionHandler = lost
        connection.invalidationHandler = lost
        self.connection = connection
        connectionID = id
        phase = .negotiating
        negotiationDeadline = Bridge.now + 2
        connection.resume()

        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in lost() }
        guard let service = proxy as? RecoveryService else {
            connectionLost()
            return
        }
        service.negotiate(version: Bridge.protocolVersion) { [weak self] compatible in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connectionID == id, self.phase == .negotiating,
                      self.active, !self.stopping else { return }
                guard Bridge.now <= self.negotiationDeadline else {
                    self.connectionLost()
                    return
                }
                guard compatible else {
                    self.connectionLost("앱과 도우미 버전이 호환되지 않아요. 메뉴에서 도우미를 업데이트해 주세요.")
                    return
                }
                self.phase = .ready
                self.helperIssue = ""
                self.poll()
            }
        }
    }

    private func disconnect() {
        let previous = connection
        if hadLease {
            let proxy = previous?.remoteObjectProxyWithErrorHandler { _ in }
            (proxy as? RecoveryService)?.suspend()
            // Let a last in-flight heartbeat expire and its existing probe finish before local detection.
            resetLocal(grace: max(8, nextProbe - Bridge.now))
        }
        connectionID = nil
        connection = nil
        phase = .disconnected
        hadLease = false
        request = nil
        canCancel = false
        previous?.invalidate()
    }

    private func connectionLost(
        _ message: String = "도우미 연결 또는 서명을 확인하지 못했어요. 감지 전용으로 유지하며 다시 시도해요."
    ) {
        if hadLease { status = "감지 전용 · 이전 도우미 검사가 끝나기를 기다리는 중" }
        disconnect()
        helperIssue = message
        nextConnectionAttempt = Bridge.now + retryDelay
        retryDelay = min(30, retryDelay * 2)
        refresh()
    }

    private func beginLocalProbe(reapOnly: Bool) {
        let now = Bridge.now
        guard !localBusy, now >= nextProbe else { return }
        localBusy = true
        nextProbe = now + 5
        let runner = self.runner
        let current = generation
        probeQueue.async { [weak self] in
            let hardware = reapOnly ? nil : PlatformState.hardwareChangeStamp()
            let result = runner.run(executable: Bridge.probe, timeout: reapOnly ? 0 : 3)
            let after = reapOnly ? nil : PlatformState.hardwareChangeStamp()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.localBusy = false
                self.localUnreaped = result == .unreaped
                guard self.active, !self.stopping, !self.daemonManaged,
                      self.generation == current, !reapOnly else { return }
                self.processLocal(result, hardware: hardware, after: after)
            }
        }
    }

    private func processLocal(_ result: ProbeResult, hardware: UInt64?, after: UInt64?) {
        let now = Bridge.now
        var changed = hardware != after || (localHardware != nil && localHardware != after)
        localHardware = after
        if case .devices(let count) = result {
            changed = changed || (localDeviceCount != nil && localDeviceCount != count)
            localDeviceCount = count
        }
        if changed {
            local.reset(at: now)
            nextProbe = now + 30
            status = "감지 전용 · 오디오 장치 구성이 안정되기를 기다리는 중"
            refresh()
            return
        }

        switch local.feed(result, at: now, enabled: false) {
        case .unarmed:
            status = "감지 전용 · 정상 응답을 확인하기 전에 장치 조회가 지연됐어요"
            ui?.alert(status)
        case .notify:
            status = "감지 전용 · 오디오 장치 조회가 연속으로 지연됐어요"
            ui?.alert(status)
        default:
            switch result {
            case .devices(let count):
                status = count > 0 ? "감지 전용 · 오디오 장치 \(count)개 응답" : "감지 전용 · 오디오 장치를 찾지 못했어요"
            case .invalid:
                status = "감지 전용 · 오디오 장치 검사 실패"
            case .unreaped:
                status = "감지 전용 · 이전 검사가 끝나기를 기다리는 중"
            case .timeout:
                break
            }
        }
        refresh()
    }

    private func manageHelper(_ action: HelperAction) {
        guard signingRequirement != nil, !stopping, helperAction == nil else { return }
        helperAction = action
        operationError = ""
        generation = UUID()
        disconnect()
        canCancel = false
        refresh()

        HelperAuthorization.run(action.rawValue) { [weak self] success in
            guard let self, !self.stopping, self.helperAction == action else { return }
            self.helperAction = nil
            if success && action == .remove {
                NSApp.terminate(nil)
                return
            }
            if !success {
                self.operationError = action == .remove
                    ? "도우미 제거를 완료하지 못했어요. 관리자 인증과 기존 도우미 상태를 확인해 주세요."
                    : "도우미 설치 또는 업데이트를 완료하지 못했어요. 관리자 인증과 기존 도우미 상태를 확인해 주세요."
            }
            self.nextPresenceCheck = 0
            self.nextConnectionAttempt = Bridge.now
            self.retryDelay = 2
            self.poll()
        }
    }

    private func refresh() {
        let helperStatus: String
        if let helperAction {
            helperStatus = helperAction == .remove
                ? "자동 복구 도우미를 제거하는 중"
                : "관리자 인증 후 자동 복구 도우미를 설정하는 중"
        } else if signingRequirement == nil {
            helperStatus = "앱 서명을 확인할 수 없어 감지만 해요."
        } else if !helperPresent {
            helperStatus = "도우미 미설치 · 자동 복구 설치에 관리자 인증이 필요해요."
        } else if !helperIssue.isEmpty {
            helperStatus = helperIssue
        } else if daemonManaged {
            helperStatus = active ? "자동 복구 도우미 연결됨" : "도우미 설치됨 · 활성 사용자 확인 대기"
        } else {
            helperStatus = "도우미 설치됨 · 연결과 버전 확인 대기"
        }
        ui?.showError(operationError)
        ui?.update(status: status, paused: paused, diagnostic: diagnostic, automatic: automatic,
                   installed: helperPresent, canCancel: canCancel, canManage: signingRequirement != nil,
                   helperStatus: helperStatus, managing: helperAction != nil)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let coordinator = Coordinator()
    app.setActivationPolicy(.accessory)
    app.delegate = coordinator
    withExtendedLifetime(coordinator) { app.run() }
}
