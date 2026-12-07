import SwiftUI
import WebKit

@MainActor
final class AppState: ObservableObject {
    @Published var downloads: [YtmDownloadItem] = []
    @Published var downloadingIds: Set<String> = []
    @Published var downloadedIds: Set<String> = []
    @Published var signedIn: Bool = false

    init() {
        refreshDownloads()
        signedIn = RustBridge.shared.isSignedIn()
    }

    func refreshDownloads() {
        Task {
            if let items = try? await RustBridge.shared.listDownloads() {
                self.downloads = items
                self.downloadedIds = Set(items.map(\.track.id))
            }
        }
    }

    func download(_ track: YtmTrack) {
        guard !downloadingIds.contains(track.id), !downloadedIds.contains(track.id) else { return }
        downloadingIds.insert(track.id)
        Task {
            defer { self.downloadingIds.remove(track.id) }
            do {
                _ = try await RustBridge.shared.downloadSong(track)
                self.downloadedIds.insert(track.id)
                self.refreshDownloads()
            } catch {
                AudioPlayer.shared.errorMessage = "Download failed: \(error.localizedDescription)"
            }
        }
    }

    @Published var batchProgress: String?

    /// Downloads every song in `tracks` that isn't saved yet, three at a time.
    func downloadAll(_ tracks: [YtmTrack]) {
        guard batchProgress == nil else { return }
        var seen = Set<String>()
        let todo = tracks.filter { !downloadedIds.contains($0.id) && !downloadingIds.contains($0.id) && seen.insert($0.id).inserted }
        guard !todo.isEmpty else { return }
        downloadingIds.formUnion(todo.map(\.id))
        let total = todo.count
        batchProgress = "Downloading 0/\(total)"
        Task {
            var done = 0
            var failed = 0
            await withTaskGroup(of: (String, Bool).self) { group in
                var next = 0
                while next < min(3, todo.count) {
                    let track = todo[next]
                    next += 1
                    downloadingIds.insert(track.id)
                    group.addTask { (track.id, (try? await RustBridge.shared.downloadSong(track)) != nil) }
                }
                for await (id, ok) in group {
                    downloadingIds.remove(id)
                    done += 1
                    if ok { downloadedIds.insert(id) } else { failed += 1 }
                    batchProgress = "Downloading \(done)/\(total)"
                    refreshDownloads()
                    if next < todo.count {
                        let track = todo[next]
                        next += 1
                        downloadingIds.insert(track.id)
                        group.addTask { (track.id, (try? await RustBridge.shared.downloadSong(track)) != nil) }
                    }
                }
            }
            batchProgress = nil
            if failed > 0 {
                AudioPlayer.shared.errorMessage = "\(failed) of \(total) downloads failed"
            }
        }
    }

    func deleteDownload(videoId: String) {
        Task {
            do {
                try await RustBridge.shared.deleteDownload(videoId: videoId)
                self.refreshDownloads()
            } catch {
                AudioPlayer.shared.errorMessage = "Delete failed: \(error.localizedDescription)"
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var appState = AppState()
    @StateObject private var player = AudioPlayer.shared
    @State private var showNowPlaying = false
    @State private var showLogin = false

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView {
                HomeView(showLogin: $showLogin)
                    .tabItem { Label("Home", systemImage: "house.fill") }

                SearchView()
                    .tabItem { Label("Search", systemImage: "magnifyingglass") }

                LibraryView(showLogin: $showLogin)
                    .tabItem { Label("Library", systemImage: "music.note.list") }

                OfflineView()
                    .tabItem { Label("Offline", systemImage: "arrow.down.circle.fill") }
            }
            .environmentObject(appState)

            if let track = player.currentTrack {
                MiniPlayerBar(track: track)
                    .padding(.bottom, 49)
                    .onTapGesture { showNowPlaying = true }
            }
        }
        .sheet(isPresented: $showNowPlaying) {
            NowPlayingView()
                .environmentObject(appState)
        }
        .sheet(isPresented: $showLogin) {
            GoogleLoginSheet(onSignedIn: {
                appState.signedIn = true
                showLogin = false
            })
        }
        .alert("Unable to complete action", isPresented: Binding(
            get: { player.errorMessage != nil },
            set: { if !$0 { player.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { player.errorMessage = nil }
        } message: {
            Text(player.errorMessage ?? "Please try again.")
        }
        .preferredColorScheme(.dark)
    }
}

struct HomeView: View {
    @EnvironmentObject var appState: AppState
    @Binding var showLogin: Bool
    @State private var shelves: [YtmShelf] = []
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if loading && shelves.isEmpty {
                    ProgressView("Loading YouTube Music...")
                } else if let error, shelves.isEmpty {
                    VStack(spacing: 12) {
                        Text("Offline or unavailable").font(.headline)
                        Text(error).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("Retry") { load() }
                    }
                    .padding()
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            ForEach(shelves) { shelf in
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(shelf.title)
                                        .font(.title3.bold())
                                        .padding(.horizontal)

                                    if !shelf.tracks.isEmpty {
                                        ForEach(shelf.tracks) { track in
                                            TrackRow(track: track, queue: shelf.tracks)
                                                .padding(.horizontal)
                                        }
                                    }

                                    if !shelf.cards.isEmpty {
                                        ScrollView(.horizontal, showsIndicators: false) {
                                            HStack(spacing: 12) {
                                                ForEach(shelf.cards) { card in
                                                    if let browseId = card.browse_id {
                                                        NavigationLink(destination: CollectionView(browseId: browseId).environmentObject(appState)) {
                                                            CardTile(card: card)
                                                        }
                                                        .buttonStyle(.plain)
                                                    } else if let vid = card.video_id {
                                                        CardTile(card: card)
                                                            .onTapGesture {
                                                                let t = YtmTrack(
                                                                    id: vid,
                                                                    title: card.title,
                                                                    artists: [YtmLink(name: card.subtitle, id: nil)],
                                                                    album: nil,
                                                                    duration: nil,
                                                                    thumbs: card.thumb_url.map { [YtmThumb(url: $0, width: 300, height: 300)] } ?? []
                                                                )
                                                                AudioPlayer.shared.play(track: t)
                                                            }
                                                    }
                                                }
                                            }
                                            .padding(.horizontal)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.bottom, 80)
                    }
                    .refreshable { load() }
                }
            }
            .navigationTitle("ytm-rs")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if appState.signedIn {
                        Button("Sign Out") {
                            Task {
                                try? await RustBridge.shared.signOut()
                                appState.signedIn = false
                                load()
                            }
                        }
                    } else {
                        Button("Sign In") { showLogin = true }
                    }
                }
            }
            .onAppear {
                if shelves.isEmpty { load() }
            }
        }
    }

    private func load() {
        loading = true
        error = nil
        Task {
            do {
                let home = try await RustBridge.shared.home()
                self.shelves = home.shelves
            } catch {
                self.error = error.localizedDescription
            }
            self.loading = false
        }
    }
}

struct SearchView: View {
    @EnvironmentObject var appState: AppState
    @State private var query = ""
    @State private var results: [YtmTrack] = []
    @State private var loading = false

    var body: some View {
        NavigationStack {
            List {
                if loading {
                    ProgressView()
                }
                ForEach(results) { track in
                    TrackRow(track: track, queue: results)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Search")
            .searchable(text: $query, prompt: "Songs, artists...")
            .onSubmit(of: .search) { runSearch() }
            .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 64) }
        }
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        loading = true
        Task {
            results = (try? await RustBridge.shared.search(query: q)) ?? []
            loading = false
        }
    }
}

struct OfflineView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        NavigationStack {
            List {
                if appState.downloads.isEmpty {
                    ContentUnavailableView(
                        "No Offline Songs",
                        systemImage: "arrow.down.circle",
                        description: Text("Tap the download icon on any song to save it for offline playback.")
                    )
                } else {
                    ForEach(appState.downloads) { item in
                        TrackRow(track: item.track, queue: appState.downloads.map(\.track))
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    appState.deleteDownload(videoId: item.track.id)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Offline (\(appState.downloads.count))")
            .toolbar {
                if !appState.downloads.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Play All") {
                            let tracks = appState.downloads.map(\.track)
                            if let first = tracks.first {
                                AudioPlayer.shared.play(track: first, in: tracks)
                            }
                        }
                    }
                }
            }
            .onAppear { appState.refreshDownloads() }
            .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 64) }
        }
    }
}

struct LibraryView: View {
    @EnvironmentObject var appState: AppState
    @Binding var showLogin: Bool
    @State private var library: YtmLibrary?
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if !appState.signedIn {
                    VStack(spacing: 12) {
                        Text("Sign in to see your liked songs and playlists")
                            .foregroundStyle(.secondary)
                        Button("Sign In") { showLogin = true }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } else {
                    NavigationLink {
                        CollectionView(browseId: "LM").environmentObject(appState)
                    } label: {
                        Label("Liked songs", systemImage: "heart.fill")
                    }
                    if let err = error {
                        Text(err).font(.caption).foregroundStyle(.red)
                        Button("Retry") { load() }
                    }
                    if let lib = library {
                        if !lib.playlists.isEmpty {
                            Section("Playlists") {
                                ForEach(lib.playlists) { card in cardLink(card) }
                            }
                        }
                        if !lib.albums.isEmpty {
                            Section("Albums") {
                                ForEach(lib.albums) { card in cardLink(card) }
                            }
                        }
                    } else if loading {
                        ProgressView()
                    }
                }
            }
            .navigationTitle("Library")
            .onAppear { if appState.signedIn && library == nil { load() } }
            .onChange(of: appState.signedIn) { _, now in
                library = nil
                if now { load() }
            }
            .refreshable { load() }
            .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 64) }
        }
    }

    @ViewBuilder
    private func cardLink(_ card: YtmCard) -> some View {
        if let id = card.browse_id {
            NavigationLink {
                CollectionView(browseId: id).environmentObject(appState)
            } label: {
                HStack(spacing: 12) {
                    AsyncImage(url: card.thumb_url.flatMap(URL.init(string:))) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
                        Color.gray.opacity(0.25)
                    }
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.title).lineLimit(1)
                        Text(card.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
    }

    private func load() {
        loading = true
        error = nil
        Task {
            do {
                library = try await RustBridge.shared.library()
            } catch {
                self.error = error.localizedDescription
            }
            loading = false
        }
    }
}

struct CollectionView: View {
    @EnvironmentObject var appState: AppState
    let browseId: String
    @State private var collection: YtmCollection?
    @State private var loading = true
    @State private var loadError: String?

    var body: some View {
        List {
            if let col = collection {
                Section {
                    HStack(spacing: 14) {
                        if let urlStr = col.thumb_url, let url = URL(string: urlStr) {
                            AsyncImage(url: url) { img in
                                img.resizable().scaledToFill()
                            } placeholder: {
                                Color.gray.opacity(0.3)
                            }
                            .frame(width: 84, height: 84)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(col.title).font(.headline)
                            Text(col.subtitle).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    if let first = col.tracks.first {
                        HStack(spacing: 10) {
                            Button {
                                AudioPlayer.shared.isShuffling = false
                                AudioPlayer.shared.play(track: first, in: col.tracks)
                            } label: {
                                Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)

                            Button {
                                AudioPlayer.shared.playShuffled(col.tracks)
                            } label: {
                                Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .tint(.red)

                            Button {
                                appState.downloadAll(col.tracks)
                            } label: {
                                if let p = appState.batchProgress {
                                    Text(p).font(.caption)
                                } else {
                                    Label("Save all", systemImage: "arrow.down.circle")
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(appState.batchProgress != nil)
                        }
                    }
                }
                ForEach(col.tracks) { track in
                    TrackRow(track: track, queue: col.tracks)
                }
            } else if let err = loadError {
                Text(err).font(.caption).foregroundStyle(.red)
            } else if loading {
                ProgressView()
            }
        }
        .listStyle(.plain)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            Task {
                do {
                    collection = try await RustBridge.shared.collection(browseId: browseId)
                } catch {
                    loadError = error.localizedDescription
                }
                loading = false
            }
        }
        .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 64) }
    }
}

struct TrackRow: View {
    @EnvironmentObject var appState: AppState
    let track: YtmTrack
    let queue: [YtmTrack]

    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: track.bestThumbURL) { img in
                img.resizable().scaledToFill()
            } placeholder: {
                Color.gray.opacity(0.25)
            }
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.body)
                    .lineLimit(1)
                Text(track.artistLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if appState.downloadingIds.contains(track.id) {
                ProgressView()
                    .frame(width: 28, height: 28)
            } else if appState.downloadedIds.contains(track.id) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Button {
                    appState.download(track)
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            AudioPlayer.shared.play(track: track, in: queue)
        }
    }
}

struct CardTile: View {
    let card: YtmCard

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AsyncImage(url: card.thumb_url.flatMap(URL.init(string:))) { img in
                img.resizable().scaledToFill()
            } placeholder: {
                Color.gray.opacity(0.25)
            }
            .frame(width: 140, height: 140)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Text(card.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .frame(width: 140, alignment: .leading)

            Text(card.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 140, alignment: .leading)
        }
    }
}

struct MiniPlayerBar: View {
    @ObservedObject var player = AudioPlayer.shared
    let track: YtmTrack

    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: track.bestThumbURL) { img in
                img.resizable().scaledToFill()
            } placeholder: {
                Color.gray.opacity(0.3)
            }
            .frame(width: 42, height: 42)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                HStack(spacing: 4) {
                    if player.isLocalPlayback {
                        Image(systemName: "arrow.down.circle.fill").font(.caption2).foregroundStyle(.green)
                    }
                    Text(player.playbackStatus ?? track.artistLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }

            Spacer()

            if player.isLoading { ProgressView().controlSize(.small) }
            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.playRequested ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.playRequested ? "Pause" : "Play")

            Button {
                player.previous()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.body)
                    .padding(6)
            }
            .buttonStyle(.plain)

            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.body)
                    .padding(6)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }
}

struct NowPlayingView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var player = AudioPlayer.shared
    @State private var showLyrics = false
    @State private var isScrubbing = false
    @State private var scrubTime: Double = 0

    var body: some View {
        VStack(spacing: 18) {
            Capsule()
                .fill(Color.secondary.opacity(0.4))
                .frame(width: 36, height: 5)
                .padding(.top, 10)

            if let track = player.currentTrack {
                if showLyrics, let lyr = player.lyrics, !lyr.lines.isEmpty {
                    let active = activeIndex(in: lyr)
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 14) {
                                ForEach(Array(lyr.lines.enumerated()), id: \.offset) { i, line in
                                    Text(line.text)
                                        .font(i == active ? .title3.bold() : .body)
                                        .foregroundStyle(i == active ? .white : .secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            if lyr.synced, let ms = line.start_ms {
                                                player.seek(to: Double(ms) / 1000.0)
                                            }
                                        }
                                        .id(i)
                                }
                            }
                            .padding()
                        }
                        .onChange(of: active) { _, new in
                            guard let new else { return }
                            withAnimation(.easeInOut(duration: 0.35)) {
                                proxy.scrollTo(new, anchor: .center)
                            }
                        }
                    }
                    .frame(maxHeight: 320)
                } else {
                    AsyncImage(url: track.bestThumbURL) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
                        Color.gray.opacity(0.25)
                    }
                    .frame(width: 280, height: 280)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .shadow(radius: 16)
                }

                VStack(spacing: 4) {
                    Text(track.title).font(.title2.bold()).lineLimit(2).multilineTextAlignment(.center)
                    Text(track.artistLine).font(.body).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.horizontal)

                if let err = player.errorMessage {
                    Text(err).font(.caption).foregroundStyle(.red).padding(.horizontal)
                }

                if let status = player.playbackStatus {
                    HStack(spacing: 8) {
                        if player.isLoading { ProgressView().controlSize(.small) }
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }

                VStack(spacing: 4) {
                    Slider(
                        value: Binding(
                            get: { min(max(isScrubbing ? scrubTime : player.currentTime, 0), max(player.duration, 1)) },
                            set: { scrubTime = $0 }
                        ),
                        in: 0...max(player.duration, 1),
                        onEditingChanged: { editing in
                            if editing { scrubTime = player.currentTime }
                            isScrubbing = editing
                            if !editing { player.seek(to: scrubTime) }
                        }
                    )
                    .tint(.red)
                    .disabled(player.isLoading || player.duration <= 0)
                    .accessibilityLabel("Playback position")
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: player.seek(to: player.currentTime + 10)
                        case .decrement: player.seek(to: player.currentTime - 10)
                        @unknown default: break
                        }
                    }
                    .onChange(of: player.currentTrack?.id) { _, _ in
                        isScrubbing = false
                        scrubTime = 0
                    }

                    HStack {
                        Text(formatTime(isScrubbing ? scrubTime : player.currentTime)).font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        Text(formatTime(player.duration)).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 24)

                HStack(spacing: 42) {
                    Button { player.previous() } label: {
                        Image(systemName: "backward.fill").font(.title)
                    }
                    Button { player.togglePlayPause() } label: {
                        Image(systemName: player.playRequested ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 62))
                    }
                    Button { player.next() } label: {
                        Image(systemName: "forward.fill").font(.title)
                    }
                }
                .foregroundStyle(.primary)

                HStack(spacing: 24) {
                    Button {
                        player.cycleRepeatMode()
                    } label: {
                        Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                            .frame(width: 44, height: 44)
                    }
                    .tint(player.repeatMode == .off ? .secondary : .red)
                    .accessibilityLabel(player.repeatMode == .off ? "Repeat off" : (player.repeatMode == .one ? "Repeat one" : "Repeat all"))

                    Button {
                        player.toggleShuffle()
                    } label: {
                        Label("Shuffle", systemImage: "shuffle")
                    }
                    .tint(player.isShuffling ? .red : .secondary)

                    Button {
                        showLyrics.toggle()
                    } label: {
                        Label("Lyrics", systemImage: showLyrics ? "quote.bubble.fill" : "quote.bubble")
                    }
                    .tint(showLyrics ? .red : .secondary)

                    if appState.downloadedIds.contains(track.id) {
                        Label("Offline Ready", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else if appState.downloadingIds.contains(track.id) {
                        ProgressView()
                    } else {
                        Button {
                            appState.download(track)
                        } label: {
                            Label("Download", systemImage: "arrow.down.circle")
                        }
                    }
                }
                .font(.subheadline)
                .labelStyle(.iconOnly)
                .padding(.top, 8)
            }

            Spacer()
        }
    }

    /// The line being sung: the last one that has started. Nil for lyrics without timing.
    private func activeIndex(in lyr: YtmLyrics) -> Int? {
        PlayerLogic.activeIndex(
            starts: lyr.lines.map(\.start_ms),
            synced: lyr.synced,
            nowMs: UInt64(max(player.currentTime, 0) * 1000)
        )
    }

    private func formatTime(_ sec: Double) -> String {
        let s = max(0, Int(sec))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct GoogleLoginSheet: View {
    let onSignedIn: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            WebViewWrapper(onCookiesCaptured: { cookie in
                Task {
                    try? await RustBridge.shared.setCookies(cookie)
                    onSignedIn()
                }
            })
            .navigationTitle("Sign in to YouTube Music")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

struct WebViewWrapper: UIViewRepresentable {
    let onCookiesCaptured: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCookiesCaptured: onCookiesCaptured) }

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView()
        web.navigationDelegate = context.coordinator
        if let url = URL(string: "https://music.youtube.com") {
            web.load(URLRequest(url: url))
        }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onCookiesCaptured: (String) -> Void
        private var done = false

        init(onCookiesCaptured: @escaping (String) -> Void) {
            self.onCookiesCaptured = onCookiesCaptured
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !done else { return }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                let ytCookies = cookies.filter { $0.domain.contains("youtube.com") }
                let hasAuth = ytCookies.contains { $0.name == "SAPISID" || $0.name == "__Secure-3PAPISID" }
                if hasAuth {
                    self.done = true
                    let header = ytCookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                    self.onCookiesCaptured(header)
                }
            }
        }
    }
}
