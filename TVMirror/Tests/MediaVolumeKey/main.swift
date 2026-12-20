func event(_ key: Int, _ state: Int, repeatFlag: Bool = false, subtype: Int16 = 8) -> MediaVolumeKey? {
    MediaVolumeKey(subtype: subtype, data: (key << 16) | (state << 8) | (repeatFlag ? 1 : 0))
}
precondition(event(0, 0x0a)?.key == .up && event(0, 0x0a)?.pressed == true)
precondition(event(1, 0x0a, repeatFlag: true)?.key == .down && event(1, 0x0a, repeatFlag: true)?.repeated == true)
precondition(event(7, 0x0b)?.key == .mute && event(7, 0x0b)?.pressed == false)
precondition(event(16, 0x0a) == nil && event(1, 0, subtype: 8) == nil && event(0, 0x0a, subtype: 0) == nil)
print("MediaVolumeKey: only volume up/down/mute auxiliary events are recognized")
