import Darwin
import Foundation

enum HeadlessInstall {
    static func install(staged: String, destination: String) throws {
        guard staged.hasPrefix("/"), staged.hasSuffix(".app"),
              destination.hasPrefix("/"), destination.hasSuffix(".app"), staged != destination,
              let variant = variant(of: staged, allowLegacy: false)
        else { throw Failure("Invalid staged TVMirror headless bundle or destination.") }
        let lockPath = destination + ".install.lock"
        let lock = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw renameFailure(lockPath) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw renameFailure(lockPath) }
        let exe = destination + "/Contents/MacOS/TVMirror"
        try ProcessIdentity.requireIdle(exe)
        var info = stat()
        if lstat(destination, &info) != 0 {
            guard errno == ENOENT else { throw renameFailure(destination) }
            try renameBundle(staged, destination, flags: UInt32(RENAME_EXCL))
            return
        }
        guard info.st_mode & S_IFMT == S_IFDIR, Self.variant(of: destination, allowLegacy: true) == variant else {
            throw Failure("Refusing to replace a GUI, foreign bundle, or symbolic link: \(destination)")
        }
        let previous = destination + ".prev"
        let archived = previous + "." + UUID().uuidString
        let hadPrevious = lstat(previous, &info) == 0
        var archivedPrevious = false
        var stagedAtPrevious = false
        do {
            if hadPrevious {
                try renameBundle(previous, archived, flags: UInt32(RENAME_EXCL))
                archivedPrevious = true
            }
            try renameBundle(staged, previous, flags: UInt32(RENAME_EXCL))
            stagedAtPrevious = true
            try ProcessIdentity.requireIdle(exe)
            // One atomic swap: the destination is never missing, and the old bundle
            // becomes .app.prev at the same instant the signed bundle is installed.
            try renameBundle(previous, destination, flags: UInt32(RENAME_SWAP))
        } catch {
            var report = [error.localizedDescription]
            if stagedAtPrevious {
                do { try renameBundle(previous, staged, flags: UInt32(RENAME_EXCL)) } catch {
                    report.append("Rollback \(previous) → \(staged) failed: \(error.localizedDescription)")
                }
            }
            if archivedPrevious {
                do { try renameBundle(archived, previous, flags: UInt32(RENAME_EXCL)) } catch {
                    report.append("Rollback \(archived) → \(previous) failed: \(error.localizedDescription)")
                }
            }
            for (label, path) in [("Destination", destination), ("Backup slot", previous), ("Archived backup", archived),
                                  ("Staged bundle (temporary)", staged)] {
                if lstat(path, &info) == 0 {
                    report.append("\(label): \(path)")
                } else if errno != ENOENT {
                    report.append("Cannot verify \(label) at \(path): \(String(cString: strerror(errno)))")
                }
            }
            throw Failure(report.joined(separator: "\n"))
        }
    }

    private enum Variant { case headless, menu }

    private static func variant(of bundle: String, allowLegacy: Bool) -> Variant? {
        let plist = URL(fileURLWithPath: bundle).appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              values["CFBundleExecutable"] as? String == "TVMirror"
        else { return nil }
        if values["CFBundleIdentifier"] as? String == "local.tvmirror.menu",
           values["TVMirrorMenu"] as? Bool == true, values["LSUIElement"] as? Bool == true { return .menu }
        guard values["CFBundleIdentifier"] as? String == "local.tvmirror.app" else { return nil }
        if values["TVMirrorHeadless"] as? Bool == true { return .headless }
        // Old headless bundles share the GUI identifier. Verify the actual stub, not just the directory name.
        let executable = URL(fileURLWithPath: bundle).appendingPathComponent("Contents/MacOS/TVMirror")
        let stub = Data("This build has no GUI. Use --headless or --discover.".utf8)
        return allowLegacy && values[ProcessIdentity.supportKey] == nil &&
            (try? Data(contentsOf: executable, options: .mappedIfSafe).range(of: stub)) != nil ? .headless : nil
    }

    private static func renameBundle(_ from: String, _ to: String, flags: UInt32) throws {
        guard renameatx_np(AT_FDCWD, from, AT_FDCWD, to, flags) == 0 else { throw renameFailure(to) }
    }

    private static func renameFailure(_ path: String) -> Failure {
        Failure("Cannot install TVMirror at \(path): \(String(cString: strerror(errno)))")
    }
}
