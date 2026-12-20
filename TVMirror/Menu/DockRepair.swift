import AppKit
import CoreGraphics
import Darwin

/// A best-effort repair for a proven departure from TVMirror's virtual screen.
/// Never restarts an unknown Dock, guesses placement from the pointer, or asks for TCC.
@MainActor
enum DockRepair {
    private static func instance() -> ProcessIdentity.Instance? {
        let docks = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
        guard docks.count == 1, let dock = docks.first, !dock.isTerminated,
              case .found(let process) = ProcessIdentity.lookup(dock.processIdentifier),
              process.path == "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock" else { return nil }
        return process
    }

    private static func screens(online: Bool) -> Set<CGDirectDisplayID>? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 128)
        var count: UInt32 = 0
        let limit = UInt32(ids.count)
        let result = online ? CGGetOnlineDisplayList(limit, &ids, &count) : CGGetActiveDisplayList(limit, &ids, &count)
        guard result == .success, count < limit else { return nil }
        return Set(ids.prefix(Int(count)))
    }

    private static func topology() -> DockRepairPolicy.Topology? {
        guard let active = screens(online: false), let online = screens(online: true) else { return nil }
        return .init(active: active, online: online)
    }

    private static func placement(_ dock: ProcessIdentity.Instance, displays: Set<CGDirectDisplayID>) -> Set<CGDirectDisplayID>? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]], !windows.isEmpty else { return nil }
        let level = Int(CGWindowLevelForKey(.dockWindow))
        var surfaces: [DockRepairPolicy.Surface] = []
        for window in windows where window[kCGWindowOwnerPID as String] as? pid_t == dock.pid {
            guard let layer = window[kCGWindowLayer as String] as? Int else { return nil }
            guard layer == level else { continue }
            guard let alpha = window[kCGWindowAlpha as String] as? Double,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
            surfaces.append(.init(bounds: rect, visible: alpha > 0))
        }
        return DockRepairPolicy.observedPlacement(surfaces, screens: Dictionary(uniqueKeysWithValues:
            displays.map { ($0, CGDisplayBounds($0)) }))
    }

    static func prepare(virtual: CGDirectDisplayID, allowed: @escaping @MainActor () -> Bool,
                        report: @escaping @MainActor (String) -> Void,
                        offerManual: @escaping @MainActor () -> Void) -> (@MainActor () async -> Void)? {
        guard let dock = instance(), let active = screens(online: false), active.contains(virtual),
              let location = placement(dock, displays: active), !location.isEmpty else {
            report("Пропуск: Dock на виртуальном экране не подтверждён")
            offerManual()
            return nil
        }
        guard location == [virtual] else {
            report("Dock был на другом экране; перезапуск не нужен")
            return nil
        }
        return {
            // Presentation options cover application/full-screen hiding. The
            // user's own Dock auto-hide preference is separate from those flags.
            let dockPreferences = UserDefaults(suiteName: "com.apple.dock")
            var removal = DockRepairPolicy.Removal(virtual: virtual)
            var absence = DockRepairPolicy.Absence()
            let deadline = now() + 3
            while now() < deadline {
                guard allowed(), !Task.isCancelled else {
                    report("Пропуск: восстановление отменено")
                    return
                }
                let sample = topology()
                if removal.stable(sample, at: now()), let sample {
                    let presentation = NSApp.currentSystemPresentationOptions
                    guard let dockPreferences, !dockPreferences.bool(forKey: "autohide"),
                          !presentation.contains(.hideDock), !presentation.contains(.autoHideDock) else {
                        report("Пропуск: текущий режим macOS скрывает Dock")
                        offerManual()
                        return
                    }
                    let location = placement(dock, displays: sample.active)
                    guard topology() == sample else {
                        report("Пропуск: конфигурация экранов снова изменилась")
                        offerManual()
                        return
                    }
                    switch absence.observe(location, at: now()) {
                    case .wait: break
                    case .returned:
                        report("Dock уже на оставшемся экране; перезапуск не нужен")
                        return
                    case .ambiguous:
                        report("Пропуск: снимок Dock неоднозначен")
                        offerManual()
                        return
                    case .restart:
                        let result = restart(expected: dock)
                        report(result.message)
                        if !result.sent { offerManual() }
                        return
                    }
                } else {
                    absence = .init()
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            report("Пропуск: не хватило однозначных снимков после удаления виртуального экрана")
            offerManual()
        }
    }

    static func restart(expected: ProcessIdentity.Instance? = nil) -> (sent: Bool, message: String) {
        guard let dock = instance(), expected == nil || dock == expected else {
            return (false, "Пропуск: экземпляр Dock сменился или недоступен")
        }
        // instance validates UID, executable and start time. No retry or SIGKILL.
        if kill(dock.pid, SIGTERM) == 0 { return (true, "Отправлен SIGTERM системному Dock") }
        return (false, "Ошибка: SIGTERM для Dock не отправлен (код \(errno))")
    }
}
