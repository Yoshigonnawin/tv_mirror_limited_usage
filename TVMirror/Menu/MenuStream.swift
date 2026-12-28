import CoreGraphics
import Foundation
import ScreenCaptureKit

enum ViewingPreset: String {
    case kino, interactive

    var title: String { self == .kino ? "Кино" : "Интерактив" }
    var target: Double { self == .kino ? 1.5 : 1.0 }
    var catchUp: Bool { self == .interactive }
    static let catchRate = 0.85
    static let padKbps = 8000

    func config(extend: Bool) -> StreamConfig {
        StreamConfig(height: 1080, fps: 60, bitrate: StreamConfig.bitrate(height: 1080, fps: 60), extend: extend)
    }
}

@MainActor
final class MenuStream {
    enum Phase {
        case idle, connecting, playing, waiting, stopping, error
    }

    @MainActor
    final class Session {
        let preset: ViewingPreset
        let extend: Bool
        let ip: String
        var tv: TV?
        var uri: String?
        let server: StreamServer
        let engine: Engine
        var monitor: DLNALatency?
        var startup: Task<Void, Never>?
        var recovery: Task<Void, Never>?
        var reconnect = ReconnectPolicy()
        var repairDock = false
        var afterDisplayRemoval: (@MainActor () async -> Void)?

        init(preset: ViewingPreset, extend: Bool, ip: String) {
            self.preset = preset
            self.extend = extend
            self.ip = ip
            let server = StreamServer()
            self.server = server
            engine = Engine(server: server)
        }
    }

    private(set) var session: Session?
    private(set) var phase: Phase = .idle
    private(set) var detail = ""
    private var cleanup: Task<Void, Never>?
    let outputMute = OutputMute()
    let tvAudio = TVAudio()
    var onChange: (() -> Void)?
    var onResult: ((String, String) -> Void)?
    var onTVObserved: ((TV) -> Void)?
    var prepareDisplayRemoval: ((CGDirectDisplayID, Bool) -> (@MainActor () async -> Void)?)?
    var canReconnect: Bool {
        guard let session, phase == .waiting, case .manual = session.reconnect.state else { return false }
        return true
    }

    var status: String {
        switch phase {
        case .idle: return "Не подключено"
        case .connecting: return "Подключение…"
        case .playing:
            let latency = session?.monitor?.latency
            return "Идёт: \(session?.preset.title ?? "Трансляция")" +
                (latency.map { String(format: ", задержка ≈ %.2f с", $0) } ?? ", измеряю задержку")
        case .waiting: return detail
        case .stopping: return "Остановка…"
        case .error: return "Ошибка: \(detail)"
        }
    }

    private func show(_ phase: Phase, _ detail: String = "") {
        self.phase = phase
        self.detail = detail
        tvAudio.follow(phase == .playing ? session?.tv : nil)
        outputMute.setStreaming(phase == .playing && session?.reconnect.shouldMuteMac == true)
        onChange?()
    }

    func start(_ preset: ViewingPreset, extend: Bool, ip: String, discoveredTV: TV?) {
        guard session == nil, cleanup == nil else { return }
        do { try SessionLock.acquire() } catch {
            let message = "Уже идёт другая трансляция или блокировка недоступна"
            log("menu session lock: \(error.localizedDescription)")
            show(.error, message)
            onResult?(preset.title, message)
            return
        }
        let s = Session(preset: preset, extend: extend, ip: ip)
        session = s
        outputMute.beginSession()
        show(.connecting)
        s.engine.onStopped = { [weak self, weak s] reason in
            guard let self, let s, self.session === s else { return }
            self.end(error: reason, action: s.preset.title)
        }
        s.engine.onVirtualDisplayWillClose = { [weak self, weak s] id in
            guard let self, let s, self.session === s else { return }
            s.afterDisplayRemoval = self.prepareDisplayRemoval?(id, s.repairDock)
        }
        s.server.onEvent = { [weak self, weak s] event, host in
            MainActor.assumeIsolated {
                guard let self, let s, self.session === s, host == s.ip else { return }
                self.clientChanged(s, opened: event == "ts-open")
            }
        }
        s.startup = Task { [self, s] in
            defer { s.startup = nil }
            do {
                guard let address = localIP(toward: ip) else {
                    throw Failure("Не найден локальный маршрут к телевизору. Проверьте Wi‑Fi и VPN.")
                }
                let tv: TV?
                if let discoveredTV, discoveredTV.controlURL != nil {
                    tv = discoveredTV
                } else {
                    tv = await DLNA.probe(ip: ip)
                }
                try Task.checkCancellation()
                guard let tv, tv.controlURL != nil else {
                    throw Failure("Телевизор не ответил. Проверьте IP и разрешение «Локальная сеть».")
                }
                s.tv = tv
                onTVObserved?(tv)
                let server = s.server
                try await Task.detached { try server.start() }.value
                try Task.checkCancellation()
                StreamServer.padBytesPerSecond = ViewingPreset.padKbps * 1000 / 8
                do {
                    try await s.engine.start(preset.config(extend: extend))
                } catch {
                    try Task.checkCancellation()
                    if (error as NSError).domain == SCStreamErrorDomain && !CGPreflightScreenCaptureAccess() {
                        CGRequestScreenCaptureAccess()
                        throw Failure("Разрешите TVMirror Menu запись экрана и системного аудио, затем перезапустите приложение.")
                    }
                    throw error
                }
                try Task.checkCancellation()
                let path = s.server.authorize(host: tv.ip)
                let uri = "http://\(address):\(s.server.port)\(path)"
                s.uri = uri
                try await DLNA.playWithRetry(tv, url: uri, hasClient: { s.server.tsCount(from: tv.ip) > 0 })
                try Task.checkCancellation()
                let monitor = DLNALatency(tv: tv, engine: s.engine, server: s.server, catchUp: preset.catchUp,
                                          target: preset.target, catchRate: ViewingPreset.catchRate)
                monitor.onUpdate = { [weak self] _ in self?.onChange?() }
                monitor.onTransport = { [weak self, weak s] state, current, time in
                    guard let self, let s, self.session === s, self.phase != .stopping else { return }
                    let hasClient = s.server.tsCount(from: s.ip) > 0
                    s.reconnect.clientChanged(now: time, hasClient: hasClient)
                    s.reconnect.renderer(.init(state: state, currentURI: current, ourURI: uri), now: time, hasClient: hasClient)
                    self.updatePlayback(s)
                }
                monitor.onPosition = { [weak s] rel, time in s?.reconnect.position(rel, now: time) }
                s.monitor = monitor
                s.reconnect.begin(now: now(), hasClient: s.server.tsCount(from: s.ip) > 0)
                monitor.start()
                onResult?(preset.title, "ТВ принял команду Play")
                clientChanged(s)
                s.recovery = Task { [weak self] in await self?.recover(s, tv: tv, uri: uri) }
            } catch {
                guard !Task.isCancelled else { return }
                end(error: error.localizedDescription, action: preset.title)
            }
        }
    }

    private func clientChanged(_ s: Session, opened: Bool = false) {
        guard s.monitor != nil, phase != .stopping else { return }
        let hasClient = s.server.tsCount(from: s.ip) > 0
        s.reconnect.clientChanged(now: now(), hasClient: hasClient, opened: opened)
        updatePlayback(s)
    }

    private func updatePlayback(_ s: Session) {
        if s.reconnect.shouldMuteMac {
            if phase != .playing {
                show(.playing)
                onResult?(s.preset.title, "Воспроизведение на ТВ подтверждено")
            }
        } else if s.reconnect.state == .connected {
            if phase != .connecting { show(.connecting) }
        } else {
            showRecovery(s)
        }
    }

    func reconnect() {
        guard canReconnect, let session else { return }
        session.reconnect.requestManual(now: now())
        show(.waiting, "Переподключение…")
    }

    private func recover(_ s: Session, tv: TV, uri: String) async {
        while !Task.isCancelled {
            guard self.session === s, phase != .stopping else { return }
            let previous = s.reconnect.state
            if let ticket = s.reconnect.next(now: now()) {
                let action = ticket.explicitlyRequested ? "Переподключить" : "Автопереподключение"
                show(.waiting, "Проверяю подключение ТВ…")
                let effect: ReconnectPolicy.Effect
                if ticket.explicitlyRequested {
                    effect = .playCurrentURI
                } else {
                    let state = await DLNA.transportState(tv)
                    let current = state == "PLAYING" || DLNA.isTransitioning(state) ? await DLNA.currentURI(tv) : nil
                    let remote = ReconnectPolicy.Remote(state: state, currentURI: current, ourURI: uri)
                    guard !Task.isCancelled else { return }
                    clientChanged(s)
                    guard s.reconnect.isCurrent(ticket) else { continue }
                    effect = s.reconnect.observed(remote, ticket: ticket, now: now())
                }
                if effect == .playCurrentURI {
                    // A replacement GET can land while the renderer probe is in flight.
                    clientChanged(s)
                    guard !Task.isCancelled, s.reconnect.isCurrent(ticket) else { continue }
                    let accepted: Bool
                    do {
                        if ticket.explicitlyRequested {
                            try await DLNA.play(tv, url: uri)
                            accepted = true
                        } else {
                            accepted = try await DLNA.resumeCurrentStream(tv, uri: uri) { [weak self] in
                                guard let self, !Task.isCancelled, s.reconnect.isCurrent(ticket) else { return false }
                                self.clientChanged(s)
                                return s.reconnect.isCurrent(ticket)
                            }
                        }
                    } catch {
                        if Task.isCancelled { return }
                        onResult?(action, "Ошибка: \(error.localizedDescription)")
                        finishRecovery(s, ticket: ticket, accepted: false)
                        continue
                    }
                    guard !Task.isCancelled else { return }
                    clientChanged(s)
                    guard s.reconnect.isCurrent(ticket) else { continue }
                    onResult?(action, accepted ? "Команда Play принята; жду ТВ" : "ТВ больше не подтверждает этот поток")
                    finishRecovery(s, ticket: ticket, accepted: accepted)
                } else {
                    onResult?(action, effect == .offerManual ? "Нужно ручное переподключение" : "ТВ пока не подтвердил поток")
                    showRecovery(s)
                }
            } else if previous != s.reconnect.state { showRecovery(s) }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
    }

    private func finishRecovery(_ s: Session, ticket: ReconnectPolicy.Ticket, accepted: Bool) {
        _ = s.reconnect.finish(ticket, now: now(), accepted: accepted)
        showRecovery(s)
    }

    private func showRecovery(_ s: Session) {
        switch s.reconnect.state {
        case .scheduled: show(.waiting, "Связь с ТВ прервана; жду повторного подключения…")
        case .awaitingManualConfirmation: show(.waiting, "Жду подтверждения воспроизведения на ТВ…")
        case .manual(.otherSource): show(.waiting, "ТВ остановлен или выбран другой источник")
        case .manual(.attemptsExhausted): show(.waiting, "ТВ не отвечает или не подтвердил поток")
        case .manual(.noClient): show(.waiting, "ТВ пока не открыл поток; можно переподключить вручную")
        case .manual(.noConfirmation): show(.waiting, "ТВ не подтвердил воспроизведение; можно переподключить вручную")
        default: break
        }
    }

    private func end(error: String? = nil, action: String = "Стоп", repairDock: Bool = false) {
        guard cleanup == nil, let s = session else { return }
        s.repairDock = repairDock
        show(.stopping)
        outputMute.endSession()
        let rendererStopped = s.reconnect.state == .manual(.otherSource)
        s.reconnect.stop()
        s.startup?.cancel()
        s.recovery?.cancel()
        cleanup = Task { [self] in
            await s.startup?.value
            await s.recovery?.value
            await s.monitor?.stop()
            await s.engine.stopAndWait()
            await s.afterDisplayRemoval?()
            s.afterDisplayRemoval = nil
            // Check the renderer before sending Stop; the remote can still race this request.
            if !rendererStopped, let tv = s.tv, let uri = s.uri, await DLNA.currentURI(tv) == uri {
                await DLNA.stop(tv)
            }
            s.server.onEvent = nil
            s.engine.onStopped = nil
            s.engine.onVirtualDisplayWillClose = nil
            session = nil
            SessionLock.release()
            cleanup = nil
            if let error {
                show(.error, error)
                onResult?(action, "Ошибка: \(error)")
            } else {
                show(.idle)
                onResult?(action, "Сеанс закрыт")
            }
        }
    }

    func stop(repairDock: Bool = false) { end(repairDock: repairDock) }

    func stopAndWait() async {
        stop()
        await cleanup?.value
    }
}
