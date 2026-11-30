import IOKit.hidsystem

struct MediaVolumeKey: Equatable {
    enum Key { case up, down, mute }
    let key: Key
    let pressed: Bool
    let repeated: Bool

    init?(subtype: Int16, data: Int) {
        guard subtype == NX_SUBTYPE_AUX_CONTROL_BUTTONS else { return nil }
        switch Int32((data >> 16) & 0xffff) {
        case NX_KEYTYPE_SOUND_UP: key = .up
        case NX_KEYTYPE_SOUND_DOWN: key = .down
        case NX_KEYTYPE_MUTE: key = .mute
        default: return nil
        }
        // AppKit's auxiliary-button payload uses 0x0a for down and 0x0b for up.
        let state = (data >> 8) & 0xff
        guard state == 0x0a || state == 0x0b else { return nil }
        pressed = state == 0x0a
        repeated = data & 1 != 0
    }
}
