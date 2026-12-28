import CoreGraphics

let builtIn: CGDirectDisplayID = 1
let virtual: CGDirectDisplayID = 7
let other: CGDirectDisplayID = 9
let mac = CGRect(x: 0, y: 0, width: 1470, height: 956)
let tv = CGRect(x: -1920, y: -124, width: 1920, height: 1080)
let screens = [builtIn: mac, virtual: tv]
let bottomOnTV = CGRect(x: -1510, y: 868, width: 640, height: 82)
let leftOnTV = CGRect(x: -1914, y: 50, width: 70, height: 470)
let bottomOnMac = CGRect(x: 334, y: 871, width: 640, height: 82)
let acrossSeam = CGRect(x: -250, y: 871, width: 640, height: 82)
typealias Policy = DockRepairPolicy

precondition(Policy.placement(strips: [bottomOnTV, tv, mac], screens: screens) == [virtual])
precondition(Policy.placement(strips: [leftOnTV], screens: screens) == [virtual])
precondition(Policy.placement(strips: [bottomOnMac, tv], screens: screens) == [builtIn])
precondition(Policy.placement(strips: [bottomOnMac, bottomOnTV], screens: screens) == [builtIn, virtual])
precondition(Policy.placement(strips: [tv, mac, acrossSeam], screens: screens).isEmpty)
precondition(Policy.placement(strips: [bottomOnTV], screens: [builtIn: mac]).isEmpty)
precondition(Policy.placement(strips: [bottomOnMac], screens: [builtIn: mac]) == [builtIn])

var wait = Policy.Removal(virtual: virtual)
precondition(!wait.stable(.init(active: [builtIn], online: [builtIn, virtual]), at: 0), "online section still stale")
precondition(!wait.stable(.init(active: [builtIn, virtual], online: [builtIn]), at: 1), "inconsistent lists")
precondition(!wait.stable(.init(active: [], online: []), at: 2), "no usable display")
let solo = Policy.Topology(active: [builtIn], online: [builtIn])
precondition(!wait.stable(solo, at: 3))
precondition(!wait.stable(solo, at: 3.5), "wait for WindowServer and Dock")
precondition(!wait.stable(nil, at: 3.6), "an unreadable sample resets the wait")
precondition(!wait.stable(solo, at: 3.8))
let external = Policy.Topology(active: [builtIn, other], online: [builtIn, other])
precondition(!wait.stable(external, at: 4.5), "topology changed again")
precondition(wait.stable(external, at: 5.2))
precondition(!wait.stable(.init(active: [builtIn, virtual], online: [builtIn, virtual]), at: 5.3))

let tracking = Policy.Surface(bounds: mac, visible: true)
let panel = Policy.Surface(bounds: bottomOnMac, visible: true)
let hidden = Policy.Surface(bounds: bottomOnMac, visible: false)
precondition(Policy.observedPlacement([], screens: [builtIn: mac]) == nil, "no Dock surfaces is ambiguous")
precondition(Policy.observedPlacement([tracking], screens: [builtIn: mac]) == [])
precondition(Policy.observedPlacement([tracking, panel], screens: [builtIn: mac]) == [builtIn])
precondition(Policy.observedPlacement([tracking, hidden], screens: [builtIn: mac]) == nil)
var absence = Policy.Absence()
precondition(absence.observe([], at: 0) == .wait)
precondition(absence.observe([], at: 0.1) == .wait)
precondition(absence.observe([], at: 0.3) == .wait)
precondition(absence.observe([], at: 0.6) == .restart)
var notMissing = Policy.Absence()
precondition(notMissing.observe([], at: 0) == .wait)
precondition(notMissing.observe([builtIn], at: 0.3) == .returned)
precondition(notMissing.observe(nil, at: 0.6) == .ambiguous)
print("DockRepairPolicy: stable active+online removal; only three spaced definite absences trigger restart")
