import SwiftUI
import AVFoundation
import MediaPlayer
import UIKit

let sonoraAccent = Color(red: 250/255, green: 45/255, blue: 72/255)

struct Track: Identifiable, Codable, Hashable {
    var id: String
    var title: String
    var artist: String
    var album: String = ""
    var artwork: String = ""
    var streamURL: String = ""
    var duration: Double = 0
    var source: String = "Preview"   // Preview, Full, Local, Downloaded, Spotify
    var localFile: String = ""       // filename inside Documents
    var genre: String = ""
    var isFull: Bool { source == "Full" || source == "Local" || source == "Downloaded" }
    var playableURL: URL? {
        if !localFile.isEmpty {
            return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(localFile)
        }
        return URL(string: streamURL)
    }
}

struct Playlist: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var name: String
    var tracks: [Track] = []
    var cover: String = ""
    var spotifyURL: String = ""
}

struct AlbumItem: Identifiable, Hashable {
    var id: String; var title: String; var artist: String; var artwork: String; var genre: String = ""
}
struct ArtistItem: Identifiable, Hashable {
    var id: String; var name: String; var genre: String = ""
}

@MainActor
final class LibraryStore: ObservableObject {
    @Published var playlists: [Playlist] = []
    @Published var favorites: [Track] = []
    @Published var recents: [Track] = []
    @Published var downloads: [Track] = []
    @Published var localTracks: [Track] = []
    @Published var searchHistory: [String] = []
    @AppStorage("spotifyClientID") var spotifyClientID: String = ""
    @AppStorage("spotifyClientSecret") var spotifyClientSecret: String = ""
    @AppStorage("appearance") var appearance: Int = 0 // 0 system 1 light 2 dark

    private var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("sonora-library.json")
    }
    private struct Saved: Codable {
        var playlists: [Playlist]; var favorites: [Track]; var recents: [Track]
        var downloads: [Track]; var localTracks: [Track]; var searchHistory: [String]
    }
    init() { load() }
    func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let s = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        playlists = s.playlists; favorites = s.favorites; recents = s.recents
        downloads = s.downloads; localTracks = s.localTracks; searchHistory = s.searchHistory
    }
    func save() {
        let s = Saved(playlists: playlists, favorites: favorites, recents: recents,
                      downloads: downloads, localTracks: localTracks, searchHistory: searchHistory)
        if let data = try? JSONEncoder().encode(s) { try? data.write(to: fileURL) }
    }
    func isFavorite(_ t: Track) -> Bool { favorites.contains { $0.id == t.id } }
    func toggleFavorite(_ t: Track) {
        if isFavorite(t) { favorites.removeAll { $0.id == t.id } } else { favorites.insert(t, at: 0) }
        save()
    }
    func addRecent(_ t: Track) {
        recents.removeAll { $0.id == t.id }; recents.insert(t, at: 0)
        recents = Array(recents.prefix(30)); save()
    }
    func addSearch(_ q: String) {
        let q = q.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        searchHistory.removeAll { $0.lowercased() == q.lowercased() }
        searchHistory.insert(q, at: 0); searchHistory = Array(searchHistory.prefix(12)); save()
    }
    func createPlaylist(name: String) {
        playlists.append(Playlist(name: name.isEmpty ? "New Playlist" : name)); save()
    }
    func add(_ t: Track, to playlistID: String) {
        guard let i = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        if !playlists[i].tracks.contains(where: { $0.id == t.id }) { playlists[i].tracks.append(t) }
        if playlists[i].cover.isEmpty { playlists[i].cover = t.artwork }
        save()
    }
    var allLibraryTracks: [Track] {
        var seen = Set<String>(); var out: [Track] = []
        for t in favorites + downloads + localTracks + playlists.flatMap({ $0.tracks }) {
            if seen.insert(t.id).inserted { out.append(t) }
        }
        return out
    }
    var downloadBytes: Int64 {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return downloads.reduce(0) { sum, t in
            let attrs = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(t.localFile).path)
            return sum + ((attrs?[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }
}

// MARK: - Player

@MainActor
final class PlayerEngine: ObservableObject {
    @Published var current: Track?
    @Published var queue: [Track] = []
    @Published var index: Int = 0
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var shuffle = false
    @Published var repeatMode = 0 // 0 off 1 all 2 one
    @Published var showFull = false
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    var onPlayTrack: ((Track) -> Void)?

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        setupRemote()
    }

    func play(_ track: Track, in list: [Track] = []) {
        queue = list.isEmpty ? [track] : list
        index = queue.firstIndex(where: { $0.id == track.id }) ?? 0
        start(track)
    }
    func start(_ track: Track) {
        guard let url = track.playableURL else { return }
        current = track; currentTime = 0
        duration = track.duration
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        let item = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: item)
        player?.automaticallyWaitsToMinimizeStalling = true
        timeObserver = player?.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] t in
            Task { @MainActor in
                guard let self else { return }
                self.currentTime = t.seconds.isFinite ? t.seconds : 0
                if let d = self.player?.currentItem?.duration.seconds, d.isFinite, d > 0 { self.duration = d }
                self.updateNowPlaying()
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleEnd() }
        }
        player?.play(); isPlaying = true
        onPlayTrack?(track)
        updateNowPlaying()
    }
    func toggle() {
        guard player != nil else { return }
        if isPlaying { player?.pause() } else { player?.play() }
        isPlaying.toggle(); updateNowPlaying()
    }
    func seek(to seconds: Double) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        currentTime = seconds
    }
    func next(manual: Bool = true) {
        guard !queue.isEmpty else { return }
        if shuffle && queue.count > 1 {
            var n = index
            while n == index { n = Int.random(in: 0..<queue.count) }
            index = n
        } else if index + 1 < queue.count {
            index += 1
        } else if repeatMode == 1 || manual {
            index = 0
        } else {
            isPlaying = false; return
        }
        start(queue[index])
    }
    func previous() {
        guard !queue.isEmpty else { return }
        if currentTime > 3 { seek(to: 0); return }
        index = index > 0 ? index - 1 : queue.count - 1
        start(queue[index])
    }
    private func handleEnd() {
        if repeatMode == 2, let current { start(current); return }
        next(manual: false)
    }
    func moveQueue(from: IndexSet, to: Int) {
        let curID = current?.id
        queue.move(fromOffsets: from, toOffset: to)
        if let curID, let i = queue.firstIndex(where: { $0.id == curID }) { index = i }
    }

    private func setupRemote() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in Task { @MainActor in if self?.isPlaying == false { self?.toggle() } }; return .success }
        c.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in if self?.isPlaying == true { self?.toggle() } }; return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.next() }; return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.previous() }; return .success }
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let e = event as? MPChangePlaybackPositionCommandEvent {
                Task { @MainActor in self?.seek(to: e.positionTime) }
            }
            return .success
        }
    }
    private func updateNowPlaying() {
        guard let current else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: current.title,
            MPMediaItemPropertyArtist: current.artist,
            MPMediaItemPropertyAlbumTitle: current.album,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if let url = URL(string: current.artwork), !current.artwork.isEmpty {
            Task.detached {
                if let (data, _) = try? await URLSession.shared.data(from: url),
                   let img = UIImage(data: data) {
                    let art = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                    await MainActor.run {
                        var i = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                        i[MPMediaItemPropertyArtwork] = art
                        MPNowPlayingInfoCenter.default().nowPlayingInfo = i
                    }
                }
            }
        }
    }
}

// MARK: - Catalog services (iTunes previews, Audius full streams, Apple charts, LRCLIB)

enum Catalog {
    static func json(_ urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.setValue("Sonora/1.0", forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: req)
        return data
    }
    static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
    }

    private struct ITunes: Decodable {
        struct R: Decodable {
            var trackId: Int?; var collectionId: Int?; var artistId: Int?
            var trackName: String?; var collectionName: String?; var artistName: String?
            var artworkUrl100: String?; var previewUrl: String?; var trackTimeMillis: Int?
            var primaryGenreName: String?
        }
        var results: [R]
    }
    static func artwork600(_ s: String?) -> String {
        (s ?? "").replacingOccurrences(of: "100x100", with: "600x600")
    }
    static func searchSongs(_ q: String, limit: Int = 25) async -> [Track] {
        guard let data = try? await json("https://itunes.apple.com/search?term=\(enc(q))&media=music&entity=song&limit=\(limit)"),
              let d = try? JSONDecoder().decode(ITunes.self, from: data) else { return [] }
        return d.results.compactMap { r in
            guard let name = r.trackName, let preview = r.previewUrl else { return nil }
            return Track(id: "it-\(r.trackId ?? name.hashValue)", title: name, artist: r.artistName ?? "",
                         album: r.collectionName ?? "", artwork: artwork600(r.artworkUrl100),
                         streamURL: preview, duration: Double(r.trackTimeMillis ?? 30000) / 1000,
                         source: "Preview", genre: r.primaryGenreName ?? "")
        }
    }
    static func searchAlbums(_ q: String) async -> [AlbumItem] {
        guard let data = try? await json("https://itunes.apple.com/search?term=\(enc(q))&media=music&entity=album&limit=20"),
              let d = try? JSONDecoder().decode(ITunes.self, from: data) else { return [] }
        return d.results.compactMap { r in
            guard let name = r.collectionName else { return nil }
            return AlbumItem(id: "al-\(r.collectionId ?? name.hashValue)", title: name,
                             artist: r.artistName ?? "", artwork: artwork600(r.artworkUrl100),
                             genre: r.primaryGenreName ?? "")
        }
    }
    static func searchArtists(_ q: String) async -> [ArtistItem] {
        guard let data = try? await json("https://itunes.apple.com/search?term=\(enc(q))&media=music&entity=musicArtist&limit=20"),
              let d = try? JSONDecoder().decode(ITunes.self, from: data) else { return [] }
        return d.results.compactMap { r in
            guard let name = r.artistName else { return nil }
            return ArtistItem(id: "ar-\(r.artistId ?? name.hashValue)", name: name, genre: r.primaryGenreName ?? "")
        }
    }
    static func albumTracks(collectionID: String) async -> [Track] {
        let id = collectionID.replacingOccurrences(of: "al-", with: "")
        guard let data = try? await json("https://itunes.apple.com/lookup?id=\(id)&entity=song"),
              let d = try? JSONDecoder().decode(ITunes.self, from: data) else { return [] }
        return d.results.compactMap { r in
            guard let name = r.trackName, let preview = r.previewUrl else { return nil }
            return Track(id: "it-\(r.trackId ?? name.hashValue)", title: name, artist: r.artistName ?? "",
                         album: r.collectionName ?? "", artwork: artwork600(r.artworkUrl100),
                         streamURL: preview, duration: Double(r.trackTimeMillis ?? 30000) / 1000,
                         source: "Preview", genre: r.primaryGenreName ?? "")
        }
    }

    private struct Audius: Decodable {
        struct T: Decodable {
            var id: String; var title: String; var duration: Int?; var genre: String?
            var is_downloadable: Bool?
            struct U: Decodable { var name: String }
            var user: U
            struct Art: Decodable {
                var a480: String?
                enum CodingKeys: String, CodingKey { case a480 = "480x480" }
            }
            var artwork: Art?
        }
        var data: [T]
    }
    private static func audiusTracks(_ url: String) async -> [Track] {
        guard let data = try? await json(url),
              let d = try? JSONDecoder().decode(Audius.self, from: data) else { return [] }
        return d.data.map { t in
            Track(id: "au-\(t.id)", title: t.title, artist: t.user.name, album: "Audius",
                  artwork: t.artwork?.a480 ?? "",
                  streamURL: "https://api.audius.co/v1/tracks/\(t.id)/stream?app_name=Sonora",
                  duration: Double(t.duration ?? 0), source: "Full", genre: t.genre ?? "")
        }
    }
    static func searchFull(_ q: String) async -> [Track] {
        await audiusTracks("https://api.audius.co/v1/tracks/search?query=\(enc(q))&app_name=Sonora")
    }
    static func trendingFull() async -> [Track] {
        await audiusTracks("https://api.audius.co/v1/tracks/trending?app_name=Sonora")
    }

    private struct RSS: Decodable {
        struct Feed: Decodable {
            struct R: Decodable {
                var id: String; var name: String; var artistName: String; var artworkUrl100: String?
                struct G: Decodable { var name: String }
                var genres: [G]?
            }
            var results: [R]
        }
        var feed: Feed
    }
    static func topSongs() async -> [Track] {
        guard let data = try? await json("https://rss.marketingtools.apple.com/api/v2/us/music/most-played/25/songs.json"),
              let d = try? JSONDecoder().decode(RSS.self, from: data) else { return [] }
        // Chart entries carry no preview; match each to iTunes for a playable preview.
        var out: [Track] = []
        for r in d.feed.results.prefix(15) {
            let matches = await searchSongs("\(r.name) \(r.artistName)", limit: 1)
            if var m = matches.first {
                if m.artwork.isEmpty { m.artwork = artwork600(r.artworkUrl100) }
                out.append(m)
            } else {
                out.append(Track(id: "rss-\(r.id)", title: r.name, artist: r.artistName,
                                 artwork: artwork600(r.artworkUrl100), source: "Preview",
                                 genre: r.genres?.first?.name ?? ""))
            }
        }
        return out
    }
    static func topAlbums() async -> [AlbumItem] {
        guard let data = try? await json("https://rss.marketingtools.apple.com/api/v2/us/music/most-played/25/albums.json"),
              let d = try? JSONDecoder().decode(RSS.self, from: data) else { return [] }
        return d.feed.results.map {
            AlbumItem(id: "al-\($0.id)", title: $0.name, artist: $0.artistName,
                      artwork: artwork600($0.artworkUrl100), genre: $0.genres?.first?.name ?? "")
        }
    }
}

// MARK: - Lyrics (LRCLIB)

struct LyricLine: Identifiable { var id = UUID(); var time: Double; var text: String }

enum LyricsService {
    static func fetch(_ track: Track) async -> [LyricLine] {
        struct Resp: Decodable { var syncedLyrics: String?; var plainLyrics: String? }
        let url = "https://lrclib.net/api/get?artist_name=\(Catalog.enc(track.artist))&track_name=\(Catalog.enc(track.title))&album_name=\(Catalog.enc(track.album))"
        if let data = try? await Catalog.json(url),
           let r = try? JSONDecoder().decode(Resp.self, from: data) {
            if let synced = r.syncedLyrics, !synced.isEmpty { return parse(synced) }
            if let plain = r.plainLyrics, !plain.isEmpty {
                return plain.split(separator: "\n").map { LyricLine(time: -1, text: String($0)) }
            }
        }
        // Fallback search
        let surl = "https://lrclib.net/api/search?track_name=\(Catalog.enc(track.title))&artist_name=\(Catalog.enc(track.artist))"
        if let data = try? await Catalog.json(surl),
           let arr = try? JSONDecoder().decode([Resp].self, from: data), let r = arr.first {
            if let synced = r.syncedLyrics, !synced.isEmpty { return parse(synced) }
            if let plain = r.plainLyrics, !plain.isEmpty {
                return plain.split(separator: "\n").map { LyricLine(time: -1, text: String($0)) }
            }
        }
        return []
    }
    static func parse(_ lrc: String) -> [LyricLine] {
        var out: [LyricLine] = []
        for line in lrc.split(separator: "\n") {
            let s = String(line)
            guard s.hasPrefix("["), let close = s.firstIndex(of: "]") else { continue }
            let stamp = String(s[s.index(after: s.startIndex)..<close])
            let parts = stamp.split(separator: ":")
            guard parts.count == 2, let m = Double(parts[0]), let sec = Double(parts[1]) else { continue }
            let text = String(s[s.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            out.append(LyricLine(time: m * 60 + sec, text: text.isEmpty ? "♪" : text))
        }
        return out.sorted { $0.time < $1.time }
    }
}

// MARK: - Spotify public import (embed metadata only)

enum SpotifyImport {
    static func parseID(_ input: String) -> (kind: String, id: String)? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        for kind in ["playlist", "album"] {
            if let r = s.range(of: "\(kind)/") {
                let rest = s[r.upperBound...]
                let id = rest.prefix { $0.isLetter || $0.isNumber }
                if id.count >= 10 { return (kind, String(id)) }
            }
            if s.hasPrefix("spotify:\(kind):") {
                let id = s.dropFirst("spotify:\(kind):".count)
                if id.count >= 10 { return (kind, String(id)) }
            }
        }
        return nil
    }

    static func importPublic(url input: String) async throws -> Playlist {
        guard let (kind, id) = parseID(input) else { throw URLError(.badURL) }
        let data = try await Catalog.json("https://open.spotify.com/embed/\(kind)/\(id)")
        guard let html = String(data: data, encoding: .utf8),
              let start = html.range(of: "id=\"__NEXT_DATA__\""),
              let open = html.range(of: ">", range: start.upperBound..<html.endIndex),
              let close = html.range(of: "</script>", range: open.upperBound..<html.endIndex),
              let jsonData = String(html[open.upperBound..<close.lowerBound]).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
        else { throw URLError(.cannotParseResponse) }

        func dig(_ o: Any, _ key: String) -> Any? {
            if let d = o as? [String: Any] {
                if let v = d[key] { return v }
                for v in d.values { if let f = dig(v, key) { return f } }
            } else if let a = o as? [Any] {
                for v in a { if let f = dig(v, key) { return f } }
            }
            return nil
        }
        let entity = dig(obj, "entity") as? [String: Any] ?? [:]
        let name = (entity["name"] as? String) ?? (entity["title"] as? String) ?? "Imported Playlist"
        var cover = ""
        if let coverArt = entity["coverArt"] as? [String: Any],
           let sources = coverArt["sources"] as? [[String: Any]],
           let first = sources.first { cover = first["url"] as? String ?? "" }
        let rawTracks = (entity["trackList"] as? [[String: Any]]) ?? []
        var tracks: [Track] = []
        for (i, t) in rawTracks.enumerated() {
            let title = t["title"] as? String ?? "Track \(i + 1)"
            let artist = t["subtitle"] as? String ?? ""
            let dur = (t["duration"] as? NSNumber)?.doubleValue ?? 0
            var preview = ""
            if let ap = t["audioPreview"] as? [String: Any] { preview = ap["url"] as? String ?? "" }
            tracks.append(Track(id: "sp-\(id)-\(i)", title: title, artist: artist, album: name,
                                artwork: cover, streamURL: preview, duration: dur / 1000, source: "Spotify"))
        }
        // Enrich artwork/preview from iTunes where possible (first 50, sequential batches).
        for i in tracks.indices.prefix(50) {
            let matches = await Catalog.searchSongs("\(tracks[i].title) \(tracks[i].artist)", limit: 1)
            if let m = matches.first {
                if !m.artwork.isEmpty { tracks[i].artwork = m.artwork }
                if tracks[i].streamURL.isEmpty { tracks[i].streamURL = m.streamURL }
                if tracks[i].album == name { tracks[i].album = m.album }
            }
        }
        return Playlist(name: name, tracks: tracks, cover: cover, spotifyURL: input)
    }
}

// MARK: - Downloads & local files

enum FileService {
    static var docs: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    static func download(_ track: Track) async throws -> Track {
        guard let url = URL(string: track.streamURL) else { throw URLError(.badURL) }
        let (tmp, _) = try await URLSession.shared.download(from: url)
        let name = "dl-\(track.id.replacingOccurrences(of: "/", with: "-")).mp3"
        let dest = docs.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        var t = track; t.localFile = name; t.source = "Downloaded"
        return t
    }
    static func importLocal(_ url: URL) throws -> Track {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let name = "local-\(UUID().uuidString)-\(url.lastPathComponent)"
        let dest = docs.appendingPathComponent(name)
        try FileManager.default.copyItem(at: url, to: dest)
        let asset = AVURLAsset(url: dest)
        let dur = CMTimeGetSeconds(asset.duration)
        let base = url.deletingPathExtension().lastPathComponent
        var title = base, artist = "Local File"
        for item in asset.metadata {
            if item.commonKey == .commonKeyTitle, let v = item.stringValue, !v.isEmpty { title = v }
            if item.commonKey == .commonKeyArtist, let v = item.stringValue, !v.isEmpty { artist = v }
        }
        return Track(id: "local-\(name)", title: title, artist: artist, album: "Local Files",
                     duration: dur.isFinite ? dur : 0, source: "Local", localFile: name)
    }
}

func formatTime(_ s: Double) -> String {
    guard s.isFinite, s >= 0 else { return "0:00" }
    let t = Int(s)
    return "\(t / 60):\(String(format: "%02d", t % 60))"
}
