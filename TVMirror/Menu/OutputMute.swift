import CoreAudio
import Darwin
import Foundation

/// This is local playback control, not muting/filtering the ScreenCaptureKit stream.
@MainActor
final class OutputMute {
    private typealias Policy = OutputMutePolicy

    private let directory = LockFiles.home.appendingPathComponent("Library/Application Support/TVMirror/Audio", isDirectory: true)
    private var journalURL: URL { directory.appendingPathComponent("mute-state.json") }
    private var journal = Policy.Journal()
    private var ticket: Int32?
    private var dirty = false
    private var task: Task<Void, Never>?
    private var enabled = true
    private var streaming = false
    private var appliedUID: String?
    private var untouched: Set<String> = []
    private var latestWarning: String?
    var onResult: ((String) -> Void)?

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

    private func refresh() {
        let wanted = enabled && streaming
        guard openJournal() else { return }
        reconcile(wanted: wanted)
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
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                journal = Policy.Journal()
            }
            ticket = fd
            keep = true // Held for this instance's lifetime, including idle crash recovery.
            return true
        } catch {
            warn("Автоглушение недоступно: \(error.localizedDescription)")
            return false
        }
    }

    private func reconcile(wanted: Bool) {
        let output = wanted ? HAL.defaultOutput() : nil
        if appliedUID != output?.uid { appliedUID = nil }
        for (uid, lease) in journal.devices {
            guard let device = HAL.resolve(uid) else { continue } // Device may be unplugged; keep the journal.
            let snapshot = device.snapshot(elements: Set(lease.original.volumes.keys))
            let decision = Policy.restoration(lease, current: snapshot)
            switch decision {
            case .retryWhenReadable:
                continue
            case .leaveAlone:
                if wanted { untouched.insert(uid) }
                if appliedUID == uid { appliedUID = nil }
            case .restore(let changes):
                if appliedUID == uid { continue }
                guard let snapshot, apply(changes, to: device, startingAt: snapshot, original: lease.original) else {
                    warn("Не удалось восстановить звук устройства вывода.")
                    continue
                }
                onResult?("Звук устройства вывода восстановлен")
            }
            journal.devices.removeValue(forKey: uid)
            dirty = true
        }
        guard persist(), let output, !untouched.contains(output.uid), journal.devices[output.uid] == nil else { return }
        let canMute = output.canMute
        guard let elements = output.volumeElements(forMute: canMute),
              let original = output.snapshot(elements: elements),
              let changes = Policy.silence(original, canMute: canMute, writableVolumes: output.writableVolumes(elements))
        else {
            warn("Не удалось прочитать или изменить управление звуком этого устройства.")
            return
        }
        guard !changes.isEmpty else {
            untouched.insert(output.uid) // Never claim somebody else's mute or zero level.
            return
        }
        guard apply(changes, to: output, startingAt: original, original: original, requireDefault: true) else {
            warn("Не удалось заглушить устройство вывода.")
            untouched.insert(output.uid)
            return // Reconcile the saved snapshot on the next tick, even after a partially successful driver call.
        }
        appliedUID = output.uid
        _ = persist()
        latestWarning = nil
        onResult?("Звук на Mac заглушён")
    }

    private func apply(_ changes: [Policy.Change], to device: HAL.Device, startingAt snapshot: Policy.Snapshot,
                       original: Policy.Snapshot, requireDefault: Bool = false) -> Bool {
        let elements = Set(original.volumes.keys)
        var current = snapshot
        for change in changes {
            let next = change.applying(to: current)
            let previous = journal.devices[device.uid]
            journal.devices[device.uid] = .init(original: original, owned: [current, next])
            dirty = true
            // Persist before every physical write (including multi-channel zeroing/restoration).
            guard persist() else {
                journal.devices[device.uid] = previous
                return false
            }
            guard (!requireDefault || HAL.defaultOutput()?.uid == device.uid),
                  device.snapshot(elements: elements) == current else {
                journal.devices[device.uid] = previous
                dirty = true
                _ = persist()
                return false
            }
            guard device.write(change),
                  device.confirm(from: current, to: next, elements: elements) else { return false }
            current = next
            journal.devices[device.uid] = .init(original: original, owned: [current])
            dirty = true
        }
        return true
    }

    @discardableResult
    private func persist() -> Bool {
        guard dirty else { return true }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(journal).write(to: journalURL, options: .atomic)
            dirty = false
            return true
        } catch {
            warn("Не удалось сохранить состояние звука: \(error.localizedDescription)")
            return false
        }
    }

    private func warn(_ message: String) {
        guard latestWarning != message else { return }
        latestWarning = message
        onResult?("Ошибка: \(message)")
    }
}

private enum HAL {
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    struct Device {
        let id: AudioObjectID
        let uid: String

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

        func confirm(from previous: OutputMutePolicy.Snapshot, to expected: OutputMutePolicy.Snapshot,
                     elements: Set<UInt32>) -> Bool {
            // HAL writes can settle asynchronously. Never accept a new, different
            // state as our own; allow only a short delay while it still reads the old value.
            for _ in 0..<3 {
                let current = snapshot(elements: elements)
                if current == expected { return true }
                guard current == previous else { return false }
                usleep(5_000)
            }
            return snapshot(elements: elements) == expected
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
