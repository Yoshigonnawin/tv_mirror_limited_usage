import Foundation

/// Measuring the TV DLNA player's latency, and the "catch-up".
///
/// DLNA latency = the headroom the TV player buffered before starting: after that it plays at exactly 1×.
/// It is measured from RelTime (playback position; whole seconds on some TVs, milliseconds on Samsung): we poll
/// the TV often and catch the moment the second changes — at that moment the screen shows "first frame + RelTime".
/// If latency is above the target, the stream clock is slowed down (rate < 1): the TV receives content slightly
/// faster than real time, plays it at 1× and thereby eats up the extra headroom.
@MainActor
final class DLNALatency {
    let tv: TV
    private unowned let engine: Engine
    private unowned let server: StreamServer
    var catchUp: Bool
    var target: Double
    var catchRate: Double
    /// Smoothed latency, s; nil — not measured yet.
    private(set) var latency: Double?
    var onUpdate: ((Double) -> Void)?
    /// Menu opts in to URI checks; headless and the legacy GUI keep their existing poll traffic.
    var onTransport: ((String?, String?, Double) -> Void)?
    var onPosition: ((Double, Double) -> Void)?
    private var task: Task<Void, Never>?
    private var stopping: Task<Void, Never>?
    private var telemetry = LatencyTelemetry()

    init(tv: TV, engine: Engine, server: StreamServer, catchUp: Bool, target: Double = 1.0, catchRate: Double = 0.85) {
        self.tv = tv
        self.engine = engine
        self.server = server
        self.catchUp = catchUp
        self.target = target
        self.catchRate = catchRate
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in await self?.run() }
    }

    // The legacy GUI uses this non-awaiting entry point; it still cancels synchronously.
    func requestStop() {
        guard stopping == nil, let task else { return }
        task.cancel()
        stopping = Task {
            await task.value
            engine.setRate(1)
            self.task = nil
            stopping = nil
        }
    }

    func stop() async {
        requestStop()
        await stopping?.value
    }

    /// Highest latency target worth catching up to; the TV player holds ~4 s on its own.
    static let maxTarget = 2.5

    /// The TV couldn't hold the current target, so aim higher. Past `maxTarget` catching up would only cause
    /// more stalls, so it is switched off for the rest of the session and latency stays where the TV keeps it.
    private func raiseTarget(by step: Double, _ why: String) {
        if target + step > Self.maxTarget {
            catchUp = false
            engine.setRate(1)
            log(String(format: "DLNA: %@ — catch-up off for this session (target would pass %.1f s)", why, Self.maxTarget))
        } else {
            target += step
            log(String(format: "DLNA: %@, new target %.2f s", why, target))
        }
    }

    private func run() async {
        // Reset promptly even when the polling task is suspended inside a SOAP request.
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.watchFreshness() }
            await poll()
            group.cancelAll()
        }
    }

    private func watchFreshness() async {
        while !Task.isCancelled, engine.running {
            applyRate(at: now())
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
        }
    }

    private func applyRate(at time: Double) {
        guard !Task.isCancelled, stopping == nil else { return }
        engine.setRate(telemetry.desiredRate(at: time, current: engine.playbackRate, enabled: catchUp,
                                             target: target, catchRate: catchRate))
    }

    private func poll() async {
        var lastRel: Double?
        var nextStatePoll = 0.0
        var prevPoll = now()
        var lastChange = now()
        var lastLog = 0.0
        var precise = false     // the TV reports RelTime with fractions of a second (Samsung does)
        while !Task.isCancelled, engine.running {
            let t = now()
            if t >= nextStatePoll {
                nextStatePoll = t + 1
                let state = await DLNA.transportState(tv)
                guard !Task.isCancelled else { return }
                if state != telemetry.state {
                    let first = server.tsFirstMedia.map { String(format: "%.2f", $0) } ?? "-"
                    log(String(format: "DLNA: TV → %@ (stream %.2f s, first frame %@)", state ?? "unknown", engine.mediaNow, first))
                }
                let received = now()
                telemetry.recordState(state, at: received)
                applyRate(at: received)
                if let onTransport {
                    let uri = state == "PLAYING" || DLNA.isTransitioning(state) ? await DLNA.currentURI(tv) : nil
                    guard !Task.isCancelled else { return }
                    onTransport(state, uri, now())
                }
            }
            let t1 = now()
            let position = await DLNA.relTime(tv)
            guard !Task.isCancelled else { return }
            let t2 = now()
            guard let rel = position else {
                telemetry.resetMeasurements()
                applyRate(at: t2)
                lastRel = nil
                try? await Task.sleep(nanoseconds: 200_000_000)
                continue
            }
            onPosition?(rel, t2)
            // Raise the target on a stopped position before applying the stale-data fallback.
            if rel != lastRel { lastChange = t2 }
            if t2 - lastChange > 2, engine.playbackRate < 1 {
                telemetry.resetMeasurements()
                raiseTarget(by: 0.5, "TV player stalled")
            }
            if rel != rel.rounded() { precise = true }
            if let lr = lastRel, rel > lr, rel - lr < 3, let first = server.tsFirstMedia {
                // Precise RelTime — the moment of measurement is the middle of the request. Whole seconds — the second
                // changed somewhere between the previous poll and this one, take the middle (needs frequent polling).
                let tc = precise ? (t1 + t2) / 2 : (prevPoll + (t1 + t2) / 2) / 2
                let (m, _) = engine.clock(at: tc)
                let sample = m - (first + rel)
                // A jump in latency = the TV player "hiccuped" and refilled its buffer. So the target
                // is too low for this network — raise it and catch up again.
                if let prev = telemetry.recordPosition(sample, roundTrip: t2 - t1, at: t2) {
                    let info = String(format: "TV rebuffered (latency %.2f → %.2f s)", prev, sample)
                    if catchUp { raiseTarget(by: 0.25, info) } else { log("DLNA: \(info)") }
                }
                if telemetry.lastAcceptedAt == t2, let med = telemetry.median {
                    latency = med
                    onUpdate?(med)
                    if t2 - lastLog > 5 {
                        lastLog = t2
                        log(String(format: "DLNA: latency ≈ %.2f s, rate %.2f, target %.2f", med, engine.playbackRate, target))
                    }
                }
            }
            applyRate(at: t2)
            lastRel = rel
            prevPoll = t2
            // Poll often only while catching up or while samples are still being collected; after that, once a second.
            let calm = precise && engine.playbackRate == 1 && telemetry.hasFullWindow
            try? await Task.sleep(nanoseconds: calm ? 750_000_000 : 80_000_000)
        }
    }
}
