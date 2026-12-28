import Darwin
import Foundation

/// Own the command lock in the same process that verifies and signals the session.
/// An `open` child cannot inherit it (`O_CLOEXEC`).
enum SessionControl {
    struct Launch {
        let app: String
        let arguments: [String]
    }

    static func run(executable: String, legacy: Bool = false, launch: Launch? = nil) -> Int32 {
        do {
            let name = "command.lock"
            guard let fd = try LockFiles.openFile(name, create: true) else { throw Failure("Missing \(name).") }
            defer { close(fd) }
            guard try LockFiles.tryLock(fd, name: name) else {
                throw Failure("TVMirror: уже выполняется другая команда запуска или остановки.")
            }
            do {
                let owners = try targets(executable: executable, legacy: legacy, launching: launch != nil)
                if owners.isEmpty {
                    print("TVMirror не запущен для выбранной сборки.")
                } else {
                    try stop(owners, legacy: legacy)
                }
            } catch {
                stderrLine(error.localizedDescription)
                if launch != nil { stderrLine("Новый сеанс не запущен.") }
                return launch == nil ? 2 : 1
            }
            if let launch { try openApp(launch) }
            return 0
        } catch {
            stderrLine(error.localizedDescription)
            return 1
        }
    }

    private static func targets(executable: String, legacy: Bool, launching: Bool) throws -> [ProcessIdentity.Instance] {
        if !legacy {
            guard let owner = try SessionLock.currentOwner() else { return [] }
            if owner.path == executable { return [owner] }
            if launching { throw Failure("Уже идёт трансляция другой сборки TVMirror: \(owner.path)") }
            return []
        }
        var matches: [ProcessIdentity.Instance] = []
        for pid in try ProcessIdentity.candidatePIDs() where pid != getpid() {
            switch ProcessIdentity.lookup(pid) {
            case .found(let process) where process.path == executable:
                if try ProcessIdentity.isLegacyStream(pid) { matches.append(process) }
            case .unknown: throw unverified(pid)
            default: break
            }
        }
        return matches
    }

    private static func unverified(_ pid: pid_t) -> Failure {
        Failure("Не удалось проверить сеанс TVMirror PID \(pid). Дальнейшие сигналы не отправятся.")
    }

    private static func isSameProcess(_ expected: ProcessIdentity.Instance) throws -> Bool {
        switch ProcessIdentity.lookup(expected.pid) {
        case .found(let current): return current == expected
        case .absent: return false
        case .unknown: throw unverified(expected.pid)
        }
    }

    private static func send(_ signal: Int32, to targets: [ProcessIdentity.Instance], legacy: Bool) throws {
        for target in targets {
            if legacy {
                guard try isSameProcess(target), try ProcessIdentity.isLegacyStream(target.pid) else { continue }
            } else {
                guard try SessionLock.currentOwner() == target else { continue }
            }
            // Check the UID, birth and executable again in this process immediately before kill(2).
            guard try isSameProcess(target) else { continue }
            if kill(target.pid, signal) != 0, errno != ESRCH {
                throw Failure("Не удалось отправить сигнал \(signal) процессу \(target.pid): \(String(cString: strerror(errno)))")
            }
        }
    }

    private static func waitForExit(_ targets: [ProcessIdentity.Instance], seconds: Double) throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while true {
            var alive = false
            for target in targets where try isSameProcess(target) { alive = true }
            if !alive { return true }
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            usleep(200_000)
        }
    }

    private static func stop(_ targets: [ProcessIdentity.Instance], legacy: Bool) throws {
        try send(SIGINT, to: targets, legacy: legacy)
        if try waitForExit(targets, seconds: 12) {
            print("TVMirror завершился после запроса SIGINT.")
            return
        }
        stderrLine("TVMirror не завершился за 12 с после SIGINT: аварийная эскалация (SIGTERM), очистка не подтверждена.")
        try send(SIGTERM, to: targets, legacy: legacy)
        guard try waitForExit(targets, seconds: 3) else {
            throw Failure("TVMirror всё ещё работает; принудительный SIGKILL не отправлен.")
        }
        print("TVMirror завершился после аварийного SIGTERM; очистка не подтверждена.")
    }

    private static func openApp(_ launch: Launch) throws {
        let opener = Process()
        opener.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        opener.arguments = ["open", "-n", launch.app, "--args"] + launch.arguments
        try opener.run()
        opener.waitUntilExit()
        guard opener.terminationStatus == 0 else { throw Failure("macOS не запустила \(launch.app)") }
    }
}
