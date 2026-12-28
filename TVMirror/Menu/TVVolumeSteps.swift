/// An intent queue for volume keys. Unlike a slider value, its contents can
/// never be sent to the renderer without a fresh GetVolume.
@MainActor
final class TVVolumeSteps {
    enum Direction: Int { case down = -1, up = 1 }
    private var pending = 0
    var hasSteps: Bool { pending != 0 }

    func enqueue(_ direction: Direction) {
        pending = min(3, max(-3, pending + direction.rawValue))
    }

    func discard() { pending = 0 }

    func send(read: () async throws -> Int, ready: () -> Bool = { true }, advance: (Int, Int) -> Int,
              write: (Int) async throws -> Void) async throws {
        guard hasSteps else { return }
        do {
            let fresh = try await read()
            try Task.checkCancellation()
            guard ready() else { return }
            let steps = pending
            discard()
            guard steps != 0 else { return }
            let target = advance(fresh, steps)
            if target != fresh { try await write(target) }
        } catch {
            // Includes repeats queued while the timed-out request was in flight.
            discard()
            throw error
        }
    }
}
