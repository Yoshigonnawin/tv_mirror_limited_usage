import AppKit
import ServiceManagement

@MainActor
final class MenuBarApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let stream = MenuStream()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let defaults = UserDefaults.standard
    private var tvs: [TV] = []
    private var discoverTask: Task<Void, Never>?
    private var quitting = false
    private var statusLine: NSMenuItem?

    private var selectedIP: String? { defaults.string(forKey: "menu.tvIP") }
    private var extend: Bool { defaults.object(forKey: "menu.extend") as? Bool ?? true }

    static func run() {
        let app = NSApplication.shared
        let delegate = MenuBarApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        stream.onChange = { [weak self] in self?.updateStatus() }
        stream.onResult = { [weak self] action, result in self?.record(action, result) }
        let shutdown = Shutdown { [weak self] code in
            Task {
                await self?.finish()
                exit(code)
            }
        }
        shutdown.watchSignals()
        updateStatus()
    }

    private func updateStatus() {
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
        statusItem.button?.toolTip = stream.status
        statusLine?.title = stream.status
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = NSMenuItem(title: stream.status, action: nil, keyEquivalent: "")
        menu.addItem(status)
        statusLine = status
        menu.addItem(.separator())
        let idle = stream.session == nil && !quitting
        add(menu, "▶ Кино", #selector(kino), enabled: idle)
        add(menu, "▶ Интерактив", #selector(interactive), enabled: idle)
        add(menu, "■ Стоп", #selector(stop), enabled: !idle && stream.phase != .stopping && !quitting)
        if stream.canReconnect { add(menu, "Переподключить", #selector(reconnect), enabled: !quitting) }

        let mode = submenu(menu, "Режим")
        add(mode, "Расширить", #selector(changeMode(_:)), represented: true, checked: extend, enabled: idle)
        add(mode, "Дублировать", #selector(changeMode(_:)), represented: false, checked: !extend, enabled: idle)
        let television = submenu(menu, "Телевизор")
        for tv in tvs {
            add(television, tv.label, #selector(selectTV(_:)), represented: tv.ip, checked: tv.ip == selectedIP, enabled: idle)
        }
        if selectedIP != nil && !tvs.contains(where: { $0.ip == selectedIP }) {
            let saved = NSMenuItem(title: "Сохранённый телевизор", action: nil, keyEquivalent: "")
            saved.state = .on
            television.addItem(saved)
        }
        add(television, discoverTask == nil ? "Обновить список" : "Поиск…", #selector(discover),
            enabled: discoverTask == nil && !quitting)
        add(television, "Ввести IP…", #selector(enterIP), enabled: idle)
        menu.addItem(.separator())
        add(menu, "Открыть лог", #selector(openLog))
        let login = SMAppService.mainApp.status
        add(menu, "Запускать при входе", #selector(toggleLogin), checked: login == .enabled || login == .requiresApproval)
        add(menu, "Выйти", #selector(quit), enabled: !quitting)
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
        log("ui: \(action) → \(result)")
    }

    @objc private func kino() { start(.kino) }
    @objc private func interactive() { start(.interactive) }

    private func start(_ preset: ViewingPreset) {
        guard !quitting else { return }
        let action = preset.title
        guard let ip = selectedIP else {
            record(action, "Ошибка: телевизор не выбран")
            notice("Сначала выберите телевизор", "В меню «Телевизор» обновите список или введите IP.")
            return
        }
        record(action, "Запрошено подключение")
        stream.start(preset, extend: extend, ip: ip, discoveredTV: tvs.first { $0.ip == ip })
    }

    @objc private func stop() {
        record("Стоп", "Запрошена остановка")
        stream.stop()
    }

    @objc private func reconnect() {
        record("Переподключить", "Запрошено пользователем")
        stream.reconnect()
    }

    @objc private func changeMode(_ sender: NSMenuItem) {
        guard let extend = sender.representedObject as? Bool else { return }
        defaults.set(extend, forKey: "menu.extend")
        record("Режим", extend ? "Расширить" : "Дублировать")
    }

    @objc private func selectTV(_ sender: NSMenuItem) {
        guard let ip = sender.representedObject as? String else { return }
        defaults.set(ip, forKey: "menu.tvIP")
        record("Выбор ТВ", "Телевизор выбран")
    }

    @objc private func discover() {
        guard discoverTask == nil, !quitting else { return }
        record("Обновить список", "Поиск запущен")
        discoverTask = Task {
            let (found, blocked) = await DLNA.discoverDetailed()
            discoverTask = nil
            guard !Task.isCancelled else { return }
            tvs = found
            if blocked {
                record("Обновить список", "Ошибка: нет доступа к локальной сети")
                notice("Нет доступа к локальной сети", "Разрешите TVMirror Menu доступ в настройках macOS и повторите поиск.")
            } else {
                record("Обновить список", "Найдено: \(found.count)")
            }
        }
    }

    @objc private func enterIP() {
        let alert = NSAlert()
        alert.messageText = "IP-адрес телевизора"
        alert.informativeText = "Введите локальный IPv4 из настроек телевизора."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 250, height: 24))
        field.stringValue = selectedIP ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "Сохранить")
        alert.addButton(withTitle: "Отмена")
        alert.window.initialFirstResponder = field
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { record("Ввести IP", "Отменено"); return }
        let ip = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPrivateIPv4(ip) else {
            record("Ввести IP", "Ошибка: нужен локальный IPv4")
            notice("Некорректный IP", "Нужен частный IPv4-адрес телевизора.")
            return
        }
        defaults.set(ip, forKey: "menu.tvIP")
        record("Ввести IP", "Адрес сохранён")
    }

    @objc private func openLog() {
        let opened = NSWorkspace.shared.open(Log.shared.fileURL)
        record("Открыть лог", opened ? "Открыт" : "Ошибка открытия")
    }

    @objc private func toggleLogin() {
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

    @objc private func quit() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        record("Выйти", "Запрошено завершение")
        quitting = true
        Task {
            await finish()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func finish() async {
        quitting = true
        discoverTask?.cancel()
        await stream.stopAndWait()
        record("Выйти", "Очистка завершена")
    }

    private func notice(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        NSApp.activate()
        alert.runModal()
    }
}
