import Foundation

@MainActor func check() async throws {
    let steps = TVVolumeSteps()
    let stalePoll = 60
    var remote = stalePoll
    var writes: [Int] = []
    remote = 10 // The TV remote changed the level after the previous poll.
    steps.enqueue(.down)
    func advance(_ level: Int, _ count: Int) -> Int { RenderingControl.VolumeRange.standard.advance(level, by: count) }
    try await steps.send(read: { await Task.yield(); return remote }, advance: advance,
                         write: { writes.append($0) })
    precondition(writes == [8], "use fresh level 10, never stale 60")

    steps.enqueue(.down)
    try await steps.send(read: {
        for _ in 0..<10 { steps.enqueue(.down) }
        return 60
    }, advance: advance, write: { writes.append($0) })
    precondition(writes == [8, 54], "cap delayed repeats at three steps")

    for duringWrite in [false, true] {
        steps.enqueue(.up)
        do {
            try await steps.send(read: {
                if duringWrite { return 10 }
                steps.enqueue(.up)
                throw URLError(.timedOut)
            }, advance: advance, write: { _ in
                steps.enqueue(.up)
                throw URLError(.timedOut)
            })
            fatalError("expected timeout")
        } catch let error as URLError { precondition(error.code == .timedOut) }
        precondition(!steps.hasSteps, "discard old and in-flight repeats after either timeout")
    }
    print("TVVolumeSteps: remote 60→10 + delayed down → 8; repeats capped; GET/SET timeouts discard backlog")
}
try await check()
