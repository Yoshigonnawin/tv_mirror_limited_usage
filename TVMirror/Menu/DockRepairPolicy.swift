import CoreGraphics

/// Geometry is in the WindowServer/Quartz coordinate space (origin at top left).
enum DockRepairPolicy {
    static func placement(strips: [CGRect], screens: [CGDirectDisplayID: CGRect]) -> Set<CGDirectDisplayID> {
        Set(screens.compactMap { id, screen in
            strips.contains(where: { matchesEdge($0, of: screen) }) ? id : nil
        })
    }

    private static func matchesEdge(_ strip: CGRect, of screen: CGRect) -> Bool {
        guard !strip.isEmpty, !strip.isInfinite, !screen.isEmpty, !screen.isInfinite,
              screen.contains(CGPoint(x: strip.midX, y: strip.midY)) else { return false }
        let overlap = strip.intersection(screen)
        guard !overlap.isNull, overlap.width >= 0.8 * strip.width, overlap.height >= 0.8 * strip.height else { return false }

        // Dock floats a few points in from the edge. Reject wallpaper, Mission
        // Control and the display-sized tracking surface that Dock also owns.
        let edgeTolerance: CGFloat = 32
        let horizontal = strip.height >= 16 && strip.height <= 0.25 * screen.height && strip.width >= 2 * strip.height
        let vertical = strip.width >= 16 && strip.width <= 0.25 * screen.width && strip.height >= 2 * strip.width
        return (horizontal && abs(strip.maxY - screen.maxY) <= edgeTolerance)
            || (vertical && (abs(strip.minX - screen.minX) <= edgeTolerance || abs(strip.maxX - screen.maxX) <= edgeTolerance))
    }

    struct Topology: Equatable {
        let active: Set<CGDirectDisplayID>
        let online: Set<CGDirectDisplayID>
    }

    struct Removal {
        let virtual: CGDirectDisplayID
        private var previous: Topology?
        private var since: Double?

        init(virtual: CGDirectDisplayID) { self.virtual = virtual }

        mutating func stable(_ sample: Topology?, at time: Double) -> Bool {
            guard let sample, !sample.active.isEmpty, sample.active.isSubset(of: sample.online),
                  !sample.active.contains(virtual), !sample.online.contains(virtual) else {
                previous = nil
                since = nil
                return false
            }
            if previous != sample {
                previous = sample
                since = time
            }
            // Quartz can report the display gone before Dock has relocated.
            return time - (since ?? time) >= 0.65
        }
    }
}
