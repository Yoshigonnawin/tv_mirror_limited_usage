import AppKit

@MainActor
final class TVVolumeView: NSStackView {
    private let label = NSTextField(labelWithString: "")
    private let slider: NSSlider
    private let mute: NSButton
    private let muteUnavailable = NSTextField(labelWithString: TVAudio.State.muteUnavailableTitle)
    private var previousVolume: Int?
    private var previousRevision: Int?
    private var previousRange: RenderingControl.VolumeRange?

    init(target: MenuBarApp) {
        slider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: target, action: #selector(MenuBarApp.setTVVolume(_:)))
        mute = NSButton(title: "Без звука", target: target, action: #selector(MenuBarApp.toggleTVMute))
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        detachesHiddenViews = true
        slider.isContinuous = false
        slider.setAccessibilityLabel("Громкость ТВ")
        slider.widthAnchor.constraint(equalToConstant: 100).isActive = true
        mute.setAccessibilityLabel("Включить или выключить звук телевизора")
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        muteUnavailable.textColor = .secondaryLabelColor
        [label, slider, mute, muteUnavailable].forEach { addArrangedSubview($0) }
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    func update(_ state: TVAudio.State?, enabled: Bool) {
        isHidden = state == nil
        label.stringValue = state?.title ?? ""
        if let range = state?.range, range != previousRange {
            slider.minValue = Double(range.min)
            slider.maxValue = Double(range.lastStep)
            slider.altIncrementValue = Double(range.step)
        }
        if let level = state?.volume, level != previousVolume || state?.volumeRevision != previousRevision
            || state?.range != previousRange {
            slider.integerValue = level
        }
        previousVolume = state?.volume
        previousRevision = state?.volumeRevision
        previousRange = state?.range
        slider.isHidden = state?.volume == nil
        slider.isEnabled = enabled
        mute.isHidden = state?.volume == nil || state?.muted == nil
        mute.isEnabled = enabled
        mute.title = state?.muted == true ? "Включить звук" : "Без звука"
        muteUnavailable.isHidden = state?.muteUnavailable != true
    }
}
