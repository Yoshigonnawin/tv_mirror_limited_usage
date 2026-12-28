/// Clock and renderer observations are injected; this policy never performs I/O.
struct ReconnectPolicy {
    enum Remote: Equatable {
        case playingOurURI, stoppedOrOtherSource, unavailable

        init(state: String?, currentURI: String?, ourURI: String) {
            if ["STOPPED", "PAUSED_PLAYBACK", "NO_MEDIA_PRESENT"].contains(state ?? "") {
                self = .stoppedOrOtherSource
            } else if let currentURI, !currentURI.isEmpty, currentURI != ourURI {
                self = .stoppedOrOtherSource
            } else if (state == "PLAYING" || state == "LG_TRANSITIONING"), currentURI == ourURI {
                self = .playingOurURI
            } else {
                self = .unavailable
            }
        }
    }
    enum Effect: Equatable { case playCurrentURI, wait, offerManual }
    enum Reason: Equatable {
        case otherSource, noClient, noConfirmation, attemptsExhausted

        var allowsPassiveRecovery: Bool { self == .noConfirmation || self == .noClient }
    }
    enum State: Equatable {
        case stopped, connected, scheduled(Double), checking, awaitingManualConfirmation(until: Double), manual(Reason)
    }
    struct Ticket: Equatable {
        let generation: Int
        let explicitlyRequested: Bool
    }

    static let grace = 3.5 // Samsung can briefly close and reopen the initial GET (~1.3 s).
    private static let manualGrace = 10.0
    private static let backoff = [2.0, 4.0]
    private static let window = 300.0
    private static let maxInWindow = 5
    private static let transportTimeout = 8.0
    private static let confirmationWindow = 20.0
    private(set) var state: State = .stopped
    private(set) var attempts = 0
    private var generation = 0
    private var explicit = false
    private var recentAttempts: [Double] = []
    private var graceUntil = 0.0
    private var transportDeadline = 0.0
    private var confirmationLimit = 0.0
    private var otherSince: Double?
    private var playbackConfirmed = false
    private var progress: (firstTime: Double, first: Double, lastTime: Double, last: Double, advancedAt: Double)?

    var shouldMuteMac: Bool { state == .connected && playbackConfirmed }

    mutating func begin(now: Double, hasClient: Bool) {
        generation += 1
        attempts = 0
        explicit = false
        recentAttempts.removeAll()
        resetObservation(now: now)
        state = hasClient ? .connected : .scheduled(now + Self.grace)
    }

    mutating func clientChanged(now: Double, hasClient: Bool, opened: Bool = false) {
        if state == .stopped || explicit { return }
        expireConfirmation(now: now)
        if case .manual = state { return }
        if case .awaitingManualConfirmation = state { return } // A GET alone cannot confirm Play.
        if hasClient, state != .connected || (opened && !playbackConfirmed) {
            generation += 1
            // A replacement GET may overlap the old one. Neither polls nor GETs
            // can keep stale, previously confirmed playback alive.
            transportDeadline = min(now + Self.transportTimeout, confirmationLimit)
            state = .connected
        } else if !hasClient, state == .connected {
            generation += 1
            playbackConfirmed = false
            progress = nil
            // A renderer that opens and immediately closes after each Play must not
            // receive an unlimited series of fresh retry budgets.
            if attempts > Self.backoff.count {
                state = .manual(.attemptsExhausted)
            } else {
                let backoff = attempts == 0 ? 0 : Self.backoff[attempts - 1]
                state = .scheduled(now + max(Self.grace, backoff))
            }
        }
    }

    private mutating func resetObservation(now: Double) {
        graceUntil = now + Self.grace
        resetDeadlines(now: now)
        otherSince = nil
        progress = nil
        playbackConfirmed = false
    }

    private mutating func resetDeadlines(now: Double) {
        transportDeadline = now + Self.transportTimeout
        confirmationLimit = now + Self.confirmationWindow
    }

    mutating func renderer(_ remote: Remote, now: Double, hasClient: Bool) {
        if state == .stopped || explicit { return }
        expireConfirmation(now: now)
        if case .manual(let reason) = state {
            // A timeout can clear passively, never by issuing another Play. A remote
            // stop/source change or an exhausted retry budget stays latched.
            guard reason.allowsPassiveRecovery else { return }
            if remote == .stoppedOrOtherSource { enterManual(.otherSource); return }
            guard remote == .playingOurURI, hasClient else { return }
            state = .connected
        }
        switch remote {
        case .playingOurURI:
            otherSince = nil
            guard hasClient else { return }
            switch state {
            case .connected, .awaitingManualConfirmation:
                state = .connected
                playbackConfirmed = true
                resetDeadlines(now: now)
            default: break
            }
        case .stoppedOrOtherSource:
            progress = nil
            guard now >= graceUntil else { return }
            if let since = otherSince, now - since >= 1 {
                enterManual(.otherSource)
            } else if otherSince == nil { otherSince = now }
        case .unavailable:
            otherSince = nil
            progress = nil
        }
    }

    mutating func position(_ rel: Double, now: Double) {
        guard shouldMuteMac else { return }
        if let p = progress, now - p.lastTime < 4, now - p.advancedAt < 4, rel >= p.last {
            progress = (p.firstTime, p.first, now, rel, rel > p.last ? now : p.advancedAt)
            if now - p.firstTime >= 12, rel - p.first >= 8 { attempts = 0 }
        } else {
            progress = (now, rel, now, rel, now)
        }
    }

    private mutating func enterManual(_ reason: Reason) {
        generation += 1
        explicit = false
        playbackConfirmed = false
        progress = nil
        // A stop observed just before a timeout must not become recoverable.
        state = .manual(reason.allowsPassiveRecovery && otherSince != nil ? .otherSource : reason)
    }

    mutating func stop() {
        generation += 1
        explicit = false
        playbackConfirmed = false
        state = .stopped
    }

    mutating func requestManual(now: Double) {
        guard case .manual = state else { return }
        generation += 1
        explicit = true
        state = .scheduled(now)
    }

    private mutating func expireConfirmation(now: Double) {
        switch state {
        case .connected where now >= transportDeadline: break
        case .scheduled, .checking:
            // Include the gaps between GETs, but never cancel a user-requested Play.
            guard !explicit, now >= confirmationLimit else { return }
        case .awaitingManualConfirmation(let deadline) where now >= deadline: break
        default: return
        }
        enterManual(.noConfirmation)
    }

    mutating func next(now: Double) -> Ticket? {
        expireConfirmation(now: now)
        guard case .scheduled(let deadline) = state, now >= deadline else { return nil }
        if !explicit {
            recentAttempts.removeAll { now - $0 >= Self.window }
            guard recentAttempts.count < Self.maxInWindow else {
                enterManual(.attemptsExhausted)
                return nil
            }
            recentAttempts.append(now)
            attempts += 1
        }
        state = .checking
        return Ticket(generation: generation, explicitlyRequested: explicit)
    }

    func isCurrent(_ ticket: Ticket) -> Bool {
        state == .checking && generation == ticket.generation
    }

    mutating func observed(_ remote: Remote, ticket: Ticket, now: Double) -> Effect {
        guard isCurrent(ticket) else { return .wait }
        switch remote {
        case .playingOurURI: return .playCurrentURI
        case .stoppedOrOtherSource:
            enterManual(.otherSource)
            return .offerManual
        case .unavailable:
            return finish(ticket, now: now, accepted: false)
        }
    }

    @discardableResult
    mutating func finish(_ ticket: Ticket, now: Double, accepted: Bool) -> Effect {
        guard isCurrent(ticket) else { return .wait }
        if ticket.explicitlyRequested {
            if accepted {
                // No ticket (and no Play) is issued while the monitor waits for
                // the TV to confirm the single user-requested command.
                explicit = false
                resetObservation(now: now)
                state = .awaitingManualConfirmation(until: now + Self.manualGrace)
                return .wait
            }
            enterManual(.attemptsExhausted)
            return .offerManual
        }
        if attempts <= Self.backoff.count {
            state = .scheduled(now + Self.backoff[attempts - 1])
            return .wait
        }
        enterManual(accepted ? .noClient : .attemptsExhausted)
        return .offerManual
    }
}
