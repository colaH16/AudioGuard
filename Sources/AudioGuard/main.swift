import AppKit
import Darwin
import GuardCore
import ServiceManagement

@MainActor
private final class Coordinator: NSObject, NSApplicationDelegate {
    private enum Preference {
        static let paused = "AudioGuard.paused"
        static let diagnostic = "AudioGuard.diagnostic"
        static let automatic = "AudioGuard.automatic"
        static let incident = "AudioGuard.lastRecoveryToken"
    }

    private let defaults = UserDefaults.standard
    private let manager = SMAppService.daemon(plistName: Bridge.service + ".plist")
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
    private var daemonManaged = false
    private var canCancel = false
    private var warningToken = ""
    private var serviceStatus: SMAppService.Status = .notRegistered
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
        ui.onInstall = { [weak self] in self?.install() }
        ui.onUninstall = { [weak self] in self?.uninstall() }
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
        nextProbe = Bridge.now + 6
        poll()
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopping = true
        suspend()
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
        request = nil
        refresh()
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
        suspend()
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

    private func suspend() {
        request = nil
        let proxy = connection?.remoteObjectProxyWithErrorHandler { _ in }
        (proxy as? RecoveryService)?.suspend()
    }

    @objc private func poll() {
        guard !stopping else { return }
        serviceStatus = signingRequirement == nil ? .notRegistered : manager.status
        let registered = serviceStatus == .enabled
        let managed = registered && signingRequirement != nil
        if managed != daemonManaged {
            if daemonManaged {
                suspend()
                disconnect()
                let grace = max(6, nextProbe - Bridge.now)
                resetLocal(grace: grace)
            }
            daemonManaged = managed
            generation = UUID()
            canCancel = false
        }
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
        if daemonManaged {
            if localUnreaped { beginLocalProbe(reapOnly: true) }
            if !localBusy && !localUnreaped { heartbeat() }
        } else {
            beginLocalProbe(reapOnly: false)
        }
        refresh()
    }

    private func heartbeat() {
        if request != nil {
            guard Bridge.now - sentAt > 2 else { return }
            disconnect()
            status = "자동 복구 도우미 응답을 기다리는 중"
            canCancel = false
        }
        if connection == nil { connect() }
        guard let connection, let id = connectionID else { return }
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
        service.heartbeat(automatic: !paused && automatic, diagnostic: diagnostic, generation: current.uuidString) {
            [weak self] status, incident, warning, canCancel, verifying in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connectionID == id, self.request == token,
                      self.generation == current, self.active, !self.stopping else { return }
                self.request = nil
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
        connection.resume()
    }

    private func disconnect() {
        let previous = connection
        connectionID = nil
        connection = nil
        request = nil
        previous?.invalidate()
    }

    private func connectionLost() {
        disconnect()
        canCancel = false
        if active && !stopping {
            status = "자동 복구 도우미에 연결할 수 없어요. 연결을 다시 시도하는 중"
            refresh()
        }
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

    private func install() {
        guard !stopping else { return }
        let installedPath = "/Applications/AudioGuard.app"
        let bundle = Bundle.main
        guard bundle.bundleURL.standardizedFileURL.path == installedPath,
              bundle.bundleURL.resolvingSymlinksInPath().path == installedPath,
              bundle.bundleIdentifier == Bridge.client, signingRequirement != nil,
              let attrs = try? FileManager.default.attributesOfItem(atPath: installedPath),
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == 0 else {
            operationError = "관리자가 소유하는 서명된 앱을 응용 프로그램 폴더에 설치해야 해요."
            refresh()
            return
        }
        do {
            try manager.register()
            operationError = ""
        } catch {
            operationError = "자동 복구 도우미를 등록하지 못했어요."
        }
        if manager.status == .requiresApproval { operationError = "시스템 설정의 로그인 항목에서 도우미를 승인해 주세요." }
        renewGeneration()
    }

    private func uninstall() {
        guard signingRequirement != nil, !stopping, Bundle.main.bundleURL.standardizedFileURL.path == "/Applications/AudioGuard.app" else { return }
        stopping = true
        suspend()
        canCancel = false
        status = "자동 복구 도우미를 제거하는 중"
        refresh()
        Task { @MainActor in
            do {
                try await manager.unregister()
                NSApp.terminate(nil)
            } catch {
                stopping = false
                operationError = "자동 복구 도우미를 제거하지 못했어요."
                renewGeneration()
            }
        }
    }

    private func refresh() {
        let registered = serviceStatus == .enabled || serviceStatus == .requiresApproval
        let error: String
        if operationError == "시스템 설정의 로그인 항목에서 도우미를 승인해 주세요.", serviceStatus == .enabled {
            operationError = ""
        }
        if signingRequirement == nil {
            error = operationError
        } else if serviceStatus == .requiresApproval && operationError.isEmpty {
            error = "시스템 설정의 로그인 항목에서 도우미를 승인해 주세요."
        } else {
            error = operationError
        }
        ui?.showError(error)
        ui?.update(status: status, paused: paused, diagnostic: diagnostic, automatic: automatic && registered,
                   installed: registered, canCancel: canCancel, canManage: signingRequirement != nil && Bundle.main.bundleURL.standardizedFileURL.path == "/Applications/AudioGuard.app")
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let coordinator = Coordinator()
    app.setActivationPolicy(.accessory)
    app.delegate = coordinator
    withExtendedLifetime(coordinator) { app.run() }
}
