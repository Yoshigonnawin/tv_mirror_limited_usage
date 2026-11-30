import CoreAudio
import Darwin
import Foundation

/// This is local playback control, not muting/filtering the ScreenCaptureKit stream.
@MainActor
final class OutputMute {
    private typealias Policy = OutputMutePolicy

    private let directory = LockFiles.supportDirectory.appendingPathComponent("Audio", isDirectory: true)
    private var journalURL: URL { directory.appendingPathComponent("mute-state.json") }
    private var journal = Policy.Journal()
    private var ticket: Int32?
    private var dirty = false
    private var task: Task<Void, Never>?
    private var enabled = true
    private var sessionActive = false
    private var streaming = false
    private var appliedUID: String?
    private var acquiringUID: String?
    private var observations: [String: OutputMuteWrite.Observation] = [:]
    private var untouched: Set<String> = []
    private var overrides = Policy.SessionOverrides()
    private var confirmedHardwareMutes: Set<String> = []
    private var missing: Set<String> = []
    private var latestWarning: String?
    private var restoreRequested = false
    private var waitingForDevice = false
    private var checkingWrite = false
    private var recoveryFailure = false
    private var manualUnmute = false
    private(set) var status: Status = .idle
    var onChange: (() -> Void)?
    var onResult: ((String) -> Void)?

    enum Status: Equatable {
        case idle, muted, settling, restored, waitingForDevice, needsAttention, manualUnmute

        var title: String? {
            switch self {
            case .idle: return nil
            case .muted: return "Звук Mac заглушён"
            case .settling: return "Звук Mac: жду подтверждения устройства…"
            case .restored: return "Звук Mac восстановлен"
            case .waitingForDevice: return "Звук Mac: ждём устройство"
            case .needsAttention: return "Проверьте звук Mac — восстановить не удалось"
            case .manualUnmute: return "Снимите mute: Настройки → Звук"
            }
        }

        var warns: Bool { self == .needsAttention || self == .waitingForDevice || self == .manualUnmute }
    }

    var hasJournal: Bool {
        !journal.devices.isEmpty || dirty || (ticket == nil && FileManager.default.fileExists(atPath: journalURL.path))
    }
    var cleanupComplete: Bool { !hasJournal && status != .needsAttention }
    var isAutoMuted: Bool { status == .muted && appliedUID != nil }

    func beginSession() {
        sessionActive = true
        overrides.reset()
        untouched.removeAll()
        restoreRequested = false
    }

    func endSession() {
        sessionActive = false
        setStreaming(false)
    }

    func prepare(enabled: Bool) {
        self.enabled = enabled
        refresh()
    }

    func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        if value { untouched.removeAll() }
        refresh()
    }

    func setStreaming(_ value: Bool) {
        guard streaming != value else { return }
        streaming = value
        if value { untouched.removeAll() }
        refresh()
    }

    func restoreNow() {
        restoreRequested = true // Don't immediately mute again in the same playback interval.
        refresh(review: true)
    }

    func settleForExit() async {
        // Quit's independent deadline bounds this even if HAL never answers.
        while status == .settling {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
    }

    private func refresh(review: Bool = false) {
        let wanted = enabled && streaming && !restoreRequested
        let hadJournal = hasJournal
        waitingForDevice = false
        checkingWrite = false
        recoveryFailure = false
        manualUnmute = false
        guard openJournal() else { setStatus(.needsAttention); return }
        reconcile(wanted: wanted, review: review)
        if manualUnmute { setStatus(.manualUnmute) }
        else if recoveryFailure { setStatus(.needsAttention) }
        else if checkingWrite { setStatus(.settling) }
        else if waitingForDevice { setStatus(.waitingForDevice) }
        else if appliedUID != nil { setStatus(.muted) }
        else if hadJournal && !hasJournal { setStatus(.restored) }
        else if status != .restored { setStatus(.idle) }
        if journal.devices.isEmpty && !dirty, let ticket {
            // Ownership of an idle Menu is a separate lock; there is no audio work to protect here.
            close(ticket)
            self.ticket = nil
        }
        if !wanted && journal.devices.isEmpty && !dirty {
            task?.cancel()
            task = nil
        } else if task == nil {
            // Observe both output routing and changes to the user's mute/volume.
            task = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    guard let self else { return }
                    self.refresh()
                }
            }
        }
    }

    private func openJournal() -> Bool {
        if ticket != nil { return true }
        do {
            let key = "audio-mute.lock"
            guard let fd = try LockFiles.openFile(key, create: true) else { throw Failure("Нет файла блокировки звука.") }
            var keep = false
            defer { if !keep { close(fd) } }
            guard try LockFiles.tryLock(fd, name: key) else {
                throw Failure("Состоянием звука управляет другой экземпляр TVMirror Menu.")
            }
            do {
                let data = try Data(contentsOf: journalURL)
                journal = try JSONDecoder().decode(Policy.Journal.self, from: data)
                dirty = journal.devices.isEmpty // Remove an empty journal left by earlier releases.
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                journal = Policy.Journal()
            }
            ticket = fd
            keep = true
            return true
        } catch {
            warn("Автоглушение недоступно: \(error.localizedDescription)")
            return false
        }
    }

    private func setStatus(_ value: Status) {
        if status != value {
            status = value
            onChange?()
        }
    }

    private func reconcile(wanted: Bool, review: Bool) {
        let output = wanted ? HAL.defaultOutput() : nil
        if appliedUID != output?.uid { appliedUID = nil }
        if acquiringUID != output?.uid { acquiringUID = nil }
        for (uid, var lease) in journal.devices {
            guard let device = HAL.resolve(uid) else {
                observations.removeValue(forKey: uid)
                waitingForDevice = true
                if missing.insert(uid).inserted { log("audio: output unavailable; retaining journal") }
                continue // Device may be unplugged; keep the journal.
            }
            if missing.remove(uid) != nil { device.note("output available; checking journal") }
            let snapshot = device.snapshot(elements: Set(lease.original.volumes.keys))
            if lease.needsReview == true {
                if Policy.requiresManualUnmute(lease, current: snapshot) {
                    manualUnmute = true
                    continue
                }
                if lease.owned.count == 1, Policy.review(lease, current: snapshot) == .forget {
                    device.note("manual sound recovery observed; dropping confirmed-write journal")
                    forget(uid)
                    continue
                }
                switch review ? Policy.review(lease, current: snapshot) : .keep {
                case .useSnapshot(let reviewed):
                    // Retain the pending pair on disk until the write-ahead transaction succeeds.
                    device.note("explicit review accepted exact snapshot")
                    lease = .init(original: lease.original, owned: [reviewed])
                case .forget:
                    device.note("explicit review found user audio audible; left unchanged")
                    forget(uid)
                    continue
                case .keep:
                    recoveryFailure = true
                    continue
                }
            }
            if lease.owned.count == 2 {
                switch observations[uid, default: .init()].inspect(lease, current: snapshot, now: now()) {
                case .waiting:
                    checkingWrite = true
                    continue
                case .needsReview:
                    if sessionActive, let snapshot, !lease.owned.contains(snapshot) {
                        overrides.record(uid)
                        device.note("external mute/volume change during write; no automatic re-mute")
                    }
                    device.note("write not confirmed; retaining journal for review")
                    flagForReview(uid, lease: lease, current: snapshot)
                    continue
                case .confirmed:
                    guard let snapshot else { continue }
                    device.note("confirmed delayed \(lease.pendingDirection?.rawValue ?? "audio") write")
                    if lease.pendingDirection == .restore, snapshot == lease.original {
                        onResult?("Звук устройства вывода восстановлен")
                    }
                    lease = .init(original: lease.original, owned: [snapshot])
                    journal.devices[uid] = lease
                    observations.removeValue(forKey: uid)
                    dirty = true
                    if acquiringUID == uid {
                        let elements = Set(lease.original.volumes.keys)
                        guard let remaining = Policy.silence(snapshot, canMute: device.canMute,
                                                             writableVolumes: device.writableVolumes(elements)) else {
                            flagForReview(uid, lease: lease, current: snapshot)
                            continue
                        }
                        acquireMute(uid, device: device, changes: remaining, current: snapshot, original: lease.original)
                        continue
                    }
                }
            }
            if confirmedHardwareMutes.contains(uid), let snapshot,
               let adjusted = Policy.preservingVolumeEdit(lease, current: snapshot) {
                if sessionActive { overrides.record(uid) }
                device.note("external volume change; retaining only confirmed hardware mute, preserving new levels")
                lease = adjusted
                journal.devices[uid] = adjusted
                dirty = true
            }
            let decision = Policy.restoration(lease, current: snapshot)
            switch decision {
            case .retryWhenReadable:
                recoveryFailure = true
                continue
            case .leaveAlone:
                if wanted { untouched.insert(uid) }
                if appliedUID == uid { appliedUID = nil }
                if let snapshot {
                    let changed = !lease.owned.contains(snapshot)
                    if changed {
                        if sessionActive { overrides.record(uid) }
                        device.note("external mute/volume change; leaving user settings and not re-muting this session")
                    }
                    switch Policy.departure(lease, current: snapshot) {
                    case .uncertainSilence:
                        device.note("output still silent without exact ownership; retaining journal for review")
                        flagForReview(uid, lease: lease, current: snapshot)
                        continue
                    case .userAudible:
                        device.note("output already audible; no restore write")
                    case .original:
                        device.note("output already at original settings; no restore write")
                    }
                }
            case .restore(let changes):
                if appliedUID == uid { continue }
                guard let snapshot else { continue }
                switch apply(changes, direction: .restore, to: device, startingAt: snapshot, original: lease.original) {
                case .confirmed:
                    confirmedHardwareMutes.remove(uid)
                    device.note("restored original output settings")
                    onResult?("Звук устройства вывода восстановлен")
                case .pending:
                    confirmedHardwareMutes.remove(uid)
                    continue
                case .blocked:
                    warn("Не удалось восстановить звук устройства вывода.")
                    continue
                }
            }
            forget(uid)
        }
        guard persist(), let output, !untouched.contains(output.uid), overrides.allowsMute(output.uid),
              journal.devices[output.uid] == nil else { return }
        let canMute = output.canMute
        guard let elements = output.volumeElements(forMute: canMute),
              let original = output.snapshot(elements: elements),
              let changes = Policy.silence(original, canMute: canMute, writableVolumes: output.writableVolumes(elements))
        else {
            warn("Не удалось прочитать или изменить управление звуком этого устройства.")
            return
        }
        guard !changes.isEmpty else {
            overrides.record(output.uid) // Never claim somebody else's silence, even after a reconnect.
            output.note("output already silent; no write or ownership")
            return
        }
        acquireMute(output.uid, device: output, changes: changes, current: original, original: original)
    }

    private func acquireMute(_ uid: String, device: HAL.Device, changes: [Policy.Change],
                             current: Policy.Snapshot, original: Policy.Snapshot) {
        switch apply(changes, direction: .mute, to: device, startingAt: current, original: original) {
        case .blocked:
            acquiringUID = nil
            untouched.insert(uid)
            warn("Не удалось заглушить устройство вывода.")
        case .pending:
            acquiringUID = uid
        case .confirmed:
            acquiringUID = nil
            appliedUID = uid
            if let lease = journal.devices[uid], Policy.ownsConfirmedHardwareMute(lease) {
                confirmedHardwareMutes.insert(uid)
            }
            latestWarning = nil
            device.note("automatic mute confirmed")
            onResult?("Звук на Mac заглушён")
        }
        _ = persist()
    }

    private func flagForReview(_ uid: String, lease: Policy.Lease, current: Policy.Snapshot?) {
        var flagged = lease
        flagged.needsReview = true
        journal.devices[uid] = flagged
        if Policy.requiresManualUnmute(flagged, current: current) { manualUnmute = true }
        dirty = true
        untouched.insert(uid)
        confirmedHardwareMutes.remove(uid)
        if appliedUID == uid { appliedUID = nil }
        if acquiringUID == uid { acquiringUID = nil }
        warn("Проверьте звук Mac: изменение устройства вывода не подтверждено.")
    }

    private func forget(_ uid: String) {
        if appliedUID == uid { appliedUID = nil }
        if acquiringUID == uid { acquiringUID = nil }
        observations.removeValue(forKey: uid)
        missing.remove(uid)
        confirmedHardwareMutes.remove(uid)
        journal.devices.removeValue(forKey: uid)
        dirty = true
    }

    private enum WriteResult { case confirmed, pending, blocked }

    private func apply(_ changes: [Policy.Change], direction: Policy.Direction, to device: HAL.Device,
                       startingAt snapshot: Policy.Snapshot, original: Policy.Snapshot) -> WriteResult {
        let elements = Set(original.volumes.keys)
        var current = snapshot
        for change in changes {
            let result = OutputMuteWrite.issue(change, direction: direction, from: current, original: original,
                previous: journal.devices[device.uid], save: { lease in
                    journal.devices[device.uid] = lease
                    dirty = true
                    return persist()
                }, allowed: { direction == .restore || HAL.defaultOutput()?.uid == device.uid },
                read: { device.snapshot(elements: elements) }, write: device.write)
            switch result {
            case .blocked:
                device.note("\(direction.rawValue) write blocked (journal, output or snapshot changed)")
                if sessionActive, direction == .mute,
                   let observed = device.snapshot(elements: elements), observed != current {
                    overrides.record(device.uid)
                    device.note("external change before mute write; no automatic re-mute")
                }
                return .blocked
            case .pending:
                device.note("\(direction.rawValue) write awaiting HAL confirmation")
                observations[device.uid] = .init()
                checkingWrite = true
                return .pending
            case .confirmed(let lease):
                current = change.applying(to: current)
                journal.devices[device.uid] = lease
                observations.removeValue(forKey: device.uid)
                dirty = true
            }
        }
        return .confirmed
    }

    @discardableResult
    private func persist() -> Bool {
        guard dirty else { return true }
        do {
            if journal.devices.isEmpty {
                do { try FileManager.default.removeItem(at: journalURL) }
                catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
            } else {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(journal).write(to: journalURL, options: .atomic)
            }
            dirty = false
            return true
        } catch {
            warn("Не удалось сохранить состояние звука: \(error.localizedDescription)")
            return false
        }
    }

    private func warn(_ message: String) {
        recoveryFailure = true
        guard latestWarning != message else { return }
        latestWarning = message
        log("audio: \(message)")
        onResult?("Ошибка: \(message)")
    }
}

private enum HAL {
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    struct Device {
        let id: AudioObjectID
        let uid: String

        func note(_ message: String) {
            // HAL ID identifies the device in this run without printing a private Bluetooth UID/name.
            log("audio: output #\(id): \(message)")
        }

        var canMute: Bool {
            isWritable(HAL.output(kAudioDevicePropertyMute))
        }

        func writableVolumes(_ elements: Set<UInt32>) -> Set<UInt32> {
            elements.filter { isWritable(HAL.output(kAudioDevicePropertyVolumeScalar, $0)) }
        }

        private func isWritable(_ address: AudioObjectPropertyAddress) -> Bool {
            var address = address
            var settable = DarwinBoolean(false)
            return AudioObjectIsPropertySettable(id, &address, &settable) == noErr && settable.boolValue
        }

        func volumeElements(forMute: Bool) -> Set<UInt32>? {
            let main = kAudioObjectPropertyElementMain
            var master = HAL.output(kAudioDevicePropertyVolumeScalar, main)
            let hasMaster = AudioObjectHasProperty(id, &master)
            // For volume fallback choose the master if present, rather than also
            // writing any linked channel controls. Without a master, cover every channel.
            if !forMute && hasMaster && isWritable(master) { return [main] }
            guard let channels = channelCount() else { return forMute && hasMaster ? [main] : nil }
            let elements = Set(1...channels)
            if !forMute { return elements }
            let observed = (hasMaster ? elements.union([main]) : elements).filter {
                var address = HAL.output(kAudioDevicePropertyVolumeScalar, $0)
                return AudioObjectHasProperty(id, &address)
            }
            return observed.isEmpty ? nil : observed
        }

        private func channelCount() -> UInt32? {
            var address = HAL.output(kAudioDevicePropertyStreamConfiguration)
            var size: UInt32 = 0
            guard let offset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers),
                  AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
                  Int(size) >= offset, size <= 64 * 1024 else { return nil }
            let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { storage.deallocate() }
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, storage) == noErr,
                  Int(size) >= offset else { return nil }
            let list = storage.assumingMemoryBound(to: AudioBufferList.self)
            guard Int(list.pointee.mNumberBuffers) <= (Int(size) - offset) / MemoryLayout<AudioBuffer>.stride else { return nil }
            let count = UnsafeMutableAudioBufferListPointer(list).reduce(0) { $0 + Int($1.mNumberChannels) }
            return (1...128).contains(count) ? UInt32(count) : nil
        }

        func snapshot(elements: Set<UInt32>) -> OutputMutePolicy.Snapshot? {
            guard HAL.uid(id) == uid else { return nil }
            var address = HAL.output(kAudioDevicePropertyMute)
            let muted: Bool?
            if AudioObjectHasProperty(id, &address) {
                guard let value: UInt32 = HAL.read(id, address, initial: 0), value <= 1 else { return nil }
                muted = value == 1
            } else {
                muted = nil
            }
            var volumes: [UInt32: Float] = [:]
            for element in elements {
                let volume = HAL.output(kAudioDevicePropertyVolumeScalar, element)
                guard let level = HAL.read(id, volume, initial: Float32(0)), (0...1).contains(level) else { return nil }
                volumes[element] = level
            }
            guard !volumes.isEmpty, HAL.uid(id) == uid else { return nil }
            return .init(muted: muted, volumes: volumes)
        }

        func write(_ change: OutputMutePolicy.Change) -> Bool {
            guard HAL.uid(id) == uid else { return false }
            switch change {
            case .mute(let muted):
                return HAL.write(id, HAL.output(kAudioDevicePropertyMute), value: UInt32(muted ? 1 : 0))
            case .volume(let element, let volume):
                return HAL.write(id, HAL.output(kAudioDevicePropertyVolumeScalar, element), value: volume)
            }
        }
    }

    static func defaultOutput() -> Device? {
        guard let id = read(system, global(kAudioHardwarePropertyDefaultOutputDevice), initial: kAudioObjectUnknown),
              id != kAudioObjectUnknown, let uid = uid(id)
        else { return nil }
        return Device(id: id, uid: uid)
    }

    static func resolve(_ uid: String) -> Device? {
        var address = global(kAudioHardwarePropertyTranslateUIDToDevice)
        let cfUID = uid as CFString
        var qualifier = Unmanaged.passUnretained(cfUID)
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withExtendedLifetime(cfUID) {
            AudioObjectGetPropertyData(system, &address, UInt32(MemoryLayout.size(ofValue: qualifier)),
                                       &qualifier, &size, &id)
        }
        guard status == noErr, id != kAudioObjectUnknown else { return nil }
        return Device(id: id, uid: uid)
    }

    private static func uid(_ id: AudioObjectID) -> String? {
        var address = global(kAudioDevicePropertyDeviceUID)
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: result))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &result) == noErr else { return nil }
        return result?.takeRetainedValue() as String?
    }

    private static func output(_ selector: AudioObjectPropertySelector,
                               _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
    }

    private static func global(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, initial: T) -> T? {
        var address = address
        var value = initial
        var bytes = UInt32(MemoryLayout<T>.size)
        let code = withUnsafeMutableBytes(of: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, $0.baseAddress!)
        }
        return code == noErr && bytes == UInt32(MemoryLayout<T>.size) ? value : nil
    }

    private static func write<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, value: T) -> Bool {
        var address = address
        var value = value
        return withUnsafeBytes(of: &value) {
            AudioObjectSetPropertyData(id, &address, 0, nil, UInt32($0.count), $0.baseAddress!) == noErr
        }
    }
}
