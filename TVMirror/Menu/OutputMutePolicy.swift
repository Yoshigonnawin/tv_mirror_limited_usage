enum OutputMutePolicy {
    struct Snapshot: Codable, Equatable {
        var muted: Bool?
        var volumes: [UInt32: Float]

        var isAudible: Bool { muted != true && volumes.values.contains { $0 > 0 } }
    }

    enum Change: Equatable {
        case mute(Bool)
        case volume(UInt32, Float)

        func applying(to state: Snapshot) -> Snapshot {
            var next = state
            switch self {
            case .mute(let value): next.muted = value
            case .volume(let element, let value): next.volumes[element] = value
            }
            return next
        }
    }

    enum Direction: String, Codable { case mute, restore }

    struct Lease: Codable {
        let original: Snapshot
        // Up to two snapshots: immediately before and after the one write
        // that was in flight. Either can be on the device after a crash.
        let owned: [Snapshot]
        var needsReview: Bool?
        var direction: Direction?

        var pendingDirection: Direction? {
            guard owned.count == 2 else { return nil }
            if let direction { return direction }
            // Older version-2 entries stored the same pair but no direction.
            // Infer it only when the one changed control returns to its original value.
            let before = owned[0], after = owned[1]
            guard before.volumes.keys == after.volumes.keys, before.volumes.keys == original.volumes.keys else { return nil }
            let levels = before.volumes.keys.filter { before.volumes[$0] != after.volumes[$0] }
            if before.muted != after.muted, levels.isEmpty, let mute = after.muted, mute == original.muted {
                return .restore
            }
            if before.muted == after.muted, levels.count == 1, let element = levels.first,
               after.volumes[element] == original.volumes[element] {
                return .restore
            }
            return nil
        }
    }

    enum Review: Equatable { case useSnapshot(Snapshot), forget, keep }

    static func requiresManualUnmute(_ lease: Lease, current: Snapshot?) -> Bool {
        current?.muted == true && review(lease, current: current) == .keep
    }

    static func review(_ lease: Lease, current: Snapshot?) -> Review {
        guard let current else { return .keep }
        if current == lease.owned.last { return .useSnapshot(current) }
        if lease.owned.count == 2 {
            if lease.pendingDirection == .restore, current == lease.owned.first {
                return .useSnapshot(current)
            }
            // In particular, a pending mute can still apply after this audible read.
            return .keep
        }
        return current.isAudible ? .forget : .keep
    }

    struct Journal: Codable {
        enum FormatError: Error { case unsupportedVersion }

        private let version = 2
        var devices: [String: Lease] = [:]

        private enum CodingKeys: String, CodingKey { case version, devices }

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(Int.self, forKey: .version) {
            case 1:
                let old = try container.decode([String: Snapshot].self, forKey: .devices)
                devices = old.filter { $0.value.muted == false }.mapValues {
                    Lease(original: $0, owned: [Change.mute(true).applying(to: $0)])
                }
            case 2:
                devices = try container.decode([String: Lease].self, forKey: .devices)
            default:
                throw FormatError.unsupportedVersion
            }
        }
    }

    enum Decision: Equatable {
        case restore([Change]), leaveAlone, retryWhenReadable
    }

    /// Manual changes are respected for the whole session, not only until the next
    /// renderer confirmation, default-output change or mute toggle.
    struct SessionOverrides {
        private var devices: Set<String> = []
        mutating func reset() { devices.removeAll() }
        mutating func record(_ device: String) { devices.insert(device) }
        mutating func remove(_ device: String) { devices.remove(device) }
        func allowsMute(_ device: String) -> Bool { !devices.contains(device) }
    }

    enum Departure: Equatable { case original, userAudible, uncertainSilence }

    static func departure(_ lease: Lease, current: Snapshot) -> Departure {
        if current == lease.original { return .original }
        return current.isAudible ? .userAudible : .uncertainSilence
    }

    static func ownsConfirmedHardwareMute(_ lease: Lease) -> Bool {
        lease.needsReview != true && lease.owned == [Change.mute(true).applying(to: lease.original)]
            && lease.original.muted == false
    }

    /// Only for a mute confirmed in this process, while no unmute has been
    /// observed. Preserve every user level and journal an exact undo of the mute bit.
    static func preservingVolumeEdit(_ lease: Lease, current: Snapshot) -> Lease? {
        guard ownsConfirmedHardwareMute(lease), current.muted == true,
              current.volumes.keys == lease.original.volumes.keys,
              current.volumes != lease.original.volumes else { return nil }
        return .init(original: Change.mute(false).applying(to: current), owned: [current])
    }

    static func silence(_ original: Snapshot, canMute: Bool, writableVolumes: Set<UInt32>) -> [Change]? {
        if original.muted == true { return [] }
        if canMute, original.muted == false { return [.mute(true)] }
        let audible = original.volumes.filter { $0.value > 0 }
        guard !original.volumes.isEmpty, audible.keys.allSatisfy(writableVolumes.contains) else { return nil }
        return audible.keys.sorted().map { .volume($0, 0) }
    }

    static func restoration(_ lease: Lease, current: Snapshot?) -> Decision {
        guard lease.needsReview != true else { return .leaveAlone }
        guard let current else { return .retryWhenReadable }
        let original = lease.original
        guard current != original, lease.owned.contains(current),
              current.volumes.keys == original.volumes.keys else { return .leaveAlone }
        var changes: [Change] = original.volumes.keys.sorted().compactMap { element in
            guard let value = original.volumes[element], current.volumes[element] != value else { return nil }
            return .volume(element, value)
        }
        if let mute = original.muted, current.muted != mute { changes.append(.mute(mute)) }
        return changes.isEmpty ? .leaveAlone : .restore(changes)
    }
}
