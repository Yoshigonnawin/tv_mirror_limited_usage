typealias Policy = OutputMutePolicy

final class DelayedHAL {
    var current = Policy.Snapshot(muted: false, volumes: [0: 0.4])
    var scheduled: Policy.Snapshot?
    var writes: [Policy.Change] = []
    func read() -> Policy.Snapshot? { current }
    func write(_ change: Policy.Change) -> Bool {
        writes.append(change)
        scheduled = change.applying(to: current)
        return true
    }
    func settle() { if let scheduled { current = scheduled; self.scheduled = nil } }
}

let driver = DelayedHAL()
let original = driver.current
var stored: Policy.Lease?
func issue(_ change: Policy.Change, from before: Policy.Snapshot) -> OutputMuteWrite.Result {
    OutputMuteWrite.issue(change, from: before, original: original, previous: stored,
                          save: { stored = $0; return true }, allowed: { true },
                          read: driver.read, write: { change in
                              precondition(stored?.owned == [before, change.applying(to: before)], "journal before write")
                              return driver.write(change)
                          })
}

guard case .pending = issue(.mute(true), from: original) else { fatalError("write initially invisible") }
var observer = OutputMuteWrite.Observation()
for t in [0.0, 0.5, 1.0, 1.5] {
    precondition(observer.inspect(stored!, current: driver.read(), now: t) == .waiting)
    precondition(stored != nil && driver.writes == [.mute(true)])
}
driver.settle()
precondition(observer.inspect(stored!, current: driver.read(), now: 2) == .confirmed)
let muted = driver.current
precondition(Policy.restoration(stored!, current: muted) == .restore([.mute(false)]))
guard case .pending = issue(.mute(false), from: muted) else { fatalError("restore also delayed") }
observer = .init()
precondition(observer.inspect(stored!, current: driver.read(), now: 3) == .waiting)
driver.settle()
precondition(observer.inspect(stored!, current: driver.read(), now: 4) == .confirmed && driver.current == original)

guard case .pending = issue(.mute(true), from: original) else { fatalError("write initially invisible") }
observer = .init()
for t in [10.0, 11.0, 12.0] {
    precondition(observer.inspect(stored!, current: driver.read(), now: t) == .waiting)
}
precondition(observer.inspect(stored!, current: driver.read(), now: 13) == .needsReview && stored != nil)
driver.current.volumes[0] = 0.75
precondition(observer.inspect(stored!, current: driver.read(), now: 14) == .needsReview)
stored?.needsReview = true
driver.settle()
precondition(Policy.restoration(stored!, current: driver.read()) == .leaveAlone, "late state is not adopted automatically")
precondition(driver.writes == [.mute(true), .mute(false), .mute(true)], "uncertainty does not write again")

let refused = OutputMuteWrite.issue(.mute(true), from: original, original: original, previous: nil,
    save: { _ in false }, allowed: { true }, read: driver.read, write: { _ in fatalError("write without journal") })
guard case .blocked = refused else { fatalError("expected blocked") }
print("Delayed fake HAL: stale snapshots retain journal, late mute and restore confirm; timeout/manual edit require review")
