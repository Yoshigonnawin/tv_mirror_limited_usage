import Darwin
import Foundation
import QuartzCore
import SystemConfiguration

/// Monotonic clock in seconds. Same base as ScreenCaptureKit PTS (host time).
func now() -> Double { CACurrentMediaTime() }

// MARK: - Log

final class Log {
    static let shared = Log()
    let fileURL: URL
    var onLine: ((String) -> Void)?
    private let lock = NSLock()
    private var buffer: [String] = []
    private let handle: FileHandle?
    private let df: DateFormatter

    private init() {
        df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // TVMIRROR_LOG — a separate log file (for test instances, so they don't overwrite the app's log)
        fileURL = ProcessInfo.processInfo.environment["TVMIRROR_LOG"].map { URL(fileURLWithPath: $0) }
            ?? dir.appendingPathComponent(Bundle.main.object(forInfoDictionaryKey: "TVMirrorMenu") as? Bool == true
                                          ? "TVMirrorMenu.log" : "TVMirror.log")
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        handle = try? FileHandle(forWritingTo: fileURL)
    }

    func write(_ msg: String) {
        let msg = Redact.line(msg)
        lock.lock()
        let line = "\(df.string(from: Date())) \(msg)"
        buffer.append(line)
        if buffer.count > 400 { buffer.removeFirst(buffer.count - 400) }
        handle?.write(Data((line + "\n").utf8))
        let cb = onLine
        lock.unlock()
        print(line)
        fflush(stdout)
        cb?(line)
    }

    var lines: [String] {
        lock.lock(); defer { lock.unlock() }
        return buffer
    }
}

func log(_ msg: String) { Log.shared.write(msg) }

/// Best-effort masking of identifying details. Review logs before sharing them:
/// IP addresses (a home-network address keeps only its last number — enough to tell the TV from the Mac),
/// the stream token, the home folder, the account and computer names, and TV names seen during discovery.
enum Redact {
    private static let lock = NSLock()
    private static var hidden: [(String, String)] = []

    /// Text that must never reach the log as is, e.g. the name a user gave their TV.
    static func hide(_ text: String, as placeholder: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 3 else { return }
        lock.lock(); defer { lock.unlock() }
        if !hidden.contains(where: { $0.0 == t }) { hidden.append((t, placeholder)) }
    }

    /// The user's own identifiers, known up front.
    private static let personal: [(String, String)] = {
        var list = [(NSHomeDirectory(), "~"), (NSFullUserName(), "<user>")]
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String? { list.append((name, "<Mac name>")) }
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String? { list.append((name, "<Mac name>")) }
        return list.filter { $0.0.count >= 3 }
    }()
    private static let userName: NSRegularExpression? = {
        let u = NSUserName()
        guard u.count >= 3 else { return nil }
        return try? NSRegularExpression(pattern: "(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: u) + "(?![A-Za-z0-9])",
                                        options: [.caseInsensitive])
    }()
    private static let ipv4 = try! NSRegularExpression(pattern: #"(?<![0-9.])([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})(?![0-9.])"#)
    private static let token = try! NSRegularExpression(pattern: #"/screen-[0-9a-f]{32}\.ts"#)
    private static let reportURL = try! NSRegularExpression(pattern: #"(?i)\b[a-z][a-z0-9+.-]*://[^\s<>"']+"#)
    private static let reportHome = try! NSRegularExpression(pattern: #"(?i)/(?:Users|home)/[^/\s<>"']+"#)
    private static let reportLocalHost = try! NSRegularExpression(pattern: #"(?i)\b[\p{L}0-9_-]+(?:\.[\p{L}0-9_-]+)*\.local\b"#)
    private static let percentEscapes = try! NSRegularExpression(pattern: #"(?i)(?:%[0-9a-f]{2})+"#)
    private static let reportIPv6 = try! NSRegularExpression(
        pattern: #"(?i)(?<![\p{L}0-9:])(?:[0-9a-f]{0,4}:){2,7}(?:[0-9]{1,3}(?:\.[0-9]{1,3}){3}|[0-9a-f]{0,4})(?:%[a-z0-9_.-]+)?(?![\p{L}0-9:])"#)
    private static let reportIPv4 = try! NSRegularExpression(pattern: #"(?i)(?<![0-9.])(?:[0-9]{1,3}|x)(?:\.(?:[0-9]{1,3}|x)){3}(?![0-9.])"#)
    private static let diagnosticPath = try! NSRegularExpression(
        pattern: #"(?i)\bfile:|(?<![\p{L}\p{N}_])(?:~|\.{1,2})?/(?=[^\r\n<>])|\b[a-z_][a-z0-9._-]*/[^\s<>/]+"#)
    private static let logTimestamp = try! NSRegularExpression(pattern: #"^\d{2}:\d{2}:\d{2}(?:\.\d{3})? "#)

    /// Localized errors may contain unquoted paths with spaces. Omit the entire
    /// diagnostic field instead of guessing where a path stops; preserve log time.
    static func diagnostic(_ message: String, identifiers: [String]) -> String {
        let withoutURLs = replace(reportURL, in: message) { parts in
            // Keep a marker for file URLs: their unquoted tail may still be a path.
            parts[0].lowercased().hasPrefix("file:") ? "file:" : "<URL>"
        }
        let text = replace(percentEscapes, in: withoutURLs) { $0[0].removingPercentEncoding ?? $0[0] }
        let sanitized = replace(reportURL, in: text) { $0[0].lowercased().hasPrefix("file:") ? "file:" : "<URL>" }
        let range = NSRange(sanitized.startIndex..., in: sanitized)
        if diagnosticPath.firstMatch(in: sanitized, range: range) != nil {
            let time = logTimestamp.firstMatch(in: sanitized, range: range)
                .flatMap { Range($0.range, in: sanitized) }.map { String(sanitized[$0]) } ?? ""
            return time + "<диагностика скрыта: путь>"
        }
        return report(sanitized, identifiers: identifiers)
    }

    /// Export stricter than the live log: even loopback IPs and masked LAN suffixes are removed.
    static func report(_ message: String, identifiers: [String]) -> String {
        // Decode valid fragments even if another percent sign is literal (e.g. an IPv6 scope).
        var s = replace(percentEscapes, in: message) { $0[0].removingPercentEncoding ?? $0[0] }
        s = replace(reportURL, in: s) { _ in "<URL>" }
        let known = Set((identifiers + [NSUserName(), NSFullUserName()]).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty })
        for value in known.sorted(by: { $0.count > $1.count }) {
            let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: value) + "(?![\\p{L}\\p{N}])"
            if let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
                s = replace(re, in: s) { _ in "<device>" }
            }
        }
        s = replace(reportHome, in: s) { _ in "~" }
        s = replace(reportLocalHost, in: s) { _ in "<host>" }
        s = replace(reportIPv6, in: s) { matches in
            let address = matches[0].split(separator: "%", maxSplits: 1)[0]
            var parsed = in6_addr()
            return inet_pton(AF_INET6, String(address), &parsed) == 1 ? "<IP>" : matches[0]
        }
        return replace(reportIPv4, in: line(s)) { _ in "<IP>" }
    }

    static func line(_ msg: String) -> String {
        var s = msg
        lock.lock(); let extra = hidden; lock.unlock()
        // longest first, so the home folder goes before the user name inside it
        for (text, placeholder) in (personal + extra).sorted(by: { $0.0.count > $1.0.count }) {
            s = s.replacingOccurrences(of: text, with: placeholder, options: .caseInsensitive)
        }
        if let userName { s = replace(userName, in: s) { _ in "<user>" } }
        s = replace(token, in: s) { _ in "/screen-<token>.ts" }
        s = replace(ipv4, in: s) { parts in
            let o = parts.compactMap { Int($0) }
            guard o.count == 4, o.allSatisfy({ $0 <= 255 }) else { return parts.joined(separator: ".") }
            if o[0] == 127 || o == [0, 0, 0, 0] { return parts.joined(separator: ".") }
            return isPrivateIPv4(parts.joined(separator: ".")) ? "x.x.x.\(o[3])" : "<non-LAN IP>"
        }
        return s
    }

    /// Replaces every match; `with` gets the capture groups (or the whole match when there are none).
    private static func replace(_ re: NSRegularExpression, in s: String, with: ([String]) -> String) -> String {
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let groups = m.numberOfRanges > 1
                ? (1..<m.numberOfRanges).map { ns.substring(with: m.range(at: $0)) }
                : [ns.substring(with: m.range)]
            out += with(groups)
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }
}

// MARK: - Big-endian byte writer

struct ByteWriter {
    var data = Data()
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { data.append(UInt8(v >> 8)); data.append(UInt8(truncatingIfNeeded: v)) }
    mutating func u24(_ v: UInt32) {
        data.append(UInt8(truncatingIfNeeded: v >> 16))
        data.append(UInt8(truncatingIfNeeded: v >> 8))
        data.append(UInt8(truncatingIfNeeded: v))
    }
    mutating func u32(_ v: UInt32) { u16(UInt16(v >> 16)); u16(UInt16(truncatingIfNeeded: v)) }
    mutating func u64(_ v: UInt64) { u32(UInt32(v >> 32)); u32(UInt32(truncatingIfNeeded: v)) }
    mutating func i16(_ v: Int16) { u16(UInt16(bitPattern: v)) }
    mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
    mutating func fourcc(_ s: String) { data.append(contentsOf: Array(s.utf8.prefix(4))) }
    mutating func zeros(_ n: Int) { data.append(contentsOf: [UInt8](repeating: 0, count: n)) }
    mutating func bytes(_ d: Data) { data.append(d) }
    mutating func bytes(_ b: [UInt8]) { data.append(contentsOf: b) }
}

// MARK: - Network

struct LANInterface {
    let name: String
    let addr: in_addr
    let ip: String
    let mask: UInt32
}

func ipString(_ a: in_addr) -> String {
    var a = a
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN))
    return String(cString: buf)
}

func isPrivateIPv4(_ ip: String) -> Bool {
    var addr = in_addr()
    guard inet_pton(AF_INET, ip, &addr) == 1 else { return false }
    let p = ip.split(separator: ".").compactMap { Int($0) }
    guard p.count == 4 else { return false }
    return p[0] == 10 || (p[0] == 192 && p[1] == 168) || (p[0] == 172 && (16...31).contains(p[1]))
}

/// Home-network interfaces. VPN tunnels (utun etc.) are skipped: multicast doesn't go through them,
/// and a VPN in TUN mode takes over the default route — which is why plain SSDP got "No route to host".
func lanInterfaces() -> [LANInterface] {
    var res: [LANInterface] = []
    var ifap: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
    defer { freeifaddrs(ifap) }
    let skip = ["utun", "ipsec", "ppp", "awdl", "llw", "bridge", "gif", "stf", "anpi", "ap"]
    for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let ifa = p.pointee
        guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
        let flags = Int32(bitPattern: ifa.ifa_flags)
        guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }
        let name = String(cString: ifa.ifa_name)
        if skip.contains(where: { name.hasPrefix($0) }) { continue }
        let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
        let ip = ipString(sin.sin_addr)
        guard isPrivateIPv4(ip) else { continue }
        guard let netmask = ifa.ifa_netmask else { continue }
        let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        res.append(LANInterface(name: name, addr: sin.sin_addr, ip: ip, mask: mask))
    }
    return res.sorted { a, b in a.name == "en0" && b.name != "en0" }
}

func sockaddrIn(_ ip: String, _ port: UInt16) -> sockaddr_in {
    var a = sockaddr_in()
    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = port.bigEndian
    inet_pton(AF_INET, ip, &a.sin_addr)
    return a
}

/// The Mac's address that can see the given host (so the TV can reach us).
func localIP(toward host: String) -> String? {
    guard isPrivateIPv4(host) else { return nil }
    let interfaces = lanInterfaces()
    let destination = sockaddrIn(host, 9).sin_addr.s_addr
    // If a VPN intercepts the socket route, use a directly connected LAN subnet,
    // not an arbitrary en0 address. Prefer the most specific matching subnet.
    let direct = interfaces.filter { $0.mask != 0 && ($0.addr.s_addr & $0.mask) == (destination & $0.mask) }
        .max { $0.mask.nonzeroBitCount < $1.mask.nonzeroBitCount }
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { return direct?.ip }
    defer { close(fd) }
    var dst = sockaddrIn(host, 9)
    let ok = withUnsafePointer(to: &dst) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
    guard ok else { return direct?.ip }
    var me = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let got = withUnsafeMutablePointer(to: &me) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) == 0 }
    }
    guard got else { return direct?.ip }
    let ip = ipString(me.sin_addr)
    return interfaces.contains(where: { $0.ip == ip }) ? ip : direct?.ip
}

/// URLSession without the system proxy: VPN clients like to set an HTTP proxy,
/// but requests to the TV must go directly over the local network.
func directSession(timeout: Double = 4, resourceTimeout: Double? = nil, delegate: URLSessionDelegate? = nil) -> URLSession {
    let c = URLSessionConfiguration.ephemeral
    c.connectionProxyDictionary = [:]
    c.timeoutIntervalForRequest = timeout
    c.timeoutIntervalForResource = resourceTimeout ?? timeout * 2
    c.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: c, delegate: delegate, delegateQueue: nil)
}

/// Refuses HTTP redirects: the TV never needs them, and a redirect could send a request to another host.
final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum Net {
    static let session = directSession(timeout: 10, delegate: NoRedirects())

    static func get(_ url: URL, timeout: Double) async throws -> Data {
        var r = URLRequest(url: url)
        r.timeoutInterval = timeout
        let (data, resp) = try await session.data(for: r)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}
