import Foundation

struct IssueReport: Encodable {
    struct Build: Encodable {
        let version: String
        let commit: String
    }

    struct State: Encodable {
        let status: String
        let preset: String?
        let mode: String
        let tvModel: String?
        let latencySeconds: Double?
        let fps: Double?
        let bitrateKbps: Double?
        let muteMacDuringStreaming: Bool
        let errors: [String]
    }

    struct Action: Encodable {
        let time: Date
        let action: String
        let result: String
    }

    let schema = 1
    let time: Date
    let build: Build
    let issue: String
    let comment: String
    let state: State
    let actions: [Action]
    let logTail: [String]

    init(time: Date, build: Build, issue: String, comment: String, state: State,
         actions: [Action], logTail: [String], identifiers: [String]) {
        func clean(_ text: String) -> String { Redact.report(text, identifiers: identifiers) }
        func diagnostic(_ text: String) -> String { Redact.diagnostic(text, identifiers: identifiers) }
        func number(_ value: Double?) -> Double? { value.flatMap { $0.isFinite ? $0 : nil } }
        self.time = time
        self.build = Build(version: diagnostic(build.version), commit: diagnostic(build.commit))
        self.issue = diagnostic(issue)
        self.comment = clean(comment)
        self.state = State(status: diagnostic(state.status), preset: state.preset.map(diagnostic), mode: diagnostic(state.mode),
                           tvModel: Self.safeModel(state.tvModel), latencySeconds: number(state.latencySeconds),
                            fps: number(state.fps), bitrateKbps: number(state.bitrateKbps),
                            muteMacDuringStreaming: state.muteMacDuringStreaming,
                            errors: state.errors.suffix(12).map(diagnostic))
        self.actions = actions.suffix(40).map { Action(time: $0.time, action: diagnostic($0.action), result: diagnostic($0.result)) }
        self.logTail = logTail.suffix(300).map(diagnostic)
    }

    /// Never substitute a renderer's free-form friendly name for a model number.
    private static func safeModel(_ model: String?) -> String? {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              model.range(of: #"^(UE|UN|UA|QN|QE|QA)[0-9]{2}[A-Z0-9]{3,15}$"#, options: .regularExpression) != nil
        else { return nil }
        return model
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    func text() -> String {
        let formatter = ISO8601DateFormatter()
        func decimal(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "—" }
        var lines = [
            "TVMirror — \(formatter.string(from: time))",
            "Сборка: \(build.version) (\(build.commit))",
            "Что не работает: \(issue)", "Комментарий: \(comment)", "",
            "Состояние: \(state.status)",
            "Пресет: \(state.preset ?? "—"), режим: \(state.mode), модель ТВ: \(state.tvModel ?? "—")",
            "Задержка: \(decimal(state.latencySeconds)) с; FPS: \(decimal(state.fps)); битрейт: \(decimal(state.bitrateKbps)) кбит/с",
            "Глушить звук Mac во время трансляции: \(state.muteMacDuringStreaming ? "да" : "нет")",
            "", "Последние ошибки:"
        ]
        lines += state.errors
        lines += ["", "Действия меню:"] + actions.map { "\(formatter.string(from: $0.time)) • \($0.action) → \($0.result)" }
        lines += ["", "Хвост лога:"] + logTail
        return lines.joined(separator: "\n") + "\n"
    }
}

enum IssueReportStore {
    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/TVMirror/reports", isDirectory: true)

    static func prepare(_ folder: URL = directory) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    @discardableResult
    static func save(_ report: IssueReport, to folder: URL = directory) throws -> (json: URL, text: URL) {
        try prepare(folder)
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let name = stamp.string(from: report.time).replacingOccurrences(of: ":", with: "-") + "-" +
            String(UUID().uuidString.prefix(8)).lowercased()
        let json = folder.appendingPathComponent(name + ".json")
        let text = folder.appendingPathComponent(name + ".txt")
        let bytes = try report.json()
        do {
            try bytes.write(to: json, options: .atomic)
            try Data(report.text().utf8).write(to: text, options: .atomic)
            for file in [json, text] {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
        } catch {
            for file in [json, text] where FileManager.default.fileExists(atPath: file.path) {
                try? FileManager.default.removeItem(at: file)
            }
            throw error
        }
        return (json, text)
    }
}
