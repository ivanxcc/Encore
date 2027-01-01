import MediaPlayer
import SwiftUI
import EncoreKit

/// Live TV on the Lock Screen, in Control Center, and for remotes and keyboards: the channel as what's
/// playing, marked live, with next and previous as channel up and down.
@MainActor
final class LiveNowPlaying {
    static let shared = LiveNowPlaying()

    private weak var session: LivePlayerSession?
    private var targets: [(MPRemoteCommand, Any)] = []
    private var artwork: (id: String, image: MPMediaItemArtwork)?

    func begin(_ session: LivePlayerSession) {
        end()
        self.session = session
        let center = MPRemoteCommandCenter.shared()
        for command in [center.playCommand, center.pauseCommand, center.togglePlayPauseCommand, center.nextTrackCommand,
                        center.previousTrackCommand, center.skipForwardCommand, center.skipBackwardCommand,
                        center.changePlaybackPositionCommand] {
            command.removeTarget(nil)
        }
        // There's nowhere to skip to in a live channel.
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.changePlaybackPositionCommand.isEnabled = false
        func on(_ command: MPRemoteCommand, _ action: @escaping @MainActor (LivePlayerSession) -> Void) {
            command.isEnabled = true
            targets.append((command, command.addTarget { [weak self] _ in
                Task { @MainActor in
                    guard let session = self?.session else { return }
                    action(session)
                }
                return .success
            }))
        }
        on(center.playCommand) { $0.resume() }
        on(center.pauseCommand) { $0.pause() }
        on(center.togglePlayPauseCommand) { $0.togglePause() }
        on(center.nextTrackCommand) { $0.change(by: 1) }
        on(center.previousTrackCommand) { $0.change(by: -1) }
    }

    func update(_ session: LivePlayerSession) {
        guard session === self.session else { return }
        let channel = session.channel
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: channel.name,
            MPMediaItemPropertyArtist: channel.categories.first ?? "Live TV",
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: session.phase == .playing && !session.isPaused ? 1.0 : 0.0,
        ]
        if artwork?.id == channel.id { info[MPMediaItemPropertyArtwork] = artwork?.image } else { loadArtwork(channel) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = session.isPaused ? .paused : .playing
        #endif
    }

    func end() {
        for (command, target) in targets { command.removeTarget(target) }
        targets = []
        session = nil
        artwork = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif
    }

    private func loadArtwork(_ channel: LiveChannel) {
        guard let url = channel.logo else { return }
        Task { [weak self] in
            guard let image = await ImagePipeline.shared.image(url, maxPixel: 600) else { return }
            guard let self, let session = self.session, session.channel.id == channel.id else { return }
            self.artwork = (channel.id, NowPlayingController.artwork(image))
            self.update(session)
        }
    }
}
