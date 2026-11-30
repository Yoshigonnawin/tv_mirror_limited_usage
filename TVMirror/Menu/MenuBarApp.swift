import AppKit
import os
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
    private var shutdown: Shutdown?
    private var statusLine: NSMenuItem?
    private var recentActions: [IssueReport.Action] = []
    private var recentErrors: [String] = []
    private var deviceNames: Set<String> = []

    private var selectedIP: String? { defaults.string(forKey: "menu.tvIP") }
    private var extend: Bool { defaults.object(forKey: "menu.extend") as? Bool ?? true }
    private var muteMac: Bool { defaults.object(forKey: "menu.muteMac") as? Bool ?? true }

    static func run() {
        let instance: MenuInstance
        do {
            switch try MenuInstance.claim(activate: { pid in
                guard let existing = NSRunningApplication(processIdentifier: pid),
                      existing.bundleIdentifier == Bundle.main.bundleIdentifier else { return false }
                return existing.activate()
            }) {
            case .primary(let claim): instance = claim
            case .activatedExisting: return
            }
        } catch {
            stderrLine(error.localizedDescription)
            exit(1)
        }
        let app = NSApplication.shared
        let delegate = MenuBarApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime((instance, delegate)) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        stream.onChange = { [weak self] in self?.updateStatus() }
        stream.onResult = { [weak self] action, result in self?.record(action, result) }
        stream.onTVObserved = { [weak self] tv in self?.rememberName(tv) }
        stream.outputMute.onResult = { [weak self] result in self?.record("Глушить звук Mac", result) }
        stream.outputMute.onChange = { [weak self] in self?.updateStatus() }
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
        if let previous = Self.takeCleanupNotice() {
            notice("Предыдущее завершение TVMirror не было полным", previous)
        }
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
        statusItem.button?.toolTip = [stream.status, stream.outputMute.status.title].compactMap { $0 }.joined(separator: "\n")
        statusLine?.title = stream.status
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = NSMenuItem(title: stream.status, action: nil, keyEquivalent: "")
        menu.addItem(status)
        statusLine = status
        menu.addItem(.separator())
        let idle = stream.session == nil && !quitting
        add(menu, "▶ Интерактив", #selector(interactive), enabled: idle)
        let cinema = add(menu, "▶ Кино — для фильмов, ≈ 4 с", #selector(kino), enabled: idle)
        cinema.toolTip = "Без провалов звука из-за догона; задержка по замеру на UE43M5550."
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
        add(menu, "Глушить звук Mac во время трансляции", #selector(toggleMuteMac), checked: muteMac, enabled: !quitting)
        if let audio = stream.outputMute.status.title {
            let item = NSMenuItem(title: audio, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        if stream.outputMute.hasJournal {
            let title = stream.outputMute.status == .needsAttention ? "Вернуть звук Mac — Повторить" : "Вернуть звук Mac"
            add(menu, title, #selector(restoreMacSound))
        }
        add(menu, "Открыть лог", #selector(openLog))
        add(menu, "Что-то не работает…", #selector(reportIssue), enabled: !quitting)
        add(menu, "Показать отчёты в Finder", #selector(showReports))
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

    @objc private func toggleMuteMac() {
        let enabled = !muteMac
        defaults.set(enabled, forKey: "menu.muteMac")
        record("Глушить звук Mac", enabled ? "Включено" : "Выключено")
        stream.outputMute.setEnabled(enabled)
    }

    @objc private func restoreMacSound() {
        record("Вернуть звук Mac", "Запрошена проверка и восстановление")
        stream.outputMute.restoreNow()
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
            for tv in found { rememberName(tv) }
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

    @objc private func reportIssue() {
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
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { record("Что-то не работает", "Отменено"); return }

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
            if saved.runModal() == .alertSecondButtonReturn { showReports() }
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

    @objc private func showReports() {
        do {
            try IssueReportStore.prepare()
            let opened = NSWorkspace.shared.open(IssueReportStore.directory)
            record("Показать отчёты", opened ? "Открыто в Finder" : "Ошибка открытия")
        } catch {
            record("Показать отчёты", "Ошибка: \(error.localizedDescription)")
        }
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
        guard let shutdown else { return .terminateNow }
        quitting = true
        // The same independent watchdog handles Quit and signals, even if main is blocked.
        shutdown.request(0)
        return .terminateLater
    }

    private func finish() async {
        quitting = true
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
        NSApp.activate()
        alert.runModal()
    }
}
