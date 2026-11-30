import Darwin
import Foundation
import os

enum LockFiles {
    static let home = FileManager.default.homeDirectoryForCurrentUser

    static let supportDirectory = home.appendingPathComponent("Library/Application Support/TVMirror", isDirectory: true)

    static func openFile(_ name: String, create: Bool, directory dir: URL = supportDirectory) throws -> Int32? {
        if create { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let path = dir.appendingPathComponent(name).path
        let fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | (create ? O_CREAT : 0), 0o600)
        if fd >= 0 { return fd }
        if !create, errno == ENOENT { return nil }
        throw Failure("Cannot open \(path): \(String(cString: strerror(errno)))")
    }

    static func tryLock(_ fd: Int32, name: String) throws -> Bool {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return true }
        if errno == EWOULDBLOCK { return false }
        throw Failure("Cannot acquire \(name): \(String(cString: strerror(errno)))")
    }
}

enum SessionLock {
    private static let name = "stream.lock"
    // Keep the descriptor open through cleanup. Never unlink a flock file.
    private static var descriptor: Int32?

    static func acquire() throws {
        guard descriptor == nil else { throw Failure("TVMirror already owns a streaming session.") }
        guard let fd = try LockFiles.openFile(name, create: true) else { throw Failure("Missing \(name).") }
        var owned = false
        defer { if !owned { close(fd) } }
        for _ in 0..<10 {
            if try LockFiles.tryLock(fd, name: name) {
                guard case .found(let process) = ProcessIdentity.lookup(getpid()) else {
                    throw Failure("Cannot identify the executable for the TVMirror session lock.")
                }
                let record = try JSONEncoder().encode(process)
                let count = record.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
                guard count == record.count, ftruncate(fd, off_t(count)) == 0 else {
                    throw Failure("Cannot record the TVMirror session owner in \(name).")
                }
                try ProcessIdentity.requireNoLegacyOwner()
                descriptor = fd
                owned = true
                return
            }
            if let owner = readOwner(fd) {
                throw Failure("Another TVMirror session already holds the lock: \(owner.path)")
            }
            usleep(20_000)
        }
        throw Failure("Another TVMirror session holds \(name), but its owner could not be verified.")
    }

    // The menu process remains open while idle; headless still relies on process exit.
    static func release() {
        guard let fd = descriptor else { return }
        descriptor = nil
        close(fd)
    }

    static func currentOwner() throws -> ProcessIdentity.Instance? {
        guard let fd = try LockFiles.openFile(name, create: false) else { return nil }
        defer { close(fd) }
        for _ in 0..<10 {
            // An unlocked file may contain the previous PID. Ignore it without reading it.
            if try LockFiles.tryLock(fd, name: name) { return nil }
            if let owner = readOwner(fd) { return owner }
            usleep(20_000) // A new owner may still be publishing its record.
        }
        throw Failure("Блокировка \(name) занята, но владельца не удалось проверить. Сигнал не отправлен.")
    }

    private static func readOwner(_ fd: Int32) -> ProcessIdentity.Instance? {
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = pread(fd, &bytes, bytes.count, 0)
        guard count > 0, let owner = try? JSONDecoder().decode(ProcessIdentity.Instance.self, from: Data(bytes.prefix(count))),
              case .found(let live) = ProcessIdentity.lookup(owner.pid), live == owner
        else { return nil }
        return owner
    }

    static func require() {
        do { try acquire() } catch {
            let message = error.localizedDescription
            let masked = message.replacingOccurrences(of: LockFiles.home.path + "/", with: "~/")
            Logger(subsystem: "local.tvmirror.app", category: "startup").error("\(masked, privacy: .public)")
            stderrLine(message)
            exit(1)
        }
    }
}

func stderrLine(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}
