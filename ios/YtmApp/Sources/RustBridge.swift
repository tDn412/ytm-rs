import Foundation
import YtmIos

struct YtmLink: Codable, Hashable {
    let name: String
    let id: String?
}

struct YtmThumb: Codable, Hashable {
    let url: String
    let width: UInt32
    let height: UInt32
}

struct YtmTrack: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let artists: [YtmLink]
    let album: YtmLink?
    let duration: UInt32?
    let thumbs: [YtmThumb]

    var artistLine: String {
        let names = artists.map(\.name).joined(separator: ", ")
        return names.isEmpty ? "Unknown Artist" : names
    }

    var bestThumbURL: URL? {
        let sorted = thumbs.sorted { $0.width > $1.width }
        guard let urlStr = sorted.first?.url else { return nil }
        return URL(string: urlStr)
    }
}

struct YtmCard: Codable, Identifiable, Hashable {
    var id: String { browse_id ?? video_id ?? title }
    let title: String
    let subtitle: String
    let browse_id: String?
    let video_id: String?
    let thumb_url: String?
}

struct YtmShelf: Codable, Identifiable {
    var id: String { title }
    let title: String
    let tracks: [YtmTrack]
    let cards: [YtmCard]
}

struct YtmHome: Codable {
    let shelves: [YtmShelf]
    let continuation: String?
}

struct YtmCollection: Codable, Identifiable {
    let id: String
    let is_album: Bool
    let title: String
    let subtitle: String
    let thumb_url: String?
    let tracks: [YtmTrack]
}

struct YtmStream: Codable {
    let url: String
    let is_local: Bool
    let duration_ms: UInt64
    let loudness_db: Float?
}

struct YtmDownloadItem: Codable, Identifiable {
    var id: String { track.id }
    let track: YtmTrack
    let path: String
}

struct YtmLyricsLine: Codable, Identifiable {
    var id: String { "\(start_ms ?? 0)-\(text)" }
    let start_ms: UInt64?
    let text: String
}

struct YtmLyrics: Codable {
    let synced: Bool
    let lines: [YtmLyricsLine]
}

struct YtmLibrary: Codable {
    let playlists: [YtmCard]
    let albums: [YtmCard]
}

private struct RustResp<T: Decodable>: Decodable {
    let ok: Bool
    let data: T?
    let error: String?
}

enum RustError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let m) = self { return m }
        return nil
    }
}

final class RustBridge {
    static let shared = RustBridge()
    private var initialized = false

    func ensureInit() throws {
        if initialized { return }
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ytm-rs", isDirectory: true)
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Downloads", isDirectory: true)
        try fm.createDirectory(at: appSupport, withIntermediateDirectories: true)
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)

        let _: Bool = try call {
            ytm_init(appSupport.path, docs.path)
        }
        initialized = true
    }

    private func call<T: Decodable>(_ block: () -> UnsafeMutablePointer<CChar>?) throws -> T {
        guard let ptr = block() else {
            throw RustError.message("Null response from Rust core")
        }
        defer { ytm_free_string(ptr) }
        let json = String(cString: ptr)
        guard let data = json.data(using: .utf8) else {
            throw RustError.message("Invalid UTF-8 from Rust core")
        }
        let decoded = try JSONDecoder().decode(RustResp<T>.self, from: data)
        if decoded.ok, let payload = decoded.data {
            return payload
        }
        throw RustError.message(decoded.error ?? "Unknown Rust error")
    }

    func home(params: String? = nil) async throws -> YtmHome {
        try ensureInit()
        return try await Task.detached(priority: .userInitiated) {
            try self.call { ytm_home(params) }
        }.value
    }

    func search(query: String) async throws -> [YtmTrack] {
        try ensureInit()
        return try await Task.detached(priority: .userInitiated) {
            try self.call { ytm_search(query) }
        }.value
    }

    func library() async throws -> YtmLibrary {
        try ensureInit()
        return try await Task.detached(priority: .userInitiated) {
            try self.call { ytm_library() }
        }.value
    }

    func collection(browseId: String) async throws -> YtmCollection {
        try ensureInit()
        return try await Task.detached(priority: .userInitiated) {
            try self.call { ytm_collection(browseId) }
        }.value
    }

    func resolveStream(videoId: String) async throws -> YtmStream {
        try ensureInit()
        return try await Task.detached(priority: .userInitiated) {
            try self.call { ytm_resolve_stream(videoId) }
        }.value
    }

    func resolveRecoveryStream(videoId: String) async throws -> YtmStream {
        try ensureInit()
        return try await Task.detached(priority: .userInitiated) {
            try self.call { ytm_resolve_recovery_stream(videoId) }
        }.value
    }

    func downloadSong(_ track: YtmTrack) async throws -> String {
        try ensureInit()
        let data = try JSONEncoder().encode(track)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        return try await Task.detached(priority: .utility) {
            try self.call { ytm_download_song(json) }
        }.value
    }

    func listDownloads() async throws -> [YtmDownloadItem] {
        try ensureInit()
        return try await Task.detached(priority: .userInitiated) {
            try self.call { ytm_list_downloads() }
        }.value
    }

    func deleteDownload(videoId: String) async throws {
        try ensureInit()
        let _: Bool = try await Task.detached(priority: .userInitiated) {
            try self.call { ytm_delete_download(videoId) }
        }.value
    }

    func isDownloaded(videoId: String) -> Bool {
        (try? ensureInit()) != nil && ytm_is_downloaded(videoId)
    }

    func lyrics(for track: YtmTrack, durationMs: UInt64) async throws -> YtmLyrics {
        try ensureInit()
        let artist = track.artistLine
        let album = track.album?.name ?? ""
        return try await Task.detached(priority: .utility) {
            try self.call { ytm_lyrics(track.id, track.title, artist, album, durationMs) }
        }.value
    }

    func setCookies(_ cookieHeader: String) async throws {
        try ensureInit()
        let _: Bool = try await Task.detached(priority: .userInitiated) {
            try self.call { ytm_set_cookies(cookieHeader) }
        }.value
    }

    func isSignedIn() -> Bool {
        (try? ensureInit()) != nil && ytm_is_signed_in()
    }

    func signOut() async throws {
        try ensureInit()
        let _: Bool = try await Task.detached(priority: .userInitiated) {
            try self.call { ytm_sign_out() }
        }.value
    }
}
