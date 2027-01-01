import AVFoundation
import AVKit
import Combine
import SwiftUI
import EncoreKit
#if canImport(UIKit)
import UIKit
#endif

/// One sitting in front of live TV: tunes a channel, moves between feeds until one plays, reconnects when
/// one drops, and changes channel. The order things are tried in is `LiveTuner`'s (in EncoreKit, tested).
@MainActor
final class LivePlayerSession: ObservableObject {
    enum Phase: Equatable {
        /// `feed` is which feed is being tried, from 1.
        case tuning(feed: Int)
        case reconnecting
        case playing
        case offAir(String)
    }

    @Published private(set) var channel: LiveChannel
    @Published private(set) var phase: Phase = .tuning(feed: 1)
    /// 1 after moving down the list, -1 after moving up: which way the picture slides.
    @Published private(set) var direction = 1
    @Published private(set) var native: NativeEngine?
    @Published private(set) var mpv: MPVEngine?
    @Published private(set) var isPaused = false
    @Published private(set) var isBuffering = false
    @Published private(set) var feeds: [AddonStream] = []
    @Published private(set) var currentFeed: Int?
    /// "1080p", from the picture itself.
    @Published private(set) var quality: String?
    @Published private(set) var hasCaptions = false
    @Published private(set) var captionsOn = UserDefaults.standard.bool(forKey: "encore.live.captions")
    @Published private(set) var fillsScreen = false

    private weak var model: LiveTVModel?
    private var tuner: LiveTuner?
    /// Goes up with every attempt, so an event from a player that has been replaced is ignored.
    private var generation = 0
    private var work: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var stallTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var pauseObservation: AnyCancellable?
    private var captionGroup: AVMediaSelectionGroup?
    private var pausedByViewer = false
    private var pausedAt: Date?
    private var closed = false
    private var lifecycle: [NSObjectProtocol] = []

    init(channel: LiveChannel) { self.channel = channel }

    // MARK: Lifecycle

    func start(model: LiveTVModel) {
        guard self.model == nil else { return }
        self.model = model
        observeLifecycle()
        LiveNowPlaying.shared.begin(self)
        tune(delay: nil)
    }

    func close() {
        guard !closed else { return }
        closed = true
        cancelWork()
        stopEngines()
        lifecycle.forEach(NotificationCenter.default.removeObserver)
        lifecycle = []
        LiveNowPlaying.shared.end()
        keepScreenAwake(false)
    }

    // MARK: Channels

    func change(by step: Int) {
        guard let model, let next = model.neighbor(of: channel, step: step) else { return }
        change(to: next, direction: step)
    }

    func change(to next: LiveChannel, direction: Int? = nil) {
        if next.id == channel.id {
            if case .offAir = phase { retry() }
            return
        }
        self.direction = direction ?? 1
        withAnimation(Theme.Motion.content) {
            channel = next
            phase = .tuning(feed: 1)
        }
        // The name and logo change at once; tuning waits a moment, so flicking past five channels
        // doesn't start five of them.
        tune(delay: .milliseconds(260))
    }

    func retry() {
        withAnimation(Theme.Motion.content) { phase = .tuning(feed: 1) }
        tune(delay: nil, fresh: true)
    }

    /// A feed picked by hand.
    func choose(feed index: Int) {
        guard feeds.indices.contains(index) else { return }
        withAnimation(Theme.Motion.content) { phase = .tuning(feed: 1) }
        cancelWork()
        stopEngines()
        tuner = LiveTuner(feeds: feeds, title: channel.name, chosen: index)
        attempt(tuner?.current)
    }

    private func tune(delay: Duration?, fresh: Bool = false) {
        cancelWork()
        stopEngines()
        feeds = []
        currentFeed = nil
        pausedByViewer = false
        LiveNowPlaying.shared.update(self)
        let channel = self.channel
        work = Task { [weak self] in
            if let delay {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            guard let model = self?.model else { return }
            let found = await model.feeds(for: channel, fresh: fresh)
            guard !Task.isCancelled, let self, !self.closed, self.channel.id == channel.id else { return }
            guard let found else {
                self.goOffAir("Couldn't reach the add-on for this channel. Check your connection.")
                return
            }
            self.feeds = found
            guard !found.isEmpty else {
                self.goOffAir("This channel has nothing to play right now.")
                return
            }
            self.tuner = LiveTuner(feeds: found, title: channel.name, memory: model.memory(for: channel))
            self.attempt(self.tuner?.current)
        }
    }

    // MARK: Playing

    private func attempt(_ attempt: LiveTuner.Attempt?, reconnecting: Bool = false) {
        guard !closed else { return }
        cancelWork()
        stopEngines()
        guard let attempt else {
            goOffAir("None of this channel's feeds are playing right now.")
            return
        }
        currentFeed = attempt.feed
        let next: Phase = reconnecting ? .reconnecting : .tuning(feed: tuner?.feedNumber ?? 1)
        if next != phase { withAnimation(Theme.Motion.content) { phase = next } }
        generation += 1
        let token = generation
        let onEvent: (PlayerEvent) -> Void = { [weak self] event in
            guard let self, self.generation == token, !self.closed else { return }
            self.handle(event, attempt)
        }
        // A new player each time: nothing left over from the last channel can be taken for this one.
        switch attempt.engine {
        case .native:
            let engine = NativeEngine()
            engine.isLive = true
            engine.onEvent = onEvent
            #if os(iOS)
            engine.player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
            #endif
            native = engine
            engine.load(attempt.source, startAt: 0)
            pauseObservation = engine.player.publisher(for: \.timeControlStatus)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] status in
                    guard let self, self.generation == token, self.phase == .playing else { return }
                    self.noteRunning(paused: status == .paused)
                }
        case .mpv:
            print("CHECK mpv wanted for \(channel.name), allowed \(checkAllowsMPV)"); fflush(stdout)
            if !checkAllowsMPV { giveUp(.unplayable); return }
            let engine = MPVEngine()
            engine.matchesDisplay = false
            engine.onEvent = onEvent
            engine.setFill(fillsScreen)
            mpv = engine
            engine.load(attempt.source, startAt: 0)
            pauseObservation = engine.$isPaused.dropFirst().sink { [weak self] paused in
                guard let self, self.generation == token, self.phase == .playing else { return }
                self.noteRunning(paused: paused)
            }
        }
        watchdog = Task { [weak self] in
            let began = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, let self, self.generation == token else { return }
                let arriving = self.native?.hasData ?? self.mpv?.hasData ?? false
                let limit = arriving ? attempt.arrivingTimeout : attempt.silentTimeout
                if Date().timeIntervalSince(began) > limit { self.giveUp(.timedOut); return }
            }
        }
    }

    private func handle(_ event: PlayerEvent, _ attempt: LiveTuner.Attempt) {
        switch event {
        case .started:
            guard phase != .playing else { return }
            watchdog?.cancel()
            isBuffering = false
            withAnimation(Theme.Motion.content) { phase = .playing }
            keepScreenAwake(true)
            LiveNowPlaying.shared.update(self)
            loadCaptions()
            settle(attempt)
        case .progress:
            noteQuality()
        case let .buffering(waiting):
            isBuffering = waiting && phase == .playing
            watchStall(waiting)
        case .ended, .failed:
            if phase == .playing {
                reconnect()
            } else {
                giveUp(native?.lastFailureWasNetwork == true ? .unreachable : .unplayable)
            }
        }
    }

    private func giveUp(_ failure: LiveTuner.Failure) {
        let next = tuner?.failed(failure)
        attempt(next)
    }

    /// The feed stopped while it was on: the same one again, or the next if it keeps stopping.
    private func reconnect() {
        let next = tuner?.interrupted()
        attempt(next, reconnecting: true)
    }

    /// Waiting for more of a live channel rarely ends by itself: after a few seconds, connect again.
    private func watchStall(_ waiting: Bool) {
        stallTask?.cancel()
        guard waiting, phase == .playing else { return }
        let token = generation
        stallTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, self.generation == token, self.isBuffering, !self.isPaused else { return }
            self.reconnect()
        }
    }

    /// Once a channel has stayed on for a moment: its feed is remembered, the channels either side are
    /// made ready, and after a little longer it counts as watched.
    private func settle(_ attempt: LiveTuner.Attempt) {
        settleTask?.cancel()
        let channel = self.channel, token = generation
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self, self.generation == token else { return }
            self.model?.prepare(around: channel)
            try? await Task.sleep(for: .seconds(7))
            guard !Task.isCancelled, self.generation == token, self.phase == .playing else { return }
            self.model?.remember(attempt, for: channel)
            self.model?.watched(channel)
        }
    }

    private func goOffAir(_ message: String) {
        stopEngines()
        withAnimation(Theme.Motion.content) { phase = .offAir(message) }
        keepScreenAwake(false)
        LiveNowPlaying.shared.update(self)
    }

    private func cancelWork() {
        for task in [work, watchdog, stallTask, settleTask] { task?.cancel() }
    }

    private func stopEngines() {
        generation += 1
        pauseObservation = nil
        captionGroup = nil
        hasCaptions = false
        quality = nil
        isBuffering = false
        isPaused = false
        native?.stop()
        native = nil
        mpv?.stop()
        mpv = nil
    }

    private func noteQuality() {
        let height = native?.pictureHeight ?? mpv.map { Int($0.info.height) } ?? 0
        let label: String? = switch height {
        case 2000...: "4K"
        case 1000..<2000: "1080p"
        case 700..<1000: "720p"
        case 1..<700: "SD"
        default: nil
        }
        if label != quality { quality = label }
        if mpv != nil, hasCaptions != (mpv?.subtitleTracks.isEmpty == false) { loadCaptions() }
    }

    // MARK: Controls

    func togglePause() {
        if case .offAir = phase { retry(); return }
        guard phase == .playing else { return }
        if isPaused { resume() } else { pause() }
    }

    func pause() {
        guard phase == .playing else { return }
        pausedByViewer = true
        native?.pause()
        mpv?.pause()
    }

    func resume() {
        pausedByViewer = false
        guard phase == .playing else { return }
        // After a real pause the channel has moved on and the feed may have let go: come back live.
        if let pausedAt, Date().timeIntervalSince(pausedAt) > 20 {
            attempt(tuner?.current, reconnecting: true)
        } else {
            native?.play()
            mpv?.play()
        }
    }

    private func noteRunning(paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        pausedAt = paused ? Date() : nil
        keepScreenAwake(!paused)
        LiveNowPlaying.shared.update(self)
    }

    func toggleFill() {
        fillsScreen.toggle()
        mpv?.setFill(fillsScreen)
    }

    // MARK: Captions

    func toggleCaptions() {
        captionsOn.toggle()
        UserDefaults.standard.set(captionsOn, forKey: "encore.live.captions")
        applyCaptions()
    }

    private func loadCaptions() {
        if let mpv {
            hasCaptions = !mpv.subtitleTracks.isEmpty
            applyCaptions()
        } else if let item = native?.player.currentItem {
            let token = generation
            Task { [weak self] in
                let group = try? await item.asset.loadMediaSelectionGroup(for: .legible)
                guard let self, self.generation == token else { return }
                self.captionGroup = group
                self.hasCaptions = group.map { !Self.captions(in: $0).isEmpty } ?? false
                self.applyCaptions()
            }
        }
    }

    private static func captions(in group: AVMediaSelectionGroup) -> [AVMediaSelectionOption] {
        group.options.filter { $0.isPlayable && !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
    }

    private func applyCaptions() {
        if let mpv {
            guard let first = mpv.subtitleTracks.first else { return }
            mpv.selectSubtitle(captionsOn ? first.id : nil)
        } else if let item = native?.player.currentItem, let group = captionGroup {
            let options = Self.captions(in: group)
            let preferred = AVMediaSelectionGroup.mediaSelectionOptions(from: options, filteredAndSortedAccordingToPreferredLanguages: Locale.preferredLanguages)
            item.select(captionsOn ? (preferred.first ?? options.first) : nil, in: group)
        }
    }

    // MARK: System

    private func keepScreenAwake(_ awake: Bool) {
        #if os(iOS) || os(tvOS)
        UIApplication.shared.isIdleTimerDisabled = awake
        #endif
    }

    /// Coming back to the app: a channel that was on is on again, live, not frozen where it was left.
    private func observeLifecycle() {
        #if os(iOS) || os(tvOS)
        lifecycle.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.phase == .playing, self.isPaused, !self.pausedByViewer else { return }
                self.attempt(self.tuner?.current, reconnecting: true)
            }
        })
        #endif
    }

    #if os(iOS) || os(macOS)
    // MARK: Picture in Picture

    private var pip: AVPictureInPictureController?
    @Published private(set) var canUsePictureInPicture = false

    /// The picture's layer lasts as long as the player screen, so Picture in Picture survives a change of channel.
    func attach(_ layer: AVPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported(), pip?.playerLayer !== layer else { return }
        pip = AVPictureInPictureController(playerLayer: layer)
        #if os(iOS)
        pip?.canStartPictureInPictureAutomaticallyFromInline = true
        #endif
        canUsePictureInPicture = pip != nil
    }

    func togglePictureInPicture() {
        guard let pip else { return }
        if pip.isPictureInPictureActive { pip.stopPictureInPicture() } else { pip.startPictureInPicture() }
    }
    #endif
}

// MARK: - The picture

/// Apple's player without its controls. One layer for the whole sitting; only the player in it changes.
#if os(macOS)
struct LivePicture: NSViewRepresentable {
    let player: AVPlayer?
    let fills: Bool
    var attach: (AVPlayerLayer) -> Void = { _ in }

    final class View: NSView {
        let playerLayer = AVPlayerLayer()
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.addSublayer(playerLayer)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> View { View() }
    func updateNSView(_ view: View, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        view.playerLayer.videoGravity = fills ? .resizeAspectFill : .resizeAspect
        let layer = view.playerLayer
        DispatchQueue.main.async { attach(layer) }
    }
}
#else
struct LivePicture: UIViewRepresentable {
    let player: AVPlayer?
    let fills: Bool
    var attach: (AVPlayerLayer) -> Void = { _ in }

    final class View: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> View { View() }
    func updateUIView(_ view: View, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        view.playerLayer.videoGravity = fills ? .resizeAspectFill : .resizeAspect
        let layer = view.playerLayer
        DispatchQueue.main.async { attach(layer) }
    }
}
#endif

@MainActor var checkAllowsMPV = false
