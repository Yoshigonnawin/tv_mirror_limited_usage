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
policy.clientChanged(now: 145, hasClient: false)
precondition(policy.attempts == 0 && policy.next(now: 149) != nil)
print("Short-lived GETs do not reset the retry budget; stable playback starts a new budget")
