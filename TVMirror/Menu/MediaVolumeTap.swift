import AppKit
import ApplicationServices

/// An active session tap is used because NSEvent global monitors cannot swallow
/// events and local monitors miss keys pressed while another app is frontmost.
@MainActor
final class MediaVolumeTap {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    var onKey: ((MediaVolumeKey) -> Bool)?
    var onDisabled: (() -> Void)?

    func start() -> Bool {
        if port != nil { return true }
        let eventType = NSEvent.EventType.systemDefined.rawValue
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                           options: .defaultTap, eventsOfInterest: CGEventMask(1) << eventType,
                                           callback: { _, type, event, user in
            guard let user else { return Unmanaged.passUnretained(event) }
            // The port source is only installed on the main run loop.
            return MainActor.assumeIsolated {
                Unmanaged<MediaVolumeTap>.fromOpaque(user).takeUnretainedValue().handle(type, event)
            }
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }
        self.port = port
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CFMachPortInvalidate(port) }
        source = nil
        port = nil
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Don't keep trying to suppress keys if macOS suspends the tap.
            stop()
            onDisabled?()
        } else if let appEvent = NSEvent(cgEvent: event), appEvent.type == .systemDefined,
                  let key = MediaVolumeKey(subtype: appEvent.subtype.rawValue, data: appEvent.data1),
                  onKey?(key) == true {
            return nil
        }
        return Unmanaged.passUnretained(event)
    }
}
