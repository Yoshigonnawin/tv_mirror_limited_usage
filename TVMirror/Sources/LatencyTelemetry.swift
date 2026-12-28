/// State and position are separate signals; moving RelTime alone is not a usable latency sample.
struct LatencyTelemetry {
    static let maxAge = 2.5
    private(set) var state: String?
    private(set) var lastStateAt: Double?
    private(set) var lastAcceptedAt: Double?
    private var samples: [Double] = []

    var median: Double? {
        samples.isEmpty ? nil : samples.sorted()[samples.count / 2]
    }
    var hasFullWindow: Bool { samples.count == 5 }

    mutating func recordState(_ state: String?, at time: Double) {
        if state != "PLAYING" || !isPlaying(at: time) { resetMeasurements() }
        self.state = state
        lastStateAt = state == nil ? nil : time
    }

    mutating func resetMeasurements() {
        samples.removeAll()
        lastAcceptedAt = nil
    }

    /// Returns the old median if the accepted sample indicates rebuffering.
    @discardableResult
    mutating func recordPosition(_ sample: Double, roundTrip: Double, at time: Double) -> Double? {
        guard isPlaying(at: time), sample.isFinite, (0..<0.2).contains(roundTrip) else { return nil }
        if let lastAcceptedAt, time - lastAcceptedAt >= Self.maxAge { resetMeasurements() }
        let jump = samples.count >= 3 ? median.flatMap { sample > $0 + 1 ? $0 : nil } : nil
        if jump != nil { resetMeasurements() }
        lastAcceptedAt = time
        samples.append(sample)
        if samples.count > 5 { samples.removeFirst() }
        return jump
    }

    mutating func desiredRate(at time: Double, current: Double, enabled: Bool, target: Double, catchRate: Double) -> Double {
        guard isPlaying(at: time), let lastAcceptedAt, time - lastAcceptedAt < Self.maxAge else {
            resetMeasurements()
            return 1
        }
        guard enabled, samples.count >= 3, let median else { return 1 }
        if median > target + 0.3 { return catchRate }
        if median < target + 0.05 { return 1 }
        return current
    }

    private func isPlaying(at time: Double) -> Bool {
        state == "PLAYING" && lastStateAt.map { time - $0 < Self.maxAge } == true
    }
}
