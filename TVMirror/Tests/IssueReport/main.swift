import Foundation

let timestamp = Date(timeIntervalSince1970: 1_785_000_000)
let secrets = ["198.51.100.25", "127.0.0.1", "x.x.x.25", "2001:db8::12", "::ffff:192.0.2.40", "::1",
               "fe80::f%en0", "/Users/DummyOwner/Sessions", NSHomeDirectory(), NSUserName(), "Studio Test TV", "Q!", "lab-mac.local"]
let sample = secrets.joined(separator: " | ")
let comment = "No picture: \(sample) • http://192.0.2.4/foo • Studio%20Test%20TV"
let diagnostics = ["~/Downloads/hidden personal file", "/Volumes/Private Disk/Movie Name", "/tmp/unquoted file",
                   "./relative folder/episode", "%2FVolumes%2FEncoded%20Disk",
                   "file:///private/tmp/unquoted Private URL", "subdirectory/bare-relative"]
let volumeChange = "12:34:56 audio: output #11: external change: mute=none volume=[1:0.0,2:0.0] → mute=none volume=[1:0.8,2:0.0]"
let report = IssueReport(
    time: timestamp, build: .init(version: "2.0", commit: "012fade"), issue: "Нет картинки", comment: comment,
    state: .init(status: diagnostics[0], preset: "kino", mode: "extend", tvModel: "UE43M5550",
                 latencySeconds: .nan, fps: 59.9, bitrateKbps: 7400, muteMacDuringStreaming: true, errors: diagnostics),
    actions: (0..<45).map { .init(time: timestamp, action: "Кино \($0)", result: diagnostics[1]) },
    logTail: (0..<309).map { "12:34:56 row \($0)" } + [volumeChange, "12:34:56 \(diagnostics[2])", "12:34:56 \(sample)"],
    identifiers: ["Studio Test TV", "Q!"])
let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tvmirror-report-test-\(UUID())")
defer { try? FileManager.default.removeItem(at: folder) }
let paths = try IssueReportStore.save(report, to: folder)
precondition(paths.json.deletingPathExtension() == paths.text.deletingPathExtension())
let json = try Data(contentsOf: paths.json)
let text = try String(contentsOf: paths.text, encoding: .utf8)
for output in [String(decoding: json, as: UTF8.self), text] {
    for secret in secrets + ["192.0.2.4", "Studio%20Test%20TV", "DummyOwner"] {
        precondition(!output.contains(secret), "unredacted data: \(secret)")
    }
    for label in ["hidden personal", "Private Disk", "unquoted file", "relative folder", "Encoded Disk", "Private URL", "bare-relative"] {
        precondition(!output.contains(label), "diagnostic path leaked: \(label)")
    }
    precondition(output.contains("UE43M5550") && output.contains("012fade") && output.contains("12:34:56"))
    precondition(output.contains(volumeChange), "volume-only output diagnostic was redacted")
}
let decoded = try JSONSerialization.jsonObject(with: json) as! [String: Any]
let state = decoded["state"] as! [String: Any]
let actions = decoded["actions"] as! [[String: Any]]
let log = decoded["logTail"] as! [String]
precondition(state["latencySeconds"] == nil && state["fps"] as? Double == 59.9)
precondition(state["muteMacDuringStreaming"] as? Bool == true)
precondition(text.contains("Глушить звук Mac во время трансляции: да"))
precondition(actions.count == 40 && actions.first?["action"] as? String == "Кино 5")
precondition(log.count == 300 && log.first?.contains("row 12") == true)
precondition(log.last == "12:34:56 <диагностика скрыта: путь>")
let permissions = try FileManager.default.attributesOfItem(atPath: paths.json.path)[.posixPermissions] as? NSNumber
precondition(permissions?.intValue == 0o600)
let spoofed = IssueReport(time: timestamp, build: report.build, issue: "Другое", comment: "",
                          state: .init(status: "idle", preset: nil, mode: "mirror", tvModel: "TV Alice’s bedroom",
                                       latencySeconds: nil, fps: nil, bitrateKbps: nil, muteMacDuringStreaming: false, errors: []),
                          actions: [], logTail: [], identifiers: [])
precondition(spoofed.state.tvModel == nil)
let offJSON = String(decoding: try spoofed.json(), as: UTF8.self)
precondition(offJSON.contains("\"muteMacDuringStreaming\" : false"))
precondition(spoofed.text().contains("Глушить звук Mac во время трансляции: нет"))
print("IssueReport: local JSON + text, mute preference, 40 actions / 300 log lines; private identifiers removed")
