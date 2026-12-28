import Darwin
import Foundation

enum ProcessIdentity {
    struct Instance: Codable, Equatable {
        let pid: pid_t
        let path: String
        let startedSeconds: UInt64
        let startedMicros: UInt64
    }

    enum Lookup {
        case found(Instance)
        case absent
        case unknown
    }

    static let supportKey = "TVMirrorProcessSupport"
    static let supportVersion = 2

    static func candidatePIDs() throws -> [pid_t] {
        let ps = Process()
        let output = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-ax", "-o", "uid=,pid=,ucomm="]
        ps.standardOutput = output
        try ps.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        guard ps.terminationStatus == 0 else { throw Failure("Cannot list TVMirror processes.") }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 3, uid_t(fields[0]) == geteuid(), fields[2] == "TVMirror" else { return nil }
            return pid_t(fields[1])
        }
    }

    static func lookup(_ pid: pid_t) -> Lookup {
        if pid <= 0 { return .unknown }
        // During exit the path can disappear shortly before the process becomes a zombie.
        for _ in 0..<3 {
            let result = lookupOnce(pid)
            if case .unknown = result { usleep(15_000) } else { return result }
        }
        return lookupOnce(pid)
    }

    private static func lookupOnce(_ pid: pid_t) -> Lookup {
        guard let before = info(pid) else { return missing(pid) }
        guard before.pbi_uid == geteuid(), before.pbi_status != SZOMB else { return .absent }
        // proc_pidpath reads the executable vnode, not argv[0] or a list of mapped libraries.
        // PROC_PIDPATHINFO_MAXSIZE is a C expression macro not imported by Swift.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return missing(pid) }
        guard let after = info(pid) else { return missing(pid) }
        guard after.pbi_uid == geteuid(), after.pbi_status != SZOMB else { return .absent }
        guard before.pbi_start_tvsec == after.pbi_start_tvsec, before.pbi_start_tvusec == after.pbi_start_tvusec,
              let path = String(validatingUTF8: buffer), path.hasPrefix("/"), !path.contains("\n")
        else { return .unknown }
        return .found(Instance(pid: pid, path: path, startedSeconds: after.pbi_start_tvsec,
                               startedMicros: after.pbi_start_tvusec))
    }

    /// Legacy headless builds select discovery/help before they can start a stream.
    /// Read the actual argv vector, not a space-delimited command line.
    static func isLegacyStream(_ pid: pid_t) throws -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var bytes = [UInt8](repeating: 0, count: 256 * 1024)
        var length = bytes.count
        let headerSize = MemoryLayout<Int32>.size
        guard sysctl(&mib, u_int(mib.count), &bytes, &length, nil, 0) == 0, length > headerSize else {
            if case .absent = lookup(pid) { return false }
            throw Failure("Не удалось проверить аргументы старого сеанса PID \(pid).")
        }
        let argc = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc > 0, argc < length, let pathEnd = bytes[headerSize..<length].firstIndex(of: 0) else {
            throw Failure("Некорректные аргументы старого сеанса PID \(pid).")
        }
        var index = pathEnd + 1
        while index < length && bytes[index] == 0 { index += 1 }
        var flags: Set<String> = []
        for _ in 0..<argc {
            guard let end = bytes[index..<length].firstIndex(of: 0) else {
                throw Failure("Некорректные аргументы старого сеанса PID \(pid).")
            }
            flags.insert(String(decoding: bytes[index..<end], as: UTF8.self))
            index = end + 1
        }
        return flags.contains("--headless") && flags.isDisjoint(with: ["--discover", "--help", "-h"])
    }

    private static func info(_ pid: pid_t) -> proc_bsdinfo? {
        var value = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &value, size) == size ? value : nil
    }

    private static func missing(_ pid: pid_t) -> Lookup {
        if let current = info(pid), current.pbi_uid != geteuid() || current.pbi_status == SZOMB { return .absent }
        if kill(pid, 0) == -1, errno == ESRCH { return .absent }
        // libproc no longer reports PID info for an unreaped zombie, but kill(0)
        // may still succeed. KERN_PROC_PID can positively identify this state.
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var entry = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        if sysctl(&mib, u_int(mib.count), &entry, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size,
           Int32(entry.kp_proc.p_stat) == SZOMB || entry.kp_eproc.e_ucred.cr_uid != geteuid() {
            return .absent
        }
        return .unknown
    }

    static func requireIdle(_ exe: String) throws {
        for pid in try candidatePIDs() where pid != getpid() {
            switch lookup(pid) {
            case .found(let process) where process.path == exe:
                throw Failure("TVMirror executable is running (PID \(pid)): \(process.path)")
            case .unknown:
                throw Failure("Cannot verify the executable of TVMirror PID \(pid).")
            default: break
            }
        }
    }

    /// Catch a running pre-lock TVMirror. It cannot honor the shared lock until it is upgraded.
    static func requireNoLegacyOwner() throws {
        for pid in try candidatePIDs() where pid != getpid() {
            switch lookup(pid) {
            case .found(let process) where process.path.hasSuffix("/Contents/MacOS/TVMirror"):
                let path = process.path
                let bundle = URL(fileURLWithPath: path).deletingLastPathComponent()
                    .deletingLastPathComponent().deletingLastPathComponent()
                let plist = bundle.appendingPathComponent("Contents/Info.plist")
                guard let data = try? Data(contentsOf: plist),
                      let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                else { throw Failure("Cannot verify process support for running TVMirror: \(path)") }
                if values["CFBundleIdentifier"] as? String == "local.tvmirror.app",
                   values[supportKey] as? Int != supportVersion, try isLegacyStream(pid) {
                    throw Failure("Another TVMirror build is already streaming (without the current session lock): \(path)")
                }
            case .unknown:
                throw Failure("Cannot verify the executable of TVMirror PID \(pid).")
            default: break
            }
        }
    }
}

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
