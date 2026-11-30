import Foundation

/// One worker per confirmed playback target. Polls the renderer (including
/// changes from its remote) and serializes/coalesces writes from both UIs and keys.
@MainActor
final class TVAudio {
    struct State: Equatable {
        static let muteUnavailableTitle = "Mute ТВ недоступен"
        var probing: Bool
        var range: RenderingControl.VolumeRange = .standard
        var volume: Int?
        var muted: Bool?
        var volumeRevision = 0
        var muteUnavailable: Bool { volume != nil && muted == nil }

        var title: String {
            if let volume { return "Громкость ТВ: \(range.label(volume))" + (muted == true ? " (без звука)" : "") }
            return probing ? "Громкость ТВ: проверяю…" : "Громкость ТВ: недоступна"
        }
    }

    private var tv: TV?
    private var worker: Task<Void, Never>?
    private var desiredVolume: Int?
    private var keySteps = TVVolumeSteps()
    private var desiredMute: Bool?
    private var sendingMute: Bool?
    private(set) var state: State? {
        didSet { if state != oldValue { onChange?() } }
    }
    var onChange: (() -> Void)?

    func follow(_ tv: TV?) {
        guard tv != self.tv else { return }
        self.tv = tv
        worker?.cancel()
        worker = nil
        desiredVolume = nil
        desiredMute = nil
        keySteps = TVVolumeSteps()
        sendingMute = nil
        state = tv.map { .init(probing: $0.renderingControl != nil) }
        guard let tv, tv.renderingControl != nil else { return }
        worker = Task { [weak self, keySteps] in await self?.work(tv, steps: keySteps) }
    }

    func setVolume(_ value: Int) {
        guard let state, state.volume != nil else { return }
        keySteps.discard() // A new explicit slider value supersedes older key steps.
        desiredVolume = state.range.quantized(value)
    }

    func step(_ direction: TVVolumeSteps.Direction) {
        guard state?.volume != nil else { return }
        keySteps.enqueue(direction)
    }

    func toggleMute() {
        guard let muted = desiredMute ?? sendingMute ?? state?.muted else { return }
        desiredMute = !muted
    }

    private func work(_ tv: TV, steps: TVVolumeSteps) async {
        let range = await DLNA.volumeRange(tv)
        var nextPoll = 0.0
        var reachable: Bool?
        while !Task.isCancelled {
            var volumeCommand = false
            if let volume = desiredVolume, let current = state?.volume {
                desiredVolume = nil
                volumeCommand = true
                nextPoll = 0
                if current != volume {
                    do {
                        try await DLNA.setVolume(tv, to: volume, range: range)
                        log("audio: TV volume set to \(range.label(volume))")
                    } catch {
                        guard !Task.isCancelled else { return }
                        steps.discard()
                        log("audio: TV SetVolume failed: \(error.localizedDescription)")
                    }
                    guard !Task.isCancelled else { return }
                }
            } else if steps.hasSteps {
                volumeCommand = true
                nextPoll = 0
                do {
                    try await steps.send(read: { try await DLNA.getVolume(tv, range: range) },
                                         ready: { desiredVolume == nil },
                                         advance: { range.advance($0, by: $1) },
                                         write: { volume in
                        try await DLNA.setVolume(tv, to: volume, range: range)
                        log("audio: TV volume keys set \(volume)")
                    })
                } catch {
                    guard !Task.isCancelled else { return }
                    log("audio: TV volume key batch dropped: \(error.localizedDescription)")
                }
                guard !Task.isCancelled else { return }
            }
            if let muted = desiredMute, let current = state?.muted {
                desiredMute = nil
                if current != muted {
                    sendingMute = muted
                    do {
                        try await DLNA.setMute(tv, to: muted)
                        log("audio: TV mute set to \(muted)")
                    } catch {
                        guard !Task.isCancelled else { return }
                        steps.discard()
                        log("audio: TV SetMute failed: \(error.localizedDescription)")
                    }
                    guard !Task.isCancelled else { return }
                    nextPoll = 0
                }
            }
            if now() >= nextPoll {
                async let volume = try? DLNA.getVolume(tv, range: range)
                async let muted = try? DLNA.getMute(tv)
                let (level, silent) = await (volume, muted)
                guard !Task.isCancelled else { return }
                if reachable != (level != nil) {
                    reachable = level != nil
                    log("audio: TV RenderingControl \(level != nil ? "responding" : "no valid volume response")")
                }
                let revision = (state?.volumeRevision ?? 0) + (volumeCommand ? 1 : 0)
                sendingMute = nil
                if level == nil { desiredVolume = nil; steps.discard() }
                if level == nil || silent == nil { desiredMute = nil }
                state = .init(probing: false, range: range, volume: level,
                              muted: level == nil ? nil : silent, volumeRevision: revision)
                nextPoll = now() + 3
            }
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
        }
    }
}
