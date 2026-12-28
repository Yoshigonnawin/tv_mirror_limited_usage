import Darwin
import Foundation

/// Independent of stream.lock: an idle menu should neither own the TV nor allow
/// another copy of Menu to present controls for the same user's audio journal.
final class MenuInstance {
    private let fd: Int32

    private init(_ fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    enum Claim {
        case primary(MenuInstance), activatedExisting
    }

    static func claim(directory: URL = LockFiles.supportDirectory, activate: (pid_t) -> Bool) throws -> Claim {
        let name = "menu-instance.lock"
        guard let fd = try LockFiles.openFile(name, create: true, directory: directory) else {
            throw Failure("Не удалось открыть блокировку TVMirror Menu.")
        }
        var retained = false
        defer { if !retained { close(fd) } }
        for _ in 0..<15 {
            if try LockFiles.tryLock(fd, name: name) {
                guard case .found(let owner) = ProcessIdentity.lookup(getpid()) else {
                    throw Failure("Не удалось определить владельца TVMirror Menu.")
                }
                let bytes = try JSONEncoder().encode(owner)
                let written = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
                guard written == bytes.count, ftruncate(fd, off_t(written)) == 0 else {
                    throw Failure("Не удалось записать владельца TVMirror Menu.")
                }
                retained = true
                return .primary(MenuInstance(fd))
            }
            if let owner = verifiedOwner(fd), activate(owner.pid) { return .activatedExisting }
            usleep(20_000) // Give the winner a chance to publish its PID and register with AppKit.
        }
        throw Failure("Другая копия TVMirror Menu уже запущена, но активировать её не удалось.")
    }

    private static func verifiedOwner(_ fd: Int32) -> ProcessIdentity.Instance? {
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = pread(fd, &bytes, bytes.count, 0)
        guard count > 0,
              let owner = try? JSONDecoder().decode(ProcessIdentity.Instance.self, from: Data(bytes.prefix(count))),
              case .found(let live) = ProcessIdentity.lookup(owner.pid), live == owner else { return nil }
        return owner
    }
}
