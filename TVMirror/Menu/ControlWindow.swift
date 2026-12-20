import AppKit

/// The status menu and the window render this same snapshot of the app/stream.
struct MenuControls {
    struct TVChoice: Equatable {
        let title: String
        let ip: String?
    }

    let status: String
    let canStart: Bool
    let canStop: Bool
    let canReconnect: Bool
    let extend: Bool
    let televisions: [TVChoice]
    let selectedIP: String?
    let searching: Bool
    let canSearch: Bool
    let muteMac: Bool
    let audioStatus: String?
    let canRemute: Bool
    let restoreTitle: String?
    let showSoundSettings: Bool
    let tvAudio: TVAudio.State?
    let mediaKeys: Bool
    let mediaKeyHint: String?
    let loginEnabled: Bool
    let repairDock: Bool
    let offerDockRestart: Bool
    let quitting: Bool
}

@MainActor
final class ControlWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    var onClose: (() -> Void)?

    private let status = NSTextField(wrappingLabelWithString: "")
    private let audioStatus = NSTextField(wrappingLabelWithString: "")
    private let interactive: NSButton
    private let kino: NSButton
    private let stop: NSButton
    private let reconnect: NSButton
    private let mode = NSSegmentedControl(labels: ["Расширить", "Дублировать"], trackingMode: .selectOne,
                                          target: nil, action: nil)
    private let television = NSPopUpButton(frame: .zero, pullsDown: false)
    private let discover: NSButton
    private let enterIP: NSButton
    private let muteMac: NSButton
    private let remute: NSButton
    private let restore: NSButton
    private let soundSettings: NSButton
    private let tvVolume: TVVolumeView
    private let mediaKeys: NSButton
    private let mediaKeyHint = NSTextField(wrappingLabelWithString: "")
    private let report: NSButton
    private let login: NSButton
    private let repairDock: NSButton
    private let restartDock: NSButton
    private let quit: NSButton
    private var televisions: [MenuControls.TVChoice] = []

    init(target: MenuBarApp) {
        interactive = NSButton(title: "▶ Интерактив", target: target, action: #selector(MenuBarApp.interactive))
        kino = NSButton(title: "▶ Кино", target: target, action: #selector(MenuBarApp.kino))
        kino.toolTip = "Для фильмов: около 4 с на проверенном ТВ, без провалов звука из-за догона."
        stop = NSButton(title: "■ Стоп", target: target, action: #selector(MenuBarApp.stop))
        reconnect = NSButton(title: "Переподключить", target: target, action: #selector(MenuBarApp.reconnect))
        discover = NSButton(title: "Обновить список", target: target, action: #selector(MenuBarApp.discover))
        enterIP = NSButton(title: "Ввести IP…", target: target, action: #selector(MenuBarApp.enterIP))
        muteMac = NSButton(checkboxWithTitle: "Глушить звук Mac во время трансляции", target: target,
                           action: #selector(MenuBarApp.toggleMuteMac))
        remute = NSButton(title: "Заглушить снова", target: target, action: #selector(MenuBarApp.remuteMac))
        restore = NSButton(title: "Вернуть звук Mac", target: target, action: #selector(MenuBarApp.restoreMacSound))
        soundSettings = NSButton(title: "Открыть настройки звука", target: target, action: #selector(MenuBarApp.openSoundSettings))
        tvVolume = TVVolumeView(target: target)
        mediaKeys = NSButton(checkboxWithTitle: "Клавиши громкости Mac управляют ТВ", target: target,
                             action: #selector(MenuBarApp.toggleMediaKeys))
        report = NSButton(title: "Что-то не работает…", target: target, action: #selector(MenuBarApp.reportIssue))
        login = NSButton(checkboxWithTitle: "Запускать при входе", target: target, action: #selector(MenuBarApp.toggleLogin))
        repairDock = NSButton(checkboxWithTitle: MenuBarApp.repairDockTitle, target: target,
                              action: #selector(MenuBarApp.toggleDockRepair))
        repairDock.toolTip = "После Стоп перезапускает Dock только если он был на виртуальном экране и не вернулся."
        restartDock = NSButton(title: "Перезапустить Dock", target: target, action: #selector(MenuBarApp.restartDock))
        quit = NSButton(title: "Выйти", target: target, action: #selector(MenuBarApp.quit))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 475),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = "TVMirror — Управление"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        window.contentMinSize = NSSize(width: 520, height: 475)

        status.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        status.lineBreakMode = .byTruncatingTail
        status.maximumNumberOfLines = 3
        audioStatus.textColor = .secondaryLabelColor
        mediaKeyHint.textColor = .secondaryLabelColor
        mode.target = target
        mode.action = #selector(MenuBarApp.changeMode(_:))
        mode.setAccessibilityLabel("Режим экрана")
        television.target = target
        television.action = #selector(MenuBarApp.selectTV(_:))
        television.setAccessibilityLabel("Телевизор")
        television.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        television.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        television.widthAnchor.constraint(lessThanOrEqualToConstant: 230).isActive = true
        let log = NSButton(title: "Открыть лог", target: target, action: #selector(MenuBarApp.openLog))
        let reports = NSButton(title: "Отчёты в Finder", target: target, action: #selector(MenuBarApp.showReports))
        let ready = NSStackView(views: [
            status, row([interactive, kino, stop, reconnect]),
            row([NSTextField(labelWithString: "Режим:"), mode]),
            row([NSTextField(labelWithString: "Телевизор:"), television, discover, enterIP]),
            muteMac, audioStatus, remute, restore, soundSettings, tvVolume, mediaKeys, mediaKeyHint,
            row([log, report, reports]), row([login, repairDock, quit]), restartDock
        ])
        ready.orientation = .vertical
        ready.alignment = .leading
        ready.spacing = 12
        ready.detachesHiddenViews = true
        ready.translatesAutoresizingMaskIntoConstraints = false
        if let content = window.contentView {
            content.addSubview(ready)
            NSLayoutConstraint.activate([
                ready.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
                ready.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
                ready.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
                ready.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20),
                status.widthAnchor.constraint(equalTo: ready.widthAnchor),
                audioStatus.widthAnchor.constraint(equalTo: ready.widthAnchor),
                mediaKeyHint.widthAnchor.constraint(equalTo: ready.widthAnchor)
            ])
        }
        window.center()
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.alignment = .centerY
        stack.spacing = 8
        stack.detachesHiddenViews = true
        return stack
    }

    func update(_ state: MenuControls) {
        status.stringValue = state.status
        interactive.isEnabled = state.canStart
        kino.isEnabled = state.canStart
        stop.isEnabled = state.canStop
        reconnect.isHidden = !state.canReconnect
        mode.isEnabled = state.canStart
        mode.selectedSegment = state.extend ? 0 : 1
        if televisions != state.televisions {
            televisions = state.televisions
            television.removeAllItems()
            var used: Set<String> = []
            for (index, choice) in televisions.enumerated() {
                // The title is not the identity: two TVs can advertise the same name.
                var title = choice.title
                var suffix = 2
                while !used.insert(title).inserted {
                    title = "\(choice.title) (\(suffix))"
                    suffix += 1
                }
                television.addItem(withTitle: title)
                television.item(at: index)?.representedObject = choice.ip
            }
        }
        television.selectItem(at: televisions.firstIndex { $0.ip == state.selectedIP } ?? 0)
        television.isEnabled = state.canStart && televisions.contains { $0.ip != nil }
        discover.title = state.searching ? "Поиск…" : "Обновить список"
        discover.isEnabled = state.canSearch
        enterIP.isEnabled = state.canStart
        muteMac.state = state.muteMac ? .on : .off
        muteMac.isEnabled = !state.quitting
        audioStatus.stringValue = state.audioStatus ?? ""
        audioStatus.isHidden = state.audioStatus == nil
        remute.isHidden = !state.canRemute
        remute.isEnabled = state.canRemute && !state.quitting
        restore.title = state.restoreTitle ?? "Вернуть звук Mac"
        restore.isHidden = state.restoreTitle == nil
        soundSettings.isHidden = !state.showSoundSettings
        tvVolume.update(state.tvAudio, enabled: !state.quitting)
        mediaKeys.state = state.mediaKeys ? .on : .off
        mediaKeys.isEnabled = !state.quitting
        mediaKeyHint.stringValue = state.mediaKeyHint ?? ""
        mediaKeyHint.isHidden = state.mediaKeyHint == nil
        report.isEnabled = !state.quitting
        login.state = state.loginEnabled ? .on : .off
        login.isEnabled = !state.quitting
        repairDock.state = state.repairDock ? .on : .off
        repairDock.isEnabled = !state.quitting
        restartDock.isHidden = !state.offerDockRestart
        restartDock.isEnabled = state.canStart
        quit.isEnabled = !state.quitting
    }

    func windowWillClose(_ notification: Notification) { onClose?() }
}
