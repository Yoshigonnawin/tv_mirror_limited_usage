var policy = ReconnectPolicy()
policy.begin(now: 0, hasClient: false)
precondition(policy.next(now: 0.3) == nil)
policy.clientChanged(now: 0.4, hasClient: true)
policy.clientChanged(now: 0.5, hasClient: false)
precondition(policy.next(now: 1.7) == nil)
policy.clientChanged(now: 1.8, hasClient: true)
precondition(policy.next(now: 5) == nil)
print("Samsung initial open → close → reopen after 1.3 s: no retry")

policy.clientChanged(now: 10, hasClient: false)
precondition(policy.next(now: 12) == nil)
let drop = policy.next(now: 13.5)!
precondition(policy.next(now: 14) == nil, "single in-flight retry")
precondition(policy.observed(.playingOurURI, ticket: drop, now: 14) == .playCurrentURI)
precondition(policy.finish(drop, now: 14, accepted: true) == .wait)
precondition(policy.next(now: 15.9) == nil)
let resumed = policy.next(now: 16)!
policy.clientChanged(now: 16.1, hasClient: true)
policy.clientChanged(now: 16.2, hasClient: false)
precondition(policy.observed(.playingOurURI, ticket: resumed, now: 16.3) == .wait, "stale probe")
print("Dropped connection: wait, single guarded resume, backoff; a live client cancels stale work")

let remoteStop = policy.next(now: 20.3)!
precondition(policy.observed(.stoppedOrOtherSource, ticket: remoteStop, now: 20.4) == .offerManual)
precondition(policy.next(now: 30) == nil)
policy.requestManual(now: 31)
precondition(policy.next(now: 31)?.explicitlyRequested == true)
policy.stop()
precondition(policy.next(now: 50) == nil)
print("TV STOPPED/other source or local Stop: no automatic Play")

policy.begin(now: 40, hasClient: false)
for time in [44.0, 46.0, 50.0] {
    let probe = policy.next(now: time)!
    let effect = policy.observed(.unavailable, ticket: probe, now: time)
    precondition(effect == (time == 50 ? .offerManual : .wait))
}
precondition(policy.attempts == 3 && policy.next(now: 100) == nil)
print("TV off: only three observation attempts, no SOAP Play, offer manual reconnect")

policy.begin(now: 100, hasClient: false)
for time in [104.0, 109.0, 115.0] {
    let retry = policy.next(now: time)!
    precondition(policy.observed(.playingOurURI, ticket: retry, now: time) == .playCurrentURI)
    policy.clientChanged(now: time + 0.1, hasClient: true)
    policy.clientChanged(now: time + 0.2, hasClient: false)
}
precondition(policy.state == .manual(.attemptsExhausted) && policy.next(now: 140) == nil)
policy.clientChanged(now: 141, hasClient: true)
precondition(policy.state == .manual(.attemptsExhausted))

let own = "our-stream", foreign = "another-source"
for (state, uri) in [("STOPPED", own), ("PAUSED_PLAYBACK", own), ("PLAYING", foreign), ("TRANSITIONING", foreign)] {
    let remote = ReconnectPolicy.Remote(state: state, currentURI: uri, ourURI: own)
    var playback = ReconnectPolicy()
    playback.begin(now: 0, hasClient: true)
    precondition(!playback.shouldMuteMac, "TCP alone is not playback")
    playback.renderer(remote, now: 1, hasClient: true)
    playback.renderer(.unavailable, now: 2, hasClient: true) // TRANSITIONING during startup
    precondition(playback.state == .connected)
    playback.renderer(.init(state: "PLAYING", currentURI: own, ourURI: own), now: 3, hasClient: true)
    precondition(playback.shouldMuteMac)
    playback.renderer(remote, now: 5, hasClient: true)
    precondition(playback.shouldMuteMac, "debounce a single answer")
    playback.renderer(remote, now: 6, hasClient: true)
    precondition(playback.state == .manual(.otherSource) && !playback.shouldMuteMac)
    playback.clientChanged(now: 7, hasClient: true)
    playback.renderer(.playingOurURI, now: 8, hasClient: true)
    precondition(playback.next(now: 9) == nil && !playback.shouldMuteMac)
    playback.requestManual(now: 10)
    let explicit = playback.next(now: 10)!
    playback.renderer(.playingOurURI, now: 10.1, hasClient: true)
    precondition(!playback.shouldMuteMac)
    precondition(playback.finish(explicit, now: 11, accepted: true) == .wait)
    playback.renderer(.playingOurURI, now: 12, hasClient: true)
    precondition(playback.shouldMuteMac)
    print("\(state) (\(uri)) with HTTP still open: release mute, latch manual until user Play")
}
precondition(ReconnectPolicy.Remote(state: "PLAYING", currentURI: "", ourURI: own) == .unavailable)

func awaitingManualPlay() -> ReconnectPolicy {
    var playback = ReconnectPolicy()
    playback.begin(now: 0, hasClient: true)
    playback.renderer(.stoppedOrOtherSource, now: 4, hasClient: true)
    playback.renderer(.stoppedOrOtherSource, now: 5, hasClient: true)
    playback.requestManual(now: 10)
    let ticket = playback.next(now: 10)!
    precondition(ticket.explicitlyRequested)
    precondition(playback.finish(ticket, now: 11, accepted: true) == .wait)
    playback.clientChanged(now: 11.1, hasClient: true) // Immediate GET
    return playback
}

for delay in [4.0, 6.0] {
    var playback = awaitingManualPlay()
    for t in [12.0, 13.0, 14.6] {
        precondition(playback.next(now: t) == nil, "no additional command")
        playback.renderer(.unavailable, now: t, hasClient: true)
        precondition(playback.state == .awaitingManualConfirmation(until: 21) && !playback.shouldMuteMac)
    }
    playback.renderer(.init(state: "PLAYING", currentURI: own, ourURI: own), now: 11 + delay, hasClient: true)
    precondition(playback.state == .connected && playback.shouldMuteMac)
    precondition(playback.next(now: 18) == nil)
}
var expired = awaitingManualPlay()
expired.renderer(.playingOurURI, now: 20, hasClient: false)
precondition(expired.next(now: 21) == nil && expired.state == .manual(.noConfirmation))
expired.renderer(.playingOurURI, now: 22, hasClient: true)
precondition(!expired.shouldMuteMac && expired.next(now: 23) == nil)
print("Manual Play: immediate GET + own PLAYING after 4–6 s → connected and mute, no new Play; 10 s timeout latches manual")

var flapping = ReconnectPolicy()
flapping.begin(now: 0, hasClient: false)
for time in [4.0, 13.0, 23.0] {
    let attempt = flapping.next(now: time)!
    precondition(flapping.observed(.playingOurURI, ticket: attempt, now: time) == .playCurrentURI)
    flapping.clientChanged(now: time + 0.1, hasClient: true)
    flapping.renderer(.playingOurURI, now: time + 1, hasClient: true)
    flapping.position(0, now: time + 1)
    flapping.position(1, now: time + 3)
    flapping.clientChanged(now: time + 4.6, hasClient: false)
}
precondition(flapping.state == .manual(.attemptsExhausted))
print("4–5 s HTTP flaps with little RelTime progress: budget not reset")

var limited = ReconnectPolicy()
limited.begin(now: 100, hasClient: false)
for time in [104.0, 124.0, 144.0, 164.0, 184.0] {
    let attempt = limited.next(now: time)!
    precondition(limited.observed(.playingOurURI, ticket: attempt, now: time) == .playCurrentURI)
    limited.clientChanged(now: time + 0.1, hasClient: true)
    for tick in 1...14 {
        let t = time + Double(tick)
        limited.renderer(.playingOurURI, now: t, hasClient: true)
        limited.position(Double(tick), now: t)
    }
    precondition(limited.attempts == 0, "continuous playback resets per-drop backoff only")
    limited.clientChanged(now: time + 15, hasClient: false)
}
precondition(limited.next(now: 204) == nil && limited.state == .manual(.attemptsExhausted))
print("Rolling budget: sixth auto-reconnect within five minutes refused despite five stable intervals")
