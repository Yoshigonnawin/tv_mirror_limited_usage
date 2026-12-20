import AppKit
import ApplicationServices
import CoreServices
import os
import ServiceManagement

@MainActor
final class MenuBarApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let stream = MenuStream()
    private let mediaTap = MediaVolumeTap()
    private lazy var statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let defaults = UserDefaults.standard
    private var tvs: [TV] = []
    private var discoverTask: Task<Void, Never>?
    private var quitting = false
    private var shutdown: Shutdown?
    private var controlWindow: ControlWindow?
    private var presentation = ControlWindowPresentation()
    private var openAfterModal = false
    private var loginEnabled = false
    private var statusLine: NSMenuItem?
    private weak var menuVolume: TVVolumeView?
    private var mediaTapFailed = false
    private var mediaKeysActive = false
    private var explainedUnavailableTVMute = false
    private var offerDockRestart = false
    private var recentActions: [IssueReport.Action] = []
    private var recentErrors: [String] = []
    private var deviceNames: Set<String> = []

    private var selectedIP: String? { defaults.string(forKey: "menu.tvIP") }
    private var extend: Bool { defaults.object(forKey: "menu.extend") as? Bool ?? true }
    private var muteMac: Bool { defaults.object(forKey: "menu.muteMac") as? Bool ?? true }
    private var wantsMediaKeys: Bool { defaults.bool(forKey: "menu.tvMediaKeys") }
    private var repairDockAfterStop: Bool { defaults.object(forKey: "menu.repairDockAfterStop") as? Bool ?? true }
    static let repairDockTitle = "Чинить Dock после остановки"

    private static let reopenRequest = Notification.Name("local.tvmirror.menu.show-controls")

    static func run() {
        // Register before advertising ownership so even an early second launch
        // can deliver its explicit reopen request. Only the winner creates UI.
        let delegate = MenuBarApp()
        let notifications = DistributedNotificationCenter.default()
        notifications.addObserver(delegate, selector: #selector(receivedReopen(_:)),
                                  name: reopenRequest, object: String(getpid()), suspensionBehavior: .deliverImmediately)
        defer { notifications.removeObserver(delegate) }
        let instance: MenuInstance
        do {
            switch try MenuInstance.claim(activate: { pid in
                guard let existing = NSRunningApplication(processIdentifier: pid),
                      existing.bundleIdentifier == Bundle.main.bundleIdentifier else { return false }
                notifications.postNotificationName(reopenRequest, object: String(pid), userInfo: nil, deliverImmediately: true)
                _ = existing.activate()
                return true // The receiver promotes itself and brings its window forward.
            }) {
            case .primary(let claim): instance = claim
            case .activatedExisting: return
            }
        } catch {
            stderrLine(error.localizedDescription)
            exit(1)
        }
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime((instance, delegate)) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = ControlWindowPresentation.isLoginLaunch(
            eventID: event?.eventID, launchProperty: event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue)
        refreshLoginStatus()
        installAppMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        stream.onChange = { [weak self] in self?.updateStatus() }
        stream.onResult = { [weak self] action, result in self?.record(action, result) }
        stream.onTVObserved = { [weak self] tv in self?.rememberName(tv) }
        stream.prepareDisplayRemoval = { [weak self] id, userStopped in
            guard let self else { return nil }
            let repair: (@MainActor () async -> Void)?
            if userStopped && !self.quitting {
                if self.repairDockAfterStop {
                    repair = DockRepair.prepare(virtual: id, allowed: { [weak self] in
                        self?.quitting == false && self?.repairDockAfterStop == true
                    }, report: { [weak self] result in self?.record("Dock", result) },
                       offerManual: { [weak self] in self?.showDockRestart() })
                } else {
                    self.record("Dock", "Пропуск: восстановление отключено")
                    self.showDockRestart()
                    repair = nil
                }
            } else {
                repair = nil
            }
            self.moveControlsOffDisplay(id)
            return repair
        }
        stream.outputMute.onResult = { [weak self] result in self?.record("Глушить звук Mac", result) }
        stream.outputMute.onChange = { [weak self] in self?.updateStatus() }
        stream.tvAudio.onChange = { [weak self] in self?.updateStatus() }
        mediaTap.onKey = { [weak self] key in self?.routeMediaKey(key) ?? false }
        mediaTap.onDisabled = { [weak self] in
            guard let self else { return }
            self.mediaTapFailed = true
            log("audio: macOS disabled the TV volume key tap; slider remains available")
            DispatchQueue.main.async { [weak self] in self?.updateStatus() }
        }
        let noticeURL = Self.cleanupNotice
        let shutdown = Shutdown(onForcedExit: { code in
            let reason = code == 124 ? "Превышено время завершения." : "Получен повторный сигнал остановки."
            Self.noteIncompleteCleanup(reason, at: noticeURL)
        }) { [weak self] code in
            Task {
                await self?.finish()
                exit(code)
            }
        }
        self.shutdown = shutdown
        shutdown.watchSignals()
        stream.outputMute.prepare(enabled: muteMac)
        updateStatus()
        let previous = Self.takeCleanupNotice()
        if presentation.finishLaunching(atLogin: atLogin, incompleteCleanup: previous != nil) {
            presentControls(previous == nil ? "Открыто при запуске" : "Незавершённая очистка")
        }
        if let previous {
            notice("Предыдущее завершение TVMirror не было полным", previous)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        requestControls("Повторное открытие приложения")
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidBecomeActive(_ notification: Notification) { updateStatus() }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        log("display: topology changed; screens=\(NSScreen.screens.count), main=\(CGMainDisplayID()), app policy=\(NSApp.activationPolicy().rawValue)")
    }

    private func moveControlsOffDisplay(_ id: CGDirectDisplayID) {
        func displayID(_ screen: NSScreen?) -> CGDirectDisplayID? {
            (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        }
        let others = NSScreen.screens.filter { displayID($0).map { $0 != id } == true }
        guard let target = others.first(where: { displayID($0).map { CGDisplayIsBuiltin($0) != 0 } == true })
                ?? others.first else { return }
        let windows = [controlWindow?.window, NSApp.modalWindow].compactMap { $0 }
        for window in windows where window.isVisible && displayID(window.screen) == id {
            let area = target.visibleFrame
            var frame = window.frame
            frame.origin = NSPoint(x: area.midX - frame.width / 2, y: area.midY - frame.height / 2)
            window.setFrameOrigin(window.constrainFrameRect(frame, to: target).origin)
        }
    }

    @objc private nonisolated func receivedReopen(_ notification: Notification) {
        // Distributed notifications can be delivered on a different thread.
        Task { @MainActor [weak self] in self?.requestControls("Повторное открытие приложения") }
    }

    @objc private func openControls() { requestControls("Из меню") }

    private func requestControls(_ reason: String) {
        if presentation.reopen() { presentControls(reason) }
    }

    private func presentControls(_ reason: String) {
        guard !quitting else { return }
        if let modal = NSApp.modalWindow {
            openAfterModal = true
            NSApp.activate()
            modal.orderFrontRegardless()
            return
        }
        if controlWindow == nil {
            let controls = ControlWindow(target: self)
            controls.onClose = { [weak self] in
                self?.record("Окно управления", "Закрыто; приложение осталось запущено")
                DispatchQueue.main.async { [weak self] in
                    guard let self, let window = self.controlWindow?.window,
                          !window.isVisible, !window.isMiniaturized else { return }
                    self.setControlActivationPolicy(.accessory)
                }
            }
            controlWindow = controls
        }
        guard let controls = controlWindow else { return }
        refreshLoginStatus()
        controls.update(controlState)
        setControlActivationPolicy(.regular)
        if NSApp.isHidden { NSApp.unhide(nil) }
        if controls.window.isMiniaturized { controls.window.deminiaturize(nil) }
        NSApp.activate()
        controls.window.makeKeyAndOrderFront(nil)
        // activate() is cooperative on modern macOS; also order the requested window
        // forward immediately instead of relying on the Dock or the menu-bar icon.
        controls.window.orderFrontRegardless()
        record("Окно управления", reason)
    }

    private func setControlActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        guard NSApp.activationPolicy() != policy else { return }
        let name = policy == .regular ? "regular" : "accessory"
        let changed = NSApp.setActivationPolicy(policy)
        log("dock: control window requested \(name), \(changed ? "accepted" : "rejected")")
    }

    private func installAppMenu() {
        let bar = NSMenu()
        let app = submenu(bar, "TVMirror")
        add(app, "Окно управления", #selector(openControls))
        app.addItem(.separator())
        add(app, "Выйти из TVMirror", #selector(quit)).keyEquivalent = "q"
        NSApp.mainMenu = bar
    }

    private var controlState: MenuControls {
        let idle = stream.session == nil && !quitting
        let audio = stream.outputMute
        var choices = tvs.map { MenuControls.TVChoice(title: $0.label, ip: $0.ip) }
        if let selectedIP {
            if !choices.contains(where: { $0.ip == selectedIP }) {
                choices.insert(.init(title: "Сохранённый телевизор", ip: selectedIP), at: 0)
            }
        } else {
            choices.insert(.init(title: "Выберите телевизор", ip: nil), at: 0)
        }
        return MenuControls(status: stream.status, canStart: idle,
                            canStop: !idle && stream.phase != .stopping && !quitting,
                            canReconnect: stream.canReconnect && !quitting, extend: extend,
                            televisions: choices, selectedIP: selectedIP, searching: discoverTask != nil,
                            canSearch: discoverTask == nil && !quitting, muteMac: muteMac,
                            audioStatus: audio.status.title, showRemute: audio.status == .muteLost,
                            restoreTitle: audio.hasJournal && audio.status != .manualUnmute
                                ? (audio.status == .needsAttention ? "Вернуть звук Mac — Повторить" : "Вернуть звук Mac") : nil,
                            showSoundSettings: audio.status == .manualUnmute,
                            tvAudio: stream.tvAudio.state, mediaKeys: wantsMediaKeys, mediaKeyHint: mediaKeyHint,
                            loginEnabled: loginEnabled, repairDock: repairDockAfterStop,
                            offerDockRestart: offerDockRestart, quitting: quitting)
    }

    private func updateStatus() {
        syncMediaKeys()
        let symbol: String
        switch stream.phase {
        case .idle: symbol = "tv"
        case .connecting, .stopping: symbol = "hourglass"
        case .playing: symbol = "tv.fill"
        case .waiting, .error: symbol = "exclamationmark.triangle"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: stream.status)
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.toolTip = [stream.status, stream.outputMute.status.title].compactMap { $0 }.joined(separator: "\n")
        statusLine?.title = stream.status
        menuVolume?.update(stream.tvAudio.state, enabled: !quitting)
        if let controlWindow, controlWindow.window.isVisible { controlWindow.update(controlState) }
        let audio = stream.outputMute.status
        if presentation.observeAudioWarning(audio.warns) {
            presentControls("Предупреждение о звуке")
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        refreshLoginStatus()
        let state = controlState
        let status = NSMenuItem(title: state.status, action: nil, keyEquivalent: "")
        menu.addItem(status)
        statusLine = status
        add(menu, "Окно управления…", #selector(openControls), enabled: !state.quitting)
        menu.addItem(.separator())
        add(menu, "▶ Интерактив", #selector(interactive), enabled: state.canStart)
        let cinema = add(menu, "▶ Кино — для фильмов, ≈ 4 с", #selector(kino), enabled: state.canStart)
        cinema.toolTip = "Без провалов звука из-за догона; задержка по замеру на UE43M5550."
        add(menu, "■ Стоп", #selector(stop), enabled: state.canStop)
        if state.canReconnect { add(menu, "Переподключить", #selector(reconnect)) }

        let mode = submenu(menu, "Режим")
        add(mode, "Расширить", #selector(changeMode(_:)), represented: true, checked: state.extend, enabled: state.canStart)
        add(mode, "Дублировать", #selector(changeMode(_:)), represented: false, checked: !state.extend, enabled: state.canStart)
        let television = submenu(menu, "Телевизор")
        for tv in state.televisions where tv.ip != nil {
            add(television, tv.title, #selector(selectTV(_:)), represented: tv.ip,
                checked: tv.ip == state.selectedIP, enabled: state.canStart)
        }
        add(television, state.searching ? "Поиск…" : "Обновить список", #selector(discover), enabled: state.canSearch)
        add(television, "Ввести IP…", #selector(enterIP), enabled: state.canStart)
        menu.addItem(.separator())
        add(menu, "Глушить звук Mac во время трансляции", #selector(toggleMuteMac), checked: state.muteMac, enabled: !state.quitting)
        if let audio = state.audioStatus {
            let item = NSMenuItem(title: audio, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        if state.showRemute {
            add(menu, "Заглушить снова", #selector(remuteMac), enabled: !state.quitting)
        }
        if let title = state.restoreTitle {
            add(menu, title, #selector(restoreMacSound))
        }
        if state.showSoundSettings {
            add(menu, "Открыть настройки звука", #selector(openSoundSettings))
        }
        if state.tvAudio != nil {
            let item = NSMenuItem()
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 30))
            let volume = TVVolumeView(target: self)
            volume.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(volume)
            NSLayoutConstraint.activate([
                volume.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                volume.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
                volume.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -14)
            ])
            volume.update(state.tvAudio, enabled: !state.quitting)
            item.view = container
            menu.addItem(item)
            menuVolume = volume
        }
        add(menu, "Клавиши громкости Mac управляют ТВ", #selector(toggleMediaKeys), checked: state.mediaKeys, enabled: !state.quitting)
        if let hint = state.mediaKeyHint {
            let item = NSMenuItem(title: hint, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        add(menu, "Открыть лог", #selector(openLog))
        add(menu, "Что-то не работает…", #selector(reportIssue), enabled: !state.quitting)
        add(menu, "Показать отчёты в Finder", #selector(showReports))
        add(menu, Self.repairDockTitle, #selector(toggleDockRepair), checked: state.repairDock, enabled: !state.quitting)
        if state.offerDockRestart {
            add(menu, "Перезапустить Dock", #selector(restartDock), enabled: state.canStart)
        }
        add(menu, "Запускать при входе", #selector(toggleLogin), checked: state.loginEnabled)
        add(menu, "Выйти", #selector(quit), enabled: !state.quitting)
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector, represented: Any? = nil,
                     checked: Bool = false, enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        item.state = checked ? .on : .off
        item.representedObject = represented
        menu.addItem(item)
        return item
    }

    private func submenu(_ menu: NSMenu, _ title: String) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let child = NSMenu(title: title)
        child.autoenablesItems = false
        menu.addItem(item)
        menu.setSubmenu(child, for: item)
        return child
    }

    private func record(_ action: String, _ result: String) {
        recentActions.append(.init(time: Date(), action: action, result: result))
        if recentActions.count > 40 { recentActions.removeFirst() }
        if result.hasPrefix("Ошибка") {
            recentErrors.append("\(action): \(result)")
            if recentErrors.count > 12 { recentErrors.removeFirst() }
        }
        log("ui: \(action) → \(result)")
    }

    private func rememberName(_ tv: TV) {
        deviceNames.insert(tv.name)
        let withoutPrefix = tv.name.replacingOccurrences(of: "[TV] ", with: "")
        deviceNames.insert(withoutPrefix)
        deviceNames.insert(tv.label)
    }

    @objc func kino() { start(.kino) }
    @objc func interactive() { start(.interactive) }

    private func start(_ preset: ViewingPreset) {
        guard stream.session == nil, !quitting else { return }
        let action = preset.title
        guard let ip = selectedIP else {
            record(action, "Ошибка: телевизор не выбран")
            notice("Сначала выберите телевизор", "В меню «Телевизор» обновите список или введите IP.")
            return
        }
        record(action, "Запрошено подключение")
        stream.start(preset, extend: extend, ip: ip, discoveredTV: tvs.first { $0.ip == ip })
    }

    @objc func stop() {
        guard stream.session != nil, stream.phase != .stopping, !quitting else { return }
        record("Стоп", "Запрошена остановка")
        offerDockRestart = false
        stream.stop(repairDock: true)
    }

    @objc func toggleDockRepair() {
        guard !quitting else { return }
        let enabled = !repairDockAfterStop
        defaults.set(enabled, forKey: "menu.repairDockAfterStop")
        record("Dock", enabled ? "Восстановление после Стоп включено" : "Восстановление после Стоп выключено")
        updateStatus()
    }

    private func showDockRestart() {
        offerDockRestart = true
        updateStatus()
    }

    @objc func restartDock() {
        guard offerDockRestart, stream.session == nil, !quitting else { return }
        let alert = NSAlert()
        alert.messageText = "Перезапустить Dock?"
        alert.informativeText = "Панель Dock на короткое время исчезнет. Её настройки не изменятся."
        alert.addButton(withTitle: "Перезапустить Dock")
        alert.addButton(withTitle: "Отмена")
        guard runModal(alert) == .alertFirstButtonReturn, stream.session == nil, !quitting else { return }
        let result = DockRepair.restart()
        record("Dock", "Ручной перезапуск: \(result.message)")
        offerDockRestart = !result.sent
        updateStatus()
    }

    @objc func reconnect() {
        guard stream.canReconnect, !quitting else { return }
        record("Переподключить", "Запрошено пользователем")
        stream.reconnect()
    }

    @objc func toggleMuteMac() {
        guard !quitting else { return }
        let enabled = !muteMac
        defaults.set(enabled, forKey: "menu.muteMac")
        record("Глушить звук Mac", enabled ? "Включено" : "Выключено")
        stream.outputMute.setEnabled(enabled)
        updateStatus()
    }

    @objc func remuteMac() {
        guard !quitting, stream.outputMute.status == .muteLost else { return }
        record("Заглушить снова", "Запрошено повторное глушение Mac")
        stream.outputMute.remute()
        updateStatus()
    }

    @objc func restoreMacSound() {
        guard stream.outputMute.status != .manualUnmute else { return }
        record("Вернуть звук Mac", "Запрошена проверка и восстановление")
        stream.outputMute.restoreNow()
        updateStatus()
    }

    @objc func openSoundSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!
        record("Настройки звука", NSWorkspace.shared.open(url) ? "Открыты" : "Ошибка открытия")
    }

    @objc func setTVVolume(_ sender: NSSlider) {
        guard !quitting, stream.phase == .playing, let state = stream.tvAudio.state, state.volume != nil else { return }
        let value = state.range.quantized(sender.integerValue)
        record("Громкость ТВ", "Запрошено \(state.range.label(value))")
        stream.tvAudio.setVolume(value)
    }

    @objc func toggleTVMute() {
        guard !quitting, stream.phase == .playing, stream.tvAudio.state?.muted != nil else { return }
        record("Звук ТВ", "Запрошено переключение mute")
        stream.tvAudio.toggleMute()
    }

    @objc func toggleMediaKeys() {
        guard !quitting else { return }
        let enable = !wantsMediaKeys
        defer { updateStatus() }
        if enable && !AXIsProcessTrusted() {
            let alert = NSAlert()
            alert.messageText = "Передавать клавиши громкости телевизору?"
            alert.informativeText = "Чтобы клавиши не снимали mute на Mac, macOS требует разрешение «Универсальный доступ» для TVMirror Menu. Разрешите его в настройках или пользуйтесь слайдером «Громкость ТВ» без разрешения."
            alert.addButton(withTitle: "Запросить доступ")
            alert.addButton(withTitle: "Только слайдер")
            guard runModal(alert) == .alertFirstButtonReturn else {
                record("Клавиши громкости ТВ", "Разрешение не запрошено; используется слайдер")
                return
            }
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        }
        defaults.set(enable, forKey: "menu.tvMediaKeys")
        mediaTapFailed = false
        record("Клавиши громкости ТВ", enable ? "Включены" : "Выключены")
    }

    private var mediaKeyHint: String? {
        guard wantsMediaKeys else { return nil }
        if mediaKeysActive {
            return stream.tvAudio.state?.muteUnavailable == true
                ? "Клавиши +/− управляют ТВ; \(TVAudio.State.muteUnavailableTitle)" : "Клавиши управляют ТВ"
        }
        if mediaTapFailed || !AXIsProcessTrusted() { return "Клавиши недоступны — используйте слайдер ТВ" }
        return "Клавиши работают, пока Menu глушит Mac"
    }

    private func syncMediaKeys() {
        let wasActive = mediaKeysActive
        if wantsMediaKeys, !quitting, stream.outputMute.isAutoMuted, stream.phase == .playing,
           stream.tvAudio.state?.volume != nil, AXIsProcessTrusted() {
            mediaKeysActive = !mediaTapFailed && mediaTap.start()
            if !mediaKeysActive && !mediaTapFailed {
                mediaTapFailed = true
                log("audio: TV volume key tap unavailable; use the slider")
            }
        } else {
            mediaTap.stop()
            mediaKeysActive = false
            mediaTapFailed = false
        }
        if mediaKeysActive != wasActive {
            log("audio: TV volume key routing \(mediaKeysActive ? "active" : "inactive")")
        }
        if !mediaKeysActive || stream.tvAudio.state?.muteUnavailable != true {
            explainedUnavailableTVMute = false
        }
    }

    private func routeMediaKey(_ event: MediaVolumeKey) -> Bool {
        guard mediaKeysActive, stream.outputMute.isAutoMuted, stream.phase == .playing,
              stream.tvAudio.state?.volume != nil else { return false }
        if event.pressed {
            switch event.key {
            case .up: stream.tvAudio.step(.up)
            case .down: stream.tvAudio.step(.down)
            case .mute:
                if !event.repeated {
                    if stream.tvAudio.state?.muteUnavailable == true {
                        explainUnavailableTVMute()
                    } else {
                        stream.tvAudio.toggleMute()
                    }
                }
            }
        }
        // Consume the paired up event too; unrelated media keys pass through.
        return true
    }

    private func explainUnavailableTVMute() {
        guard !explainedUnavailableTVMute else { return }
        explainedUnavailableTVMute = true
        // Do not open AppKit windows synchronously from the event tap callback.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.mediaKeysActive, self.stream.tvAudio.state?.muteUnavailable == true else { return }
            let message = TVAudio.State.muteUnavailableTitle
            self.record("Звук ТВ", message)
            if self.controlWindow?.window.isVisible != true || NSApp.isHidden { self.requestControls(message) }
        }
    }

    @objc func changeMode(_ sender: Any) {
        guard stream.session == nil, !quitting else { return }
        let value: Bool?
        if let segments = sender as? NSSegmentedControl, segments.selectedSegment >= 0 {
            value = segments.selectedSegment == 0
        } else {
            value = (sender as? NSMenuItem)?.representedObject as? Bool
        }
        guard let extend = value else { return }
        defaults.set(extend, forKey: "menu.extend")
        record("Режим", extend ? "Расширить" : "Дублировать")
        updateStatus()
    }

    @objc func selectTV(_ sender: Any) {
        guard stream.session == nil, !quitting else { return }
        let item = (sender as? NSPopUpButton)?.selectedItem ?? sender as? NSMenuItem
        guard let ip = item?.representedObject as? String else { updateStatus(); return }
        saveTV(ip, action: "Выбор ТВ", outcome: "Телевизор выбран")
    }

    private func saveTV(_ ip: String, action: String, outcome: String) {
        defaults.set(ip, forKey: "menu.tvIP")
        record(action, outcome)
        updateStatus()
    }

    @objc func discover() {
        guard discoverTask == nil, !quitting else { return }
        record("Обновить список", "Поиск запущен")
        discoverTask = Task {
            let (found, blocked) = await DLNA.discoverDetailed()
            discoverTask = nil
            guard !Task.isCancelled else { return }
            tvs = found
            for tv in found { rememberName(tv) }
            if blocked {
                record("Обновить список", "Ошибка: нет доступа к локальной сети")
                notice("Нет доступа к локальной сети", "Разрешите TVMirror Menu доступ в настройках macOS и повторите поиск.")
            } else {
                record("Обновить список", "Найдено: \(found.count)")
                if let ip = TVSelection.automaticIP(selectedIP: selectedIP, foundIPs: found.map(\.ip)) {
                    saveTV(ip, action: "Выбор ТВ", outcome: "Единственный найденный телевизор выбран автоматически")
                    return
                }
            }
            updateStatus()
        }
        updateStatus()
    }

    @objc func enterIP() {
        guard stream.session == nil, !quitting else { return }
        let alert = NSAlert()
        alert.messageText = "IP-адрес телевизора"
        alert.informativeText = "Введите локальный IPv4 из настроек телевизора."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 250, height: 24))
        field.stringValue = selectedIP ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "Сохранить")
        alert.addButton(withTitle: "Отмена")
        alert.window.initialFirstResponder = field
        guard runModal(alert) == .alertFirstButtonReturn else { record("Ввести IP", "Отменено"); return }
        let ip = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPrivateIPv4(ip) else {
            record("Ввести IP", "Ошибка: нужен локальный IPv4")
            notice("Некорректный IP", "Нужен частный IPv4-адрес телевизора.")
            return
        }
        saveTV(ip, action: "Ввести IP", outcome: "Адрес сохранён")
    }

    @objc func openLog() {
        let opened = NSWorkspace.shared.open(Log.shared.fileURL)
        record("Открыть лог", opened ? "Открыт" : "Ошибка открытия")
    }

    @objc func reportIssue() {
        guard !quitting else { return }
        let recent = recentActions.reversed().map(\.action).filter {
            !["Что-то не работает", "Показать отчёты"].contains($0)
        }
        let common = ["Кнопка Кино", "Кнопка Интерактив", "Стоп", "Выбор ТВ", "Расширить/Дублировать",
                      "Нет картинки", "Нет звука", "Сильно отстаёт", "Картинка тормозит/артефакты",
                      "Экран не убрался", "Другое"]
        var seen: Set<String> = []
        let titles = Array(recent.filter { seen.insert($0).inserted }.prefix(5))
        seen = Set(titles)
        let choices = titles + common.filter { seen.insert($0).inserted }
        record("Что-то не работает", "Форма открыта")

        let alert = NSAlert()
        alert.messageText = "Что-то не работает?"
        alert.informativeText = "Отчёт сохранится только на этом Mac. Не добавляйте в комментарий чужие имена и адреса."
        alert.addButton(withTitle: "Сохранить")
        alert.addButton(withTitle: "Отмена")
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 145))
        let choiceLabel = NSTextField(labelWithString: "Что не работает")
        choiceLabel.frame = NSRect(x: 0, y: 124, width: 340, height: 18)
        let choice = NSPopUpButton(frame: NSRect(x: 0, y: 94, width: 340, height: 27))
        choice.addItems(withTitles: choices)
        choice.selectItem(withTitle: titles.first ?? "Другое")
        let commentLabel = NSTextField(labelWithString: "Комментарий (необязательно)")
        commentLabel.frame = NSRect(x: 0, y: 72, width: 340, height: 18)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 340, height: 70))
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        let comment = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        comment.isRichText = false
        comment.isVerticallyResizable = true
        comment.autoresizingMask = [.width]
        comment.textContainer?.widthTracksTextView = true
        scroll.documentView = comment
        for view in [choiceLabel, choice, commentLabel, scroll] as [NSView] { form.addSubview(view) }
        alert.accessoryView = form
        guard runModal(alert) == .alertFirstButtonReturn else { record("Что-то не работает", "Отменено"); return }

        record("Что-то не работает", "Сохранение локального отчёта")
        let report = makeReport(issue: choice.titleOfSelectedItem ?? "Другое", comment: String(comment.string.prefix(4000)))
        do {
            try IssueReportStore.save(report)
            record("Что-то не работает", "Отчёт сохранён")
            let saved = NSAlert()
            saved.messageText = "Отчёт сохранён"
            saved.informativeText = "JSON и текст доступны в папке отчётов. Ничего не отправлено."
            saved.addButton(withTitle: "OK")
            saved.addButton(withTitle: "Показать отчёты в Finder")
            if runModal(saved) == .alertSecondButtonReturn { showReports() }
        } catch {
            record("Что-то не работает", "Ошибка: \(error.localizedDescription)")
            notice("Не удалось сохранить отчёт", "Проверьте доступ к папке отчётов и свободное место на диске.")
        }
    }

    private func makeReport(issue: String, comment: String) -> IssueReport {
        let s = stream.session
        let tv = s?.tv ?? tvs.first { $0.ip == selectedIP }
        let stats = s?.engine.streamStatistics()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let revision = Bundle.main.object(forInfoDictionaryKey: "TVMirrorBuildRevision") as? String ?? "unknown"
        let state = IssueReport.State(status: stream.status, preset: s?.preset.rawValue,
                                      mode: (s?.extend ?? extend) ? "extend" : "mirror",
                                      tvModel: tv?.model, latencySeconds: s?.monitor?.latency,
                                      fps: stats?.fps, bitrateKbps: stats?.kbps,
                                      muteMacDuringStreaming: muteMac, errors: recentErrors)
        return IssueReport(time: Date(), build: .init(version: version, commit: revision),
                           issue: issue, comment: comment, state: state, actions: recentActions,
                           logTail: Log.shared.lines, identifiers: Array(deviceNames))
    }

    @objc func showReports() {
        do {
            try IssueReportStore.prepare()
            let opened = NSWorkspace.shared.open(IssueReportStore.directory)
            record("Показать отчёты", opened ? "Открыто в Finder" : "Ошибка открытия")
        } catch {
            record("Показать отчёты", "Ошибка: \(error.localizedDescription)")
        }
    }

    @objc func toggleLogin() {
        guard !quitting else { return }
        defer { refreshLoginStatus(); updateStatus() }
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
                record("Запускать при входе", "Выключено")
            } else {
                try service.register()
                record("Запускать при входе", service.status == .requiresApproval ? "Ожидает разрешения" : "Включено")
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch {
            record("Запускать при входе", "Ошибка: \(error.localizedDescription)")
            notice("Не удалось изменить автозапуск", "Переместите TVMirror Menu в «Программы» и проверьте объекты входа macOS.")
        }
    }

    private func refreshLoginStatus() {
        let login = SMAppService.mainApp.status
        loginEnabled = login == .enabled || login == .requiresApproval
    }

    @objc func quit() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        guard let shutdown else { return .terminateNow }
        quitting = true
        updateStatus()
        // The same independent watchdog handles Quit and signals, even if main is blocked.
        shutdown.request(0)
        return .terminateLater
    }

    private func finish() async {
        quitting = true
        syncMediaKeys()
        record("Выйти", "Запрошено завершение")
        discoverTask?.cancel()
        await stream.stopAndWait()
        await stream.outputMute.settleForExit()
        if stream.outputMute.cleanupComplete {
            record("Выйти", "Очистка завершена")
        } else {
            let reason = "Звук не восстановлен; проверьте звук Mac после повторного запуска."
            record("Выйти", reason)
            Self.noteIncompleteCleanup(reason, at: Self.cleanupNotice)
        }
    }

    private static var cleanupNotice: URL {
        LockFiles.home.appendingPathComponent("Library/Application Support/TVMirror")
            .appendingPathComponent("menu-cleanup-notice.txt")
    }

    private nonisolated static func noteIncompleteCleanup(_ reason: String, at url: URL) {
        let message = "\(reason) Очистка не завершена. Проверьте звук Mac, при необходимости подключите устройство и нажмите «Вернуть звук Mac»."
        Logger(subsystem: "local.tvmirror.menu", category: "shutdown").error("\(message, privacy: .public)")
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(message.utf8).write(to: url, options: .atomic)
        } catch {
            Logger(subsystem: "local.tvmirror.menu", category: "shutdown").error("Could not persist cleanup notice")
        }
    }

    private static func takeCleanupNotice() -> String? {
        guard let message = try? String(contentsOf: cleanupNotice, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: cleanupNotice)
        return message
    }

    private func notice(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        _ = runModal(alert)
    }

    private func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate()
        defer {
            if openAfterModal {
                openAfterModal = false
                presentControls("Открыто после диалога")
            }
        }
        return alert.runModal()
    }
}
