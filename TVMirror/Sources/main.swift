import Darwin
import Foundation

// No arguments — the regular windowed app.
// With --headless / --discover — command-line mode for testing and debugging:
//   TVMirror --discover
let args = CommandLine.arguments
if args.contains("--help") || args.contains("-h") {
    print("""
    TVMirror — stream the Mac screen and audio to a DLNA TV.

    Usage:
      TVMirror --help
      TVMirror --discover
      TVMirror --check-stream-lock [hold-seconds]
      TVMirror --headless --tv <private IPv4> [--extend] [--height 1080] [--fps 60]
               [--pad-kbps 8000] [--catchup --target 1.0 --catch-rate 0.85]
      TVMirror --headless --test-pattern [--port 8090] [--no-audio] [--duration 20]

    --extend creates a second display; without it TVMirror mirrors the Mac screen.
    --catchup can mute audio while reducing the TV's buffer.
    Without --tv, --headless serves a stream for local testing.
    --check-stream-lock only acquires the session lock; it does not capture or start networking.
    """)
} else if args.dropFirst().first == "--pidpath" {
    guard args.count == 3, let pid = pid_t(args[2]), pid > 0 else { exit(2) }
    switch ProcessIdentity.lookup(pid) {
    case .found(let process): print(process.path)
    case .absent: exit(1)
    case .unknown: exit(3)
    }
} else if args.dropFirst().first == "--stop-session" {
    guard args.count == 3 || (args.count == 4 && args[3] == "--legacy"), args[2].hasPrefix("/") else { exit(2) }
    exit(SessionControl.run(executable: args[2], legacy: args.count == 4))
} else if args.dropFirst().first == "--start-session" {
    guard args.count >= 4, args[2].hasPrefix("/"), args[3].hasPrefix("/") else { exit(2) }
    exit(SessionControl.run(executable: args[2], launch: .init(app: args[3], arguments: Array(args.dropFirst(4)))))
} else if args.dropFirst().first == "--install-headless" {
    guard args.count == 4 else { exit(2) }
    do { try HeadlessInstall.install(staged: args[2], destination: args[3]) } catch {
        stderrLine(error.localizedDescription)
        exit(1)
    }
} else if args.dropFirst().first == "--check-stream-lock" {
    guard args.count <= 3, let seconds = UInt32(args.count == 3 ? args[2] : "0"), seconds <= 60 else {
        stderrLine("--check-stream-lock takes an optional hold time of 0…60 seconds.")
        exit(2)
    }
    SessionLock.require()
    print("TVMirror stream lock acquired")
    fflush(stdout)
    sleep(seconds)
} else if args.contains("--headless") || args.contains("--discover") {
    Headless.run(args)
} else {
    #if TVMIRROR_MENUBAR
    MainActor.assumeIsolated { MenuBarApp.run() }
    #else
    SessionLock.require()
    TVMirrorApp.main()
    #endif
}

enum Headless {
    static func run(_ args: [String]) -> Never {
        if args.contains("--discover") {
            Task {
                for tv in await DLNA.discover() {
                    print("\(tv.ip)\t\(tv.label)\tdlna=\(tv.controlURL ?? "-")\tsamsung=\(tv.samsung)")
                }
                exit(0)
            }
        } else {
            DispatchQueue.main.async { startStream(args) }
        }
        dispatchMain()
    }

    @MainActor
    private static func startStream(_ args: [String]) {
        func value(_ k: String) -> String? {
            guard let i = args.firstIndex(of: k), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        func argumentError(_ message: String) -> Never {
            stderrLine(message)
            exit(2)
        }
        func bounded<T: Comparable>(_ flag: String, _ fallback: T, _ range: ClosedRange<T>,
                                    _ parse: (String) -> T?) -> T {
            guard args.contains(flag) else { return fallback }
            guard let n = value(flag).flatMap(parse), range.contains(n) else {
                argumentError("\(flag) must be in \(range.lowerBound)…\(range.upperBound).")
            }
            return n
        }
        let ip = value("--tv")
        if args.contains("--tv"), ip.map(isPrivateIPv4) != true {
            argumentError("--tv requires a private IPv4 address. Use --discover to find the TV.")
        }
        let duration = value("--duration").flatMap(Double.init)
        if args.contains("--duration"), duration.map({ $0 > 0 && $0 <= Double(UInt32.max) }) != true {
            argumentError("--duration requires a positive finite number of seconds.")
        }
        let port = bounded("--port", UInt16(8090), 1...65525, { UInt16($0) }) // StreamServer tries 10 consecutive ports.
        let fps = bounded("--fps", 30, 1...120, { Int($0) })
        let padKbps = bounded("--pad-kbps", 0, 0...100_000, { Int($0) })
        let target = bounded("--target", 1.0, 0.1...DLNALatency.maxTarget, { Double($0) })
        let catchRate = bounded("--catch-rate", 0.85, 0.1...1.0, { Double($0) })
        let height = bounded("--height", 1080, 16...2160, { Int($0) })
        let width = args.contains("--width") ? bounded("--width", 1920, 16...4096, { Int($0) }) : nil
        SessionLock.require()

        let server = StreamServer()
        let engine = Engine(server: server)
        var cfg = StreamConfig()
        cfg.testPattern = args.contains("--test-pattern")
        cfg.height = height
        cfg.fps = fps
        cfg.audio = !args.contains("--no-audio")
        cfg.bitrate = Int(value("--bitrate") ?? "") ?? StreamConfig.bitrate(height: cfg.height, fps: cfg.fps)
        cfg.width = width
        cfg.lowLatency = !args.contains("--no-lowlatency")
        cfg.profile = value("--profile") ?? "auto"
        cfg.ltr = args.contains("--ltr")
        cfg.extend = args.contains("--extend")
        cfg.fpsInSPS = !args.contains("--no-fps-sps")
        cfg.plainSPS = args.contains("--plain-sps")
        if let f = value("--dlna-flags") { StreamServer.dlnaFlags = f.padding(toLength: 32, withPad: "0", startingAt: 0) }
        if let m = value("--mime") { StreamServer.dlnaMime = m }
        StreamServer.dlnaPN = value("--pn")
        StreamServer.dlnaTLAG = args.contains("--tlag")
        StreamServer.padBytesPerSecond = padKbps * 1000 / 8
        var monitor: DLNALatency?
        var activeTV: TV?
        var startup: Task<Void, Never>?

        let stat = DispatchSource.makeTimerSource(queue: .main)
        let shutdown = Shutdown { code in
            stat.cancel()
            startup?.cancel()
            Task {
                log("shutdown: stopping the stream")
                // Join startup before cleanup so it can't create a display or send Play after Stop.
                await startup?.value
                await monitor?.stop()
                await engine.stopAndWait()
                if let tv = activeTV { await DLNA.stop(tv) }
                exit(code)
            }
        }
        shutdown.watchSignals()
        engine.onStopped = { _ in shutdown.request(1) }

        startup = Task {
            guard !Task.isCancelled else { return }
            let route = ip.flatMap(localIP(toward:)).flatMap { isPrivateIPv4($0) ? $0 : nil }
            if ip != nil, route == nil {
                let message = "Cannot find a local IPv4 address for the route to the TV. Check Wi-Fi and VPN settings."
                log(message)
                stderrLine(message)
                shutdown.request(1)
                return
            }
            do { try server.start(preferredPort: port) } catch {
                log("server: \(error.localizedDescription)")
                shutdown.request(1)
                return
            }
            do { try await engine.start(cfg) } catch {
                if !Task.isCancelled {
                    log("could not start: \(error.localizedDescription)")
                    shutdown.request(1)
                }
                return
            }
            guard !Task.isCancelled else { return }
            if let ip, let me = route {
                var tv: TV?
                for attempt in 1...20 {
                    tv = await DLNA.probe(ip: ip)
                    guard !Task.isCancelled else { return }
                    if tv != nil { break }
                    log("TV \(ip) is not responding (attempt \(attempt)/20) — waiting for Local Network permission")
                    if attempt < 20 {
                        do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
                    }
                }
                guard let tv else {
                    log("TV \(ip) is not responding — check the address and Local Network permission.")
                    shutdown.request(1)
                    return
                }
                guard tv.controlURL != nil else {
                    log("TV \(ip) responded, but no DLNA player was found.")
                    shutdown.request(1)
                    return
                }
                activeTV = tv
                let path = server.authorize(host: tv.ip)
                guard await playWithRetry(tv, url: "http://\(me):\(server.port)\(path)") else {
                    if !Task.isCancelled { shutdown.request(1) }
                    return
                }
                guard !Task.isCancelled else { return }
                let m = DLNALatency(tv: tv, engine: engine, server: server, catchUp: args.contains("--catchup"),
                                    target: target, catchRate: catchRate)
                m.start()
                monitor = m
            } else {
                // no TV — only this Mac may read the stream (ffprobe, VLC). Printed straight to the terminal:
                // the log masks the token.
                print("stream for local testing: http://127.0.0.1:\(server.port)\(server.streamPath)")
            }
            if let duration {
                do { try await Task.sleep(nanoseconds: UInt64(duration * 1e9)) } catch { return }
                shutdown.request(0)
            }
        }
        // stats every 2 seconds
        stat.schedule(deadline: .now() + 2, repeating: 2)
        stat.setEventHandler {
            guard engine.running else { return }
            let s = String(format: "fps %.0f (captured %.0f) · %.0f kbit/s · encoder %.1f ms · DLNA %d",
                           engine.fpsOut, engine.capturedFps, engine.kbpsOut, engine.encodeMs, server.tsCount)
            log(s)
        }
        stat.resume()
    }

    private static func playWithRetry(_ tv: TV, url: String) async -> Bool {
        for attempt in 1...3 {
            do {
                try await DLNA.play(tv, url: url)
                return true
            } catch {
                guard !Task.isCancelled else { return false }
                log("DLNA Play attempt \(attempt)/3 failed: \(error.localizedDescription)")
                if attempt < 3 {
                    do { try await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000) } catch { return false }
                }
                // A lost SOAP response doesn't prove Play failed. Never send a retry's Stop
                // if the renderer confirms it is already playing this exact stream.
                if await DLNA.isPlaying(tv, uri: url) {
                    log("DLNA: playback of this session was confirmed after a SOAP error")
                    return true
                }
                guard !Task.isCancelled else { return false }
            }
        }
        log("DLNA: 3 SOAP attempts failed and playback of this session could not be confirmed. Stopping capture.")
        return false
    }
}

/// Watch signals and the shutdown deadline off the main queue, even if capture or display teardown stalls.
final class Shutdown {
    private let queue = DispatchQueue(label: "tvmirror.shutdown", qos: .userInitiated)
    private let cleanup: @MainActor (Int32) -> Void
    private var sources: [Int32: DispatchSourceSignal] = [:]
    private var signalSeen = false
    private var started = false

    init(cleanup: @escaping @MainActor (Int32) -> Void) {
        self.cleanup = cleanup
    }

    func watchSignals() {
        queue.sync {
            for number in [SIGINT, SIGTERM] {
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
                source.setEventHandler {
                    if self.signalSeen || (self.sources[number]?.data ?? 0) > 1 { _exit(128 + number) }
                    self.signalSeen = true
                    self.begin(0)
                }
                sources[number] = source
                source.resume()
            }
        }
    }

    func request(_ code: Int32) {
        queue.async { self.begin(code) }
    }

    private func begin(_ code: Int32) {
        guard !started else { return }
        started = true
        queue.asyncAfter(deadline: .now() + 8) { _exit(124) }
        DispatchQueue.main.async { self.cleanup(code) }
    }
}
