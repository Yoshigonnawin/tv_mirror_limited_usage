/// A lease covers only mute. Volume is a fingerprint, never written back.
enum OutputMutePolicy {
    struct Snapshot: Codable, Equatable {
        let muted: Bool
        let volumes: [UInt32: Float]
    }

    enum Decision: Equatable {
        case restoreMute, leaveAlone, retryWhenReadable
    }

    static func restoration(original: Snapshot, current: Snapshot?) -> Decision {
        guard !original.muted else { return .leaveAlone }
        guard let current else { return .retryWhenReadable }
        return current.muted && current.volumes == original.volumes ? .restoreMute : .leaveAlone
    }
}
