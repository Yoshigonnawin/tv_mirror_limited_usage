enum OutputMutePolicy {
    struct Snapshot: Codable, Equatable {
        var muted: Bool?
        var volumes: [UInt32: Float]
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

    struct Lease: Codable {
        let original: Snapshot
        // Up to two snapshots: immediately before and after the one write
        // that was in flight. Either can be on the device after a crash.
        let owned: [Snapshot]
        var needsReview: Bool?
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
