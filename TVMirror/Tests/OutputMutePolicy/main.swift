import Foundation

typealias Policy = OutputMutePolicy
let original = Policy.Snapshot(muted: false, volumes: [0: 0.4, 1: 0.3, 2: 0.5])
let appMuted = Policy.Change.mute(true).applying(to: original)
let muteLease = Policy.Lease(original: original, owned: [appMuted])
precondition(Policy.silence(original, canMute: true, writableVolumes: []) == [.mute(true)])
precondition(Policy.silence(appMuted, canMute: true, writableVolumes: [0]) == [])
precondition(Policy.restoration(muteLease, current: appMuted) == .restore([.mute(false)]))
precondition(Policy.restoration(muteLease, current: original) == .leaveAlone)
precondition(Policy.restoration(muteLease, current: nil) == .retryWhenReadable)
for changed in [
    Policy.Change.volume(0, 0.5).applying(to: appMuted),
    Policy.Change.volume(1, 0.1).applying(to: appMuted),
    Policy.Snapshot(muted: true, volumes: [0: 0.4])
] {
    precondition(Policy.restoration(muteLease, current: changed) == .leaveAlone)
}

let stereo = Policy.Snapshot(muted: nil, volumes: [1: 0.3, 2: 0.5])
let plan = Policy.silence(stereo, canMute: false, writableVolumes: [1, 2])!
precondition(plan == [.volume(1, 0), .volume(2, 0)])
precondition(Policy.silence(stereo, canMute: false, writableVolumes: [1]) == nil)
let intermediate = plan[0].applying(to: stereo)
let zeroed = plan[1].applying(to: intermediate)
let volumeLease = Policy.Lease(original: stereo, owned: [zeroed])
precondition(Policy.silence(zeroed, canMute: false, writableVolumes: [1, 2]) == [])
precondition(Policy.restoration(volumeLease, current: zeroed) == .restore([.volume(1, 0.3), .volume(2, 0.5)]))
precondition(Policy.restoration(volumeLease, current: intermediate) == .leaveAlone, "user raised one channel")
precondition(Policy.restoration(volumeLease, current: Policy.Change.mute(true).applying(to: zeroed)) == .leaveAlone)
precondition(original.isAudible && !appMuted.isAudible)
precondition(!zeroed.isAudible && intermediate.isAudible, "one channel is enough to hear the Mac")
precondition(Policy.departure(volumeLease, current: intermediate) == .userAudible)

var overrides = Policy.SessionOverrides()
overrides.record("speakers")
overrides.record("headphones")
overrides.remove("speakers")
precondition(overrides.allowsMute("speakers") && !overrides.allowsMute("headphones"),
             "explicit re-mute must not reset other devices")
overrides.record("speakers")
precondition(!overrides.allowsMute("speakers"), "another manual edit is protected again")
overrides.reset()
precondition(overrides.allowsMute("speakers") && overrides.allowsMute("headphones"))

let master = Policy.Snapshot(muted: false, volumes: [0: 0.25])
let masterFallback = Policy.silence(master, canMute: false, writableVolumes: [0])
precondition(masterFallback == [.volume(0, 0)])
let masterZero = Policy.Change.volume(0, 0).applying(to: master)
precondition(Policy.restoration(.init(original: master, owned: [masterZero]), current: masterZero) == .restore([.volume(0, 0.25)]))

// A crash mid-write may leave either of the two journaled states, but
// a different output volume is never claimed by the recovery.
var journal = Policy.Journal()
journal.devices["stereo"] = .init(original: stereo, owned: [intermediate, zeroed])
let saved = try JSONEncoder().encode(journal)
let reloaded = try JSONDecoder().decode(Policy.Journal.self, from: saved)
let pending = reloaded.devices["stereo"]!
precondition(Policy.restoration(pending, current: intermediate) == .restore([.volume(1, 0.3)]))
precondition(Policy.restoration(pending, current: zeroed) == .restore([.volume(1, 0.3), .volume(2, 0.5)]))
precondition(Policy.restoration(pending, current: Policy.Change.volume(1, 0.9).applying(to: zeroed)) == .leaveAlone)
let v1 = Data(#"{"version":1,"devices":{"old":{"muted":false,"volumes":[0,0.25]}}}"#.utf8)
let old = try JSONDecoder().decode(Policy.Journal.self, from: v1)
let oldMuted = Policy.Change.mute(true).applying(to: master)
precondition(Policy.restoration(old.devices["old"]!, current: oldMuted) == .restore([.mute(false)]))
print("OutputMutePolicy: hardware mute, master/channel zeroing, manual overrides, absent output and v1/v2 crash recovery OK")
