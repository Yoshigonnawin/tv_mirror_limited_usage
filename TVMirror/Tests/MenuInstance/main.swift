import Darwin
import Foundation

let args = CommandLine.arguments
if args.count == 3 && args[1] == "--hold" {
    let directory = URL(fileURLWithPath: args[2], isDirectory: true)
    guard case .primary(let lock) = try MenuInstance.claim(directory: directory, activate: { _ in false }) else {
        fatalError("first process must own Menu")
    }
    print("ready")
    fflush(stdout)
    // Parent ends the claim via EOF; no signals and no AppKit or HAL.
    withExtendedLifetime(lock) { _ = readLine() }
} else {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("menu-instance-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let primary = Process()
    let stdin = Pipe(), stdout = Pipe()
    primary.executableURL = URL(fileURLWithPath: args[0]).standardizedFileURL
    primary.arguments = ["--hold", directory.path]
    primary.standardInput = stdin
    primary.standardOutput = stdout
    try primary.run()
    defer {
        try? stdin.fileHandleForWriting.close()
        primary.waitUntilExit()
    }
    let ready = try stdout.fileHandleForReading.read(upToCount: 6)
    precondition(ready == Data("ready\n".utf8))
    var activated: [pid_t] = []
    let second = try MenuInstance.claim(directory: directory) { pid in
        activated.append(pid)
        return true
    }
    guard case .activatedExisting = second else { fatalError("second instance started") }
    precondition(activated == [primary.processIdentifier])
    try stdin.fileHandleForWriting.close()
    primary.waitUntilExit()
    precondition(primary.terminationStatus == 0)
    guard case .primary(let lock) = try MenuInstance.claim(directory: directory, activate: { _ in false }) else {
        fatalError("lock must be available after the primary exits")
    }
    withExtendedLifetime(lock) { print("MenuInstance: second process targets verified owner once; next launch wins after release") }
}
