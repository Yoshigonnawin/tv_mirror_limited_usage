import Foundation

/// One worker per confirmed playback target. Polls the renderer (including
/// changes from its remote) and serializes/coalesces writes from both UIs and keys.
@MainActor
final class TVAudio {
    struct State: Equatable {
        let available: Bool
        var volume: Int?
        var muted: Bool?
        var volumeRevision = 0

        var title: String {
            if let volume { return "Громкость ТВ: \(volume)%" + (muted == true ? " (без звука)" : "") }
            return available ? "Громкость ТВ: нет ответа…" : "Громкость ТВ: недоступна"
        }
    }

    private var tv: TV?
    private var worker: Task<Void, Never>?
    private var desiredVolume: Int?
    private var desiredMute: Bool?
    private var sendingVolume: Int?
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
        sendingVolume = nil
        sendingMute = nil
        state = tv.map { .init(available: $0.renderingControl != nil) }
        guard let tv, tv.renderingControl != nil else { return }
        worker = Task { [weak self] in await self?.work(tv) }
    }

    func setVolume(_ value: Int) {
        guard state?.volume != nil else { return }
        desiredVolume = min(100, max(0, value))
    }

    func step(_ delta: Int) {
        guard let current = desiredVolume ?? sendingVolume ?? state?.volume else { return }
        setVolume(current + delta)
    }

    func toggleMute() {
        guard let muted = desiredMute ?? sendingMute ?? state?.muted else { return }
        desiredMute = !muted
    }

    private func work(_ tv: TV) async {
        var nextPoll = 0.0
        var reachable: Bool?
        while !Task.isCancelled {
            if let volume = desiredVolume, let current = state?.volume {
                desiredVolume = nil
                if current != volume {
                    sendingVolume = volume
                    do {
                        try await DLNA.setVolume(tv, to: volume)
                        log("audio: TV volume set to \(volume)%")
                    } catch {
                        guard !Task.isCancelled else { return }
                        log("audio: TV SetVolume failed: \(error.localizedDescription)")
                    }
                    guard !Task.isCancelled else { return }
                    nextPoll = 0
                }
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
                        log("audio: TV SetMute failed: \(error.localizedDescription)")
                    }
                    guard !Task.isCancelled else { return }
                    nextPoll = 0
                }
            }
            if now() >= nextPoll {
                async let volume = try? DLNA.getVolume(tv)
                async let muted = try? DLNA.getMute(tv)
                let (level, silent) = await (volume, muted)
                guard !Task.isCancelled else { return }
                if reachable != (level != nil) {
                    reachable = level != nil
                    log("audio: TV RenderingControl \(level != nil ? "responding" : "no valid volume response")")
                }
                let revision = (state?.volumeRevision ?? 0) + (sendingVolume != nil ? 1 : 0)
                sendingVolume = nil
                sendingMute = nil
                if level == nil { desiredVolume = nil }
                if silent == nil { desiredMute = nil }
                state = .init(available: true, volume: level, muted: silent, volumeRevision: revision)
                nextPoll = now() + 3
            }
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
        }
    }
}
