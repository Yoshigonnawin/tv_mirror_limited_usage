// Compile with TVMirror/Sources/LatencyTelemetry.swift; no TV or app is needed.
var telemetry = LatencyTelemetry()
func rate(_ time: Double, current: Double = 0.85, enabled: Bool = true) -> Double {
    telemetry.desiredRate(at: time, current: current, enabled: enabled, target: 0.8, catchRate: 0.85)
}

telemetry.recordState("PLAYING", at: 0)
for time in [0.1, 0.2, 0.3] { telemetry.recordPosition(2.0, roundTrip: 0.05, at: time) }
precondition(rate(0.3, current: 1) == 0.85)
precondition(rate(0.3, enabled: false) == 1)

// Moving positions arrive, but every request is too slow to be accepted.
for time in [0.9, 1.5, 2.1, 2.7] {
    telemetry.recordState("PLAYING", at: time - 0.01)
    telemetry.recordPosition(2.0, roundTrip: 0.3, at: time)
}
precondition(telemetry.lastAcceptedAt == 0.3)
precondition(rate(2.7) == 0.85)
precondition(rate(2.9) == 1)
precondition(telemetry.lastAcceptedAt == nil)

for time in [3.0, 3.1] {
    telemetry.recordPosition(2.0, roundTrip: 0.05, at: time)
    precondition(rate(time, current: 1) == 1)
}
telemetry.recordPosition(2.0, roundTrip: 0.05, at: 3.2)
precondition(rate(3.2, current: 1) == 0.85)
telemetry.recordState(nil, at: 3.3)
telemetry.recordPosition(2.0, roundTrip: 0.05, at: 3.4)
precondition(rate(3.4) == 1 && telemetry.state == nil && telemetry.lastAcceptedAt == nil)

telemetry.recordState("PLAYING", at: 4)
for time in [4.1, 5.2, 6.4] { telemetry.recordPosition(2.0, roundTrip: 0.05, at: time) }
precondition(rate(6.4, current: 1) == 0.85)
precondition(rate(6.6) == 1) // accepted position is fresh, PLAYING state is not
print("LatencyTelemetry: catch-up → slow RTTs → 1× → 3 new samples; missing/stale PLAYING → 1×, kino stays at 1×")
