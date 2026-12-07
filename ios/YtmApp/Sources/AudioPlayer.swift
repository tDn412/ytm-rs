import AVFoundation
import Foundation
import MediaPlayer
import Combine

@MainActor
final class AudioPlayer: ObservableObject {
    static let shared = AudioPlayer()

    @Published var currentTrack: YtmTrack?
    @Published var queue: [YtmTrack] = []
    @Published var currentIndex: Int = 0
    @Published var isPlaying: Bool = false
    @Published var isLoading: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var isLocalPlayback: Bool = false
    @Published var lyrics: YtmLyrics?
    @Published var errorMessage: String?
    @Published var isShuffling: Bool = false
    /// The queue in its original order, to go back to when shuffle is switched off.
    private var orderedQueue: [YtmTrack] = []
    /// Streams resolved ahead of time (the next song), so skipping starts at once.
    private var prefetched: [String: (stream: YtmStream, at: Date)] = [:]

    private var loadGeneration = UUID()
    private var wantsPlayback = false
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?

    private init() {
        setupAudioSession()
        setupRemoteCommands()
    }

    private func setupAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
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
            guard let ev = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(to: ev.positionTime) }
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

    /// Plays `list` in random order.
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

    private func loadAndPlay(_ track: YtmTrack) {
        let generation = UUID()
        loadGeneration = generation
        wantsPlayback = true
        player?.pause()
        if let obs = timeObserver {
            player?.removeTimeObserver(obs)
            timeObserver = nil
        }
        if let obs = endObserver {
            NotificationCenter.default.removeObserver(obs)
            endObserver = nil
        }
        player = nil
        isPlaying = false
        isLocalPlayback = false
        currentTrack = track
        isLoading = true
        errorMessage = nil
        lyrics = nil
        currentTime = 0
        duration = Double(track.duration ?? 0)

        Task {
            do {
                let stream = try await resolve(track.id)
                guard loadGeneration == generation else { return }
                guard let url = URL(string: stream.url) else {
                    throw RustError.message("Invalid stream URL")
                }
                isLocalPlayback = stream.is_local
                if stream.duration_ms > 0 {
                    duration = Double(stream.duration_ms) / 1000.0
                }
                guard currentTrack?.id == track.id else { return }
                startAVPlayer(url: url, track: track)
                fetchLyrics(for: track, durationMs: stream.duration_ms)
                prefetchNext()
            } catch {
                guard loadGeneration == generation else { return }
                isLoading = false
                isPlaying = false
                errorMessage = error.localizedDescription
            }
        }
    }

    /// A prefetched stream when there's a fresh one (stream URLs last hours; 30 min is
    /// well inside that), else resolved now.
    private func resolve(_ id: String) async throws -> YtmStream {
        if let p = prefetched.removeValue(forKey: id), Date().timeIntervalSince(p.at) < 30 * 60 {
            return p.stream
        }
        return try await RustBridge.shared.resolveStream(videoId: id)
    }

    /// Resolves the song after this one in the background.
    private func prefetchNext() {
        guard let n = PlayerLogic.nextIndex(after: currentIndex, count: queue.count) else { return }
        let id = queue[n].id
        guard prefetched[id] == nil else { return }
        Task {
            if let s = try? await RustBridge.shared.resolveStream(videoId: id), !s.is_local {
                prefetched[id] = (s, Date())
            }
        }
    }

    private func startAVPlayer(url: URL, track: YtmTrack) {
        if let obs = timeObserver {
            player?.removeTimeObserver(obs)
            timeObserver = nil
        }
        if let endObs = endObserver {
            NotificationCenter.default.removeObserver(endObs)
            endObserver = nil
        }

        let item = AVPlayerItem(url: url)
        let av = AVPlayer(playerItem: item)
        self.player = av

        timeObserver = av.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self, self.player === av, !self.isLoading else { return }
            self.currentTime = time.seconds.isFinite ? time.seconds : 0
            if let itemDur = av.currentItem?.duration.seconds, itemDur.isFinite && itemDur > 0 {
                self.duration = itemDur
            }
            self.updateNowPlayingInfo()
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.next() }
        }

        if wantsPlayback { av.play() }
        isPlaying = wantsPlayback
        isLoading = false
        updateNowPlayingInfo()
    }

    private func fetchLyrics(for track: YtmTrack, durationMs: UInt64) {
        Task {
            if let lyr = try? await RustBridge.shared.lyrics(for: track, durationMs: durationMs) {
                if currentTrack?.id == track.id {
                    self.lyrics = lyr
                }
            }
        }
    }

    func togglePlayPause() {
        if isPlaying { pause() } else { resume() }
    }

    func pause() {
        wantsPlayback = false
        player?.pause()
        isPlaying = false
        updateNowPlayingInfo()
    }

    func resume() {
        wantsPlayback = true
        guard !isLoading, player != nil else { return }
        player?.play()
        isPlaying = true
        updateNowPlayingInfo()
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite, !isLoading, duration > 0 else { return }
        let seconds = min(max(0, seconds), duration)
        let cm = CMTime(seconds: seconds, preferredTimescale: 600)
        player?.seek(to: cm)
        currentTime = seconds
        updateNowPlayingInfo()
    }

    func next() {
        guard !queue.isEmpty else { return }
        if let n = PlayerLogic.nextIndex(after: currentIndex, count: queue.count) {
            currentIndex = n
            loadAndPlay(queue[currentIndex])
        } else {
            pause()
        }
    }

    func previous() {
        guard !queue.isEmpty else { return }
        if currentTime > 3 {
            seek(to: 0)
            return
        }
        if currentIndex > 0 {
            currentIndex -= 1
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
        if let album = track.album?.name {
            info[MPMediaItemPropertyAlbumTitle] = album
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
