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
        let strips = windows.compactMap { window -> CGRect? in
            guard window[kCGWindowOwnerPID as String] as? pid_t == dock.pid,
                  window[kCGWindowLayer as String] as? Int == level,
                  let alpha = window[kCGWindowAlpha as String] as? Double, alpha > 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any] else { return nil }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)
        }
        return DockRepairPolicy.placement(strips: strips, screens: Dictionary(uniqueKeysWithValues:
            displays.map { ($0, CGDisplayBounds($0)) }))
    }

    static func prepare(virtual: CGDirectDisplayID, allowed: @escaping @MainActor () -> Bool,
                        report: @escaping @MainActor (String) -> Void) -> (@MainActor () async -> Void)? {
        guard let dock = instance(), let active = screens(online: false), active.contains(virtual),
              placement(dock, displays: active) == [virtual] else {
            report("Пропуск: Dock на виртуальном экране не подтверждён")
            return nil
        }
        return {
            var removal = DockRepairPolicy.Removal(virtual: virtual)
            let deadline = now() + 2
            while now() < deadline {
                guard allowed(), !Task.isCancelled else {
                    report("Пропуск: восстановление отменено")
                    return
                }
                let sample = topology()
                if removal.stable(sample, at: now()), let sample {
                    guard let location = placement(dock, displays: sample.active), topology() == sample else {
                        report("Пропуск: состояние Dock или экранов не удалось проверить")
                        return
                    }
                    if !location.isEmpty {
                        report("Dock уже на оставшемся экране; перезапуск не нужен")
                        return
                    }
                    let presentation = NSApp.currentSystemPresentationOptions
                    guard !presentation.contains(.hideDock), !presentation.contains(.autoHideDock) else {
                        report("Пропуск: текущий режим macOS скрывает Dock")
                        return
                    }
                    // lookup validates the UID, executable and start time again.
                    guard instance() == dock else {
                        report("Пропуск: экземпляр Dock уже сменился или недоступен")
                        return
                    }
                    if kill(dock.pid, SIGTERM) == 0 {
                        report("Отправлен SIGTERM системному Dock после удаления виртуального экрана")
                    } else {
                        report("Ошибка: SIGTERM для Dock не отправлен (код \(errno))")
                    }
                    return // Once per Stop; no SIGKILL or retry.
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            report("Пропуск: удаление виртуального экрана не подтверждено стабильной конфигурацией")
        }
    }
}
