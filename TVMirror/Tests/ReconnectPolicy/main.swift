var policy = ReconnectPolicy()
policy.begin(now: 0, hasClient: false)
precondition(policy.next(now: 0.3) == nil)
policy.clientChanged(now: 0.4, hasClient: true)
policy.clientChanged(now: 0.5, hasClient: false)
precondition(policy.next(now: 1.7) == nil)
policy.clientChanged(now: 1.8, hasClient: true)
precondition(policy.next(now: 5) == nil)
policy.renderer(.playingOurURI, now: 5, hasClient: true)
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
policy.renderer(.playingOurURI, now: 142, hasClient: true)
precondition(policy.state == .manual(.attemptsExhausted) && !policy.shouldMuteMac)

let own = "our-stream", foreign = "another-source"
let transitioning = ReconnectPolicy.Remote(state: "TRANSITIONING", currentURI: own, ourURI: own)
let playing = ReconnectPolicy.Remote(state: "PLAYING", currentURI: own, ourURI: own)
var reopened = ReconnectPolicy()
reopened.begin(now: 0, hasClient: true)
reopened.clientChanged(now: 5.9, hasClient: false)
reopened.clientChanged(now: 7.18, hasClient: true)
reopened.clientChanged(now: 8.15, hasClient: true) // MenuStream repeats the client snapshot on every poll.
reopened.renderer(transitioning, now: 8.15, hasClient: true)
precondition(reopened.state == .connected && !reopened.shouldMuteMac)
var stalled = reopened
reopened.renderer(playing, now: 9.30, hasClient: true)
precondition(reopened.shouldMuteMac && reopened.attempts == 0 && reopened.next(now: 10) == nil)
print("GET at 7.18 s → TRANSITIONING at 8.15 s → own PLAYING at 9.30 s: no retry or premature timeout")

for overlap in [false, true] {
    var cycling = ReconnectPolicy()
    cycling.begin(now: 100, hasClient: true)
    for t in [106.0, 112.0, 118.0] {
        if !overlap { cycling.clientChanged(now: t - 0.1, hasClient: false) }
        cycling.clientChanged(now: t, hasClient: true, opened: true)
        // Closing the previous connection still leaves a live client.
        if overlap { cycling.clientChanged(now: t + 0.1, hasClient: true) }
        cycling.renderer(transitioning, now: t + 1, hasClient: true)
        precondition(cycling.state == .connected && !cycling.shouldMuteMac)
    }
    var gap = cycling
    gap.clientChanged(now: 119.9, hasClient: false)
    precondition(gap.next(now: 120) == nil && gap.state == .manual(.noConfirmation))
    gap.requestManual(now: 121)
    precondition(gap.next(now: 121)?.explicitlyRequested == true, "expired window must not block a user Play")
    cycling.clientChanged(now: 119.9, hasClient: true, opened: true)
    precondition(cycling.state == .connected && cycling.next(now: 120) == nil)
    cycling.clientChanged(now: 121, hasClient: true, opened: true)
    precondition(cycling.state == .manual(.noConfirmation) && cycling.attempts == 0)
    cycling.renderer(playing, now: 122, hasClient: true)
    precondition(cycling.shouldMuteMac)
    cycling.clientChanged(now: 129, hasClient: true, opened: true)
    precondition(cycling.next(now: 130) == nil && cycling.state == .manual(.noConfirmation),
                 "an overlapping GET must not prolong stale playback")
}
print("Six-second GET cycles with and without overlap share a 20 s limit, including gaps")

for t in [10.0, 12.0, 15.17] {
    stalled.clientChanged(now: t, hasClient: true)
    stalled.renderer(transitioning, now: t, hasClient: true)
    precondition(stalled.state == .connected && !stalled.shouldMuteMac)
}
precondition(stalled.next(now: 15.19) == nil && stalled.state == .manual(.noConfirmation))
stalled.clientChanged(now: 16, hasClient: true)
stalled.renderer(transitioning, now: 16, hasClient: true)
stalled.renderer(playing, now: 17, hasClient: false)
precondition(stalled.state == .manual(.noConfirmation) && !stalled.shouldMuteMac)
var late = stalled
late.renderer(playing, now: 18, hasClient: true)
precondition(late.shouldMuteMac && late.next(now: 25.9) == nil && late.attempts == 0)
late.renderer(.unavailable, now: 26, hasClient: true)
precondition(late.state == .manual(.noConfirmation) && !late.shouldMuteMac)
print("Polls do not renew the GET deadline; late own PLAYING + client restores playback without Play")

var noClient = ReconnectPolicy()
noClient.begin(now: 0, hasClient: false)
for time in [4.0, 6.0, 10.0] {
    let ticket = noClient.next(now: time)!
    precondition(noClient.observed(playing, ticket: ticket, now: time) == .playCurrentURI)
    if time == 10 {
        var stopped = noClient
        stopped.renderer(.stoppedOrOtherSource, now: 10.1, hasClient: false)
        stopped.finish(ticket, now: 10.2, accepted: true)
        stopped.renderer(playing, now: 11, hasClient: true)
        precondition(stopped.state == .manual(.otherSource) && !stopped.shouldMuteMac)
    }
    noClient.finish(ticket, now: time, accepted: true)
}
precondition(noClient.state == .manual(.noClient) && noClient.attempts == 3)
noClient.renderer(playing, now: 11, hasClient: false)
noClient.clientChanged(now: 12, hasClient: true, opened: true)
noClient.renderer(transitioning, now: 13, hasClient: true)
precondition(noClient.state == .manual(.noClient) && !noClient.shouldMuteMac)
var lateClient = noClient
lateClient.renderer(playing, now: 14, hasClient: true)
precondition(lateClient.shouldMuteMac && lateClient.next(now: 15) == nil && lateClient.attempts == 3)
print("After three accepted Plays, a late client needs own PLAYING and consumes no extra attempt")

for (state, uri) in [("STOPPED", own), ("PAUSED_PLAYBACK", own), ("PLAYING", foreign), ("TRANSITIONING", foreign), ("LG_TRANSITIONING", foreign)] {
    let remote = ReconnectPolicy.Remote(state: state, currentURI: uri, ourURI: own)
    for var changed in [stalled, noClient] {
        changed.renderer(remote, now: 18, hasClient: true)
        changed.renderer(playing, now: 19, hasClient: true)
        precondition(changed.state == .manual(.otherSource) && !changed.shouldMuteMac && changed.next(now: 20) == nil)
    }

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
precondition(ReconnectPolicy.Remote(state: "LG_TRANSITIONING", currentURI: own, ourURI: own) == .playingOurURI)
precondition(ReconnectPolicy.Remote(state: "LG_TRANSITIONING", currentURI: "", ourURI: own) == .unavailable)

func awaitingManualPlay() -> ReconnectPolicy {
    var playback = ReconnectPolicy()
    playback.begin(now: 0, hasClient: true)
    playback.renderer(.stoppedOrOtherSource, now: 4, hasClient: true)
    playback.renderer(.stoppedOrOtherSource, now: 5, hasClient: true)
    playback.requestManual(now: 10)
    let ticket = playback.next(now: 10)!
    precondition(ticket.explicitlyRequested)
    precondition(playback.finish(ticket, now: 11, accepted: true) == .wait)
    playback.clientChanged(now: 11.1, hasClient: true, opened: true) // Immediate GET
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
expired.clientChanged(now: 19, hasClient: true, opened: true)
expired.renderer(.playingOurURI, now: 20, hasClient: false)
precondition(expired.next(now: 21) == nil && expired.state == .manual(.noConfirmation))
expired.clientChanged(now: 21.5, hasClient: true)
precondition(!expired.shouldMuteMac)
expired.renderer(.playingOurURI, now: 22, hasClient: true)
precondition(expired.shouldMuteMac && expired.next(now: 23) == nil)
print("Manual Play: one command, 10 s wait; late confirmation is passive and requires own PLAYING + client")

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

var delayed = ReconnectPolicy()
delayed.begin(now: 0, hasClient: false)
for time in [4.0, 19.0, 34.0] {
    let attempt = delayed.next(now: time)!
    delayed.clientChanged(now: time + 0.1, hasClient: true)
    precondition(!delayed.isCurrent(attempt))
    delayed.renderer(transitioning, now: time + 9, hasClient: true)
    precondition(delayed.state == .manual(.noConfirmation))
    delayed.renderer(playing, now: time + 10, hasClient: true)
    precondition(delayed.shouldMuteMac)
    delayed.clientChanged(now: time + 10.5, hasClient: false)
}
precondition(delayed.attempts == 3 && delayed.state == .manual(.attemptsExhausted) && delayed.next(now: 55) == nil)
print("Passive recovery preserves the per-drop attempt limit")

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
limited.renderer(playing, now: 205, hasClient: true)
precondition(limited.state == .manual(.attemptsExhausted) && !limited.shouldMuteMac)
print("Rolling budget: sixth auto-reconnect within five minutes refused despite five stable intervals")
