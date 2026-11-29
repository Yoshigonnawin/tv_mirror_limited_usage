import Foundation

enum ViewingPreset: String {
    case kino, interactive

    var title: String { self == .kino ? "Кино" : "Интерактив" }
    var target: Double { self == .kino ? 1.5 : 0.8 }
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
    var onChange: (() -> Void)?
    var onResult: ((String, String) -> Void)?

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
        show(.connecting)
        s.engine.onStopped = { [weak self, weak s] reason in
            guard let self, let s, self.session === s else { return }
            self.end(error: reason, action: s.preset.title)
        }
        s.server.onEvent = { [weak self, weak s] _, host in
            MainActor.assumeIsolated {
                guard let self, let s, self.session === s, host == s.ip else { return }
                self.clientChanged(s)
            }
        }
        s.startup = Task { [self] in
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
                let server = s.server
                try await Task.detached { try server.start() }.value
                try Task.checkCancellation()
                StreamServer.padBytesPerSecond = ViewingPreset.padKbps * 1000 / 8
                try await s.engine.start(preset.config(extend: extend))
                try Task.checkCancellation()
                let path = s.server.authorize(host: tv.ip)
                let uri = "http://\(address):\(s.server.port)\(path)"
                s.uri = uri
                do {
                    try await DLNA.play(tv, url: uri)
                } catch {
                    guard !Task.isCancelled, await DLNA.isPlaying(tv, uri: uri) else { throw error }
                }
                try Task.checkCancellation()
                let monitor = DLNALatency(tv: tv, engine: s.engine, server: s.server, catchUp: preset.catchUp,
                                          target: preset.target, catchRate: ViewingPreset.catchRate)
                monitor.onUpdate = { [weak self] _ in self?.onChange?() }
                s.monitor = monitor
                monitor.start()
                onResult?(preset.title, "ТВ принял команду Play")
                clientChanged(s)
            } catch {
                guard !Task.isCancelled else { return }
                end(error: error.localizedDescription, action: preset.title)
            }
        }
    }

    private func clientChanged(_ s: Session) {
        guard s.monitor != nil, phase != .stopping else { return }
        if s.server.tsCount(from: s.ip) > 0 {
            if phase != .playing {
                show(.playing)
                onResult?(s.preset.title, "Телевизор читает поток")
            }
        } else if phase == .playing {
            show(.waiting, "Телевизор отключился")
        }
    }

    private func end(error: String? = nil, action: String = "Стоп") {
        guard cleanup == nil, let s = session else { return }
        show(.stopping)
        s.startup?.cancel()
        cleanup = Task { [self] in
            await s.startup?.value
            await s.monitor?.stop()
            await s.engine.stopAndWait()
            // Never stop something the user selected on the TV after our stream.
            if let tv = s.tv, let uri = s.uri, await DLNA.currentURI(tv) == uri {
                await DLNA.stop(tv)
            }
            s.server.onEvent = nil
            s.engine.onStopped = nil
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

    func stop() { end() }

    func stopAndWait() async {
        stop()
        await cleanup?.value
    }
}
