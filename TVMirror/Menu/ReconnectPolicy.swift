/// Clock and renderer observations are injected; this policy never performs I/O.
struct ReconnectPolicy {
    enum Remote: Equatable { case playingOurURI, stoppedOrOtherSource, unavailable }
    enum Effect: Equatable { case playCurrentURI, wait, offerManual }
    enum Reason: Equatable { case otherSource, noClient, attemptsExhausted }
    enum State: Equatable {
        case stopped, connected, scheduled(Double), checking, manual(Reason)
    }
    struct Ticket: Equatable {
        let generation: Int
        let explicitlyRequested: Bool
    }

    static let grace = 3.5 // Samsung can briefly close and reopen the initial GET (~1.3 s).
    private static let backoff = [2.0, 4.0]
    private(set) var state: State = .stopped
    private(set) var attempts = 0
    private var generation = 0
    private var explicit = false
    private var connectedSince: Double?

    mutating func begin(now: Double, hasClient: Bool) {
        generation += 1
        attempts = 0
        explicit = false
        connectedSince = hasClient ? now : nil
        state = hasClient ? .connected : .scheduled(now + Self.grace)
    }

    mutating func clientChanged(now: Double, hasClient: Bool) {
        if state == .stopped { return }
        if hasClient, state != .connected {
            generation += 1
            explicit = false
            connectedSince = now
            state = .connected
        } else if !hasClient, state == .connected {
            generation += 1
            if let since = connectedSince, now - since >= Self.grace { attempts = 0 }
            connectedSince = nil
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

    mutating func stop() {
        generation += 1
        connectedSince = nil
        state = .stopped
    }

    mutating func requestManual(now: Double) {
        guard case .manual = state else { return }
        generation += 1
        explicit = true
        state = .scheduled(now)
    }

    mutating func next(now: Double) -> Ticket? {
        guard case .scheduled(let deadline) = state, now >= deadline else { return nil }
        state = .checking
        if !explicit { attempts += 1 }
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
            state = .manual(.otherSource)
            return .offerManual
        case .unavailable:
            return finish(ticket, now: now, accepted: false)
        }
    }

    @discardableResult
    mutating func finish(_ ticket: Ticket, now: Double, accepted: Bool) -> Effect {
        guard isCurrent(ticket) else { return .wait }
        if ticket.explicitlyRequested {
            // A deliberate reconnect authorizes one full Play, not a new auto-retry cycle.
            state = accepted ? .manual(.noClient) : .manual(.attemptsExhausted)
            return .offerManual
        }
        if attempts <= Self.backoff.count {
            state = .scheduled(now + Self.backoff[attempts - 1])
            return .wait
        }
        state = .manual(accepted ? .noClient : .attemptsExhausted)
        return .offerManual
    }
}
