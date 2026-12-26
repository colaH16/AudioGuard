import AppKit
import Darwin
import GuardCore
import ServiceManagement

@MainActor
final class GuardUI: NSObject, NSMenuDelegate {
    var onPause: ((Bool) -> Void)?
    var onCancel: (() -> Void)?
    var onDiagnostic: ((Bool) -> Void)?
    var onAutomatic: ((Bool) -> Void)?
    var onInstall: (() -> Void)?
    var onUninstall: (() -> Void)?
    var onQuit: (() -> Void)?

    private let defaults = UserDefaults.standard
    private let threadKey = "AudioGuard.codexThreadID"
    private let notices = NoticeStore(defaults: .standard)
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let helperLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let statusLine = NSMenuItem(title: "감시를 시작하는 중", action: nil, keyEquivalent: "")
    private let errorLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let guidanceLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let panel = NSPanel(
        contentRect: .zero,
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: true
    )

    private let alertPanel = NSPanel(
        contentRect: .zero,
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: true
    )
    private var activeAlert: UUID?

    private var paused = false
    private var diagnostic = true
    private var automatic = true
    private var pendingGeneration = UUID()
    private var openingConversation = false
    private var connectionError = ""
    private var sessionInactive = false
    private var screenLocked = false
    private lazy var login = LoginItem(
        read: { LoginItem.state(for: SMAppService.mainApp.status) },
        register: { try SMAppService.mainApp.register() },
        unregister: { try await SMAppService.mainApp.unregister() }
    )
    private lazy var loginItem = makeItem("로그인 시 실행", #selector(toggleLogin))
    private lazy var loginSettings = makeItem("로그인 항목 설정 열기…", #selector(openLoginSettings))
    private let loginError = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private lazy var pauseItem = makeItem("자동 복구 일시 중지", #selector(togglePause))
    private lazy var cancelItem = makeItem("이번 장애의 복구 취소", #selector(cancel))
    private lazy var diagnosticItem = makeItem("재시작 전 진단 수집", #selector(toggleDiagnostic))
    private lazy var detectionItem = makeItem("감지 전용", #selector(toggleDetectionOnly))
    private lazy var installItem = makeItem("자동 복구 도우미 설치…", #selector(install))
    private lazy var uninstallItem = makeItem("자동 복구 도우미 제거…", #selector(uninstall))

    override init() {
        super.init()
        // LSUIElement apps need the standard responder-chain actions too.
        let mainMenu = NSMenu()
        let edit = NSMenu(title: "편집")
        for (title, selector, key) in [
            ("잘라내기", #selector(NSText.cut(_:)), "x"),
            ("복사", #selector(NSText.copy(_:)), "c"),
            ("붙여넣기", #selector(NSText.paste(_:)), "v"),
            ("전체 선택", #selector(NSText.selectAll(_:)), "a")
        ] {
            edit.addItem(withTitle: title, action: selector, keyEquivalent: key)
        }
        let entry = NSMenuItem(title: "편집", action: nil, keyEquivalent: "")
        entry.submenu = edit
        mainMenu.addItem(entry)
        NSApp.mainMenu = mainMenu
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let versionItem = NSMenuItem(title: "AudioGuard \(version) (\(build))", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false

        menu.autoenablesItems = false
        menu.delegate = self
        loginError.isEnabled = false
        loginError.isHidden = true
        loginSettings.isHidden = true
        [statusLine, helperLine, errorLine, guidanceLine, .separator(), pauseItem, cancelItem, detectionItem,
         diagnosticItem, .separator(), makeItem("진단 기록 보기", #selector(showDiagnostics)),
         makeItem("ChatGPT 대화 연결 설정…", #selector(setConversation)), .separator(),
         loginItem, loginSettings, loginError, installItem, uninstallItem, .separator(),
         versionItem, makeItem("AudioGuard 종료", #selector(quit))]
            .forEach(menu.addItem)
        statusItem.menu = menu

        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovableByWindowBackground = false
        panel.backgroundColor = .windowBackgroundColor
        panel.hasShadow = true
        panel.title = "AudioGuard"
        alertPanel.isFloatingPanel = true
        alertPanel.becomesKeyOnlyIfNeeded = true
        alertPanel.hidesOnDeactivate = false
        alertPanel.level = .floating
        alertPanel.collectionBehavior = panel.collectionBehavior
        alertPanel.animationBehavior = .none
        alertPanel.hasShadow = true
        alertPanel.ignoresMouseEvents = true
        alertPanel.title = "AudioGuard"

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(self, selector: #selector(sessionBecameActive),
                                    name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(sessionResignedActive),
                                    name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        let distributedCenter = DistributedNotificationCenter.default()
        distributedCenter.addObserver(self, selector: #selector(didLock),
                                      name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        distributedCenter.addObserver(self, selector: #selector(didUnlock),
                                      name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(displayPending),
                                               name: NSApplication.didChangeScreenParametersNotification,
                                               object: nil)
        update(status: statusLine.title, paused: false, diagnostic: true,
               automatic: true, installed: false, canCancel: false)
        displayPending()
    }

    func update(status: String, paused: Bool, diagnostic: Bool, automatic: Bool,
                installed: Bool, canCancel: Bool, canManage: Bool = false,
                helperStatus: String = "", managing: Bool = false) {
        self.paused = paused
        self.diagnostic = diagnostic
        self.automatic = automatic
        statusLine.title = status
        helperLine.title = helperStatus
        helperLine.isHidden = helperStatus.isEmpty
        pauseItem.state = paused ? .on : .off
        diagnosticItem.state = diagnostic ? .on : .off
        detectionItem.state = installed && canManage && automatic ? .off : .on
        cancelItem.isEnabled = canCancel
        installItem.title = installed ? "자동 복구 도우미 업데이트…" : "자동 복구 도우미 설치…"
        installItem.isHidden = !canManage
        installItem.isEnabled = !managing
        detectionItem.isEnabled = installed && canManage && !managing
        diagnosticItem.isEnabled = installed && canManage && !managing
        pauseItem.isEnabled = installed && canManage && !managing
        uninstallItem.isHidden = !installed || !canManage
        uninstallItem.isEnabled = !managing
        refreshStatusIcon()
    }

    func presentRecovery(failed: Bool = false) {
        notices.recordRecovery(failed: failed)
        noticeChanged()
    }

    func presentTimeout() {
        notices.recordTimeout()
        noticeChanged()
    }

    func presentHelperWarning(token: String, status: String, automaticEnabled: Bool) {
        switch notices.helperWarning(token: token, status: status, automaticEnabled: automaticEnabled) {
        case .timeoutPanel: noticeChanged()
        case .small: alert(status)
        case .none: break
        }
    }

    private func noticeChanged() {
        pendingGeneration = UUID()
        connectionError = ""
        displayPending()
    }

    func alert(_ text: String) {
        guard let screen = activeScreen else { return }
        let visible = screen.visibleFrame
        let width = min(360, visible.width - 32)
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.preferredMaxLayoutWidth = width - 40
        label.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            label.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            label.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])
        let height = max(64, label.fittingSize.height + 32)
        alertPanel.setFrame(NSRect(x: visible.maxX - width - 16, y: visible.maxY - height - 16,
                                   width: width, height: height), display: false)
        alertPanel.contentView = content
        alertPanel.orderFrontRegardless()

        let token = UUID()
        activeAlert = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.activeAlert == token else { return }
            self.alertPanel.orderOut(nil)
            self.activeAlert = nil
        }
    }

    func showError(_ text: String) {
        errorLine.title = text
        refreshStatusIcon()
    }

    private var threadID: UUID? {
        defaults.string(forKey: threadKey).flatMap(UUID.init(uuidString:))
    }

    private func refreshStatusIcon() {
        errorLine.isHidden = errorLine.title.isEmpty
        guidanceLine.isHidden = guidanceLine.title.isEmpty
        let hasError = !errorLine.isHidden || statusLine.title.contains("실패")
        let symbol = hasError ? "exclamationmark.triangle" : paused ? "pause.circle" : "waveform.path"
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "AudioGuard")
        statusItem.button?.toolTip = "AudioGuard · \(statusLine.title)"
    }

    private func makeItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        login.refresh()
        updateLoginItems()
    }

    private func updateLoginItems() {
        let pending = login.state == .approval
        loginItem.title = pending ? "로그인 시 실행 승인 대기 · 등록 취소" : "로그인 시 실행"
        loginItem.state = pending ? .mixed : (login.state == .on ? .on : .off)
        loginItem.isEnabled = !login.busy && login.state != .unavailable
        loginSettings.isHidden = !pending && login.state != .unavailable && login.error == nil
        loginError.title = login.error ?? (login.state == .unavailable ? "로그인 항목을 확인할 수 없어요." : "")
        loginError.isHidden = loginError.title.isEmpty
    }

    @objc private func openLoginSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    @objc private func toggleLogin() {
        guard !login.busy && loginItem.isEnabled else { return }
        loginItem.isEnabled = false
        Task { @MainActor in
            await login.toggle()
            updateLoginItems()
            if let error = login.error { alert(error) }
            else if login.state == .approval { alert("시스템 설정의 로그인 항목에서 AudioGuard를 허용해 주세요.") }
        }
    }

    @objc private func togglePause() { onPause?(!paused) }
    @objc private func cancel() { onCancel?() }
    @objc private func toggleDiagnostic() { onDiagnostic?(!diagnostic) }
    @objc private func toggleDetectionOnly() { onAutomatic?(!automatic) }
    @objc private func quit() { onQuit?() }

    @objc private func install() {
        let alert = NSAlert()
        let updating = !uninstallItem.isHidden
        alert.messageText = updating ? "자동 복구 도우미를 업데이트할까요?" : "자동 복구 도우미를 설치할까요?"
        alert.informativeText = "관리자 인증과 정상 응답 확인이 끝나면 설정에 따라 자동 복구가 동작해요. 복구 중에는 통화나 녹음이 끊길 수 있어요."
        alert.addButton(withTitle: updating ? "업데이트" : "설치")
        alert.addButton(withTitle: "취소")
        if alert.runModal() == .alertFirstButtonReturn { onInstall?() }
    }

    @objc private func uninstall() {
        let alert = NSAlert()
        alert.messageText = "자동 복구 도우미를 제거할까요?"
        alert.informativeText = "관리자 인증이 필요해요. 제거가 끝나면 AudioGuard가 종료돼요."
        alert.addButton(withTitle: "제거")
        alert.addButton(withTitle: "취소")
        if alert.runModal() == .alertFirstButtonReturn { onUninstall?() }
    }

    @objc private func showDiagnostics() {
        let directory = URL(fileURLWithPath: "/Library/Application Support/AudioGuard/Diagnostics", isDirectory: true)
            .appendingPathComponent(String(getuid()), isDirectory: true)
        if !NSWorkspace.shared.open(directory) {
            guidanceLine.title = "이 계정의 진단 폴더를 열 수 없어요."
            refreshStatusIcon()
        } else {
            guidanceLine.title = ""
            refreshStatusIcon()
        }
    }

    @objc private func setConversation() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "ChatGPT 대화 연결 설정"
        alert.informativeText = "기존 대화 링크를 입력하세요. 테스트는 대화만 열고 설정을 저장하지 않아요."
        let settings = ConversationSettingsView()
        let input = settings.input
        if let threadID, let url = ConversationLink.canonicalURL(for: threadID) {
            input.stringValue = url.absoluteString
        }
        alert.accessoryView = settings
        alert.window.initialFirstResponder = input
        alert.addButton(withTitle: "저장")
        alert.addButton(withTitle: "취소")
        alert.addButton(withTitle: "연결 해제")
        while true {
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                guard let id = ConversationLink.parse(input.stringValue) else {
                    alert.informativeText = "codex://threads/ 뒤에 UUID만 있는 주소를 입력해 주세요."
                    continue
                }
                defaults.set(id.uuidString, forKey: threadKey)
            case .alertThirdButtonReturn:
                defaults.removeObject(forKey: threadKey)
            default:
                return
            }
            connectionError = ""
            displayPending()
            return
        }
    }

    @objc private func sessionBecameActive() {
        sessionInactive = false
        displayPending()
    }

    @objc private func sessionResignedActive() {
        sessionInactive = true
        panel.orderOut(nil)
        alertPanel.orderOut(nil)
    }

    @objc private func didLock() {
        screenLocked = true
        panel.orderOut(nil)
        alertPanel.orderOut(nil)
    }

    @objc private func didUnlock() {
        screenLocked = false
        displayPending()
    }

    private var activeScreen: NSScreen? {
        guard !sessionInactive, !screenLocked,
              let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true,
              session["CGSSessionScreenIsLocked"] as? Bool != true,
              (session[kCGSessionUserIDKey as String] as? NSNumber)?.uint32Value == getuid()
        else { return nil }
        let cursor = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main
    }

    @objc private func displayPending() {
        let pending = notices.pending()
        guard !pending.isEmpty, let screen = activeScreen else {
            panel.orderOut(nil)
            return
        }
        let visible = screen.visibleFrame
        let width = visible.width / sqrt(2)
        let height = visible.height / sqrt(2)
        panel.setFrame(NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2,
                              width: width, height: height), display: false)
        buildPanelContent(pending)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func buildPanelContent(_ pending: PendingNotice) {
        let content = NSView()
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "waveform.path", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 40, weight: .medium))
        icon.contentTintColor = .controlAccentColor
        let heading: String
        if let failed = pending.recoveryFailed {
            heading = failed ? "오디오 재시작 요청에 실패했어요" : "오디오 자동 복구를 실행했어요"
        } else {
            heading = "오디오 장치 조회에 응답이 없었어요"
        }
        let title = NSTextField(wrappingLabelWithString: heading)
        title.alignment = .center
        title.preferredMaxLayoutWidth = max(200, panel.frame.width - 48)
        title.font = .systemFont(ofSize: 28, weight: .semibold)
        let confirmation = makeButton("확인", #selector(acknowledge))
        confirmation.bezelStyle = .rounded

        let contentStack = NSStackView(views: [icon, title])
        contentStack.orientation = .vertical
        contentStack.alignment = .centerX
        contentStack.spacing = 20
        if pending.timeout {
            let message = pending.recoveryFailed == nil
                ? "자동 재시작은 하지 않았어요."
                : "다른 시점에도 장치 조회가 지연됐어요. 그때는 재시작하지 않았어요."
            let detail = NSTextField(wrappingLabelWithString: message)
            detail.alignment = .center
            detail.preferredMaxLayoutWidth = title.preferredMaxLayoutWidth
            detail.font = .systemFont(ofSize: 17)
            contentStack.addArrangedSubview(detail)
        }
        if threadID != nil {
            let conversation = makeButton("chatgpt에 요청 보내기!", #selector(openConversation))
            conversation.isEnabled = !openingConversation
            let buttons = NSStackView(views: [conversation, confirmation])
            buttons.spacing = 12
            contentStack.addArrangedSubview(buttons)
            let hint = NSTextField(labelWithString: "대화만 열려요. 요청은 직접 보내 주세요.")
            hint.textColor = .secondaryLabelColor
            contentStack.addArrangedSubview(hint)
            if !connectionError.isEmpty {
                let error = NSTextField(wrappingLabelWithString: connectionError)
                error.alignment = .center
                error.textColor = .systemRed
                error.preferredMaxLayoutWidth = 360
                contentStack.addArrangedSubview(error)
            }
        } else {
            contentStack.addArrangedSubview(confirmation)
        }
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            contentStack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            contentStack.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 20),
            contentStack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -20)
        ])
        panel.contentView = content
    }

    private func makeButton(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.controlSize = .large
        button.bezelStyle = .rounded
        return button
    }

    @objc private func acknowledge() {
        pendingGeneration = UUID()
        notices.acknowledge()
        connectionError = ""
        panel.orderOut(nil)
    }

    @objc private func openConversation() {
        guard !openingConversation, let threadID,
              !notices.pending().isEmpty else { return }
        openingConversation = true
        let generation = pendingGeneration
        displayPending()
        openThread(threadID) { [weak self] accepted in
            guard let self else { return }
            self.openingConversation = false
            guard self.pendingGeneration == generation else {
                self.displayPending()
                return
            }
            if accepted {
                self.acknowledge()
            } else {
                self.connectionFailed()
            }
        }
    }

    private func connectionFailed() {
        connectionError = "대화를 열 수 없어요. 메뉴 막대의 대화 연결 설정을 확인한 뒤 다시 시도해 주세요."
        displayPending()
    }
}

/// Both actions target the same app. Only the incident handler acknowledges a recovery.
@MainActor
private func openThread(_ id: UUID, completion: @escaping @MainActor (Bool) -> Void) {
    let workspace = NSWorkspace.shared
    guard let url = ConversationLink.canonicalURL(for: id),
          let app = workspace.urlForApplication(withBundleIdentifier: "com.openai.codex") else {
        completion(false)
        return
    }
    workspace.open([url], withApplicationAt: app, configuration: .init()) { application, error in
        let accepted = application != nil && error == nil
        // The settings alert runs its own modal event loop.
        RunLoop.main.perform(inModes: [.modalPanel, .default]) {
            MainActor.assumeIsolated { completion(accepted) }
        }
    }
}

@MainActor
private final class ConversationSettingsView: NSView, NSTextFieldDelegate {
    let input = NSTextField()
    private let test = ConversationTest()
    private let button = NSButton(title: "연결 테스트", target: nil, action: nil)
    private let result = NSTextField(wrappingLabelWithString: "")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 76))
        input.frame = NSRect(x: 0, y: 50, width: 380, height: 26)
        input.placeholderString = "codex://threads/<UUID>"
        input.delegate = self
        addSubview(input)

        // An accessory button leaves the modal open and preserves the draft.
        button.target = self
        button.action = #selector(testConnection)
        button.sizeToFit()
        button.setFrameOrigin(NSPoint(x: 0, y: 6))
        addSubview(button)

        let left = button.frame.maxX + 8
        result.frame = NSRect(x: left, y: 0, width: bounds.width - left, height: 40)
        result.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        addSubview(result)
        test.onChange = { [weak self] in self?.refresh() }
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    func controlTextDidChange(_ notification: Notification) {
        test.inputChanged()
    }

    @objc private func testConnection() {
        test.start(input.stringValue, open: openThread)
    }

    private func refresh() {
        button.isEnabled = test.state != .opening
        result.textColor = .secondaryLabelColor
        switch test.state {
        case .idle: result.stringValue = "메시지나 진단 기록은 보내지 않아요."
        case .opening: result.stringValue = "대화 열기를 요청하고 있어요…"
        case .accepted: result.stringValue = "열기를 요청했어요. 원하는 대화가 열렸는지 확인해 주세요."
        case .invalid:
            result.textColor = .systemRed
            result.stringValue = "codex://threads/로 시작하는 대화 링크를 확인해 주세요."
        case .failed:
            result.textColor = .systemRed
            result.stringValue = "대화를 열 수 없어요. 앱 설치와 링크를 확인한 뒤 다시 시도해 주세요."
        }
    }
}
