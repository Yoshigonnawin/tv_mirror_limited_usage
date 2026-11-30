import CoreAudio
import Darwin
import Foundation

/// This is local playback control, not muting/filtering the ScreenCaptureKit stream.
@MainActor
final class OutputMute {
    private struct Journal: Codable {
        var version = 1
        var devices: [String: OutputMutePolicy.Snapshot] = [:]
    }

    private let directory = LockFiles.home.appendingPathComponent("Library/Application Support/TVMirror/Audio", isDirectory: true)
    private var journalURL: URL { directory.appendingPathComponent("mute-state.json") }
    private var journal = Journal()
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
                journal = try JSONDecoder().decode(Journal.self, from: data)
                guard journal.version == 1 else { throw Failure("Неизвестная версия записи состояния звука.") }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                journal = Journal()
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
        for (uid, original) in journal.devices {
            guard let device = HAL.resolve(uid) else { continue } // Device may be unplugged; keep the journal.
            let decision = OutputMutePolicy.restoration(original: original, current: device.snapshot())
            switch decision {
            case .retryWhenReadable:
                continue
            case .leaveAlone:
                if wanted { untouched.insert(uid) }
                if appliedUID == uid { appliedUID = nil }
            case .restoreMute:
                if appliedUID == uid { continue }
                guard device.setMute(false) else {
                    warn("Не удалось восстановить звук устройства вывода.")
                    continue
                }
                onResult?("Звук устройства вывода восстановлен")
            }
            journal.devices.removeValue(forKey: uid)
            dirty = true
        }
        guard persist(), let output, !untouched.contains(output.uid), journal.devices[output.uid] == nil else { return }
        guard let original = output.snapshot(), output.canMute else {
            warn("Устройство вывода не предоставляет доступный mute и снимок громкости.")
            return
        }
        if original.muted {
            untouched.insert(output.uid) // Never claim (or reapply) somebody else's mute.
            return
        }
        journal.devices[output.uid] = original
        dirty = true
        guard persist() else {
            journal.devices.removeValue(forKey: output.uid)
            return
        }
        // Do not act on an old snapshot if macOS switched outputs or the user changed a setting.
        guard HAL.defaultOutput()?.uid == output.uid, output.snapshot() == original else {
            journal.devices.removeValue(forKey: output.uid)
            dirty = true
            _ = persist()
            return
        }
        guard output.setMute(true) else {
            warn("Не удалось заглушить устройство вывода.")
            untouched.insert(output.uid)
            return // Reconcile the saved snapshot on the next tick, even after a partially successful driver call.
        }
        appliedUID = output.uid
        latestWarning = nil
        onResult?("Звук на Mac заглушён")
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
            var address = HAL.output(kAudioDevicePropertyMute)
            var settable = DarwinBoolean(false)
            return AudioObjectIsPropertySettable(id, &address, &settable) == noErr && settable.boolValue
        }

        func snapshot() -> OutputMutePolicy.Snapshot? {
            guard HAL.uid(id) == uid,
                  let mute: UInt32 = HAL.read(id, HAL.output(kAudioDevicePropertyMute), initial: 0), mute <= 1
            else { return nil }
            // Record the main volume plus the preferred stereo pair when exposed by the driver.
            var elements: Set<UInt32> = [kAudioObjectPropertyElementMain, 1, 2]
            var stereo = [UInt32](repeating: 0, count: 2)
            var size = UInt32(stereo.count * MemoryLayout<UInt32>.size)
            var address = HAL.output(kAudioDevicePropertyPreferredChannelsForStereo)
            let status = stereo.withUnsafeMutableBytes {
                AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0.baseAddress!)
            }
            if status == noErr { elements.formUnion(stereo) }
            var volumes: [UInt32: Float] = [:]
            for element in elements {
                var volume = HAL.output(kAudioDevicePropertyVolumeScalar, element)
                if AudioObjectHasProperty(id, &volume) {
                    guard let level = HAL.read(id, volume, initial: Float32(0)), (0...1).contains(level) else { return nil }
                    volumes[element] = level
                }
            }
            guard !volumes.isEmpty, HAL.uid(id) == uid else { return nil }
            return .init(muted: mute == 1, volumes: volumes)
        }

        func setMute(_ muted: Bool) -> Bool {
            guard HAL.uid(id) == uid else { return false }
            var address = HAL.output(kAudioDevicePropertyMute)
            var value: UInt32 = muted ? 1 : 0
            return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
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
}
