import Foundation

typealias Policy = OutputMutePolicy

final class DelayedHAL {
    var current = Policy.Snapshot(muted: false, volumes: [0: 0.4])
    var scheduled: Policy.Snapshot?
    var writes: [Policy.Change] = []
    var discardNextWrite = false
    func read() -> Policy.Snapshot? { current }
    func write(_ change: Policy.Change) -> Bool {
        writes.append(change)
        if discardNextWrite {
            discardNextWrite = false
            return false
        }
        scheduled = change.applying(to: current)
        return true
    }
    func settle() { if let scheduled { current = scheduled; self.scheduled = nil } }
}

let driver = DelayedHAL()
let original = driver.current
var stored: Policy.Lease?
func issue(_ change: Policy.Change, direction: Policy.Direction, from before: Policy.Snapshot) -> OutputMuteWrite.Result {
    OutputMuteWrite.issue(change, direction: direction, from: before, original: original, previous: stored,
                          save: { stored = $0; return true }, allowed: { true },
                          read: driver.read, write: { change in
                              precondition(stored?.owned == [before, change.applying(to: before)], "journal before write")
                              precondition(stored?.direction == direction)
                              return driver.write(change)
                          })
}

guard case .pending = issue(.mute(true), direction: .mute, from: original) else { fatalError("write initially invisible") }
var observer = OutputMuteWrite.Observation()
for t in [0.0, 0.5, 1.0, 1.5] {
    precondition(observer.inspect(stored!, current: driver.read(), now: t) == .waiting)
    precondition(stored != nil && driver.writes == [.mute(true)])
}
driver.settle()
precondition(observer.inspect(stored!, current: driver.read(), now: 2) == .confirmed)
let muted = driver.current
precondition(Policy.restoration(stored!, current: muted) == .restore([.mute(false)]))
guard case .pending = issue(.mute(false), direction: .restore, from: muted) else { fatalError("restore also delayed") }
observer = .init()
precondition(observer.inspect(stored!, current: driver.read(), now: 3) == .waiting)
driver.settle()
precondition(observer.inspect(stored!, current: driver.read(), now: 4) == .confirmed && driver.current == original)

guard case .pending = issue(.mute(true), direction: .mute, from: original) else { fatalError("write initially invisible") }
observer = .init()
for t in [10.0, 11.0, 12.0] {
    precondition(observer.inspect(stored!, current: driver.read(), now: t) == .waiting)
}
precondition(observer.inspect(stored!, current: driver.read(), now: 13) == .needsReview && stored != nil)
stored?.needsReview = true
precondition(Policy.review(stored!, current: driver.read()) == .keep, "audible now does not cancel an in-flight mute")
driver.current.volumes[0] = 0.75
precondition(observer.inspect(stored!, current: driver.read(), now: 14) == .needsReview)
driver.settle()
precondition(Policy.restoration(stored!, current: driver.read()) == .leaveAlone, "late state is not adopted automatically")
precondition(driver.writes == [.mute(true), .mute(false), .mute(true)], "uncertainty does not write again")

let refused = OutputMuteWrite.issue(.mute(true), direction: .mute, from: original, original: original, previous: nil,
    save: { _ in false }, allowed: { true }, read: driver.read, write: { _ in fatalError("write without journal") })
guard case .blocked = refused else { fatalError("expected blocked") }
print("Delayed fake HAL: stale snapshots retain journal, late mute and restore confirm; timeout/manual edit require review")

// A route glitch at the final pre-write check is retryable only after rollback.
for rollbackOK in [true, false] {
    let prior = Policy.Lease(original: original, owned: [muted])
    var saved: Policy.Lease?
    let result = OutputMuteWrite.issue(.volume(0, 0), direction: .mute, from: muted, original: original,
        previous: prior, save: { lease in
            saved = lease
            return lease?.owned.count == 2 || rollbackOK
        }, allowed: { false }, read: driver.read, write: { _ in fatalError("route changed") })
    precondition(saved?.owned == prior.owned)
    switch (result, rollbackOK) {
    case (.routeChanged, true), (.blocked, false): break
    default: fatalError("only a clean rollback may retry automatically")
    }
}
let edited = OutputMuteWrite.issue(.mute(true), direction: .mute, from: original, original: original,
    previous: nil, save: { _ in true }, allowed: { true }, read: { .init(muted: false, volumes: [0: 0.6]) },
    write: { _ in fatalError("user edited volume") })
guard case .blocked = edited else { fatalError("manual edits are not transient route glitches") }
print("Fake HAL: route loss rolls back before retry, manual edits and failed rollback remain blocked")

// Exercise the review decision and then run the chosen restore through the
// same journal-before-HAL writer that the menu action uses.
func clickRestore() -> Bool {
    guard let pending = stored, case .useSnapshot(let before) = Policy.review(pending, current: driver.read()),
          case .restore(let changes) = Policy.restoration(.init(original: pending.original, owned: [before]), current: before)
    else { return false }
    precondition(changes == [.mute(false)])
    guard case .pending = issue(changes[0], direction: .restore, from: before) else {
        fatalError("retry must reach the delayed driver")
    }
    return true
}

driver.discardNextWrite = true
guard case .pending = issue(.mute(false), direction: .restore, from: muted) else { fatalError("failed restore") }
observer = .init()
for t in [20.0, 21.0, 22.0] {
    precondition(observer.inspect(stored!, current: driver.read(), now: t) == .waiting)
}
precondition(observer.inspect(stored!, current: driver.read(), now: 23) == .needsReview)
stored?.needsReview = true
let encoded = try JSONEncoder().encode(stored!)
stored = try JSONDecoder().decode(Policy.Lease.self, from: encoded)
precondition(stored?.direction == .restore)
let older = Policy.Lease(original: original, owned: [muted, original], needsReview: true)
precondition(Policy.review(older, current: muted) == .useSnapshot(muted), "older journals can be recovered too")

let beforeRetry = driver.writes.count
driver.current.volumes[0] = 0.9
precondition(!clickRestore() && driver.writes.count == beforeRetry)
precondition(driver.current.volumes[0] == 0.9 && stored?.needsReview == true)
driver.current = muted
precondition(clickRestore() && driver.writes.count == beforeRetry + 1)
driver.settle()
observer = .init()
precondition(observer.inspect(stored!, current: driver.read(), now: 24) == .confirmed && driver.current == original)
print("Fake HAL: failed restore → Retry writes again and restores original; external volume → no write")

// The same departure and session override guard used by OutputMute: the
// external unmute may return to the exact pre-mute snapshot, or change volume too.
for userLevel in [original.volumes[0]!, 0.88] {
    var overrides = Policy.SessionOverrides()
    let device = "fake-speakers"
    driver.current = original
    stored = nil
    precondition(overrides.allowsMute(device))
    guard case .pending = issue(.mute(true), direction: .mute, from: original) else { fatalError("initial mute") }
    driver.settle()
    stored = .init(original: original, owned: [muted])
    driver.current = .init(muted: false, volumes: [0: userLevel])
    let lease = stored!
    precondition(Policy.restoration(lease, current: driver.read()) == .leaveAlone)
    precondition(Policy.departure(lease, current: driver.current) == (userLevel == original.volumes[0] ? .original : .userAudible))
    precondition(!lease.owned.contains(driver.current))
    overrides.record(device)
    stored = nil
    let writes = driver.writes.count
    // Renderer drops and confirms playback again; another output is still eligible.
    for _ in 0..<2 { precondition(!overrides.allowsMute(device) && overrides.allowsMute("other output")) }
    // Stop has no owned write to undo. Mac keeps the user's unmuted state and level.
    precondition(stored == nil && driver.writes.count == writes)
    precondition(driver.current.muted == false && driver.current.volumes[0] == userLevel)
    overrides.reset() // A new user-started session can acquire again.
    precondition(overrides.allowsMute(device))
}
print("Fake HAL: app mute → user unmute/volume change → reconnect → Stop preserves audible Mac and never re-mutes")

driver.current = .init(muted: true, volumes: [0: 0.88])
let ownedMute = Policy.Lease(original: original, owned: [muted])
let userEdited = driver.current
let rebased = Policy.preservingVolumeEdit(ownedMute, current: userEdited)!
precondition(rebased.original.volumes == userEdited.volumes)
precondition(Policy.preservingVolumeEdit(.init(original: original, owned: [original, muted]), current: userEdited) == nil)
precondition(Policy.preservingVolumeEdit(ownedMute, current: .init(muted: false, volumes: [0: 0.88])) == nil)
precondition(Policy.restoration(rebased, current: userEdited) == .restore([.mute(false)]))
stored = rebased
guard case .pending = OutputMuteWrite.issue(.mute(false), direction: .restore, from: userEdited,
    original: rebased.original, previous: rebased, save: { stored = $0; return true },
    allowed: { true }, read: driver.read, write: driver.write)
else { fatalError("Stop should only undo the proven mute bit") }
driver.settle()
precondition(driver.current.muted == false && driver.current.volumes[0] == 0.88)
precondition(stored?.original == driver.current)
print("Fake HAL: user changes volume while hardware mute remains → Stop restores only mute, preserving 88%")

// Stop can be the first observation after a failed/late mute and user volume edit.
// The same observation and review gates used during reconcile must retain the
// journal, not offer an unsafe restore, and tell the user to unmute manually.
let pendingMute = Policy.Lease(original: original, owned: [original, muted], direction: .mute)
driver.current = .init(muted: true, volumes: [0: 0.71])
observer = .init()
precondition(observer.inspect(pendingMute, current: driver.read(), now: 30) == .needsReview)
var needsReview = pendingMute
needsReview.needsReview = true
precondition(Policy.requiresManualUnmute(needsReview, current: driver.read()))
precondition(Policy.restoration(needsReview, current: driver.read()) == .leaveAlone)
precondition(Policy.review(needsReview, current: driver.read()) == .keep)
driver.current.muted = false
precondition(!Policy.requiresManualUnmute(needsReview, current: driver.read()))
precondition(Policy.review(needsReview, current: driver.read()) == .keep, "unconfirmed mute may still be pending")
precondition(!Policy.requiresManualUnmute(needsReview, current: muted), "exact confirmation is safe to review")
print("Fake HAL: Stop sees unproven mute + changed volume → manual unmute guidance, no write or journal loss")
