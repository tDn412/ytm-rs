import AVFoundation
import Foundation
import MediaPlayer
import Combine

@MainActor
final class AudioPlayer: ObservableObject {
    static let shared = AudioPlayer()

    @Published var currentTrack: YtmTrack?
    @Published var queue: [YtmTrack] = []
    @Published var currentIndex = 0
    @Published var isPlaying = false
    @Published var isLoading = false
    /// User intent stays true while buffering, so pause remains available.
    @Published private(set) var playRequested = false
    @Published var playbackStatus: String?
    @Published var repeatMode: PlayerLogic.RepeatMode = .off
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var isLocalPlayback = false
    @Published var lyrics: YtmLyrics?
    @Published var errorMessage: String?
    @Published var isShuffling = false

    private var orderedQueue: [YtmTrack] = []
    private var prefetched: [String: (stream: YtmStream, at: Date)] = [:]
    private var loadGeneration = UUID()
    private var playerGeneration = UUID()
    private var loadTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var recoveryAttempts = 0
    private var stableSince: Date?
    private var hasPlayed = false
    private var didReachEnd = false
    private var pendingSeekPosition: Double?
    private var isRestoringPosition = false
    private var interruption = PlayerLogic.Interruption()

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var itemObservation: NSKeyValueObservation?
    private var playbackObservation: NSKeyValueObservation?
    private var itemNotifications: [NSObjectProtocol] = []
    private var sessionNotifications: [NSObjectProtocol] = []

    private init() {
        setupAudioSession()
        setupRemoteCommands()
    }

    private func setupAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        let center = NotificationCenter.default
        sessionNotifications.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] notification in
            let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let options = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            Task { @MainActor [weak self] in self?.handleInterruption(type: type, options: options) }
        })
        sessionNotifications.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
        ) { [weak self] notification in
            let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            // Losing headphones/Bluetooth must not switch to speaker or auto-resume.
            Task { @MainActor [weak self] in self?.pause() }
        })
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor in self?.seek(to: position) }
            return .success
        }
    }

    func play(track: YtmTrack, in list: [YtmTrack]? = nil) {
        orderedQueue = list ?? [track]
        if isShuffling {
            queue = PlayerLogic.shuffled(orderedQueue, first: track)
            currentIndex = 0
        } else {
            queue = orderedQueue
            currentIndex = queue.firstIndex(where: { $0.id == track.id }) ?? 0
        }
        loadAndPlay(track)
    }

    func playShuffled(_ list: [YtmTrack]) {
        guard let first = list.randomElement() else { return }
        isShuffling = true
        play(track: first, in: list)
    }

    func toggleShuffle() {
        isShuffling.toggle()
        guard let current = currentTrack, !orderedQueue.isEmpty else { return }
        if isShuffling {
            queue = PlayerLogic.shuffled(orderedQueue, first: current)
            currentIndex = 0
        } else {
            queue = orderedQueue
            currentIndex = queue.firstIndex(where: { $0.id == current.id }) ?? 0
        }
        prefetchNext()
    }

    func cycleRepeatMode() {
        repeatMode = repeatMode.next
        prefetchNext()
    }

    private func loadAndPlay(_ track: YtmTrack) {
        interruption.cancelAutomaticResume()
        cancelPendingWork()
        tearDownPlayer()
        currentTrack = track
        currentTime = 0
        duration = Double(track.duration ?? 0)
        isLocalPlayback = false
        lyrics = nil
        errorMessage = nil
        playbackStatus = nil
        recoveryAttempts = 0
        hasPlayed = false
        didReachEnd = false
        playRequested = !interruption.isActive
        guard playRequested else { return }
        loadStream(for: track, at: 0, reconnecting: false)
    }

    /// Every attempt gets a new identity, including retries of the same song.
    private func loadStream(for track: YtmTrack, at position: Double, reconnecting: Bool) {
        cancelPendingWork()
        tearDownPlayer()
        let generation = loadGeneration
        let attempt = recoveryAttempts
        let cached = reconnecting ? nil : prefetched.removeValue(forKey: track.id)
        isLoading = true
        playbackStatus = reconnecting ? "Reconnecting…" : "Loading…"
        currentTime = position
        updateNowPlayingInfo()
        armWatchdog(seconds: 20, generation: generation)
        loadTask = Task { [weak self] in
            do {
                let stream: YtmStream
                if let cached, Date().timeIntervalSince(cached.at) < 30 * 60 {
                    stream = cached.stream
                } else if attempt >= 2 {
                    stream = try await RustBridge.shared.resolveRecoveryStream(videoId: track.id)
                } else {
                    stream = try await RustBridge.shared.resolveStream(videoId: track.id)
                }
                guard let self, !Task.isCancelled, self.loadGeneration == generation,
                      self.playRequested, !self.interruption.isActive else { return }
                guard let url = URL(string: stream.url), url.scheme != nil else {
                    throw RustError.message("Invalid stream URL")
                }
                self.loadTask = nil
                self.isLocalPlayback = stream.is_local
                if stream.duration_ms > 0 { self.duration = Double(stream.duration_ms) / 1000 }
                self.startAVPlayer(url: url, position: position)
                self.fetchLyrics(for: track, durationMs: stream.duration_ms, generation: generation)
                self.prefetchNext()
            } catch {
                guard let self, !Task.isCancelled, self.loadGeneration == generation else { return }
                self.loadTask = nil
                self.recover(from: error.localizedDescription)
            }
        }
    }

    private func cancelPendingWork() {
        loadGeneration = UUID()
        loadTask?.cancel()
        loadTask = nil
        retryTask?.cancel()
        retryTask = nil
        cancelWatchdog()
    }

    private func tearDownPlayer() {
        playerGeneration = UUID()
        itemObservation?.invalidate()
        itemObservation = nil
        playbackObservation?.invalidate()
        playbackObservation = nil
        if let observer = timeObserver { player?.removeTimeObserver(observer) }
        timeObserver = nil
        for observer in itemNotifications { NotificationCenter.default.removeObserver(observer) }
        itemNotifications.removeAll()
        player?.pause()
        player = nil
        pendingSeekPosition = nil
        isRestoringPosition = false
        stableSince = nil
        isPlaying = false
        isLoading = false
    }

    private func startAVPlayer(url: URL, position: Double) {
        let item = AVPlayerItem(url: url)
        let av = AVPlayer(playerItem: item)
        player = av
        let generation = playerGeneration
        pendingSeekPosition = position > 0 ? position : nil
        av.automaticallyWaitsToMinimizeStalling = true
        itemObservation = item.observe(\.status, options: [.initial, .new]) { [weak self, weak av] _, _ in
            Task { @MainActor [weak self, weak av] in
                guard let self, let av, self.isCurrent(av, generation: generation) else { return }
                if av.currentItem?.status == .failed {
                    self.recover(from: av.currentItem?.error?.localizedDescription ?? "Unable to play this song")
                } else if av.currentItem?.status == .readyToPlay {
                    self.prepareToPlay(av, generation: generation)
                }
            }
        }
        playbackObservation = av.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self, weak av] _, _ in
            Task { @MainActor [weak self, weak av] in
                guard let self, let av, self.isCurrent(av, generation: generation) else { return }
                self.updatePlaybackState(av)
            }
        }
        timeObserver = av.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self, weak av] time in
            Task { @MainActor [weak self, weak av] in
                guard let self, let av, self.isCurrent(av, generation: generation) else { return }
                if !self.isRestoringPosition, self.pendingSeekPosition == nil, time.seconds.isFinite {
                    self.currentTime = max(0, time.seconds)
                }
                if let seconds = av.currentItem?.duration.seconds, seconds.isFinite, seconds > 0 {
                    self.duration = seconds
                }
                // Brief bursts of audio do not reset a failing connection's retry budget.
                if let since = self.stableSince, Date().timeIntervalSince(since) >= 15 {
                    self.recoveryAttempts = 0
                }
                self.updateNowPlayingInfo()
            }
        }
        let center = NotificationCenter.default
        itemNotifications.append(center.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self, weak av] _ in
            Task { @MainActor [weak self, weak av] in
                guard let self, let av, self.isCurrent(av, generation: generation),
                      self.playRequested, !self.interruption.isActive else { return }
                self.didReachEnd = true
                self.advance(naturalEnd: true)
            }
        })
        itemNotifications.append(center.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self, weak av] _ in
            Task { @MainActor [weak self, weak av] in
                guard let self, let av, self.isCurrent(av, generation: generation) else { return }
                self.recover(from: av.currentItem?.error?.localizedDescription ?? "Playback connection lost")
            }
        })
        itemNotifications.append(center.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
        ) { [weak self, weak av] _ in
            Task { @MainActor [weak self, weak av] in
                guard let self, let av, self.isCurrent(av, generation: generation), self.playRequested else { return }
                self.stableSince = nil
                self.isPlaying = false
                self.isLoading = true
                self.playbackStatus = "Reconnecting…"
                self.armWatchdog(seconds: 15, generation: self.loadGeneration)
                self.updateNowPlayingInfo()
            }
        })
        // Wait for readiness and restored position before playing a recovered stream.
        if item.status == .readyToPlay { prepareToPlay(av, generation: generation) }
        updateNowPlayingInfo()
    }

    private func isCurrent(_ av: AVPlayer, generation: UUID) -> Bool {
        player === av && playerGeneration == generation
    }

    private func prepareToPlay(_ av: AVPlayer, generation: UUID) {
        guard !isRestoringPosition else { return }
        if let position = pendingSeekPosition {
            pendingSeekPosition = nil
            isRestoringPosition = true
            let bounded = duration > 0 ? min(position, max(0, duration - 0.1)) : position
            av.seek(to: CMTime(seconds: bounded, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak av] finished in
                Task { @MainActor [weak self, weak av] in
                    guard let self, let av, self.isCurrent(av, generation: generation) else { return }
                    self.isRestoringPosition = false
                    guard finished else {
                        if self.playRequested { self.recover(from: "Unable to restore playback position") }
                        return
                    }
                    self.currentTime = bounded
                    self.playIfPermitted(av)
                }
            }
        } else {
            playIfPermitted(av)
        }
    }

    private func playIfPermitted(_ av: AVPlayer) {
        guard playRequested, !interruption.isActive else { av.pause(); return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            av.play()
            updatePlaybackState(av)
        } catch {
            finishWithError("Unable to activate audio: \(error.localizedDescription)")
        }
    }

    private func updatePlaybackState(_ av: AVPlayer) {
        guard playRequested, !interruption.isActive else {
            if av.timeControlStatus != .paused { av.pause() }
            isPlaying = false
            isLoading = false
            stableSince = nil
            updateNowPlayingInfo()
            return
        }
        if av.timeControlStatus == .playing && !isRestoringPosition && pendingSeekPosition == nil {
            isPlaying = true
            isLoading = false
            playbackStatus = nil
            hasPlayed = true
            if stableSince == nil { stableSince = Date() }
            cancelWatchdog()
        } else {
            isPlaying = false
            isLoading = true
            stableSince = nil
            playbackStatus = hasPlayed || recoveryAttempts > 0 ? "Reconnecting…" : "Loading…"
            armWatchdog(seconds: 15, generation: loadGeneration)
        }
        updateNowPlayingInfo()
    }

    private func cancelWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    private func armWatchdog(seconds: Double, generation: UUID) {
        guard watchdogTask == nil, playRequested, !interruption.isActive else { return }
        watchdogTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            catch { return }
            guard let self, self.loadGeneration == generation, self.playRequested,
                  !self.interruption.isActive, !self.isPlaying else { return }
            self.watchdogTask = nil
            self.recover(from: "Playback timed out. Check your connection and try again.")
        }
    }

    private func savePosition() {
        guard pendingSeekPosition == nil, !isRestoringPosition,
              let seconds = player?.currentTime().seconds, seconds.isFinite else { return }
        currentTime = max(0, seconds)
    }

    private func recover(from message: String) {
        guard playRequested, !interruption.isActive, let track = currentTrack else { return }
        savePosition()
        let position = currentTime
        guard let delay = PlayerLogic.retryDelay(after: recoveryAttempts, isLocal: isLocalPlayback) else {
            finishWithError(message)
            return
        }
        recoveryAttempts += 1
        cancelPendingWork()
        tearDownPlayer()
        let generation = loadGeneration
        prefetched.removeValue(forKey: track.id)
        isLoading = true
        playbackStatus = "Reconnecting… (\(recoveryAttempts)/3)"
        updateNowPlayingInfo()
        retryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            catch { return }
            guard let self, self.loadGeneration == generation, self.playRequested,
                  !self.interruption.isActive else { return }
            self.retryTask = nil
            self.loadStream(for: track, at: position, reconnecting: true)
        }
    }

    private func finishWithError(_ message: String) {
        savePosition()
        cancelPendingWork()
        tearDownPlayer()
        playRequested = false
        playbackStatus = "Playback failed. Tap play to retry."
        errorMessage = message
        updateNowPlayingInfo()
    }

    private func fetchLyrics(for track: YtmTrack, durationMs: UInt64, generation: UUID) {
        Task { [weak self] in
            guard let lyrics = try? await RustBridge.shared.lyrics(for: track, durationMs: durationMs) else { return }
            guard let self, self.loadGeneration == generation else { return }
            self.lyrics = lyrics
        }
    }

    private func prefetchNext() {
        guard let next = PlayerLogic.nextIndex(after: currentIndex, count: queue.count,
                                               repeatMode: repeatMode), next != currentIndex else { return }
        let id = queue[next].id
        guard prefetched[id] == nil else { return }
        let generation = loadGeneration
        Task { [weak self] in
            guard let stream = try? await RustBridge.shared.resolveStream(videoId: id), !stream.is_local else { return }
            guard let self, self.loadGeneration == generation else { return }
            self.prefetched = [id: (stream, Date())]
        }
    }

    func togglePlayPause() {
        if playRequested { pause() } else { resume() }
    }

    func pause() {
        interruption.cancelAutomaticResume()
        suspendPlayback()
    }

    private func suspendPlayback() {
        savePosition()
        playRequested = false
        cancelPendingWork()
        player?.pause()
        isPlaying = false
        isLoading = false
        stableSince = nil
        playbackStatus = nil
        updateNowPlayingInfo()
    }

    func resume() {
        guard !interruption.isActive, let track = currentTrack else { return }
        guard !playRequested else { return }
        playRequested = true
        errorMessage = nil
        recoveryAttempts = 0
        if let av = player, av.currentItem?.status != .failed {
            if didReachEnd {
                didReachEnd = false
                pendingSeekPosition = 0
                currentTime = 0
            }
            armWatchdog(seconds: 15, generation: loadGeneration)
            if av.currentItem?.status == .readyToPlay {
                prepareToPlay(av, generation: playerGeneration)
            } else {
                updatePlaybackState(av)
            }
        } else {
            loadStream(for: track, at: currentTime, reconnecting: currentTime > 0)
        }
    }

    private func handleInterruption(type: UInt?, options: UInt) {
        guard let type, let kind = AVAudioSession.InterruptionType(rawValue: type) else { return }
        switch kind {
        case .began:
            interruption.begin(wasPlaying: isPlaying)
            suspendPlayback()
        case .ended:
            let allowed = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
            if interruption.end(systemAllowsResume: allowed) { resume() }
        @unknown default:
            pause()
        }
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite, duration > 0, !isLoading else { return }
        let position = min(max(0, seconds), duration)
        currentTime = position
        didReachEnd = false
        guard let av = player, !isRestoringPosition else { return }
        pendingSeekPosition = nil
        av.seek(to: CMTime(seconds: position, preferredTimescale: 600))
        updateNowPlayingInfo()
    }

    func next() { advance(naturalEnd: false) }

    private func advance(naturalEnd: Bool) {
        guard !queue.isEmpty else { return }
        if let next = PlayerLogic.nextIndex(after: currentIndex, count: queue.count,
                                             repeatMode: repeatMode, naturalEnd: naturalEnd) {
            currentIndex = next
            loadAndPlay(queue[next])
        } else {
            pause()
        }
    }

    func previous() {
        guard !queue.isEmpty else { return }
        if currentTime > 3 { seek(to: 0); return }
        if currentIndex > 0 {
            currentIndex -= 1
            loadAndPlay(queue[currentIndex])
        } else if repeatMode == .all {
            currentIndex = queue.count - 1
            loadAndPlay(queue[currentIndex])
        } else {
            seek(to: 0)
        }
    }

    private func updateNowPlayingInfo() {
        guard let track = currentTrack else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artistLine,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let album = track.album?.name { info[MPMediaItemPropertyAlbumTitle] = album }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
    }
}
