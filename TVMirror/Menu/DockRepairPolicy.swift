import CoreGraphics

/// Geometry is in the WindowServer/Quartz coordinate space (origin at top left).
enum DockRepairPolicy {
    struct Surface {
        let bounds: CGRect
        let visible: Bool
    }

    /// nil is uncertainty, not evidence that the panel is missing.
    static func observedPlacement(_ surfaces: [Surface], screens: [CGDirectDisplayID: CGRect]) -> Set<CGDirectDisplayID>? {
        guard !surfaces.isEmpty, !screens.isEmpty,
              screens.values.allSatisfy({ !$0.isEmpty && !$0.isInfinite }),
              surfaces.allSatisfy({ !$0.bounds.isEmpty && !$0.bounds.isInfinite }) else { return nil }
        let located = placement(strips: surfaces.filter(\.visible).map(\.bounds), screens: screens)
        if located.count > 1 { return nil }
        for surface in surfaces {
            if surface.visible, screens.values.contains(where: { matchesEdge(surface.bounds, of: $0) }) { continue }
            for screen in screens.values {
                let overlap = surface.bounds.intersection(screen)
                guard !overlap.isEmpty else { continue }
                // The display-sized tracking surface is not the panel. A
                // smaller unclassified/fading surface could be a moving panel.
                guard overlap.width >= 0.9 * screen.width, overlap.height >= 0.9 * screen.height,
                      surface.bounds.width <= 1.1 * screen.width, surface.bounds.height <= 1.1 * screen.height
                else { return nil }
            }
        }
        return located
    }

    struct Absence {
        enum Decision { case wait, returned, ambiguous, restart }
        private var last: Double?
        private var count = 0

        mutating func observe(_ location: Set<CGDirectDisplayID>?, at time: Double) -> Decision {
            guard let location else { return .ambiguous }
            if !location.isEmpty { return .returned }
            if let last, time - last < 0.25 { return .wait }
            last = time
            count += 1
            return count >= 3 ? .restart : .wait
        }
    }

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
