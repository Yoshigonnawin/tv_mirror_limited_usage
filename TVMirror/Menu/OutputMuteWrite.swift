/// The same write-ahead transaction runs against CoreAudio and the fake driver.
enum OutputMuteWrite {
    typealias Policy = OutputMutePolicy

    enum Result {
        case confirmed(Policy.Lease)
        case pending
        case routeChanged
        case blocked
    }

    static func issue(_ change: Policy.Change, direction: Policy.Direction, from before: Policy.Snapshot, original: Policy.Snapshot,
                      previous: Policy.Lease?, save: (Policy.Lease?) -> Bool,
                      allowed: () -> Bool, read: () -> Policy.Snapshot?, write: (Policy.Change) -> Bool) -> Result {
        let after = change.applying(to: before)
        guard save(.init(original: original, owned: [before, after], direction: direction)) else {
            _ = save(previous)
            return .blocked
        }
        guard allowed() else {
            // No write was issued. A transient loss of the default output can be retried.
            return save(previous) ? .routeChanged : .blocked
        }
        guard read() == before else {
            _ = save(previous)
            return .blocked
        }
        // Even an error can be reported after the driver accepted (or partly applied) a write.
        _ = write(change)
        if read() == after { return .confirmed(.init(original: original, owned: [after])) }
        return .pending
    }

    struct Observation {
        enum Result: Equatable { case waiting, confirmed, needsReview }
        private var unconfirmedSince: Double?
        private var polls = 0

        mutating func inspect(_ lease: Policy.Lease, current: Policy.Snapshot?, now: Double) -> Result {
            if let current {
                if current == lease.owned.last { return .confirmed }
                guard current == lease.owned.first else { return .needsReview }
            }
            if unconfirmedSince == nil { unconfirmedSince = now }
            polls += 1
            // Never drop the journal if HAL still reports its old value. After
            // several seconds without confirmation, stop acting automatically.
            return polls >= 4 && now - (unconfirmedSince ?? now) >= 3 ? .needsReview : .waiting
        }
    }
}
