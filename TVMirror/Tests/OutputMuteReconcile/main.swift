// swiftc TVMirror/Menu/OutputMute*.swift TVMirror/Sources/{ProcessIdentity,SessionLock}.swift TVMirror/Tests/OutputMuteReconcile/main.swift -o TVMirror/build/verify/OutputMuteReconcile
import Foundation

typealias Snapshot = OutputMutePolicy.Snapshot
typealias Change = OutputMutePolicy.Change

// Keep even the log and clock local to this synchronous test.
var messages: [String] = []
func log(_ message: String) { messages.append(message) }
func now() -> Double { 0 }

final class FakeDevice: OutputMuteDevice {
    let id: UInt32
    var uid: String { "private-device-\(id)" }
    var current: Snapshot
    var canMute: Bool { current.muted != nil }
    var writes: [Change] = []
    var delayNext = false
    var readable = true
    var readsBeforeFailure: Int?
    private var pending: Change?

    init(_ id: UInt32, _ snapshot: Snapshot) {
        self.id = id
        current = snapshot
    }

    func volumeElements(forMute: Bool) -> Set<UInt32>? { Set(current.volumes.keys) }
    func writableVolumes(_ elements: Set<UInt32>) -> Set<UInt32> { elements }
    func snapshot(elements: Set<UInt32>) -> Snapshot? {
        if let remaining = readsBeforeFailure {
            readsBeforeFailure = remaining > 0 ? remaining - 1 : nil
            if remaining == 0 { return nil }
        }
        return readable && elements == Set(current.volumes.keys) ? current : nil
    }

    func write(_ change: Change) -> Bool {
        precondition(pending == nil, "second write before acknowledgement")
        writes.append(change)
        if delayNext {
            delayNext = false
            pending = change
        } else {
            current = change.applying(to: current)
        }
        return true
    }

    func settle() {
        guard let pending else { fatalError("no scheduled write") }
        current = pending.applying(to: current)
        self.pending = nil
    }
}

final class FakeHAL: OutputMuteHAL {
    let devices: [FakeDevice]
    var output: FakeDevice?
    var systemID: UInt32?
    var loseAfterRead = false

    init(_ devices: FakeDevice...) {
        self.devices = devices
        output = devices.first
    }

    func defaultOutput() -> (any OutputMuteDevice)? {
        defer { if loseAfterRead { output = nil; loseAfterRead = false } }
        return output
    }

    func defaultSystemOutputID() -> UInt32? { systemID ?? output?.id }
    func resolve(_ uid: String) -> (any OutputMuteDevice)? { devices.first { $0.uid == uid } }
}

let original = Snapshot(muted: false, volumes: [0: 0.4])

@MainActor
func scenario(_ name: String, initial: Snapshot = original,
              _ run: (OutputMute, FakeHAL, FakeDevice) -> Void) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("output-mute-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    messages.removeAll()
    let speakers = FakeDevice(11, initial)
    let hal = FakeHAL(speakers, FakeDevice(22, original))
    let audio = OutputMute(hal: hal, supportDirectory: root)
    audio.beginSession()
    run(audio, hal, speakers)
    audio.endSession()
    precondition(audio.cleanupComplete, "leftover mute journal")
    precondition(!messages.contains { $0.contains("private-device") }, "UID in diagnostic log")
    print("OutputMuteReconcile: \(name) OK")
}

MainActor.assumeIsolated {
    scenario("isolated route glitches, sustained loss, synchronous restore and Stop") { audio, hal, device in
        hal.systemID = 22
        audio.setStreaming(true)
        for _ in 0..<3 {
            hal.output = nil
            audio.poll()
            hal.output = device
            audio.poll()
            precondition(audio.isAutoMuted && audio.hasJournal && device.writes == [.mute(true)])
        }
        precondition(messages.filter { $0.contains("DefaultOutputDevice #11 ≠ DefaultSystemOutputDevice #22") }.count == 1)
        precondition(hal.devices[1].writes.isEmpty, "system sound output is diagnostic only")
        hal.output = nil
        for _ in 0..<3 { audio.poll() }
        precondition(device.current == original && !audio.hasJournal && audio.status == .restored)
        hal.output = device
        audio.poll()
        precondition(audio.isAutoMuted && device.writes == [.mute(true), .mute(false), .mute(true)])
        hal.output = nil
        audio.poll()
        audio.setStreaming(false)
        precondition(device.current == original && !audio.hasJournal, "Stop bypasses debounce")
    }

    scenario("playback resumes during pending restore, delayed re-mute and final restore") { audio, _, device in
        audio.setStreaming(true)
        device.delayNext = true
        audio.setStreaming(false)
        audio.setStreaming(true)
        audio.poll()
        precondition(audio.status == .settling && audio.hasJournal && device.writes == [.mute(true), .mute(false)])
        device.settle()
        device.delayNext = true
        audio.poll()
        precondition(device.writes == [.mute(true), .mute(false), .mute(true)] && audio.status == .settling)
        device.settle()
        audio.poll()
        audio.poll()
        precondition(audio.isAutoMuted && audio.hasJournal && device.writes.count == 3)
        device.delayNext = true
        audio.setStreaming(false)
        device.settle()
        audio.poll()
        precondition(audio.status == .restored && !audio.hasJournal && device.current == original)
        precondition(!messages.contains { $0.contains("external change") })
    }

    scenario("switch back while old output is restoring, transient loss just before write") { audio, hal, device in
        hal.loseAfterRead = true
        audio.setStreaming(true)
        precondition(device.writes.isEmpty && !audio.hasJournal)
        hal.output = device
        audio.poll()
        precondition(audio.isAutoMuted)
        device.delayNext = true
        let other = hal.devices[1]
        hal.output = other
        audio.poll()
        precondition(other.current.muted == true)
        hal.output = device
        audio.poll()
        precondition(other.current == original && audio.status == .settling)
        device.settle()
        audio.poll()
        precondition(audio.isAutoMuted && device.writes == [.mute(true), .mute(false), .mute(true)])
    }

    scenario("manual unmute, reconnect, per-device re-mute and latest volume at Stop") { audio, hal, device in
        audio.setStreaming(true)
        device.current = original // Same value as our own restore, but no restore was issued.
        audio.poll()
        precondition(audio.status == .muteLost && !audio.isAutoMuted && !audio.hasJournal)
        precondition(messages.contains { $0.contains("output #11: external change: mute=true volume=[0:0.4] → mute=false volume=[0:0.4]") })
        audio.setStreaming(false)
        audio.remute()
        audio.setStreaming(true)
        audio.setEnabled(false)
        audio.setEnabled(true)
        precondition(audio.status == .muteLost && device.writes == [.mute(true)])
        let other = hal.devices[1]
        hal.output = other
        audio.poll()
        other.current.muted = false
        audio.poll()
        precondition(audio.status == .muteLost)
        hal.output = device
        audio.remute() // Stale click for the other device.
        precondition(device.writes.count == 1 && other.writes.count == 1)
        device.current.volumes[0] = 0.85
        audio.remute()
        precondition(audio.isAutoMuted && device.writes == [.mute(true), .mute(true)])
        hal.output = other
        audio.poll()
        precondition(other.writes.count == 1 && audio.status == .muteLost)
        precondition(device.current == Snapshot(muted: false, volumes: [0: 0.85]))
        audio.remute()
        other.current = Snapshot(muted: false, volumes: [0: 0.7])
        audio.poll()
        audio.poll()
        precondition(audio.status == .muteLost && other.writes == [.mute(true), .mute(true)])
        audio.remute()
        audio.setStreaming(false)
        precondition(other.current == Snapshot(muted: false, volumes: [0: 0.7]))
    }

    scenario("blocked re-mute remains available but never retries on its own") { audio, _, device in
        audio.setStreaming(true)
        device.current = original
        audio.poll()
        device.readsBeforeFailure = 1 // Initial sample succeeds, pre-write validation fails.
        audio.remute()
        precondition(audio.status == .needsAttention && audio.canRemute && !audio.hasJournal)
        audio.poll()
        audio.poll()
        precondition(audio.canRemute && device.current.isAudible && device.writes == [.mute(true)])
        device.delayNext = true
        audio.remute()
        precondition(!audio.canRemute && audio.status == .settling)
        device.settle()
        audio.poll()
        precondition(audio.isAutoMuted && !audio.canRemute && device.writes == [.mute(true), .mute(true)])
        audio.setStreaming(false)
        audio.setStreaming(true)
        precondition(audio.isAutoMuted, "confirmation releases the old override")
    }

    scenario("old output recovery failure does not hide re-mute or its UI updates") { audio, hal, device in
        audio.setStreaming(true)
        device.readable = false
        let other = hal.devices[1]
        hal.output = other
        audio.poll()
        precondition(audio.status == .needsAttention && !audio.canRemute && other.current.muted == true)
        var updates = 0
        audio.onChange = { updates += 1 }
        other.current = original
        audio.poll()
        precondition(audio.status == .needsAttention && audio.canRemute && updates == 1)
        audio.remute()
        precondition(audio.status == .needsAttention && !audio.canRemute && updates == 2)
        precondition(other.writes == [.mute(true), .mute(true)] && device.writes == [.mute(true)])
        device.readable = true
        audio.poll()
        precondition(device.current == original && audio.isAutoMuted)
    }

    scenario("re-mute survives two missing defaults and uses the latest levels") { audio, hal, device in
        audio.setStreaming(true)
        device.current = original
        audio.poll()
        hal.output = nil
        audio.remute()
        audio.poll()
        precondition(audio.canRemute && device.writes == [.mute(true)])
        device.current.volumes[0] = 0.7
        hal.output = device
        audio.poll()
        precondition(audio.isAutoMuted && !audio.canRemute && device.writes == [.mute(true), .mute(true)])
        audio.setStreaming(false)
        precondition(device.current == Snapshot(muted: false, volumes: [0: 0.7]))
    }

    scenario("default disappears at the re-mute write guard") { audio, hal, device in
        audio.setStreaming(true)
        device.current = original
        audio.poll()
        hal.loseAfterRead = true
        audio.remute()
        precondition(device.writes == [.mute(true)] && !audio.hasJournal)
        audio.poll()
        hal.output = device
        audio.poll()
        precondition(audio.isAutoMuted && device.writes == [.mute(true), .mute(true)])
    }

    scenario("debounced click expires on switch, sustained loss or playback stop") { audio, hal, device in
        audio.setStreaming(true)
        device.current = original
        audio.poll()
        let other = hal.devices[1]
        hal.output = other
        audio.poll()
        other.current = original
        audio.poll()
        enum Interruption: CaseIterable { case switchOutput, loss, stop }
        for interruption in Interruption.allCases {
            hal.output = nil
            audio.remute()
            switch interruption {
            case .switchOutput:
                hal.output = device
                audio.poll()
            case .loss:
                audio.poll()
                audio.poll()
            case .stop:
                audio.setStreaming(false)
            }
            hal.output = other
            audio.setStreaming(true)
            audio.poll()
            precondition(audio.canRemute && other.writes == [.mute(true)] && device.writes == [.mute(true)])
        }
    }

    scenario("manual volume edit survives our delayed restore") { audio, _, device in
        audio.setStreaming(true)
        device.current.volumes[0] = 0.65
        audio.poll()
        precondition(audio.isAutoMuted)
        device.delayNext = true
        audio.setStreaming(false)
        audio.setStreaming(true)
        device.settle()
        audio.poll()
        precondition(audio.status == .muteLost && device.writes == [.mute(true), .mute(false)])
        precondition(device.current == Snapshot(muted: false, volumes: [0: 0.65]))
    }

    let stereo = Snapshot(muted: nil, volumes: [1: 0.3, 2: 0.5])
    scenario("partial stereo restore, fallback re-mute and manual channel change", initial: stereo) { audio, _, device in
        audio.setStreaming(true)
        device.delayNext = true
        audio.setStreaming(false)
        audio.setStreaming(true)
        device.settle()
        device.delayNext = true
        audio.poll()
        precondition(device.writes.last == .volume(2, 0.5) && audio.status == .settling)
        device.settle()
        audio.poll()
        precondition(audio.isAutoMuted && device.current.volumes == [1: 0, 2: 0])
        device.current.volumes[1] = 0.8
        audio.poll()
        precondition(audio.status == .muteLost && !audio.hasJournal)
        precondition(messages.contains { $0.contains("external change: mute=none volume=[1:0.0,2:0.0] → mute=none volume=[1:0.8,2:0.0]") })
        audio.remute()
        audio.restoreNow()
        audio.poll()
        precondition(device.current.volumes == [1: 0.8, 2: 0] && audio.status == .restored)
    }

    scenario("pre-existing silence is never claimed", initial: .init(muted: true, volumes: [0: 0.4])) { audio, _, device in
        audio.setStreaming(true)
        audio.poll()
        audio.remute()
        precondition(audio.status == .idle && !audio.hasJournal && device.writes.isEmpty)
        device.current.muted = false
        audio.poll()
        audio.poll()
        precondition(audio.status == .muteLost && !audio.hasJournal && device.writes.isEmpty)
        precondition(messages.filter { $0.contains("external change") }.count == 1)
        device.current.muted = true
        audio.remute()
        precondition(audio.status == .idle && !audio.hasJournal && device.writes.isEmpty)
    }
}
