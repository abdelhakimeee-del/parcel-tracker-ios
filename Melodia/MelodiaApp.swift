import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import UIKit
import WebKit
import MediaPlayer
import AVKit
import PhotosUI

// MARK: - Models

struct Track: Identifiable, Codable, Equatable, Hashable {
    var id: UUID = UUID()
    var title: String
    var artist: String
    var urlString: String
    var lyrics: String = ""
    var isExample: Bool = false
    var hue: Double = 0.95
    // Local import (optional so old saved snapshots still decode)
    var localFileName: String? = nil
    var artworkFileName: String? = nil
    var fileSize: Int64? = nil
    var album: String? = nil
    var artworkURLString: String? = nil
    var isPreview: Bool = false
    var youtubeID: String? = nil
    var isDownloadable: Bool? = nil
    var genre: String? = nil
    var year: String? = nil
    var addedAt: Date? = nil

    var isLocal: Bool { localFileName != nil }

    var playbackURL: URL? {
        if let localFileName {
            return MusicStore.musicDirectory.appendingPathComponent(localFileName)
        }
        return URL(string: urlString)
    }
}

struct Playlist: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var trackIDs: [UUID] = []
    var coverHue: Double? = nil
    var coverArtworkURLString: String? = nil
    var coverFileName: String? = nil
    var details: String? = nil
}

// MARK: - Store

final class MusicStore: ObservableObject {
    @Published var tracks: [Track] = [] { didSet { save() } }
    @Published var playlists: [Playlist] = [] { didSet { save() } }
    @Published var favorites: Set<UUID> = [] { didSet { save() } }
    @Published var recent: [UUID] = [] { didSet { save() } }
    @Published var playCounts: [String: Int] = [:] { didSet { save() } }
    @Published var downloadProgress: [UUID: Double] = [:]
    @Published var downloadError: String? = nil

    private let key = "melodia.store.v1"
    private var loading = true

    struct Snapshot: Codable {
        var tracks: [Track]
        var playlists: [Playlist]
        var favorites: [UUID]
        var recent: [UUID]
        var playCounts: [String: Int]
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let snap = try? JSONDecoder().decode(Snapshot.self, from: data) {
            tracks = snap.tracks.filter { !$0.isExample }
            playlists = snap.playlists
            favorites = Set(snap.favorites)
            recent = snap.recent
            playCounts = snap.playCounts
        } else {
            tracks = []
            playlists = [Playlist(name: "Evening Favorites", trackIDs: []),
                         Playlist(name: "Rap FR / DZ", trackIDs: [])]
        }
        loading = false
    }


    func save() {
        guard !loading else { return }
        let snap = Snapshot(tracks: tracks, playlists: playlists,
                            favorites: Array(favorites), recent: recent,
                            playCounts: playCounts)
        if let data = try? JSONEncoder().encode(snap) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    func track(_ id: UUID) -> Track? { tracks.first { $0.id == id } }
    var favoriteTracks: [Track] { tracks.filter { favorites.contains($0.id) } }
    var recentTracks: [Track] { recent.compactMap { track($0) } }
    var totalPlays: Int { playCounts.values.reduce(0, +) }
    var topTrack: Track? {
        guard let best = playCounts.max(by: { $0.value < $1.value }),
              let id = UUID(uuidString: best.key) else { return nil }
        return track(id)
    }

    func toggleFavorite(_ t: Track) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.6)) {
            if favorites.contains(t.id) { favorites.remove(t.id) }
            else { favorites.insert(t.id) }
        }
    }

    func markPlayed(_ t: Track) {
        recent.removeAll { $0 == t.id }
        recent.insert(t.id, at: 0)
        recent = Array(recent.prefix(20))
        playCounts[t.id.uuidString, default: 0] += 1
    }

    static var musicDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Music", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Newest additions first, everywhere songs are listed.
    var songsNewestFirst: [Track] {
        tracks.enumerated().sorted { a, b in
            let da = a.element.addedAt ?? .distantPast
            let db = b.element.addedAt ?? .distantPast
            return da == db ? a.offset < b.offset : da > db
        }.map { $0.element }
    }

    /// Best catalog match for a song, for filling missing metadata/artwork.
    static func catalogMatch(term: String, title: String) async -> CatalogSong? {
        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        comps.queryItems = [URLQueryItem(name: "term", value: term),
                            URLQueryItem(name: "media", value: "music"),
                            URLQueryItem(name: "entity", value: "song"),
                            URLQueryItem(name: "limit", value: "10")]
        guard let url = comps.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let resp = try? JSONDecoder().decode(CatalogResponse.self, from: data)
        else { return nil }
        func norm(_ t: String) -> String {
            t.lowercased().folding(options: .diacriticInsensitive, locale: .current)
        }
        let wanted = norm(title)
        return resp.results.first { norm($0.trackName) == wanted }
            ?? resp.results.first { norm($0.trackName).contains(wanted) || wanted.contains(norm($0.trackName)) }
            ?? resp.results.first
    }

    /// Import audio files picked from the Files app. Copies them into
    /// Documents/Music so they survive relaunch, extracts title/artist/artwork,
    /// and skips duplicates (same filename + size already imported).
    func importFiles(_ urls: [URL]) async -> (added: Int, skipped: Int) {
        var added: [Track] = []
        var skipped = 0
        let fm = FileManager.default
        for src in urls {
            let scoped = src.startAccessingSecurityScopedResource()
            defer { if scoped { src.stopAccessingSecurityScopedResource() } }

            let originalName = src.lastPathComponent
            let size = (try? fm.attributesOfItem(atPath: src.path)[.size] as? NSNumber)?.int64Value ?? 0

            // Duplicate guard: same filename + size already in the library.
            if tracks.contains(where: { $0.localFileName == originalName && $0.fileSize == size }) ||
               added.contains(where: { $0.localFileName == originalName && $0.fileSize == size }) {
                skipped += 1
                continue
            }

            // Pick a free destination name (same name, different size -> suffix).
            var destName = originalName
            var counter = 2
            var duplicateOnDisk = false
            while fm.fileExists(atPath: MusicStore.musicDirectory.appendingPathComponent(destName).path) {
                let existingSize = (try? fm.attributesOfItem(
                    atPath: MusicStore.musicDirectory.appendingPathComponent(destName).path)[.size] as? NSNumber)?.int64Value
                if existingSize == size { duplicateOnDisk = true; break }
                let base = (originalName as NSString).deletingPathExtension
                let ext = (originalName as NSString).pathExtension
                destName = ext.isEmpty ? "\(base)-\(counter)" : "\(base)-\(counter).\(ext)"
                counter += 1
            }
            if duplicateOnDisk { skipped += 1; continue }
            let dest = MusicStore.musicDirectory.appendingPathComponent(destName)
            do {
                try fm.copyItem(at: src, to: dest)
            } catch {
                skipped += 1
                continue
            }

            // Smart metadata: embedded tags first (title/artist/album/
            // artwork/genre/year across common, ID3 and iTunes keys),
            // then filename inference, then catalog matching for gaps.
            var title: String? = nil
            var artist: String? = nil
            var album: String? = nil
            var genre: String? = nil
            var year: String? = nil
            var artworkName: String? = nil
            let asset = AVURLAsset(url: dest)
            let allItems = (try? await asset.load(.metadata)) ?? []
            let commonItems = (try? await asset.load(.commonMetadata)) ?? []
            for item in commonItems + allItems {
                let text = (try? await item.load(.stringValue))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                func setIfEmpty(_ slot: inout String?) {
                    if slot == nil, let text, !text.isEmpty { slot = text }
                }
                switch item.commonKey {
                case .commonKeyTitle: setIfEmpty(&title)
                case .commonKeyArtist: setIfEmpty(&artist)
                case .commonKeyAlbumName: setIfEmpty(&album)
                case .commonKeyType: setIfEmpty(&genre)
                case .commonKeyCreationDate:
                    if year == nil, let text, text.count >= 4 { year = String(text.prefix(4)) }
                case .commonKeyArtwork:
                    if artworkName == nil, let data = try? await item.load(.dataValue), !data.isEmpty {
                        let name = (destName as NSString).deletingPathExtension + ".artwork.jpg"
                        if (try? data.write(to: MusicStore.musicDirectory.appendingPathComponent(name))) != nil {
                            artworkName = name
                        }
                    }
                default: break
                }
                let rawID = item.identifier?.rawValue ?? ""
                if rawID.contains("TIT2") || rawID.contains("©nam") { setIfEmpty(&title) }
                if rawID.contains("TPE1") || rawID.contains("TPE2") || rawID.contains("©ART") || rawID.contains("aART") { setIfEmpty(&artist) }
                if rawID.contains("TALB") || rawID.contains("©alb") { setIfEmpty(&album) }
                if rawID.contains("TCON") || rawID.contains("©gen") || rawID.contains("gnre") { setIfEmpty(&genre) }
                if rawID.contains("TYER") || rawID.contains("TDRC") || rawID.contains("©day") {
                    if year == nil, let text, text.count >= 4 { year = String(text.prefix(4)) }
                }
                if rawID.contains("covr") || rawID.contains("APIC") {
                    if artworkName == nil, let data = try? await item.load(.dataValue), !data.isEmpty {
                        let name = (destName as NSString).deletingPathExtension + ".artwork.jpg"
                        if (try? data.write(to: MusicStore.musicDirectory.appendingPathComponent(name))) != nil {
                            artworkName = name
                        }
                    }
                }
            }
            // Filename inference: "Artist - Title", "01. Artist – Title (Official Audio)"…
            var fileBase = (originalName as NSString).deletingPathExtension
                .replacingOccurrences(of: "_", with: " ")
            for junk in ["(official audio)", "(official video)", "(official music video)",
                         "[official audio]", "[official video]", "(lyrics)", "(audio)",
                         "(clip officiel)", "(audio officiel)"] {
                fileBase = fileBase.replacingOccurrences(of: junk, with: "", options: .caseInsensitive)
            }
            fileBase = fileBase.trimmingCharacters(in: .whitespaces)
            if let range = fileBase.range(of: #"^\d{1,3}[\.\-\)]\s*"#, options: .regularExpression) {
                fileBase.removeSubrange(range)
            }
            var fileArtist: String? = nil
            var fileTitle = fileBase
            for sep in [" - ", " – ", " — ", " | "] where fileBase.contains(sep) {
                let parts = fileBase.components(separatedBy: sep)
                if parts.count >= 2 {
                    fileArtist = parts[0].trimmingCharacters(in: .whitespaces)
                    fileTitle = parts.dropFirst().joined(separator: sep)
                        .trimmingCharacters(in: .whitespaces)
                }
                break
            }
            if title == nil { title = fileTitle }
            if artist == nil { artist = fileArtist }
            // "Title - Artist" vs "Artist - Title": let the catalog decide.
            if let fa = fileArtist, artist == fa, title == fileTitle {
                let forward = await MusicStore.catalogMatch(term: "\(fa) \(fileTitle)", title: fileTitle)
                let swapped = await MusicStore.catalogMatch(term: "\(fileTitle) \(fa)", title: fa)
                func matches(_ song: CatalogSong?, _ name: String) -> Bool {
                    guard let song else { return false }
                    return song.artistName.lowercased()
                        .contains(name.lowercased().prefix(4))
                }
                if !matches(forward, fa), matches(swapped, fileTitle) {
                    artist = fileTitle
                    title = fa
                }
            }
            // Catalog matching fills whatever is still missing.
            var artworkURL: String? = nil
            if album == nil || genre == nil || year == nil || artworkName == nil || artist == nil {
                let term = [artist, title].compactMap { $0 }.joined(separator: " ")
                if let match = await MusicStore.catalogMatch(term: term, title: title ?? "") {
                    if artist == nil { artist = match.artistName }
                    if album == nil { album = match.collectionName }
                    if genre == nil { genre = match.primaryGenreName }
                    if year == nil, let rel = match.releaseDate { year = String(rel.prefix(4)) }
                    if artworkName == nil { artworkURL = match.artworkLarge }
                }
            }
            let finalTitle = title ?? fileBase
            let hue = Double(abs(finalTitle.hashValue) % 100) / 100.0
            added.append(Track(title: finalTitle, artist: artist ?? "Unknown Artist", urlString: "",
                               hue: hue, localFileName: destName,
                               artworkFileName: artworkName, fileSize: size, album: album,
                               artworkURLString: artworkURL,
                               genre: genre, year: year,
                               addedAt: Date().addingTimeInterval(Double(added.count))))
        }
        if !added.isEmpty {
            tracks.insert(contentsOf: added, at: 0)
        }
        return (added.count, skipped)
    }

    func addTrack(title: String, artist: String, url: String, lyrics: String) {
        let hue = Double(abs(title.hashValue) % 100) / 100.0
        tracks.insert(Track(title: title, artist: artist.isEmpty ? "Unknown Artist" : artist,
                            urlString: url, lyrics: lyrics, hue: hue, addedAt: Date()), at: 0)
    }

    @discardableResult
    func addCatalogTrack(_ t: Track) -> Track {
        if let existing = tracks.first(where: { $0.urlString == t.urlString && !$0.urlString.isEmpty }) {
            return existing
        }
        var stamped = t
        if stamped.addedAt == nil { stamped.addedAt = Date() }
        tracks.insert(stamped, at: 0)
        save()
        return stamped
    }

    /// Download a full song (direct MP3 link or Audius free track) for offline playback.
    func downloadTrack(_ t: Track) {
        guard t.localFileName == nil, !t.isPreview, t.youtubeID == nil,
              let url = URL(string: t.urlString), downloadProgress[t.id] == nil else { return }
        if !tracks.contains(where: { $0.id == t.id }) { tracks.insert(t, at: 0) }
        downloadProgress[t.id] = 0
        downloadError = nil
        Task { @MainActor in
            do {
                let downloader = FileDownloader()
                let (fileURL, response) = try await downloader.download(url) { [weak self] p in
                    self?.downloadProgress[t.id] = p
                }
                let data = try Data(contentsOf: fileURL)
                try? FileManager.default.removeItem(at: fileURL)
                guard data.count > 10000 else { throw URLError(.badServerResponse) }
                var ext = url.pathExtension.lowercased()
                if ext.isEmpty || ext.count > 5 {
                    ext = (response.mimeType ?? "").contains("mp4") ? "m4a" : "mp3"
                }
                let base = t.title.replacingOccurrences(of: "/", with: "-")
                var name = "\(base).\(ext)"; var n = 2
                while FileManager.default.fileExists(atPath: MusicStore.musicDirectory.appendingPathComponent(name).path) {
                    name = "\(base)-\(n).\(ext)"; n += 1
                }
                try data.write(to: MusicStore.musicDirectory.appendingPathComponent(name))
                if let i = tracks.firstIndex(where: { $0.id == t.id }) {
                    tracks[i].localFileName = name
                    tracks[i].fileSize = Int64(data.count)
                }
                downloadProgress[t.id] = nil
            } catch {
                downloadProgress[t.id] = nil
                downloadError = "Download failed for \(t.title). Check the link and connection."
            }
        }
    }

    /// Download from the Download tab: progress, real cover saved locally,
    /// optional M4A conversion at the chosen quality, lands in Songs.
    func downloadLinkTrack(_ t: Track, format: String, quality: String) {
        guard let url = URL(string: t.urlString), downloadProgress[t.id] == nil else { return }
        if !tracks.contains(where: { $0.id == t.id }) { tracks.insert(t, at: 0) }
        downloadProgress[t.id] = 0
        downloadError = nil
        Task { @MainActor in
            do {
                let downloader = FileDownloader()
                let (fileURL, response) = try await downloader.download(url) { [weak self] p in
                    self?.downloadProgress[t.id] = p
                }
                let data = try Data(contentsOf: fileURL)
                try? FileManager.default.removeItem(at: fileURL)
                guard data.count > 10000 else { throw URLError(.badServerResponse) }
                var ext = url.pathExtension.lowercased()
                if ext.isEmpty || ext.count > 5 {
                    let mime = response.mimeType ?? ""
                    ext = mime.contains("mp4") ? "m4a" : "mp3"
                }
                let base = t.title.replacingOccurrences(of: "/", with: "-")
                func uniqueName(_ e: String) -> String {
                    var name = "\(base).\(e)"; var n = 2
                    while FileManager.default.fileExists(
                        atPath: MusicStore.musicDirectory.appendingPathComponent(name).path) {
                        name = "\(base)-\(n).\(e)"; n += 1
                    }
                    return name
                }
                var name = uniqueName(ext)
                var dest = MusicStore.musicDirectory.appendingPathComponent(name)
                try data.write(to: dest)
                var finalSize = Int64(data.count)

                // Optional M4A conversion at the chosen quality.
                if format == "M4A" && ext != "m4a" {
                    let preset = quality == "Standard" ? AVAssetExportPresetLowQuality
                        : (quality == "Best" ? AVAssetExportPresetHighestQuality
                           : AVAssetExportPresetMediumQuality)
                    let asset = AVURLAsset(url: dest)
                    if let session = AVAssetExportSession(asset: asset, presetName: preset) {
                        let m4aName = uniqueName("m4a")
                        let m4aDest = MusicStore.musicDirectory.appendingPathComponent(m4aName)
                        session.outputURL = m4aDest
                        session.outputFileType = .m4a
                        await session.export()
                        if session.status == .completed {
                            try? FileManager.default.removeItem(at: dest)
                            name = m4aName; dest = m4aDest
                            finalSize = Int64((try? FileManager.default
                                .attributesOfItem(atPath: dest.path)[.size] as? Int) ?? data.count)
                        }
                    }
                }

                // Save the real cover inside the app so it shows offline
                // and on the lock screen.
                var coverName: String? = nil
                if let artStr = t.artworkURLString, let artURL = URL(string: artStr),
                   let (artData, _) = try? await URLSession.shared.data(from: artURL) {
                    coverName = saveCoverImage(artData, for: t)
                }

                if let i = tracks.firstIndex(where: { $0.id == t.id }) {
                    tracks[i].localFileName = name
                    tracks[i].fileSize = finalSize
                    if let coverName { tracks[i].artworkFileName = coverName }
                    tracks[i].addedAt = Date()
                }
                downloadProgress[t.id] = nil
            } catch {
                downloadProgress[t.id] = nil
                downloadError = "Download failed for \(t.title). Check the link and connection."
            }
        }
    }

    func removeDownload(_ t: Track) {
        guard let name = t.localFileName, !t.urlString.isEmpty else { return }
        try? FileManager.default.removeItem(at: MusicStore.musicDirectory.appendingPathComponent(name))
        if let i = tracks.firstIndex(where: { $0.id == t.id }) {
            tracks[i].localFileName = nil; tracks[i].fileSize = nil
        }
    }

    /// Manual edit of a song's title/artist/album/genre/year/cover.
    func updateTrack(_ updated: Track) {
        if let i = tracks.firstIndex(where: { $0.id == updated.id }) {
            tracks[i] = updated
            save()
        }
    }

    /// Save a user-picked cover image inside the app; returns its filename.
    func saveCoverImage(_ data: Data, for track: Track) -> String? {
        guard let img = UIImage(data: data),
              let jpg = img.jpegData(compressionQuality: 0.85) else { return nil }
        let name = "cover-\(track.id.uuidString).jpg"
        do {
            try jpg.write(to: MusicStore.musicDirectory.appendingPathComponent(name))
            ArtworkCache.cache.removeObject(forKey: name as NSString)
            return name
        } catch { return nil }
    }

    /// Save a playlist cover image picked by tapping the cover frame.
    func setPlaylistCover(_ data: Data, playlistID: UUID) {
        guard let img = UIImage(data: data),
              let jpg = img.jpegData(compressionQuality: 0.85) else { return }
        let name = "playlist-\(playlistID.uuidString).jpg"
        do {
            try jpg.write(to: MusicStore.musicDirectory.appendingPathComponent(name))
            ArtworkCache.cache.removeObject(forKey: name as NSString)
            if let i = playlists.firstIndex(where: { $0.id == playlistID }) {
                playlists[i].coverFileName = name
                playlists[i].coverArtworkURLString = nil
                save()
            }
        } catch { return }
    }

    func deleteTrack(_ t: Track) {
        if let name = t.localFileName {
            try? FileManager.default.removeItem(
                at: MusicStore.musicDirectory.appendingPathComponent(name))
        }
        if let art = t.artworkFileName {
            try? FileManager.default.removeItem(
                at: MusicStore.musicDirectory.appendingPathComponent(art))
        }
        tracks.removeAll { $0.id == t.id }
        favorites.remove(t.id)
        recent.removeAll { $0 == t.id }
        for i in playlists.indices { playlists[i].trackIDs.removeAll { $0 == t.id } }
    }
}


/// Fast file download with progress (delegate-based, not byte-by-byte).
final class FileDownloader: NSObject, URLSessionDownloadDelegate {
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var progressHandler: ((Double) -> Void)?
    private var session: URLSession?

    func download(_ url: URL, progress: @escaping (Double) -> Void) async throws -> (URL, URLResponse) {
        progressHandler = progress
        return try await withCheckedThrowingContinuation { cont in
            continuation = cont
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            self.session = session
            session.downloadTask(with: url).resume()
        }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            let p = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            DispatchQueue.main.async { [weak self] in self?.progressHandler?(p) }
        }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // Move out of the temp location before it is deleted.
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".download")
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            continuation?.resume(returning: (dest, downloadTask.response ?? URLResponse()))
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
        session.finishTasksAndInvalidate()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error {
            continuation?.resume(throwing: error)
            continuation = nil
        }
        session.finishTasksAndInvalidate()
    }
}

// MARK: - Player

enum RepeatMode { case off, all, one }

final class Player: ObservableObject {
    @Published var current: Track?
    @Published var isPlaying = false
    @Published var progress: Double = 0
    @Published var duration: Double = 0
    @Published var shuffle = false
    @Published var repeatMode: RepeatMode = .off
    @Published var queue: [Track] = []
    @Published var notice: String? = nil

    private var avPlayer: AVPlayer?
    private var timer: Timer?
    private var tickCount = 0
    weak var store: MusicStore?
    weak var webView: WKWebView?
    private var lastYTState = -2
    private var wantPlaying = false
    private var lastYTRetry = Date.distantPast
    private var ytSeekWork: DispatchWorkItem?
    var isYouTube: Bool { current?.youtubeID != nil }

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        UIApplication.shared.beginReceivingRemoteControlEvents()
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            guard let self, !self.isPlaying else { return .success }
            self.toggle(); return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            guard let self, self.isPlaying else { return .success }
            self.toggle(); return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in self?.toggle(); return .success }
        center.nextTrackCommand.addTarget { [weak self] _ in self?.next(); return .success }
        center.previousTrackCommand.addTarget { [weak self] _ in self?.previous(); return .success }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self?.seek(to: e.positionTime); return .success
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    func updateNowPlaying() {
        guard let t = current else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: t.title,
            MPMediaItemPropertyArtist: t.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: progress,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let album = t.album { info[MPMediaItemPropertyAlbumTitle] = album }
        // Artwork for lock screen / Control Center, in priority order:
        // manually edited / embedded cover file, then remote cover
        // (cached), then a generated Melodia cover so it is never blank.
        var artwork: UIImage? = nil
        if let artName = t.artworkFileName {
            artwork = ArtworkCache.image(named: artName)
        }
        if artwork == nil, let urlStr = t.artworkURLString {
            artwork = remoteArtworkCache[urlStr]
        }
        if artwork == nil { artwork = Self.generatedCover(for: t) }
        if let artwork {
            info[MPMediaItemPropertyArtwork] =
                MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        // Fetch remote cover once, then refresh Now Playing with it.
        if t.artworkFileName == nil, let urlStr = t.artworkURLString,
           remoteArtworkCache[urlStr] == nil, let url = URL(string: urlStr) {
            Task {
                if let (data, _) = try? await URLSession.shared.data(from: url),
                   let img = UIImage(data: data) {
                    await MainActor.run {
                        self.remoteArtworkCache[urlStr] = img
                        if self.current?.id == t.id { self.updateNowPlaying() }
                    }
                }
            }
        }
    }

    /// Generated cover (gradient + note) when a song has no artwork.
    static func generatedCover(for t: Track) -> UIImage {
        let size = CGSize(width: 600, height: 600)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let colors = [UIColor(hue: CGFloat(t.hue), saturation: 0.75, brightness: 0.85, alpha: 1),
                          UIColor(hue: CGFloat((t.hue + 0.16).truncatingRemainder(dividingBy: 1)),
                                  saturation: 0.85, brightness: 0.45, alpha: 1)]
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                      colors: colors.map { $0.cgColor } as CFArray,
                                      locations: [0, 1])!
            ctx.cgContext.drawLinearGradient(gradient, start: .zero,
                                             end: CGPoint(x: size.width, y: size.height),
                                             options: [])
            let note = UIImage(systemName: "music.note",
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 240, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            note?.draw(in: CGRect(x: 180, y: 180, width: 240, height: 240))
        }
    }

    func setSleepTimer(minutes: Int) {
        sleepWork?.cancel()
        guard minutes > 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isPlaying else { return }
            self.toggle()
        }
        sleepWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(minutes * 60), execute: work)
    }
    private var sleepWork: DispatchWorkItem?
    private var remoteArtworkCache: [String: UIImage] = [:]

    func play(_ track: Track, queue: [Track]) {
        if UserDefaults.standard.bool(forKey: "melodia.offlineOnly"), track.localFileName == nil {
            notice = "Offline Only is on in Settings. Download this song first, or turn Offline Only off."
            return
        }
        self.queue = queue.isEmpty ? [track] : queue
        start(track)
    }

    private func start(_ track: Track) {
        wantPlaying = true
        try? AVAudioSession.sharedInstance().setActive(true)
        if track.youtubeID != nil {
            avPlayer?.pause(); avPlayer = nil
            let sameSong = current?.youtubeID == track.youtubeID
            current = track; progress = 0
            if sameSong {
                // Repeat-one / replay: restart the already-loaded song.
                youtubeJS("if(window.melodiaPlayer){window.melodiaPlayer.seekTo(0,true);window.melodiaPlayer.playVideo();}")
            } else {
                duration = 0
            }
            withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { isPlaying = true }
            store?.markPlayed(track)
            updateNowPlaying()
            return
        }
        guard let url = track.playbackURL else { notice = "This song has no playable link."; return }
        current = track
        progress = 0
        duration = 0
        avPlayer?.pause()
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 2
        avPlayer = AVPlayer(playerItem: item)
        avPlayer?.automaticallyWaitsToMinimizeStalling = false
        avPlayer?.playImmediately(atRate: 1.0)
        withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { isPlaying = true }
        store?.markPlayed(track)
        updateNowPlaying()
    }

    /// Native-feel playback: Melodia's own controls drive the official
    /// embedded player behind the scenes; no YouTube page is ever shown.
    func youtubeJS(_ js: String) {
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func handleYouTube(state: Int, time: Double, duration ytDuration: Double) {
        guard isYouTube else { return }
        if ytDuration > 0 { duration = ytDuration }
        if time >= 0 { progress = time }
        let stateChanged = state != lastYTState
        lastYTState = state
        // Autoplay watchdog: if the user tapped a song we must be
        // singing. Some embedded loads land paused/cued on first tap;
        // keep asking until it actually plays, no manual stop/start.
        if wantPlaying && state != 1 && state != 0 &&
            Date().timeIntervalSince(lastYTRetry) > 0.8 {
            lastYTRetry = Date()
            youtubeJS("if(window.melodiaPlayer&&window.melodiaPlayer.playVideo){window.melodiaPlayer.playVideo();}")
        }
        switch state {
        case 1: // playing
            if !isPlaying { withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { isPlaying = true } }
        case 2: // paused
            if !wantPlaying && isPlaying { withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { isPlaying = false } }
        case 0: // ended
            next(auto: true)
            return
        default:
            break
        }
        // Time reports arrive twice a second; refreshing Now Playing that
        // often is wasteful, so only do it on real state changes.
        if stateChanged { updateNowPlaying() }
    }

    func toggle() {
        wantPlaying = !isPlaying
        if isYouTube {
            let cmd = isPlaying ? "pauseVideo" : "playVideo"
            youtubeJS("if(window.melodiaPlayer&&window.melodiaPlayer.\(cmd)){window.melodiaPlayer.\(cmd)();}")
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { isPlaying.toggle() }
            updateNowPlaying()
            return
        }
        guard avPlayer != nil else { return }
        if isPlaying { avPlayer?.pause() } else { avPlayer?.playImmediately(atRate: 1.0) }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { isPlaying.toggle() }
        updateNowPlaying()
    }

    func refreshNowPlaying() { updateNowPlaying() }

    func next(auto: Bool = false) {
        guard let cur = current, !queue.isEmpty else { return }
        if auto && repeatMode == .one { start(cur); return }
        var idx = queue.firstIndex(of: cur) ?? 0
        if shuffle && queue.count > 1 {
            var nextIdx = idx
            while nextIdx == idx { nextIdx = Int.random(in: 0..<queue.count) }
            idx = nextIdx
        } else {
            idx += 1
            if idx >= queue.count {
                if auto && repeatMode == .off {
                    isPlaying = false
                    avPlayer?.pause()
                    youtubeJS("if(window.melodiaPlayer){window.melodiaPlayer.pauseVideo();}")
                    updateNowPlaying()
                    return
                }
                idx = 0
            }
        }
        start(queue[idx])
    }

    func previous() {
        guard let cur = current, !queue.isEmpty else { return }
        if progress > 4 { seek(to: 0); return }
        var idx = (queue.firstIndex(of: cur) ?? 0) - 1
        if idx < 0 { idx = queue.count - 1 }
        start(queue[idx])
    }

    func seek(to seconds: Double) {
        if isYouTube {
            progress = seconds
            ytSeekWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.youtubeJS("if(window.melodiaPlayer&&window.melodiaPlayer.seekTo){window.melodiaPlayer.seekTo(\(seconds),true);}")
                self?.updateNowPlaying()
            }
            ytSeekWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
            return
        }
        avPlayer?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        progress = seconds
    }

    private func tick() {
        guard let p = avPlayer, let item = p.currentItem else { return }
        let d = item.duration.seconds
        if d.isFinite && d > 0 { duration = d }
        progress = p.currentTime().seconds
        tickCount += 1
        if tickCount % 10 == 0 { updateNowPlaying() }
        if duration > 0 && progress >= duration - 0.45 && isPlaying {
            next(auto: true)
        }
    }
}

// MARK: - Liquid Glass helpers

struct GlassCard: ViewModifier {
    var radius: CGFloat = 20
    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.08), .white.opacity(0.25)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
            )
    }
}

extension View {
    func liquidGlass(radius: CGFloat = 20) -> some View { modifier(GlassCard(radius: radius)) }
}

enum ArtworkCache {
    static let cache = NSCache<NSString, UIImage>()
    static func image(named name: String) -> UIImage? {
        if let hit = cache.object(forKey: name as NSString) { return hit }
        let path = MusicStore.musicDirectory.appendingPathComponent(name).path
        guard let img = UIImage(contentsOfFile: path) else { return nil }
        cache.setObject(img, forKey: name as NSString)
        return img
    }
}

struct Artwork: View {
    let track: Track
    var size: CGFloat = 52
    var playing: Bool = false
    @State private var pulse = false

    var body: some View {
        ZStack {
            if let urlStr = track.artworkURLString, let url = URL(string: urlStr) {
                AsyncImage(url: url) { img in
                    img.resizable().scaledToFill().frame(width: size, height: size).clipped()
                } placeholder: {
                    LinearGradient(colors: [.pink, .purple], startPoint: .topLeading, endPoint: .bottomTrailing)
                }
            } else if let artName = track.artworkFileName, let cover = ArtworkCache.image(named: artName) {
                Image(uiImage: cover)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipped()
            } else {
            LinearGradient(colors: [Color(hue: track.hue, saturation: 0.75, brightness: 0.95),
                                    Color(hue: (track.hue + 0.14).truncatingRemainder(dividingBy: 1),
                                          saturation: 0.85, brightness: 0.6)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "music.note")
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous))
        .shadow(color: .black.opacity(0.38), radius: playing ? 22 : 10, y: 10)
        .scaleEffect(playing && pulse ? 1.035 : 1.0)
        .animation(playing ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : .default,
                   value: pulse)
        .onAppear { pulse = true }
    }
}

// Animated equalizer bars (party / now-playing touch)
struct Equalizer: View {
    var playing: Bool
    var color: Color = .pink
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0/60.0)) { ctx in
            HStack(alignment: .bottom, spacing: 2.5) {
                ForEach(0..<5, id: \.self) { i in
                    let t = ctx.date.timeIntervalSinceReferenceDate
                    let h = playing ? 5 + 9 * abs(sin(t * 3.2 + Double(i) * 1.1)) : 4
                    Capsule().fill(color).frame(width: 3, height: h)
                }
            }
            .frame(height: 16, alignment: .bottom)
        }
    }
}

// MARK: - App

@main
struct MelodiaApp: App {
    @StateObject private var store = MusicStore()
    @StateObject private var player = Player()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(player)
                .tint(Color(red: 0.98, green: 0.18, blue: 0.28))
                .onAppear { player.store = store }
        }
    }
}


// MARK: - Cinematic splash (tap to skip)

struct SplashView: View {
    @EnvironmentObject var store: MusicStore
    var onFinish: () -> Void
    @State private var gathered = false
    @State private var logoIn = false
    @State private var leaving = false
    @State private var finished = false
    @State private var covers: [String] = []

    func finish() {
        guard !finished else { return }
        finished = true
        withAnimation(.easeInOut(duration: 0.5)) { leaving = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { onFinish() }
    }

    /// Real covers: his library first, then his taste catalog.
    var coverURLs: [String] {
        var urls = store.songsNewestFirst.compactMap { $0.artworkURLString }
        urls += covers
        var seen = Set<String>()
        return urls.filter { seen.insert($0).inserted }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                RadialGradient(colors: [Color.purple.opacity(0.38), Color.pink.opacity(0.18), .clear],
                               center: .center, startRadius: 10, endRadius: 420)
                    .ignoresSafeArea()
                    .opacity(gathered ? 1 : 0.3)

                // Album covers fly in from every direction and gather
                // into a glowing cluster at the centre.
                ForEach(0..<14, id: \.self) { i in
                    let angle = Double(i) / 14.0 * 2 * .pi
                    let startX = cos(angle) * geo.size.width * 0.75
                    let startY = sin(angle) * geo.size.height * 0.62
                    let ring = i % 2 == 0 ? 86.0 : 52.0
                    let endX = cos(angle + 0.4) * ring
                    let endY = sin(angle + 0.4) * ring * 0.82 - 40
                    coverTile(i)
                        .frame(width: i % 3 == 0 ? 74 : 58, height: i % 3 == 0 ? 74 : 58)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .rotationEffect(.degrees(gathered ? Double(i % 5 - 2) * 7 : Double(i) * 24))
                        .scaleEffect(gathered ? 1 : 0.55)
                        .opacity(gathered ? (logoIn ? 0.25 : 1) : 0)
                        .offset(x: gathered ? endX : startX,
                                y: gathered ? endY : startY)
                        .animation(.spring(response: 0.85, dampingFraction: 0.78)
                            .delay(Double(i) * 0.045), value: gathered)
                        .animation(.easeInOut(duration: 0.5), value: logoIn)
                }

                VStack(spacing: 14) {
                    TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { ctx in
                        let t = ctx.date.timeIntervalSinceReferenceDate
                        HStack(alignment: .center, spacing: 5) {
                            ForEach(0..<13, id: \.self) { i in
                                let center = 1.0 - abs(Double(i) - 6.0) / 7.0
                                let wave = 0.30 + 0.70 * abs(sin(t * 3.8 + Double(i) * 0.55))
                                Capsule()
                                    .fill(LinearGradient(
                                        colors: [Color(red: 1.0, green: 0.30, blue: 0.48),
                                                 Color(red: 0.66, green: 0.30, blue: 1.0)],
                                        startPoint: .top, endPoint: .bottom))
                                    .frame(width: 6, height: 10 + 54 * center * wave)
                            }
                        }
                        .frame(height: 68)
                        .padding(.horizontal, 24).padding(.vertical, 14)
                        .liquidGlass(radius: 999)
                    }
                    Text("Melodia")
                        .font(.system(size: 52, weight: .bold, design: .rounded))
                        .foregroundStyle(LinearGradient(
                            colors: [.white, Color(red: 1.0, green: 0.55, blue: 0.70)],
                            startPoint: .top, endPoint: .bottom))
                    Capsule()
                        .fill(LinearGradient(colors: [.pink, .purple],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: logoIn ? 120 : 0, height: 3)
                    Text("Your music, beautifully")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.72))
                }
                .scaleEffect(logoIn ? 1 : 0.72)
                .opacity(logoIn ? 1 : 0)
                .blur(radius: logoIn ? 0 : 8)
                .offset(y: 54)
            }
            .scaleEffect(leaving ? 1.25 : 1)
            .opacity(leaving ? 0 : 1)
            .blur(radius: leaving ? 12 : 0)
        }
        .contentShape(Rectangle())
        .onTapGesture { finish() }
        .onAppear {
            gathered = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) {
                withAnimation(.spring(response: 0.65, dampingFraction: 0.78)) { logoIn = true }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.15) { finish() }
            Task {
                let songs = await CatalogAPI.search("Flenn Didine Canon 16 SDM Cheb Hasni", limit: 15)
                await MainActor.run {
                    covers = songs.compactMap { $0.artworkLarge }
                }
            }
        }
    }

    @ViewBuilder func coverTile(_ i: Int) -> some View {
        if i < coverURLs.count, let url = URL(string: coverURLs[i]) {
            AsyncImage(url: url) { img in
                img.resizable().scaledToFill()
            } placeholder: { gradientTile(i) }
        } else {
            gradientTile(i)
        }
    }

    func gradientTile(_ i: Int) -> some View {
        let hues: [Double] = [0.95, 0.78, 0.62, 0.08, 0.45, 0.88, 0.55]
        return LinearGradient(
            colors: [Color(hue: hues[i % hues.count], saturation: 0.8, brightness: 0.95),
                     Color(hue: hues[(i + 2) % hues.count], saturation: 0.85, brightness: 0.55)],
            startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay(Image(systemName: "music.note")
                .font(.title3.weight(.semibold)).foregroundStyle(.white.opacity(0.92)))
    }
}

struct RootView: View {
    @EnvironmentObject var store: MusicStore
    @EnvironmentObject var player: Player
    @State private var tab = 0
    @State private var showPlayer = false
    @State private var showSplash = true
    @State private var tabCollapsed = false
    @State private var expandWork: DispatchWorkItem? = nil
    @Namespace private var artworkNS

    struct TabItem: Identifiable {
        let tag: Int; let name: String; let icon: String
        var id: Int { tag }
    }
    var tabItems: [TabItem] {
        [TabItem(tag: 0, name: "Home", icon: "play.circle.fill"),
         TabItem(tag: 1, name: "Library", icon: "music.note.list"),
         TabItem(tag: 2, name: "Favorites", icon: "heart.fill"),
         TabItem(tag: 4, name: "Download", icon: "arrow.down.circle.fill"),
         TabItem(tag: 3, name: "Search", icon: "magnifyingglass")]
    }

    func tabIcon(_ tag: Int) -> String {
        switch tag {
        case 0: return "house.fill"
        case 1: return "music.note.list"
        case 2: return "heart.fill"
        case 4: return "arrow.down.circle.fill"
        default: return "magnifyingglass"
        }
    }

    func expandTabs() {
        expandWork?.cancel()
        withAnimation(.spring(response: 0.5, dampingFraction: 0.82)) {
            tabCollapsed = false
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // Official embedded playback engine, kept behind Melodia's own
            // interface so tapping a song simply starts singing inside
            // Melodia (artwork, controls, mini-player, Now Playing).
            if let vid = player.current?.youtubeID {
                YouTubePlayerView(videoID: vid)
                    .frame(width: 320, height: 180)
                    .opacity(0.01)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            Group {
                switch tab {
                case 0:
                    HomeView(onScroll: { scrolling in
                        if scrolling {
                            expandWork?.cancel()
                            if !tabCollapsed {
                                withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                                    tabCollapsed = true
                                }
                            }
                            let work = DispatchWorkItem {
                                withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) {
                                    tabCollapsed = false
                                }
                            }
                            expandWork = work
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
                        } else if tabCollapsed {
                            expandWork?.cancel()
                            withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) {
                                tabCollapsed = false
                            }
                        }
                    })
                case 1: LibraryView()
                case 2: NavigationStack { FavoritesView() }
                case 4: DownloadView()
                default: SearchView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Apple Music behaviour, frame by frame from the video:
            // expanded = mini-player pill above the full tab bar;
            // scrolling collapses to ONE row — current tab in a glass
            // circle, mini-player capsule in the middle, Search in a
            // glass circle; middle tabs vanish. Tapping the collapsed
            // row (or stopping / scrolling back up) expands it again.
            Group {
                if tabCollapsed {
                    HStack(spacing: 10) {
                        Button { expandTabs() } label: {
                            Image(systemName: tabIcon(tab))
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.pink)
                                .frame(width: 52, height: 52)
                                .liquidGlass(radius: 999)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        if player.current != nil && !showPlayer {
                            MiniPlayer(namespace: artworkNS)
                                .onTapGesture {
                                    withAnimation(.spring(response: 0.55, dampingFraction: 0.82)) { showPlayer = true }
                                }
                        } else {
                            Spacer()
                        }
                        Button {
                            if tab == 3 { expandTabs() }
                            else {
                                withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                                    tab = 3; tabCollapsed = false
                                }
                            }
                        } label: {
                            Image(systemName: tab == 3 ? "house.fill" : "magnifyingglass")
                                .font(.system(size: 19, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 52, height: 52)
                                .liquidGlass(radius: 999)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 14)
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .bottom)))
                } else {
                    VStack(spacing: 10) {
                        if player.current != nil && !showPlayer {
                            MiniPlayer(namespace: artworkNS)
                                .padding(.horizontal, 14)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                                .onTapGesture {
                                    withAnimation(.spring(response: 0.55, dampingFraction: 0.82)) { showPlayer = true }
                                }
                        }
                        HStack(spacing: 0) {
                            ForEach(tabItems) { item in
                                let tag = item.tag
                                let name = item.name
                                let icon = item.icon
                                Button {
                                    withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                                        tab = tag
                                    }
                                } label: {
                                    VStack(spacing: 2) {
                                        Image(systemName: icon)
                                            .font(.system(size: 21, weight: .semibold))
                                        Text(name)
                                            .font(.system(size: 10, weight: .semibold))
                                    }
                                    .foregroundStyle(tab == tag ? Color.pink : Color.primary.opacity(0.75))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(Capsule().fill(tab == tag ? Color.primary.opacity(0.10) : Color.clear))
                                    .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .liquidGlass(radius: 999)
                        .padding(.horizontal, 14)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
                }
            }
            .padding(.bottom, 8)
            .animation(.spring(response: 0.5, dampingFraction: 0.82), value: tabCollapsed)
        }
        .overlay {
            if showSplash {
                SplashView {
                    withAnimation(.easeInOut(duration: 0.45)) { showSplash = false }
                }
                .transition(.opacity)
                .zIndex(10)
            }
        }
        .fullScreenCover(isPresented: $showPlayer) {
            FullPlayer(namespace: artworkNS, dismiss: {
                withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) { showPlayer = false }
            })
            .environmentObject(store)
            .environmentObject(player)
        }
        .animation(.spring(response: 0.5, dampingFraction: 0.85), value: player.current?.id)
        .alert("Melodia", isPresented: Binding(
            get: { player.notice != nil },
            set: { if !$0 { player.notice = nil } })) {
            Button("OK", role: .cancel) { player.notice = nil }
        } message: { Text(player.notice ?? "") }
        .onChange(of: player.current?.id) { _, _ in
            if player.current?.youtubeID != nil {
                withAnimation(.spring(response: 0.55, dampingFraction: 0.82)) { showPlayer = true }
            }
        }
    }
}

// MARK: - Rows & cards

struct TrackRow: View {
    @EnvironmentObject var store: MusicStore
    @EnvironmentObject var player: Player
    let track: Track
    var queue: [Track]
    @State private var heartPop = false
    @State private var showEdit = false

    var isCurrent: Bool { player.current?.id == track.id }

    /// Download from the three-dot menu, inside Melodia itself.
    /// Sources that allow downloading save a real offline file in
    /// Songs with progress + Downloaded mark; other sources save the
    /// song to the Library for in-app playback, with a clear notice.
    func downloadFromMenu() {
        if track.localFileName == nil && !track.isPreview && track.youtubeID == nil
            && !track.urlString.isEmpty {
            store.downloadTrack(track)
        } else {
            _ = store.addCatalogTrack(track)
            player.notice = "Saved to your Library. This source does not allow file downloading, so the song plays inside Melodia; direct MP3/M4A and Free Full songs download for offline."
        }
    }

    var body: some View {
        // Compact Spotify-style row: small rounded artwork, neat type,
        // small elegant actions, no oversized blocks.
        HStack(spacing: 11) {
            Artwork(track: track, size: 44, playing: isCurrent && player.isPlaying)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(track.title)
                    .font(.system(size: 15, weight: isCurrent ? .semibold : .medium))
                    .foregroundStyle(isCurrent ? Color.pink : .primary)
                    .lineLimit(1)
                let detail = [track.album, track.year, track.genre]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " • ")
                Text(detail.isEmpty ? track.artist : "\(track.artist) • \(detail)")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if track.isPreview {
                    Text("PREVIEW 30s").font(.system(size: 10, weight: .bold)).foregroundStyle(.pink)
                } else if track.youtubeID != nil {
                    Text("Full Song").font(.system(size: 10, weight: .bold)).foregroundStyle(.red)
                } else if track.isLocal && !track.urlString.isEmpty {
                    Text("Downloaded").font(.system(size: 10, weight: .bold)).foregroundStyle(.green)
                }
            }
            Spacer(minLength: 6)
            if let p = store.downloadProgress[track.id] {
                ProgressView(value: p).frame(width: 34)
            } else if track.localFileName == nil && !track.isPreview && track.youtubeID == nil && !track.urlString.isEmpty {
                Button { store.downloadTrack(track) } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 36)
                }.buttonStyle(.plain)
            } else if track.isLocal && !track.urlString.isEmpty {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 15)).foregroundStyle(.green)
            }
            if isCurrent { Equalizer(playing: player.isPlaying) }
            Button {
                store.toggleFavorite(track)
                heartPop = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { heartPop = false }
            } label: {
                Image(systemName: store.favorites.contains(track.id) ? "heart.fill" : "heart")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(store.favorites.contains(track.id) ? .pink : .secondary)
                    .frame(width: 32, height: 36)
                    .scaleEffect(heartPop ? 1.45 : 1.0)
                    .animation(.spring(response: 0.3, dampingFraction: 0.45), value: heartPop)
            }
            .buttonStyle(.plain)
            Menu {
                Button { player.play(track, queue: queue) } label: {
                    Label("Play", systemImage: "play.fill")
                }
                if track.localFileName != nil {
                    Label("Downloaded", systemImage: "checkmark.circle.fill")
                } else if store.downloadProgress[track.id] != nil {
                    Label("Downloading…", systemImage: "arrow.down.circle")
                } else {
                    Button { downloadFromMenu() } label: {
                        Label("Download", systemImage: "arrow.down.circle.fill")
                    }
                }
                if !store.tracks.contains(where: { $0.id == track.id }) {
                    Button { store.addCatalogTrack(track) } label: {
                        Label("Add to Library", systemImage: "plus")
                    }
                    ForEach(store.playlists) { pl in
                        Button {
                            let saved = store.addCatalogTrack(track)
                            if let i = store.playlists.firstIndex(where: { $0.id == pl.id }),
                               !store.playlists[i].trackIDs.contains(saved.id) {
                                store.playlists[i].trackIDs.insert(saved.id, at: 0); store.save()
                            }
                        } label: { Label("Add to \(pl.name)", systemImage: "list.bullet") }
                    }
                }
                Button { showEdit = true } label: { Label("Edit Song", systemImage: "pencil") }
                Button { store.toggleFavorite(track) } label: { Label("Favorites", systemImage: "heart") }
                if track.isLocal && !track.urlString.isEmpty {
                    Button { store.removeDownload(track) } label: {
                        Label("Remove Download", systemImage: "trash.slash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 3)
        .sheet(isPresented: $showEdit) { EditTrackView(track: track) }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                if isCurrent { player.toggle() } else { player.play(track, queue: queue) }
            }
        }
        .contextMenu {
            Button { player.play(track, queue: queue) } label: { Label("Play", systemImage: "play.fill") }
            if !store.tracks.contains(where: { $0.id == track.id }) {
                Button { store.addCatalogTrack(track) } label: { Label("Add to Library", systemImage: "plus") }
                ForEach(store.playlists) { pl in
                    Button {
                        let saved = store.addCatalogTrack(track)
                        if let i = store.playlists.firstIndex(where: { $0.id == pl.id }),
                           !store.playlists[i].trackIDs.contains(saved.id) {
                            store.playlists[i].trackIDs.insert(saved.id, at: 0); store.save()
                        }
                    } label: { Label("Add to \(pl.name)", systemImage: "list.bullet") }
                }
            }
            Button { showEdit = true } label: { Label("Edit Song", systemImage: "pencil") }
            Button { store.toggleFavorite(track) } label: { Label("Favorites", systemImage: "heart") }
            if track.localFileName == nil && !track.isPreview && track.youtubeID == nil && !track.urlString.isEmpty {
                Button { store.downloadTrack(track) } label: { Label("Download", systemImage: "arrow.down.circle.fill") }
            }
            if track.isLocal && !track.urlString.isEmpty {
                Button { store.removeDownload(track) } label: { Label("Remove Download", systemImage: "trash.slash") }
            }
            if !track.isExample {
                Button(role: .destructive) { store.deleteTrack(track) } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }
}

struct TrackList: View {
    let tracks: [Track]
    var body: some View {
        List {
            ForEach(tracks) { t in TrackRow(track: t, queue: tracks) }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }
}



/// Stable photo picker presented as its own sheet. The SwiftUI
/// PhotosPicker inside the Edit Song sheet was dismissing itself,
/// so cover picking goes through PHPickerViewController instead.
struct PhotoPickerSheet: UIViewControllerRepresentable {
    @Environment(\.dismiss) var dismiss
    var onPick: (Data) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ vc: PHPickerViewController, context: Context) {}
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: PhotoPickerSheet
        init(parent: PhotoPickerSheet) { self.parent = parent }
        func picker(_ picker: PHPickerViewController,
                    didFinishPicking results: [PHPickerResult]) {
            parent.dismiss()
            guard let provider = results.first?.itemProvider,
                  provider.canLoadObject(ofClass: UIImage.self) else { return }
            provider.loadObject(ofClass: UIImage.self) { object, _ in
                guard let img = object as? UIImage,
                      let data = img.jpegData(compressionQuality: 0.9) else { return }
                DispatchQueue.main.async { self.parent.onPick(data) }
            }
        }
    }
}

struct EditTrackView: View {
    @EnvironmentObject var store: MusicStore
    @EnvironmentObject var player: Player
    @Environment(\.dismiss) var dismiss
    let track: Track
    @State private var title = ""
    @State private var artist = ""
    @State private var album = ""
    @State private var genre = ""
    @State private var year = ""
    @State private var artworkFileName: String? = nil
    @State private var artworkURLString: String? = nil
    @State private var showPhotoPicker = false
    @State private var coverResults: [CatalogSong] = []
    @State private var searchingCover = false

    var previewTrack: Track {
        var t = track
        t.title = title; t.artist = artist
        t.artworkFileName = artworkFileName
        t.artworkURLString = artworkURLString
        return t
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 16) {
                        Artwork(track: previewTrack, size: 84)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        VStack(alignment: .leading, spacing: 14) {
                            Button { showPhotoPicker = true } label: {
                                Label("Choose from Photos", systemImage: "photo")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 16).padding(.vertical, 10)
                                    .liquidGlass(radius: 999)
                            }
                            .buttonStyle(.plain)
                            Button {
                                Task { await searchCover() }
                            } label: {
                                Group {
                                    if searchingCover { ProgressView() }
                                    else { Label("Search Cover", systemImage: "magnifyingglass") }
                                }
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 16).padding(.vertical, 10)
                                .liquidGlass(radius: 999)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if !coverResults.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(coverResults) { song in
                                    Button {
                                        artworkURLString = song.artworkLarge
                                        artworkFileName = nil
                                        if artist.isEmpty || artist == "Unknown Artist" {
                                            artist = song.artistName
                                        }
                                        if album.isEmpty { album = song.collectionName ?? "" }
                                    } label: {
                                        VStack(spacing: 4) {
                                            AsyncImage(url: song.artworkLarge.flatMap(URL.init)) { img in
                                                img.resizable().scaledToFill()
                                            } placeholder: { Color.gray.opacity(0.3) }
                                            .frame(width: 72, height: 72)
                                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .stroke(artworkURLString == song.artworkLarge ? Color.pink : .clear,
                                                        lineWidth: 2.5))
                                            Text(song.artistName).font(.caption2).lineLimit(1)
                                                .frame(width: 72)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                } header: { Text("Cover") }

                Section("Song") {
                    TextField("Title", text: $title)
                    TextField("Artist", text: $artist)
                    TextField("Album", text: $album)
                    TextField("Genre", text: $genre)
                    TextField("Year", text: $year).keyboardType(.numberPad)
                }
            }
            .navigationTitle("Edit Song")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                title = track.title
                artist = track.artist == "Unknown Artist" ? "" : track.artist
                album = track.album ?? ""
                genre = track.genre ?? ""
                year = track.year ?? ""
                artworkFileName = track.artworkFileName
                artworkURLString = track.artworkURLString
            }
            .sheet(isPresented: $showPhotoPicker) {
                PhotoPickerSheet { data in
                    if let name = store.saveCoverImage(data, for: track) {
                        artworkFileName = name
                        artworkURLString = nil
                    }
                }
                .ignoresSafeArea()
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    func searchCover() async {
        searchingCover = true
        defer { searchingCover = false }
        let term = [artist, title].filter { !$0.isEmpty }.joined(separator: " ")
        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        comps.queryItems = [URLQueryItem(name: "term", value: term),
                            URLQueryItem(name: "media", value: "music"),
                            URLQueryItem(name: "entity", value: "song"),
                            URLQueryItem(name: "limit", value: "12")]
        if let url = comps.url,
           let (data, _) = try? await URLSession.shared.data(from: url),
           let resp = try? JSONDecoder().decode(CatalogResponse.self, from: data) {
            coverResults = resp.results.filter { $0.artworkUrl100 != nil }
        }
    }

    func save() {
        var t = track
        t.title = title.trimmingCharacters(in: .whitespaces)
        let cleanArtist = artist.trimmingCharacters(in: .whitespaces)
        t.artist = cleanArtist.isEmpty ? track.artist : cleanArtist
        t.album = album.isEmpty ? nil : album
        t.genre = genre.isEmpty ? nil : genre
        t.year = year.isEmpty ? nil : year
        t.artworkFileName = artworkFileName
        t.artworkURLString = artworkURLString
        store.updateTrack(t)
        if player.current?.id == t.id {
            player.current = t
            player.refreshNowPlaying()
        }
        dismiss()
    }
}

struct BigCard: View {
    @EnvironmentObject var player: Player
    let track: Track
    var queue: [Track]

    var body: some View {
        Button { player.play(track, queue: queue) } label: {
            VStack(alignment: .leading, spacing: 8) {
                Artwork(track: track, size: 152,
                        playing: player.current?.id == track.id && player.isPlaying)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                Text(track.title).font(.headline).lineLimit(1)
                    .foregroundStyle(.primary)
                Text(track.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: 152, alignment: .leading)
            .padding(10)
            .liquidGlass(radius: 34)
            .contentShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Screens

struct HomeView: View {
    var onScroll: (Bool) -> Void = { _ in }
    @EnvironmentObject var store: MusicStore
    @EnvironmentObject var player: Player
    @State private var appeared = false
    @State private var chip = "All"
    @State private var trending: [Track] = []
    @State private var rapFR: [Track] = []
    @State private var rai: [Track] = []
    @State private var recommended: [Track] = []
    @State private var albums: [CatalogSong] = []
    @State private var artistCovers: [String: String] = [:]
    @State private var showSettings = false
    @State private var dynamicMixes: [(String, String, [Track])] = []

    let favouriteArtists = ["Flenn", "Didine Canon 16", "Cheb Hasni", "Cheb Momo",
                            "SDM", "Werenoi", "TIF", "Central Cee", "Soolking", "Djam"]

    /// Taste profile from actual listening: most-played artists first,
    /// then favorites/recents/library. Card names and covers follow it.
    var tasteArtists: [String] {
        var score: [String: Int] = [:]
        for t in store.tracks {
            let plays = store.playCounts[t.id.uuidString] ?? 0
            if plays > 0 { score[t.artist, default: 0] += plays * 3 }
            if store.favorites.contains(t.id) { score[t.artist, default: 0] += 4 }
        }
        for (i, t) in store.recentTracks.enumerated() {
            score[t.artist, default: 0] += max(1, 10 - i)
        }
        let ranked = score.sorted { $0.value > $1.value }.map { $0.key }
            .filter { $0 != "Unknown Artist" && !$0.isEmpty }
        return ranked.isEmpty ? favouriteArtists : ranked + favouriteArtists.filter { !ranked.contains($0) }
    }

    var tasteGenre: String? {
        var score: [String: Int] = [:]
        for t in store.tracks {
            if let g = t.genre, !g.isEmpty {
                score[g, default: 0] += 1 + (store.playCounts[t.id.uuidString] ?? 0)
            }
        }
        return score.max(by: { $0.value < $1.value })?.key
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    GeometryReader { geo in
                        Color.clear
                            .onChange(of: geo.frame(in: .named("homeScroll")).minY) { _, y in
                                onScroll(y < -60)
                            }
                    }
                    .frame(height: 0)
                    // Top chips, Spotify-style content, Apple Music look.
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 9) {
                            ForEach(["All", "Music", "Playlists", "Downloaded"], id: \.self) { c in
                                Button {
                                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { chip = c }
                                } label: {
                                    Text(c)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(chip == c ? .black : .primary)
                                        .padding(.horizontal, 18).padding(.vertical, 10)
                                        .background(Capsule().fill(chip == c ? Color.white : Color.clear))
                                        .liquidGlass(radius: 999)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if chip == "All" || chip == "Music" {
                        shortcutGrid
                        jumpBackIn
                        popularRadio
                        recentsSection
                        albumsSection
                        recommendedSection
                        artistsSection
                    }
                    if chip == "All" || chip == "Playlists" {
                        playlistsSection
                    }
                    if chip == "Downloaded" {
                        downloadedSection
                    }
                    if chip == "All" {
                        allSongsSection
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 2)
                .padding(.bottom, 150)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 14)
            }
            .coordinateSpace(name: "homeScroll")
            .navigationTitle("Melodia")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                Button { showSettings = true } label: { Image(systemName: "gearshape.fill") }
            }
            .sheet(isPresented: $showSettings) { SettingsView().environmentObject(player).environmentObject(store) }
            .task { await loadHome() }
            .onAppear {
                withAnimation(.spring(response: 0.7, dampingFraction: 0.85)) { appeared = true }
            }
        }
    }

    // MARK: Sections

    var shortcutGrid: some View {
        let top = tasteArtists.first ?? "Flenn"
        let second = tasteArtists.dropFirst().first ?? "SDM"
        let fallback = trending.isEmpty ? recommended : trending
        let items: [(String, String, [Track])] = [
            (store.recentTracks.isEmpty ? "\(top) Mix" : "Jump Back In",
             "clock.arrow.circlepath",
             store.recentTracks.isEmpty ? fallback : store.recentTracks),
            (store.favoriteTracks.isEmpty ? "Because You Like \(top)" : "Your Favorites",
             "heart.fill",
             store.favoriteTracks.isEmpty ? recommended : store.favoriteTracks),
            ("\(top) Radio", "dot.radiowaves.left.and.right",
             dynamicMixes.first(where: { $0.0.contains(top) })?.2 ?? rapFR),
            ("\(second) & More", "flame.fill",
             dynamicMixes.dropFirst().first?.2 ?? rai),
            (tasteGenre.map { "\($0) Mix" } ?? "Trending For You",
             "chart.line.uptrend.xyaxis", trending),
            ("Made For You", "sparkles", recommended),
        ]
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                   GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(items, id: \.0) { name, icon, tracks in
                Button {
                    let playable = tracks.isEmpty ? fallback : tracks
                    if let first = playable.first { player.play(first, queue: playable) }
                } label: {
                    HStack(spacing: 10) {
                        if let first = (tracks.isEmpty ? fallback : tracks).first {
                            Artwork(track: first, size: 46)
                                .clipShape(Circle())
                        } else {
                            Image(systemName: icon)
                                .font(.title3).foregroundStyle(.pink)
                                .frame(width: 46, height: 46)
                        }
                        Text(name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        Image(systemName: "play.circle.fill")
                            .foregroundStyle(.pink)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(minHeight: 62)
                    .liquidGlass(radius: 999)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder var jumpBackIn: some View {
        let tracks = store.recentTracks.isEmpty ? trending : store.recentTracks
        if !tracks.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("Jump back in")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(tracks.prefix(10)) { t in BigCard(track: t, queue: tracks) }
                    }.padding(.horizontal, 2)
                }
            }
        } else { loadingRow }
    }

    @ViewBuilder var popularRadio: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Made for you")
            if dynamicMixes.isEmpty && rapFR.isEmpty && rai.isEmpty {
                loadingRow
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(dynamicMixes, id: \.0) { name, subtitle, tracks in
                            radioCard(name: name, subtitle: subtitle, tracks: tracks)
                        }
                        if dynamicMixes.isEmpty {
                            radioCard(name: "\(tasteArtists.first ?? "Flenn") Radio",
                                      subtitle: tasteArtists.prefix(2).joined(separator: ", "),
                                      tracks: rapFR)
                            radioCard(name: tasteGenre.map { "\($0) Radio" } ?? "Top Hits Radio",
                                      subtitle: "Trending now", tracks: trending)
                        }
                    }.padding(.horizontal, 2)
                }
            }
        }
    }

    func radioCard(name: String, subtitle: String, tracks: [Track]) -> some View {
        Button {
            let playable = tracks.isEmpty ? trending : tracks
            if let first = playable.first { player.play(first, queue: playable) }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .bottomLeading) {
                    if let first = tracks.first {
                        Artwork(track: first, size: 142)
                    } else {
                        LinearGradient(colors: [.pink, .purple],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                            .frame(width: 142, height: 142)
                    }
                    Image(systemName: "play.circle.fill")
                        .font(.title.weight(.bold)).foregroundStyle(.white)
                        .padding(10)
                        .shadow(color: .black.opacity(0.5), radius: 6)
                }
                .frame(width: 142, height: 142)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                Text(name).font(.headline).foregroundStyle(.primary).lineLimit(1)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: 142, alignment: .leading)
            .padding(10)
            .liquidGlass(radius: 34)
            .contentShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder var recentsSection: some View {
        if !store.recentTracks.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("Recents")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(store.recentTracks.prefix(10)) { t in
                            BigCard(track: t, queue: store.recentTracks)
                        }
                    }.padding(.horizontal, 2)
                }
            }
        }
    }

    @ViewBuilder var albumsSection: some View {
        if !albums.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("Popular albums and singles")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(albums.prefix(12)) { song in
                            Button { playAlbumSong(song) } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    AsyncImage(url: song.artworkLarge.flatMap(URL.init)) { img in
                                        img.resizable().scaledToFill()
                                    } placeholder: {
                                        LinearGradient(colors: [.pink, .purple],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                                    }
                                    .frame(width: 142, height: 142)
                                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                                    .shadow(color: .black.opacity(0.30), radius: 14, y: 8)
                                    Text(song.collectionName ?? song.trackName)
                                        .font(.headline).foregroundStyle(.primary).lineLimit(1)
                                    Text(song.artistName)
                                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .frame(width: 142, alignment: .leading)
                                .padding(10)
                                .liquidGlass(radius: 34)
                                .contentShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }.padding(.horizontal, 2)
                }
            }
        }
    }

    @ViewBuilder var recommendedSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Recommended for today")
            if recommended.isEmpty {
                loadingRow
            } else {
                ForEach(recommended.prefix(6)) { t in
                    TrackRow(track: t, queue: recommended)
                    Divider().opacity(0.5)
                }
            }
        }
    }

    @ViewBuilder var artistsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Your favourite artists")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 18) {
                    ForEach(Array(tasteArtists.prefix(10)), id: \.self) { artist in
                        Button { playArtist(artist) } label: {
                            VStack(spacing: 8) {
                                AsyncImage(url: artistCovers[artist].flatMap(URL.init)) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: {
                                    LinearGradient(colors: [.pink, .purple],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                                        .overlay(Text(String(artist.prefix(1)))
                                            .font(.title.bold()).foregroundStyle(.white))
                                }
                                .frame(width: 104, height: 104)
                                .clipShape(Circle())
                                .shadow(color: .black.opacity(0.30), radius: 12, y: 7)
                                Text(artist)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary).lineLimit(1)
                                    .frame(width: 104)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }.padding(.horizontal, 2)
            }
        }
    }

    @ViewBuilder var playlistsSection: some View {
        if !store.playlists.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("Your Playlists")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(store.playlists) { pl in
                            VStack(alignment: .leading, spacing: 8) {
                                PlaylistCoverEditor(playlist: pl, size: 150)
                                NavigationLink { PlaylistDetail(playlistID: pl.id) } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(pl.name).font(.headline).lineLimit(1)
                                            .foregroundStyle(.primary)
                                        Text("\(pl.trackIDs.count) songs").font(.subheadline).foregroundStyle(.secondary)
                                    }
                                    .frame(width: 150, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }.frame(width: 150)
                        }
                    }.padding(.horizontal, 2)
                }
            }
        }
    }

    @ViewBuilder var downloadedSection: some View {
        let dl = store.songsNewestFirst.filter { $0.localFileName != nil }
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Downloaded")
            if dl.isEmpty {
                Text("Download songs from the Download tab and they appear here, ready offline.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                ForEach(dl) { t in
                    TrackRow(track: t, queue: dl)
                    Divider().opacity(0.5)
                }
            }
        }
    }

    @ViewBuilder var allSongsSection: some View {
        if !store.tracks.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("All Songs")
                ForEach(store.songsNewestFirst.prefix(10)) { t in
                    TrackRow(track: t, queue: store.songsNewestFirst)
                    Divider().opacity(0.5)
                }
            }
        }
    }

    var loadingRow: some View {
        HStack(spacing: 10) { ProgressView(); Text("Loading songs…").foregroundStyle(.secondary) }
    }

    func sectionTitle(_ s: String) -> some View {
        Text(s).font(.title2.bold())
    }

    // MARK: Loading & playback (everything plays inside Melodia)

    func loadHome() async {
        // Sequential full-song shelves (parallel bursts get bot-checked
        // on mobile networks), each backed by the rich catalog so Home
        // is never empty.
        if trending.isEmpty {
            trending = await YouTubeSearch.fetchSafe("top songs 2026 official audio", limit: 15)
            if trending.isEmpty { trending = await catalogSearch("top hits 2026").map { $0.asTrack() } }
        }
        if rapFR.isEmpty {
            rapFR = await YouTubeSearch.fetchSafe("Flenn Didine Canon 16 SDM Werenoi rap algérien français official audio", limit: 15)
            if rapFR.isEmpty { rapFR = await catalogSearch("Flenn SDM Werenoi").map { $0.asTrack() } }
        }
        if rai.isEmpty {
            rai = await YouTubeSearch.fetchSafe("Cheb Hasni Cheb Momo raï algérien official audio", limit: 15)
            if rai.isEmpty { rai = await catalogSearch("Cheb Hasni Cheb Momo").map { $0.asTrack() } }
        }
        if recommended.isEmpty {
            recommended = await YouTubeSearch.fetchSafe("Flenn Didine Canon 16 Cheb Hasni recommended official audio", limit: 15)
            if recommended.isEmpty { recommended = await catalogSearch("Didine Canon 16").map { $0.asTrack() } }
        }
        if dynamicMixes.isEmpty {
            var mixes: [(String, String, [Track])] = []
            for artist in tasteArtists.prefix(3) {
                var tracks = await YouTubeSearch.fetchSafe("\(artist) official audio", limit: 15)
                if tracks.isEmpty {
                    tracks = await catalogSearch(artist).map { $0.asTrack() }
                }
                if !tracks.isEmpty {
                    mixes.append(("\(artist) Mix",
                                  "Because you listen to \(artist)", tracks))
                }
            }
            if let genre = tasteGenre {
                let tracks = await catalogSearch(genre).map { $0.asTrack() }
                if !tracks.isEmpty {
                    mixes.append(("\(genre) Mix", "Your favourite sound", tracks))
                }
            }
            if !recommended.isEmpty {
                mixes.append(("Daily Mix", "Made from your taste today", recommended))
            }
            dynamicMixes = mixes
        }
        if albums.isEmpty { albums = await catalogSearch(tasteArtists.prefix(3).joined(separator: " ")) }
        if artistCovers.isEmpty {
            for artist in tasteArtists.prefix(10) {
                if let song = await catalogSearch(artist).first,
                   let art = song.artworkLarge {
                    artistCovers[artist] = art
                }
            }
        }
    }

    func catalogSearch(_ term: String) async -> [CatalogSong] {
        await CatalogAPI.search(term, limit: 15)
    }

    func playAlbumSong(_ song: CatalogSong) {
        Task {
            let hints = [(title: song.trackName, artist: song.artistName, artwork: song.artworkLarge)]
            if let results = try? await YouTubeSearch.smart(
                term: "\(song.artistName) \(song.trackName)", hints: hints),
               let first = results.first {
                await MainActor.run { player.play(first, queue: results) }
            } else {
                let preview = song.asTrack()
                await MainActor.run { player.play(preview, queue: [preview]) }
            }
        }
    }

    func playArtist(_ artist: String) {
        Task {
            let results = await YouTubeSearch.fetchSafe("\(artist) official audio", limit: 15)
            if let first = results.first {
                await MainActor.run { player.play(first, queue: results) }
            } else if let song = await catalogSearch(artist).first {
                let preview = song.asTrack()
                await MainActor.run { player.play(preview, queue: [preview]) }
            }
        }
    }
}

struct PlaylistCover: View {
    @EnvironmentObject var store: MusicStore
    let playlist: Playlist
    var size: CGFloat = 52
    var body: some View {
        ZStack {
            if let name = playlist.coverFileName, let img = ArtworkCache.image(named: name) {
                Image(uiImage: img).resizable().scaledToFill()
            } else if let urlStr = playlist.coverArtworkURLString, let url = URL(string: urlStr) {
                AsyncImage(url: url) { img in img.resizable().scaledToFill() } placeholder: { gradient }
            } else if let first = playlist.trackIDs.compactMap({ store.track($0) }).first {
                Artwork(track: first, size: size)
            } else { gradient.overlay(Image(systemName: "music.note.list").foregroundStyle(.white).font(.system(size: size * 0.4))) }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.16, style: .continuous))
    }
    var gradient: LinearGradient {
        let hue = playlist.coverHue ?? 0.95
        return LinearGradient(colors: [Color(hue: hue, saturation: 0.8, brightness: 0.95),
                                       Color(hue: (hue + 0.16).truncatingRemainder(dividingBy: 1), saturation: 0.85, brightness: 0.6)],
                              startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}


/// Tapping the playlist picture frame edits its cover; tapping anywhere
/// else on the card/row opens the playlist's songs.
struct PlaylistCoverEditor: View {
    @EnvironmentObject var store: MusicStore
    let playlist: Playlist
    var size: CGFloat = 52
    @State private var showPhotoPicker = false
    var body: some View {
        Button { showPhotoPicker = true } label: {
            PlaylistCover(playlist: playlist, size: size)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Change playlist cover")
        .sheet(isPresented: $showPhotoPicker) {
            PhotoPickerSheet { data in
                store.setPlaylistCover(data, playlistID: playlist.id)
            }
            .ignoresSafeArea()
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var player: Player
    @EnvironmentObject var store: MusicStore
    @Environment(\.dismiss) var dismiss
    @AppStorage("melodia.offlineOnly") private var offlineOnly = false
    @AppStorage("melodia.sleepMinutes") private var sleepMinutes = 0
    @State private var confirmClear = false
    var downloaded: [Track] { store.tracks.filter { $0.localFileName != nil && !$0.urlString.isEmpty } }
    var body: some View {
        NavigationStack {
            Form {
                Section("Playback") {
                    Toggle("Offline Only", isOn: $offlineOnly)
                    Picker("Sleep Timer", selection: $sleepMinutes) {
                        Text("Off").tag(0); Text("15 minutes").tag(15); Text("30 minutes").tag(30); Text("60 minutes").tag(60)
                    }
                    .onChange(of: sleepMinutes) { _, v in player.setSleepTimer(minutes: v) }
                }
                Section("Downloads") {
                    HStack {
                        Text("Downloaded songs")
                        Spacer()
                        Text("\(downloaded.count)").foregroundStyle(.secondary)
                    }
                    Button(role: .destructive) { confirmClear = true } label: {
                        Text("Remove All Downloads")
                    }
                    .disabled(downloaded.isEmpty)
                }
                Section("About") {
                    Text("Melodia plays full songs right inside the app, plus your Files and MP3 links, and free songs you can download for offline listening.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
            .confirmationDialog("Remove all downloads?", isPresented: $confirmClear,
                                titleVisibility: .visible) {
                Button("Remove Downloads", role: .destructive) {
                    for t in downloaded { store.removeDownload(t) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Downloaded files are deleted from this phone. Songs imported from Files stay.")
            }
        }
        .presentationBackground(.ultraThinMaterial)
    }
}

struct RadioView: View {
    @EnvironmentObject var store: MusicStore
    @State private var stations: [(String, String, [Track])] = []
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    if stations.isEmpty {
                        HStack(spacing: 10) { ProgressView(); Text("Loading stations…").foregroundStyle(.secondary) }
                    }
                    ForEach(stations, id: \.0) { name, subtitle, tracks in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(name).font(.title2.bold())
                            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 16) { ForEach(tracks) { t in BigCard(track: t, queue: tracks) } }
                            }
                        }
                    }
                }.padding(20).padding(.bottom, 90)
            }
            .navigationTitle("Radio")
            .task {
                if stations.isEmpty {
                    async let a = YouTubeSearch.fetchSafe("rap français mix 2026 official audio", limit: 12)
                    async let b = YouTubeSearch.fetchSafe("top hits radio mix official audio", limit: 12)
                    async let c = YouTubeSearch.fetchSafe("chill beats radio official audio", limit: 12)
                    stations = [("Rap FR Radio", "SDM, Werenoi, TIF and more", await a),
                                ("Top Hits Radio", "The biggest songs right now", await b),
                                ("Chill Radio", "Relax and unwind", await c)]
                }
            }
        }
    }
}

struct LibraryView: View {
    @EnvironmentObject var store: MusicStore
    @State private var showAdd = false
    @State private var showImporter = false
    @State private var importStatus: String? = nil

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { PlaylistsView() } label: { libraryRow("Playlists", "music.note.list") }
                    NavigationLink { ArtistsView() } label: { libraryRow("Artists", "music.mic") }
                    NavigationLink { AlbumsView() } label: { libraryRow("Albums", "square.stack.fill") }
                    NavigationLink { SongsView() } label: { libraryRow("Songs", "music.note") }
                    NavigationLink { FavoritesView() } label: { libraryRow("Favorites", "heart.fill") }
                    NavigationLink { DownloadedView() } label: { libraryRow("Downloaded", "arrow.down.circle.fill") }
                }
                Section("Recently Added") {
                    ForEach(store.songsNewestFirst.prefix(10)) { t in TrackRow(track: t, queue: store.songsNewestFirst) }
                }
            }
            .listStyle(.plain)
                .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.large)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button { showImporter = true } label: {
                            Image(systemName: "folder.badge.plus")
                        }
                        Button { showAdd = true } label: { Image(systemName: "plus.circle.fill") }
                    }
                }
                .sheet(isPresented: $showAdd) { AddTrackView().environmentObject(store) }
                .sheet(isPresented: $showImporter) {
                    DocumentPicker { urls in
                        showImporter = false
                        handleImport(.success(urls)) { importStatus = $0 }
                    }
                    .ignoresSafeArea()
                }
                .alert("Import from Files", isPresented: Binding(
                    get: { importStatus != nil },
                    set: { if !$0 { importStatus = nil } })) {
                    Button("OK", role: .cancel) { importStatus = nil }
                } message: {
                    Text(importStatus ?? "")
                }
        }
    }

    func libraryRow(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).foregroundStyle(Color(red: 0.98, green: 0.18, blue: 0.28)).frame(width: 28)
            Text(title).font(.body)
        }.padding(.vertical, 4)
    }

    func handleImport(_ result: Result<[URL], Error>, done: @escaping (String) -> Void) {
        switch result {
        case .success(let urls) where !urls.isEmpty:
            Task {
                let r = await store.importFiles(urls)
                await MainActor.run {
                    if r.added > 0 && r.skipped == 0 {
                        done("Added \(r.added) song(s) from your files 🎵")
                    } else if r.added > 0 {
                        done("Added \(r.added) song(s), skipped \(r.skipped) (already added or unreadable).")
                    } else {
                        done("No songs added — files already exist or could not be read.")
                    }
                }
            }
        case .failure:
            done("Could not open the files. Try again.")
        default:
            break
        }
    }
}

struct DocumentPicker: UIViewControllerRepresentable {
    var onPick: ([URL]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: AudioImport.types, asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }
    }
}

enum AudioImport {
    static var types: [UTType] {
        var list: [UTType] = [.audio]
        for ext in ["mp3", "m4a", "aac", "wav", "flac", "aiff", "caf", "ogg", "opus", "webm", "mp4"] {
            if let t = UTType(filenameExtension: ext) { list.append(t) }
        }
        return list
    }
}

struct AddTrackView: View {
    @EnvironmentObject var store: MusicStore
    @Environment(\.dismiss) var dismiss
    @State private var title = ""
    @State private var artist = ""
    @State private var url = ""
    @State private var lyrics = ""
    @State private var showImporter = false
    @State private var importing = false
    @State private var importStatus: String? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        showImporter = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "folder.badge.plus")
                                .font(.title2)
                                .foregroundStyle(.pink)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Import from Files")
                                    .font(.headline).foregroundStyle(.primary)
                                Text("Choose one or more songs from your phone — MP3 / M4A / WAV / FLAC")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if importing { ProgressView() }
                        }
                        .padding(.vertical, 6)
                    }
                    .disabled(importing)
                    if let importStatus {
                        Text(importStatus).font(.subheadline).foregroundStyle(.pink)
                    }
                } footer: {
                    Text("Songs are copied into Melodia and stay after closing the app. Titles and artwork are read automatically.")
                }
                Section("Or with a direct MP3 link") {
                    TextField("Title", text: $title)
                    TextField("Artist", text: $artist)
                    TextField("Direct MP3 link", text: $url)
                        .keyboardType(.URL).autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                Section("Lyrics (optional)") {
                    TextEditor(text: $lyrics).frame(minHeight: 110)
                }
            }
            .navigationTitle("Add Song")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        store.addTrack(title: title, artist: artist, url: url, lyrics: lyrics)
                        dismiss()
                    }
                    .disabled(title.isEmpty || URL(string: url) == nil)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(.ultraThinMaterial)
        .sheet(isPresented: $showImporter) {
            DocumentPicker { urls in
                showImporter = false
                importing = true
                importStatus = nil
                Task {
                    let r = await store.importFiles(urls)
                    await MainActor.run {
                        importing = false
                        if r.added > 0 && r.skipped == 0 {
                            dismiss()
                        } else if r.added > 0 {
                            importStatus = "Added \(r.added) song(s), skipped \(r.skipped) (already added or unreadable)."
                        } else {
                            importStatus = "No songs added — files already exist or could not be read."
                        }
                    }
                }
            }
            .ignoresSafeArea()
        }
    }
}

struct SongsView: View {
    @EnvironmentObject var store: MusicStore
    var body: some View { TrackList(tracks: store.songsNewestFirst).navigationTitle("Songs") }
}
struct DownloadedView: View {
    @EnvironmentObject var store: MusicStore
    var body: some View {
        Group {
            if store.tracks.filter(\.isLocal).isEmpty {
                ContentUnavailableView("No downloads", systemImage: "arrow.down.circle",
                    description: Text("Download songs to listen offline."))
            } else { TrackList(tracks: store.songsNewestFirst.filter(\.isLocal)) }
        }.navigationTitle("Downloaded")
    }
}
struct ArtistsView: View {
    @EnvironmentObject var store: MusicStore
    var artists: [String] { Array(Set(store.tracks.map(\.artist))).sorted() }
    var body: some View {
        Group {
            if artists.isEmpty {
                ContentUnavailableView("No artists yet", systemImage: "music.mic",
                    description: Text("Import or download songs and their artists appear here."))
            } else {
                List(artists, id: \.self) { artist in
                    NavigationLink(artist) { TrackList(tracks: store.songsNewestFirst.filter { $0.artist == artist }).navigationTitle(artist) }
                }.listStyle(.plain)
            }
        }.navigationTitle("Artists")
    }
}
struct AlbumsView: View {
    @EnvironmentObject var store: MusicStore
    var albums: [String] { Array(Set(store.tracks.compactMap(\.album))).sorted() }
    var body: some View {
        Group {
            if albums.isEmpty {
                ContentUnavailableView("No albums yet", systemImage: "square.stack.fill",
                    description: Text("Songs with album info appear here."))
            } else {
                List(albums, id: \.self) { album in
                    NavigationLink(album) { TrackList(tracks: store.songsNewestFirst.filter { $0.album == album }).navigationTitle(album) }
                }.listStyle(.plain)
            }
        }.navigationTitle("Albums")
    }
}

struct PlaylistsView: View {
    @EnvironmentObject var store: MusicStore
    @State private var newName = ""
    @State private var showNew = false

    var body: some View {
            List {
                ForEach(store.playlists) { pl in
                    HStack(spacing: 12) {
                        PlaylistCoverEditor(playlist: pl, size: 52)
                        NavigationLink {
                            PlaylistDetail(playlistID: pl.id)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(pl.name).font(.body.weight(.medium))
                                Text("\(pl.trackIDs.count) songs")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                    }
                }
                .onDelete { idx in store.playlists.remove(atOffsets: idx) }
            }
            .listStyle(.plain)
            .navigationTitle("Playlists")
            .toolbar {
                Button { showNew = true } label: { Image(systemName: "plus.circle.fill") }
            }
            .alert("New Playlist", isPresented: $showNew) {
                TextField("Name", text: $newName)
                Button("Create") {
                    if !newName.isEmpty {
                        withAnimation(.spring()) {
                            store.playlists.append(Playlist(name: newName))
                        }
                        newName = ""
                    }
                }
                Button("Cancel", role: .cancel) { newName = "" }
            }
    }
}

struct PlaylistDetail: View {
    @EnvironmentObject var store: MusicStore
    @Environment(\.dismiss) var dismiss
    let playlistID: UUID
    @State private var showPicker = false
    @State private var showEdit = false
    @State private var editName = ""
    @State private var editDetails = ""
    @State private var showPhotoPicker = false

    var playlist: Playlist? { store.playlists.first { $0.id == playlistID } }
    var tracks: [Track] { (playlist?.trackIDs ?? []).compactMap { store.track($0) } }
    func update(_ change: (inout Playlist) -> Void) {
        if let i = store.playlists.firstIndex(where: { $0.id == playlistID }) {
            change(&store.playlists[i]); store.save()
        }
    }

    var body: some View {
        List {
            if let pl = playlist {
                Section {
                    VStack(spacing: 12) {
                        PlaylistCoverEditor(playlist: pl, size: 190)
                        Text(pl.name).font(.title2.bold())
                        if let d = pl.details, !d.isEmpty {
                            Text(d).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Text("\(tracks.count) songs").font(.subheadline).foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Button { showPhotoPicker = true } label: {
                                Label("Change Cover", systemImage: "photo")
                                    .padding(.horizontal, 14).padding(.vertical, 8)
                                    .liquidGlass(radius: 999)
                            }
                            .buttonStyle(.plain)
                            ShareLink(item: pl.name + "\n" + tracks.map { "\($0.title) — \($0.artist)" }.joined(separator: "\n")) {
                                Label("Share", systemImage: "square.and.arrow.up")
                            }
                        }
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.pink)
                        HStack(spacing: 10) {
                            ForEach([0.95, 0.75, 0.55, 0.35, 0.12, 0.0], id: \.self) { hue in
                                Button {
                                    update { $0.coverHue = hue; $0.coverArtworkURLString = nil; $0.coverFileName = nil }
                                } label: {
                                    Circle().fill(LinearGradient(colors: [Color(hue: hue, saturation: 0.8, brightness: 0.95),
                                                                          Color(hue: (hue + 0.16).truncatingRemainder(dividingBy: 1), saturation: 0.85, brightness: 0.6)],
                                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                                        .frame(width: 34, height: 34)
                                }.buttonStyle(.plain)
                            }
                        }
                        if let first = tracks.first, first.artworkURLString != nil {
                            Button("Use First Song Cover") {
                                update { $0.coverArtworkURLString = first.artworkURLString; $0.coverFileName = nil }
                            }.font(.subheadline.weight(.semibold)).foregroundStyle(.pink)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
            }
            Section {
                ForEach(tracks) { t in TrackRow(track: t, queue: tracks) }
                    .onMove { from, to in
                        update { $0.trackIDs.move(fromOffsets: from, toOffset: to) }
                    }
                    .onDelete { idx in
                        update { $0.trackIDs.remove(atOffsets: idx) }
                    }
            }
        }
        .listStyle(.plain)
            .navigationTitle(playlist?.name ?? "Playlist")
            .toolbar {
                EditButton()
                Button { showPicker = true } label: { Image(systemName: "plus") }
                Menu {
                    Button {
                        editName = playlist?.name ?? ""; editDetails = playlist?.details ?? ""; showEdit = true
                    } label: { Label("Rename / Description", systemImage: "pencil") }
                    Button(role: .destructive) {
                        store.playlists.removeAll { $0.id == playlistID }; dismiss()
                    } label: { Label("Delete Playlist", systemImage: "trash") }
                } label: { Image(systemName: "ellipsis.circle") }
            }
            .alert("Playlist Settings", isPresented: $showEdit) {
                TextField("Name", text: $editName)
                TextField("Description", text: $editDetails)
                Button("Save") {
                    if !editName.isEmpty { update { $0.name = editName; $0.details = editDetails } }
                }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(isPresented: $showPhotoPicker) {
                PhotoPickerSheet { data in
                    store.setPlaylistCover(data, playlistID: playlistID)
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showPicker) {
                NavigationStack {
                    List(store.tracks) { t in
                        Button {
                            if let i = store.playlists.firstIndex(where: { $0.id == playlistID }),
                               !store.playlists[i].trackIDs.contains(t.id) {
                                store.playlists[i].trackIDs.insert(t.id, at: 0)
                            }
                            showPicker = false
                        } label: {
                            HStack {
                                Artwork(track: t, size: 44)
                                VStack(alignment: .leading) {
                                    Text(t.title).foregroundStyle(.primary)
                                    Text(t.artist).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .navigationTitle("Add Song")
                }
                .presentationBackground(.ultraThinMaterial)
            }
    }
}

struct FavoritesView: View {
    @EnvironmentObject var store: MusicStore
    var body: some View {
            Group {
                if store.favoriteTracks.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "heart").font(.system(size: 48)).foregroundStyle(.pink)
                        Text("No favorites yet").font(.headline)
                        Text("Tap the heart on any song").foregroundStyle(.secondary)
                    }
                    .padding(30).liquidGlass(radius: 28)
                } else {
                    TrackList(tracks: store.favoriteTracks)
                }
            }
            .navigationTitle("Favorites")
            .navigationBarTitleDisplayMode(.large)
    }
}

enum YouTubeSearch {
    enum SearchError: LocalizedError {
        case network(String)
        case blocked(Int)
        case noData
        var errorDescription: String? {
            switch self {
            case .network(let m): return "Could not reach YouTube. Check your connection and try again. (\(m))"
            case .blocked(let code): return "YouTube refused the search (HTTP \(code)). Try again in a moment."
            case .noData: return "YouTube returned no readable results. Check your connection and try again."
            }
        }
    }

    /// Safe wrapper for Home/Radio shelves: empty on failure, never crashes.
    static func fetchSafe(_ term: String, limit: Int = 25) async -> [Track] {
        (try? await fetch(term, limit: limit)) ?? []
    }

    static func fetch(_ term: String, limit: Int = 25) async throws -> [Track] {
        // On some mobile networks YouTube answers the desktop page with a
        // consent/bot shell containing no videoId at all. Try several
        // legitimate page variants sequentially (never a parallel burst,
        // which itself triggers bot checks) until one parses.
        let variants: [(String, String, String, String)] = [
            ("en", "US", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36", "en-US,en;q=0.9"),
            ("fr", "DZ", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15", "fr-FR,fr;q=0.9,en;q=0.8"),
            ("en", "GB", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36", "en-GB,en;q=0.9"),
        ]
        var lastError: Error = SearchError.noData
        for (hl, gl, ua, lang) in variants {
            do {
                return try await fetchOnce(term, limit: limit, hl: hl, gl: gl, ua: ua, lang: lang)
            } catch {
                lastError = error
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
        }
        throw lastError
    }

    private static func fetchOnce(_ term: String, limit: Int, hl: String, gl: String,
                                  ua: String, lang: String) async throws -> [Track] {
        var comps = URLComponents(string: "https://www.youtube.com/results")!
        comps.queryItems = [URLQueryItem(name: "search_query", value: term),
                            URLQueryItem(name: "hl", value: hl),
                            URLQueryItem(name: "gl", value: gl)]
        var req = URLRequest(url: comps.url!)
        req.timeoutInterval = 20
        // A mobile User-Agent makes YouTube redirect to m.youtube.com, whose
        // page contains no videoId JSON at all (verified externally).
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue(lang, forHTTPHeaderField: "Accept-Language")
        req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        req.setValue("CONSENT=YES+cb.20240101-00-p0.en+FX+000; SOCS=CAI", forHTTPHeaderField: "Cookie")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            throw SearchError.network(error.localizedDescription)
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw SearchError.blocked(http.statusCode)
        }
        guard let html = String(data: data, encoding: .utf8),
              html.contains("\"videoId\"") else { throw SearchError.noData }
        var seen = Set<String>(); var out: [Track] = []
        func clean(_ raw: String) -> String {
            let wrapped = "\"" + raw + "\""
            if let d = wrapped.data(using: .utf8),
               let v = try? JSONDecoder().decode(String.self, from: d) { return v }
            return raw
        }
        func add(_ vid: String, _ title: String, _ artist: String) {
            guard !seen.contains(vid), out.count < limit else { return }
            seen.insert(vid)
            out.append(Track(title: title, artist: artist,
                             urlString: "https://www.youtube.com/watch?v=" + vid,
                             hue: Double(abs(title.hashValue) % 100) / 100.0,
                             artworkURLString: "https://i.ytimg.com/vi/" + vid + "/hqdefault.jpg",
                             youtubeID: vid))
        }
        let patterns = [
            #""videoId":"([A-Za-z0-9_-]{11})".*?"title":\{"runs":\[\{"text":"((?:[^"\\]|\\.)*)"\}\].*?"(?:ownerText|longBylineText)":\{"runs":\[\{"text":"((?:[^"\\]|\\.)*)""#,
            #""videoId":"([A-Za-z0-9_-]{11})".*?"title":\{"simpleText":"((?:[^"\\]|\\.)*)"\}.*?"(?:ownerText|longBylineText)":\{"runs":\[\{"text":"((?:[^"\\]|\\.)*)""#,
            #""videoId":"([A-Za-z0-9_-]{11})".*?"title":\{"runs":\[\{"text":"((?:[^"\\]|\\.)*)""#,
            #""videoId":"([A-Za-z0-9_-]{11})".*?"title":\{"simpleText":"((?:[^"\\]|\\.)*)""#,
        ]
        let ns = html as NSString
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for m in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
                let vid = ns.substring(with: m.range(at: 1))
                let title = clean(ns.substring(with: m.range(at: 2)))
                let artist = m.numberOfRanges > 3 && m.range(at: 3).location != NSNotFound
                    ? clean(ns.substring(with: m.range(at: 3))) : ""
                add(vid, title, artist)
                if out.count >= limit { break }
            }
            if out.count >= min(limit, 8) { break }
        }
        // Last resort: bare videoIds + oEmbed titles.
        if out.isEmpty,
           let regex = try? NSRegularExpression(pattern: #""videoId":"([A-Za-z0-9_-]{11})""#) {
            var ids: [String] = []
            for m in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
                let vid = ns.substring(with: m.range(at: 1))
                if !ids.contains(vid) { ids.append(vid) }
                if ids.count >= 10 { break }
            }
            for vid in ids {
                if let oe = URL(string: "https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=\(vid)&format=json"),
                   let (d, _) = try? await URLSession.shared.data(from: oe),
                   let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                   let title = obj["title"] as? String {
                    add(vid, title, obj["author_name"] as? String ?? "")
                }
            }
        }
        if out.isEmpty { throw SearchError.noData }
        return out
    }

    /// Comprehensive song search: several YouTube phrasings in parallel,
    /// plus catalog-guided lookups ("artist title official audio") so a
    /// song known to the catalog is found full-length even when a plain
    /// query ranks videos/talks above it. Results are merged, deduped and
    /// ranked: exact title and official audio first, covers/karaoke/live
    /// pushed down unless the user asked for them.
    static func smart(term: String,
                      hints: [(title: String, artist: String, artwork: String?)] = []) async throws -> [Track] {
        var queries: [(String, Int)] = [("\(term) official audio", 30),
                                        (term, 20)]
        for hint in hints.prefix(3) {
            queries.append(("\(hint.artist) \(hint.title) official audio", 40))
        }
        // Sequential on purpose: parallel bursts get bot-checked on
        // mobile networks and every query fails at once.
        var batches: [(Int, [Track])] = []
        for (q, weight) in queries {
            if let tracks = try? await fetch(q, limit: 20), !tracks.isEmpty {
                batches.append((weight, tracks))
            }
            if batches.count >= 2 { break }
        }
        func norm(_ text: String) -> String {
            text.lowercased()
                .folding(options: .diacriticInsensitive, locale: .current)
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        let termNorm = norm(term)
        let tokens = termNorm.split(separator: " ").map(String.init).filter { $0.count > 1 }
        let penalties = ["karaoke", "instrumental", "cover", "reaction", "tutorial",
                         "slowed", "sped up", "nightcore", "8d audio", "live session", "concert"]
        var best: [String: (track: Track, score: Int)] = [:]
        for (weight, tracks) in batches {
            for (index, var track) in tracks.enumerated() {
                let titleNorm = norm(track.title)
                let artistNorm = norm(track.artist)
                var score = weight + max(0, 20 - index)
                if titleNorm == termNorm { score += 60 }
                if titleNorm.contains(termNorm) { score += 35 }
                for token in tokens {
                    if titleNorm.contains(token) { score += 8 }
                    if artistNorm.contains(token) { score += 6 }
                }
                if titleNorm.contains("official audio") || titleNorm.contains("audio officiel") { score += 25 }
                if titleNorm.contains("official") || titleNorm.contains("officiel") { score += 12 }
                if artistNorm.contains("official") || artistNorm.contains("officiel") || artistNorm.contains("vevo") { score += 10 }
                for bad in penalties where titleNorm.contains(bad) && !termNorm.contains(bad) {
                    score -= 30
                }
                // Enrich with catalog artwork / clean names on a match.
                for hint in hints where norm(hint.title) == titleNorm
                    || (titleNorm.contains(norm(hint.title)) && artistNorm.contains(norm(hint.artist))) {
                    if let art = hint.artwork { track.artworkURLString = art }
                    track.album = track.album ?? hint.artist
                    score += 20
                    break
                }
                let key = track.youtubeID ?? norm(track.title + track.artist)
                if let existing = best[key] {
                    if score > existing.score { best[key] = (track, score) }
                } else {
                    best[key] = (track, score)
                }
            }
        }
        let ranked = best.values.sorted { $0.score > $1.score }.map { $0.track }
        if ranked.isEmpty { throw SearchError.noData }
        return Array(ranked.prefix(30))
    }
}

// MARK: - Real song search (iTunes Search API, official 30s previews)

struct CatalogSong: Identifiable, Decodable {
    var trackId: Int
    var trackName: String
    var artistName: String
    var collectionName: String?
    var artworkUrl100: String?
    var previewUrl: String?
    var primaryGenreName: String?
    var releaseDate: String?
    var largeArtwork: String? = nil
    var id: Int { trackId }
    var artworkLarge: String? {
        largeArtwork ?? artworkUrl100?.replacingOccurrences(of: "100x100bb", with: "600x600bb")
    }
    func asTrack() -> Track {
        Track(title: trackName, artist: artistName, urlString: previewUrl ?? "",
              hue: Double(abs(trackName.hashValue) % 100) / 100.0,
              album: collectionName, artworkURLString: artworkLarge, isPreview: true,
              genre: primaryGenreName, year: releaseDate.map { String($0.prefix(4)) })
    }
}

struct CatalogResponse: Decodable { var results: [CatalogSong] }

/// Spotify-scale catalog coverage from legitimate public catalogs.
/// Spotify's own search API requires app credentials / user OAuth and
/// its web search page ships no track data, so Melodia merges the two
/// large public catalogs that need no account: Deezer and iTunes
/// (several storefronts). Together they cover most of what Spotify
/// lists, with real covers, albums and playable previews; tapping a
/// result resolves and plays the full song inside Melodia.
enum CatalogAPI {
    struct DeezerResponse: Decodable {
        struct Item: Decodable {
            var id: Int; var title: String; var preview: String?
            var artist: Artist; var album: Album
            struct Artist: Decodable { var name: String }
            struct Album: Decodable { var title: String?; var cover_xl: String?; var cover_big: String?; var cover_medium: String? }
        }
        var data: [Item]
    }

    static func search(_ term: String, limit: Int = 30) async -> [CatalogSong] {
        async let deezer = deezerSearch(term, limit: limit)
        async let itunes = itunesSearch(term, limit: limit)
        let (d, i) = await (deezer, itunes)
        func norm(_ t: String) -> String {
            t.lowercased().folding(options: .diacriticInsensitive, locale: .current)
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        let termNorm = norm(term)
        var seen = Set<String>(); var merged: [(CatalogSong, Int)] = []
        for (index, song) in (d + i).enumerated() {
            let key = norm(song.trackName) + "|" + norm(song.artistName)
            if seen.contains(key) { continue }
            seen.insert(key)
            var score = 100 - index
            let title = norm(song.trackName), artist = norm(song.artistName)
            if title == termNorm { score += 80 }
            if title.contains(termNorm) { score += 40 }
            if artist.contains(termNorm) { score += 30 }
            for token in termNorm.split(separator: " ") {
                if title.contains(token) { score += 6 }
                if artist.contains(token) { score += 5 }
            }
            merged.append((song, score))
        }
        return merged.sorted { $0.1 > $1.1 }.map { $0.0 }
    }

    private static func deezerSearch(_ term: String, limit: Int) async -> [CatalogSong] {
        var comps = URLComponents(string: "https://api.deezer.com/search")!
        comps.queryItems = [URLQueryItem(name: "q", value: term),
                            URLQueryItem(name: "limit", value: String(limit))]
        guard let url = comps.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let resp = try? JSONDecoder().decode(DeezerResponse.self, from: data)
        else { return [] }
        return resp.data.map { item in
            CatalogSong(trackId: -item.id, trackName: item.title, artistName: item.artist.name,
                        collectionName: item.album.title,
                        artworkUrl100: item.album.cover_medium ?? item.album.cover_big,
                        previewUrl: item.preview, primaryGenreName: nil, releaseDate: nil,
                        largeArtwork: item.album.cover_xl ?? item.album.cover_big)
        }
    }

    private static func itunesSearch(_ term: String, limit: Int) async -> [CatalogSong] {
        var all: [CatalogSong] = []
        for country in ["DZ", "FR", "US"] {
            var comps = URLComponents(string: "https://itunes.apple.com/search")!
            comps.queryItems = [URLQueryItem(name: "term", value: term),
                                URLQueryItem(name: "media", value: "music"),
                                URLQueryItem(name: "entity", value: "song"),
                                URLQueryItem(name: "country", value: country),
                                URLQueryItem(name: "limit", value: String(limit))]
            if let url = comps.url,
               let (data, _) = try? await URLSession.shared.data(from: url),
               let resp = try? JSONDecoder().decode(CatalogResponse.self, from: data) {
                all += resp.results.filter { $0.previewUrl != nil }
                if !all.isEmpty { break }
            }
        }
        return all
    }
}

struct SearchView: View {
    @EnvironmentObject var store: MusicStore
    @EnvironmentObject var player: Player
    @State private var query = ""
    @State private var scope = 0
    @State private var catalog: [CatalogSong] = []
    @State private var searching = false
    @State private var searchError: String? = nil
    @State private var addedIDs: Set<Int> = []
    @State private var youtube: [Track] = []
    @State private var youtubeError: String? = nil
    @State private var youtubeSearching = false
    @State private var audius: [Track] = []
    @State private var audiusError: String? = nil
    @State private var recentSearches: [String] = UserDefaults.standard.stringArray(forKey: "melodia.recentSearches") ?? []

    var libraryResults: [Track] {
        if query.isEmpty { return store.songsNewestFirst }
        return store.songsNewestFirst.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
            $0.artist.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    recentlySearchedView
                } else {
                    searchResultsView
                }
            }
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $query, prompt: "Artists, Songs, Lyrics, and More")
            .onSubmit(of: .search) { rememberSearch(query) }
            .task(id: query) {
                await searchCatalog()
                if Task.isCancelled { return }
                async let yt: Void = searchYouTube()
                async let au: Void = searchAudius()
                _ = await (yt, au)
            }
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: catalog.count)
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: youtube.count)
        }
    }

    func rememberSearch(_ term: String) {
        let t = term.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        recentSearches.removeAll { $0.caseInsensitiveCompare(t) == .orderedSame }
        recentSearches.insert(t, at: 0)
        recentSearches = Array(recentSearches.prefix(12))
        UserDefaults.standard.set(recentSearches, forKey: "melodia.recentSearches")
    }

    @ViewBuilder var recentlySearchedView: some View {
        List {
            if !recentSearches.isEmpty {
                Section {
                    ForEach(recentSearches, id: \.self) { term in
                        Button {
                            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { query = term }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                                Text(term).foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    HStack {
                        Text("Recently Searched")
                        Spacer()
                        Button("Clear") {
                            withAnimation {
                                recentSearches = []
                                UserDefaults.standard.removeObject(forKey: "melodia.recentSearches")
                            }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.pink)
                        .textCase(nil)
                    }
                }
            } else {
                ContentUnavailableView("Search", systemImage: "magnifyingglass",
                    description: Text("Artists, songs, albums and lyrics — all in one place."))
            }
        }
        .listStyle(.plain)
        .transition(.opacity)
    }

    /// One comprehensive search, Apple Music style: query suggestions,
    /// artist (circular), albums and songs with covers, full-song
    /// results, every row playable, three-dot Download everywhere.
    @ViewBuilder var searchResultsView: some View {
        List {
            // Live query suggestions
            let suggestions = Array(Set(catalog.prefix(8).map { $0.artistName } +
                                       catalog.prefix(8).map { "\($0.artistName) \($0.trackName)" }))
                .filter { $0.caseInsensitiveCompare(query) != .orderedSame }
                .prefix(3)
            if !suggestions.isEmpty {
                Section {
                    ForEach(Array(suggestions), id: \.self) { term in
                        Button {
                            rememberSearch(term)
                            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { query = term }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                                Text(term.lowercased()).foregroundStyle(.primary).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            // Artists (circular)
            let artists = Array(Set(catalog.map { $0.artistName })).prefix(4)
            if !artists.isEmpty {
                Section {
                    ForEach(Array(artists), id: \.self) { artist in
                        NavigationLink {
                            ArtistPage(artist: artist,
                                       cover: catalog.first(where: { $0.artistName == artist })?.artworkLarge)
                        } label: {
                            HStack(spacing: 12) {
                                AsyncImage(url: catalog.first(where: { $0.artistName == artist })?.artworkLarge.flatMap(URL.init)) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: {
                                    LinearGradient(colors: [.pink, .purple],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                                }
                                .frame(width: 48, height: 48)
                                .clipShape(Circle())
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(artist).foregroundStyle(.primary).lineLimit(1)
                                    Text("Artist").font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            // Albums / singles
            let albums = catalog.filter { $0.collectionName != nil }.prefix(5)
            if !albums.isEmpty {
                Section {
                    ForEach(Array(albums)) { song in
                        NavigationLink {
                            AlbumPage(song: song)
                        } label: {
                            HStack(spacing: 12) {
                                AsyncImage(url: song.artworkLarge.flatMap(URL.init)) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: {
                                    LinearGradient(colors: [.pink, .purple],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                                }
                                .frame(width: 48, height: 48)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(song.collectionName ?? song.trackName)
                                        .foregroundStyle(.primary).lineLimit(1)
                                    Text("Album • \(song.artistName)")
                                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            // Songs (full results first, catalog playable always)
            if !youtube.isEmpty || !catalog.isEmpty {
                Section {
                    ForEach(youtube) { t in TrackRow(track: t, queue: youtube) }
                    ForEach(catalog.prefix(15)) { song in catalogSongRow(song) }
                } header: { Text("Songs") }
            } else if youtubeSearching || searching {
                HStack { Spacer(); ProgressView("Searching…"); Spacer() }
            } else {
                ContentUnavailableView.search(text: query)
            }
            if !audius.isEmpty {
                Section {
                    ForEach(audius.prefix(8)) { t in TrackRow(track: t, queue: audius) }
                } header: { Text("Free Full Songs") }
            }
        }
        .listStyle(.plain)
        .transition(.opacity)
    }

    @ViewBuilder func catalogSongRow(_ song: CatalogSong) -> some View {
        HStack(spacing: 11) {
            Button {
                rememberSearch("\(song.artistName) \(song.trackName)")
                playSuggestion(song)
            } label: {
                HStack(spacing: 11) {
                    AsyncImage(url: song.artworkLarge.flatMap(URL.init)) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
                        LinearGradient(colors: [.pink, .purple],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(song.trackName).foregroundStyle(.primary).lineLimit(1)
                        Text("Song • \(song.artistName)")
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Menu {
                Button { playSuggestion(song) } label: { Label("Play", systemImage: "play.fill") }
                Button {
                    _ = store.addCatalogTrack(song.asTrack())
                    player.notice = "Saved to Songs. Catalog songs play inside Melodia; direct MP3/M4A and Free Full songs download for offline."
                } label: { Label("Download", systemImage: "arrow.down.circle.fill") }
                NavigationLink {
                    ArtistPage(artist: song.artistName, cover: song.artworkLarge)
                } label: { Label("Go to Artist", systemImage: "music.mic") }
                NavigationLink {
                    AlbumPage(song: song)
                } label: { Label("Go to Album", systemImage: "square.stack.fill") }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    /// Spotify-style live suggestions as the user types: real songs with
    /// covers and artists. Tapping one plays the full song inside Melodia.
    @ViewBuilder var suggestionsView: some View {
        if !catalog.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Suggestions")
                    .font(.caption.weight(.bold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(catalog.prefix(10)) { song in
                            Button { playSuggestion(song) } label: {
                                HStack(spacing: 9) {
                                    AsyncImage(url: song.artworkUrl100.flatMap(URL.init)) { img in
                                        img.resizable().scaledToFill()
                                    } placeholder: {
                                        LinearGradient(colors: [.pink, .purple],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                                    }
                                    .frame(width: 38, height: 38)
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(song.trackName)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(.primary).lineLimit(1)
                                        Text(song.artistName)
                                            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Image(systemName: "play.circle.fill")
                                        .foregroundStyle(.pink)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 7)
                                .liquidGlass(radius: 999)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
            .padding(.bottom, 8)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    /// Play the full song for a suggestion, inside Melodia itself.
    func playSuggestion(_ song: CatalogSong) {
        Task {
            let hints = [(title: song.trackName, artist: song.artistName, artwork: song.artworkLarge)]
            if let results = try? await YouTubeSearch.smart(
                term: "\(song.artistName) \(song.trackName)", hints: hints),
               let first = results.first {
                await MainActor.run { player.play(first, queue: results) }
            } else {
                // Full-song source unreachable right now: play the
                // catalog preview immediately instead of doing nothing.
                let preview = song.asTrack()
                await MainActor.run { player.play(preview, queue: [preview]) }
            }
        }
    }

    /// Songs tab: full-song results when available; otherwise the rich
    /// catalog itself (real covers/albums, playable) — never a dead
    /// failure screen while songs are known.
    @ViewBuilder var songsList: some View {
        if query.trimmingCharacters(in: .whitespaces).isEmpty {
            ContentUnavailableView("Search any song", systemImage: "magnifyingglass",
                description: Text("Type a song or artist name."))
        } else if youtube.isEmpty && catalog.isEmpty && (youtubeSearching || searching) {
            ProgressView("Searching…").frame(maxHeight: .infinity)
        } else if youtube.isEmpty && catalog.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            List {
                if !youtube.isEmpty {
                    Section {
                        ForEach(youtube) { t in
                            TrackRow(track: t, queue: youtube)
                                .contextMenu {
                                    Button { addFull(t) } label: { Label("Add to Library", systemImage: "plus") }
                                }
                        }
                    } header: { Text("Songs") }
                }
                if !catalog.isEmpty {
                    Section {
                        ForEach(catalog) { song in
                            HStack(spacing: 11) {
                            Button { playSuggestion(song) } label: {
                                HStack(spacing: 11) {
                                    AsyncImage(url: song.artworkLarge.flatMap(URL.init)) { img in
                                        img.resizable().scaledToFill()
                                    } placeholder: {
                                        LinearGradient(colors: [.pink, .purple],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                                    }
                                    .frame(width: 44, height: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(song.trackName).font(.system(size: 15, weight: .medium))
                                            .foregroundStyle(.primary).lineLimit(1)
                                        Text(song.collectionName.map { "\(song.artistName) • \($0)" } ?? song.artistName)
                                            .font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "play.circle.fill").foregroundStyle(.pink)
                                }
                            }
                            .buttonStyle(.plain)
                                    Menu {
                                        Button { playSuggestion(song) } label: {
                                            Label("Play", systemImage: "play.fill")
                                        }
                                        Button {
                                            _ = store.addCatalogTrack(song.asTrack())
                                            player.notice = "Saved to Songs. Catalog songs play inside Melodia; direct MP3/M4A and Free Full songs download for offline."
                                        } label: {
                                            Label("Download", systemImage: "arrow.down.circle.fill")
                                        }
                                        Button { store.toggleFavorite(song.asTrack()) } label: {
                                            Label("Favorites", systemImage: "heart")
                                        }
                                    } label: {
                                        Image(systemName: "ellipsis")
                                            .font(.system(size: 17, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 30, height: 36)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                            }
                        }
                    } header: {
                        Text(youtube.isEmpty ? "Songs" : "More Songs")
                    } footer: {
                        Text("Tap any song and it starts playing right here in Melodia.")
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    @ViewBuilder var catalogList: some View {
        if query.trimmingCharacters(in: .whitespaces).isEmpty {
            ContentUnavailableView("Search real songs",
                systemImage: "magnifyingglass",
                description: Text("Find any song, play its official preview, and add it to your library."))
        } else if searching && catalog.isEmpty && scope == 2 {
            ProgressView("Searching…").frame(maxHeight: .infinity)
        } else if let searchError, catalog.isEmpty {
            ContentUnavailableView("Search failed", systemImage: "wifi.exclamationmark",
                description: Text(searchError))
        } else if catalog.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            List {
                Section {
                    ForEach(catalog) { song in catalogRow(song) }
                } header: {
                    Text("Songs")
                } footer: {
                    Text("Catalog results play the official 30-second preview provided by Apple. Add your own files from Library to play full songs.")
                }
            }
            .listStyle(.plain)
        }
    }

    @ViewBuilder func fullList(tracks: [Track], emptyTitle: String, error: String? = nil, isSearching: Bool? = nil, footer: String) -> some View {
        if query.trimmingCharacters(in: .whitespaces).isEmpty {
            ContentUnavailableView(emptyTitle, systemImage: "magnifyingglass",
                description: Text("Type a song or artist name."))
        } else if (isSearching ?? searching) && tracks.isEmpty {
            ProgressView("Searching…").frame(maxHeight: .infinity)
        } else if let error, tracks.isEmpty {
            ContentUnavailableView("Search failed", systemImage: "wifi.exclamationmark",
                description: Text(error))
        } else if tracks.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            List {
                Section {
                    ForEach(tracks) { t in
                        TrackRow(track: t, queue: tracks)
                            .contextMenu {
                                Button { addFull(t) } label: { Label("Add to Library", systemImage: "plus") }
                                ForEach(store.playlists) { pl in
                                    Button { addFull(t, playlist: pl) } label: { Label("Add to \(pl.name)", systemImage: "list.bullet") }
                                }
                            }
                            .swipeActions {
                                Button { addFull(t) } label: { Label("Add", systemImage: "plus") }.tint(.pink)
                            }
                    }
                } footer: { Text(footer) }
            }
            .listStyle(.plain)
        }
    }

    func addFull(_ t: Track, playlist: Playlist? = nil) {
        let track = store.addCatalogTrack(t)
        if let playlist, let i = store.playlists.firstIndex(where: { $0.id == playlist.id }),
           !store.playlists[i].trackIDs.contains(track.id) {
            store.playlists[i].trackIDs.insert(track.id, at: 0); store.save()
        }
    }

    func searchYouTube() async {
        let term = query.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { youtube = []; youtubeError = nil; return }
        if Task.isCancelled { return }
        youtubeSearching = true
        defer { youtubeSearching = false }
        do {
            let hints = catalog.prefix(6).map { (title: $0.trackName, artist: $0.artistName, artwork: $0.artworkLarge) }
            let results = try await YouTubeSearch.smart(term: term, hints: hints)
            if !Task.isCancelled { youtube = results; youtubeError = nil }
        } catch {
            if !Task.isCancelled {
                youtube = []
                youtubeError = (error as? LocalizedError)?.errorDescription
                    ?? "Could not reach YouTube. Check your connection and try again."
            }
        }
    }

    struct AudiusResponse: Decodable {
        struct Item: Decodable {
            var id: String; var title: String
            var artwork: [String: String]?
            var user: User; var is_downloadable: Bool?
            struct User: Decodable { var name: String }
        }
        var data: [Item]
    }

    func searchAudius() async {
        let term = query.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { audius = []; audiusError = nil; return }
        var comps = URLComponents(string: "https://discoveryprovider.audius.co/v1/tracks/search")!
        comps.queryItems = [URLQueryItem(name: "query", value: term),
                            URLQueryItem(name: "app_name", value: "Melodia"),
                            URLQueryItem(name: "limit", value: "25")]
        guard let (data, _) = try? await URLSession.shared.data(from: comps.url!),
              let resp = try? JSONDecoder().decode(AudiusResponse.self, from: data) else {
            if !Task.isCancelled { audiusError = "Could not reach Audius. Check your connection and try again." }
            return
        }
        audiusError = nil
        if !Task.isCancelled {
            audius = resp.data.map { item in
                Track(title: item.title, artist: item.user.name,
                      urlString: "https://discoveryprovider.audius.co/v1/tracks/\(item.id)/stream?app_name=Melodia",
                      hue: Double(abs(item.title.hashValue) % 100) / 100.0,
                      artworkURLString: item.artwork?["480x480"] ?? item.artwork?["150x150"],
                      isDownloadable: item.is_downloadable)
            }
        }
    }

    func catalogRow(_ song: CatalogSong) -> some View {
        HStack(spacing: 12) {
            AsyncImage(url: song.artworkUrl100.flatMap(URL.init)) { img in
                img.resizable().scaledToFill()
            } placeholder: {
                LinearGradient(colors: [.pink, .purple], startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay(Image(systemName: "music.note").foregroundStyle(.white))
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(song.trackName).font(.body).lineLimit(1)
                Text(song.artistName).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                if let album = song.collectionName {
                    Text(album).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            Spacer()
            Text("PREVIEW").font(.caption2.weight(.bold)).foregroundStyle(.pink)
            Menu {
                Button { addToLibrary(song) } label: {
                    Label(addedIDs.contains(song.trackId) ? "In Library" : "Add to Library",
                          systemImage: addedIDs.contains(song.trackId) ? "checkmark" : "plus")
                }
                ForEach(store.playlists) { pl in
                    Button { addToLibrary(song, playlist: pl) } label: {
                        Label("Add to \(pl.name)", systemImage: "list.bullet")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(.pink)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            let t = song.asTrack()
            player.play(t, queue: catalog.map { $0.asTrack() })
        }
    }

    func addToLibrary(_ song: CatalogSong, playlist: Playlist? = nil) {
        let track = store.addCatalogTrack(song.asTrack())
        addedIDs.insert(song.trackId)
        if let playlist, let i = store.playlists.firstIndex(where: { $0.id == playlist.id }),
           !store.playlists[i].trackIDs.contains(track.id) {
            store.playlists[i].trackIDs.insert(track.id, at: 0)
            store.save()
        }
    }

    func searchCatalog() async {
        let term = query.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { catalog = []; return }
        try? await Task.sleep(nanoseconds: 150_000_000)
        if Task.isCancelled { return }
        searching = true
        defer { searching = false }
        let results = await CatalogAPI.search(term)
        if Task.isCancelled { return }
        catalog = results
        searchError = results.isEmpty ? "Check your connection and try again." : nil
    }
}


// MARK: - Artist & Album pages (Apple Music style)

struct ArtistPage: View {
    @EnvironmentObject var store: MusicStore
    @EnvironmentObject var player: Player
    let artist: String
    var cover: String? = nil
    @State private var songs: [CatalogSong] = []
    @State private var loading = true

    var albums: [CatalogSong] {
        var seen = Set<String>()
        return songs.filter { song in
            guard let album = song.collectionName else { return false }
            return seen.insert(album).inserted
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                AsyncImage(url: (cover ?? songs.first?.artworkLarge).flatMap(URL.init)) { img in
                    img.resizable().scaledToFill()
                } placeholder: {
                    LinearGradient(colors: [.pink, .purple],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                }
                .frame(width: 170, height: 170)
                .clipShape(Circle())
                .padding(.top, 12)
                Text(artist).font(.title.bold()).multilineTextAlignment(.center)
                HStack(spacing: 14) {
                    Button { playSongs(shuffled: false) } label: {
                        Label("Play", systemImage: "play.fill")
                            .fontWeight(.semibold)
                            .padding(.horizontal, 34).padding(.vertical, 11)
                            .background(Capsule().fill(.white))
                            .foregroundStyle(.black)
                    }
                    .buttonStyle(.plain)
                    Button { playSongs(shuffled: true) } label: {
                        Image(systemName: "shuffle")
                            .font(.headline)
                            .frame(width: 46, height: 46)
                            .liquidGlass(radius: 999)
                    }
                    .buttonStyle(.plain)
                    Button {
                        for song in songs { _ = store.addCatalogTrack(song.asTrack()) }
                        player.notice = "Added \(songs.count) songs to your Library."
                    } label: {
                        Image(systemName: "plus")
                            .font(.headline)
                            .frame(width: 46, height: 46)
                            .liquidGlass(radius: 999)
                    }
                    .buttonStyle(.plain)
                }
                if loading {
                    ProgressView("Loading…").padding(.top, 20)
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Top Songs").font(.title2.bold())
                        ForEach(Array(songs.prefix(8).enumerated()), id: \.element.id) { index, song in
                            songRow(song, number: index + 1)
                            Divider().opacity(0.4)
                        }
                    }
                    if !albums.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Albums").font(.title2.bold())
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 16) {
                                    ForEach(albums.prefix(10)) { song in
                                        NavigationLink { AlbumPage(song: song) } label: {
                                            VStack(alignment: .leading, spacing: 7) {
                                                AsyncImage(url: song.artworkLarge.flatMap(URL.init)) { img in
                                                    img.resizable().scaledToFill()
                                                } placeholder: {
                                                    LinearGradient(colors: [.pink, .purple],
                                                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                                                }
                                                .frame(width: 142, height: 142)
                                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                                Text(song.collectionName ?? song.trackName)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.primary).lineLimit(1)
                                                Text(song.releaseDate.map { String($0.prefix(4)) } ?? "")
                                                    .font(.caption).foregroundStyle(.secondary)
                                            }
                                            .frame(width: 142, alignment: .leading)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(20).padding(.bottom, 150)
        }
        .navigationTitle(artist)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            songs = await CatalogAPI.search(artist, limit: 30)
                .filter { $0.artistName.localizedCaseInsensitiveContains(artist) || artist.localizedCaseInsensitiveContains($0.artistName) }
            if songs.isEmpty { songs = await CatalogAPI.search(artist, limit: 30) }
            loading = false
        }
    }

    @ViewBuilder func songRow(_ song: CatalogSong, number: Int) -> some View {
        HStack(spacing: 12) {
            Text("\(number)").foregroundStyle(.secondary).frame(width: 22)
            Button { playSong(song) } label: {
                HStack(spacing: 12) {
                    AsyncImage(url: song.artworkLarge.flatMap(URL.init)) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
                        LinearGradient(colors: [.pink, .purple],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(song.trackName).foregroundStyle(.primary).lineLimit(1)
                        Text(song.collectionName ?? artist)
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Menu {
                Button { playSong(song) } label: { Label("Play", systemImage: "play.fill") }
                Button {
                    _ = store.addCatalogTrack(song.asTrack())
                    player.notice = "Saved to Songs. Catalog songs play inside Melodia; direct MP3/M4A and Free Full songs download for offline."
                } label: { Label("Download", systemImage: "arrow.down.circle.fill") }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(.secondary)
                    .frame(width: 30, height: 40).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    func playSong(_ song: CatalogSong) {
        Task {
            let hints = [(title: song.trackName, artist: song.artistName, artwork: song.artworkLarge)]
            if let results = try? await YouTubeSearch.smart(
                term: "\(song.artistName) \(song.trackName)", hints: hints),
               let first = results.first {
                await MainActor.run { player.play(first, queue: results) }
            } else {
                let preview = song.asTrack()
                await MainActor.run { player.play(preview, queue: [preview]) }
            }
        }
    }

    func playSongs(shuffled: Bool) {
        guard let first = shuffled ? songs.randomElement() : songs.first else { return }
        player.shuffle = shuffled
        playSong(first)
    }
}

struct AlbumPage: View {
    @EnvironmentObject var store: MusicStore
    @EnvironmentObject var player: Player
    let song: CatalogSong
    @State private var tracks: [CatalogSong] = []
    @State private var loading = true

    var albumName: String { song.collectionName ?? song.trackName }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                AsyncImage(url: song.artworkLarge.flatMap(URL.init)) { img in
                    img.resizable().scaledToFill()
                } placeholder: {
                    LinearGradient(colors: [.pink, .purple],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                }
                .frame(width: 260, height: 260)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.top, 12)
                VStack(spacing: 4) {
                    Text(albumName).font(.title2.bold()).multilineTextAlignment(.center)
                    NavigationLink {
                        ArtistPage(artist: song.artistName, cover: song.artworkLarge)
                    } label: {
                        Text(song.artistName).font(.headline).foregroundStyle(.pink)
                    }
                    Text([song.primaryGenreName, song.releaseDate.map { String($0.prefix(4)) }]
                        .compactMap { $0 }.joined(separator: " • "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 14) {
                    Button { playAlbum(shuffled: true) } label: {
                        Image(systemName: "shuffle")
                            .font(.headline)
                            .frame(width: 46, height: 46)
                            .liquidGlass(radius: 999)
                    }
                    .buttonStyle(.plain)
                    Button { playAlbum(shuffled: false) } label: {
                        Label("Play", systemImage: "play.fill")
                            .fontWeight(.semibold)
                            .padding(.horizontal, 40).padding(.vertical, 11)
                            .background(Capsule().fill(.white))
                            .foregroundStyle(.black)
                    }
                    .buttonStyle(.plain)
                    Button {
                        for t in tracks { _ = store.addCatalogTrack(t.asTrack()) }
                        player.notice = "Added \(tracks.count) songs to your Library."
                    } label: {
                        Image(systemName: "plus")
                            .font(.headline)
                            .frame(width: 46, height: 46)
                            .liquidGlass(radius: 999)
                    }
                    .buttonStyle(.plain)
                }
                if loading {
                    ProgressView("Loading…").padding(.top, 16)
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                            HStack(spacing: 12) {
                                Text("\(index + 1)").foregroundStyle(.secondary).frame(width: 24)
                                Button { playTrack(track) } label: {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(track.trackName).foregroundStyle(.primary).lineLimit(1)
                                        Text(track.artistName)
                                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Menu {
                                    Button { playTrack(track) } label: { Label("Play", systemImage: "play.fill") }
                                    Button {
                                        _ = store.addCatalogTrack(track.asTrack())
                                        player.notice = "Saved to Songs. Catalog songs play inside Melodia; direct MP3/M4A and Free Full songs download for offline."
                                    } label: { Label("Download", systemImage: "arrow.down.circle.fill") }
                                } label: {
                                    Image(systemName: "ellipsis").foregroundStyle(.secondary)
                                        .frame(width: 30, height: 40).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            Divider().opacity(0.4)
                        }
                    }
                }
            }
            .padding(20).padding(.bottom, 150)
        }
        .navigationTitle(albumName)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let results = await CatalogAPI.search("\(song.artistName) \(albumName)", limit: 30)
            let inAlbum = results.filter { ($0.collectionName ?? "") == albumName }
            tracks = inAlbum.isEmpty ? [song] : inAlbum
            loading = false
        }
    }

    func playTrack(_ track: CatalogSong) {
        Task {
            let hints = [(title: track.trackName, artist: track.artistName, artwork: track.artworkLarge)]
            if let results = try? await YouTubeSearch.smart(
                term: "\(track.artistName) \(track.trackName)", hints: hints),
               let first = results.first {
                await MainActor.run { player.play(first, queue: results) }
            } else {
                let preview = track.asTrack()
                await MainActor.run { player.play(preview, queue: [preview]) }
            }
        }
    }

    func playAlbum(shuffled: Bool) {
        guard let first = shuffled ? tracks.randomElement() : tracks.first else { return }
        player.shuffle = shuffled
        playTrack(first)
    }
}

// MARK: - Download tab (paste a link, get the song with its real cover)

struct LinkAnalysis: Identifiable {
    var id = UUID()
    var title: String
    var artist: String
    var album: String? = nil
    var genre: String? = nil
    var year: String? = nil
    var artworkURLString: String? = nil
    var downloadURLString: String? = nil   // nil = platform does not allow downloading
    var sourceFormat: String = "mp3"
    var sourceName: String = "Direct link"
    var youtubeID: String? = nil
    var note: String? = nil
    var fileSize: Int64? = nil
}

enum LinkAnalyzer {
    static let audioExts = ["mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "aiff", "caf"]

    static func cleanName(_ raw: String) -> String {
        var s = raw.removingPercentEncoding ?? raw
        s = s.replacingOccurrences(of: "_", with: " ")
             .replacingOccurrences(of: "+", with: " ")
        for junk in ["(Official Audio)", "(Official Video)", "[Official Audio]",
                     "(official audio)", "(Audio Officiel)", "(Lyrics)", "(Paroles)"] {
            s = s.replacingOccurrences(of: junk, with: "")
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    static func splitArtistTitle(_ raw: String) -> (artist: String?, title: String) {
        let s = cleanName(raw)
        for sep in [" - ", " – ", " — ", " | "] {
            let parts = s.components(separatedBy: sep)
            if parts.count >= 2 {
                return (parts[0].trimmingCharacters(in: .whitespaces),
                        parts.dropFirst().joined(separator: sep).trimmingCharacters(in: .whitespaces))
            }
        }
        return (nil, s)
    }

    /// Real cover / album / genre / year from the music catalog.
    static func enrich(_ a: inout LinkAnalysis) async {
        let term = [a.artist, a.title].filter { !$0.isEmpty && $0 != "Unknown Artist" }
            .joined(separator: " ")
        guard !term.isEmpty else { return }
        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        comps.queryItems = [URLQueryItem(name: "term", value: term),
                            URLQueryItem(name: "media", value: "music"),
                            URLQueryItem(name: "entity", value: "song"),
                            URLQueryItem(name: "limit", value: "5")]
        guard let url = comps.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let resp = try? JSONDecoder().decode(CatalogResponse.self, from: data),
              let match = resp.results.first else { return }
        if a.artworkURLString == nil { a.artworkURLString = match.artworkLarge }
        if a.album == nil { a.album = match.collectionName }
        if a.genre == nil { a.genre = match.primaryGenreName }
        if a.year == nil, let rel = match.releaseDate { a.year = String(rel.prefix(4)) }
        if a.artist == "Unknown Artist" { a.artist = match.artistName }
    }

    static func analyze(_ raw: String) async throws -> LinkAnalysis {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let host = url.host?.lowercased() else {
            throw URLError(.badURL)
        }
        let ext = url.pathExtension.lowercased()

        // 1) Direct audio file link — downloadable as-is.
        if audioExts.contains(ext) {
            let base = url.deletingPathExtension().lastPathComponent
            let parts = splitArtistTitle(base)
            var a = LinkAnalysis(title: parts.title,
                                 artist: parts.artist ?? "Unknown Artist",
                                 downloadURLString: trimmed,
                                 sourceFormat: ext,
                                 sourceName: "Direct \(ext.uppercased()) link")
            var req = URLRequest(url: url); req.httpMethod = "HEAD"; req.timeoutInterval = 15
            if let (_, resp) = try? await URLSession.shared.data(for: req),
               resp.expectedContentLength > 0 {
                a.fileSize = resp.expectedContentLength
            }
            await enrich(&a)
            return a
        }

        // 2) YouTube — metadata + real thumbnail; downloading is not
        //    permitted by the platform, so offer in-app playback instead.
        if host.contains("youtube.") || host == "youtu.be" || host.contains("music.youtube") {
            var vid: String? = nil
            if host == "youtu.be" { vid = url.pathComponents.dropFirst().first }
            if vid == nil {
                vid = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "v" })?.value
            }
            if vid == nil, url.path.contains("/shorts/") {
                vid = url.pathComponents.last
            }
            var title = "YouTube song"; var artist = "Unknown Artist"
            var thumb: String? = vid.map { "https://i.ytimg.com/vi/\($0)/hqdefault.jpg" }
            if let vid,
               let oe = URL(string: "https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=\(vid)&format=json"),
               let (data, _) = try? await URLSession.shared.data(from: oe),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let t = obj["title"] as? String {
                    let parts = splitArtistTitle(t)
                    title = parts.title
                    if let ar = parts.artist { artist = ar }
                }
                if artist == "Unknown Artist", let au = obj["author_name"] as? String {
                    artist = au.replacingOccurrences(of: " - Topic", with: "")
                }
                if let th = obj["thumbnail_url"] as? String { thumb = th }
            }
            var a = LinkAnalysis(title: title, artist: artist,
                                 artworkURLString: thumb,
                                 sourceName: "YouTube", youtubeID: vid,
                                 note: "YouTube does not allow downloading its songs. Tap Play to listen right here in Melodia, or paste a direct MP3/M4A link to download.")
            await enrich(&a)
            if thumb != nil && a.artworkURLString == nil { a.artworkURLString = thumb }
            return a
        }

        // 3) Spotify / Apple Music — real cover + metadata, no download.
        if host.contains("spotify.") || host.contains("music.apple.") {
            var title = "Song"; var artist = "Unknown Artist"; var thumb: String? = nil
            let oeURL = host.contains("spotify.")
                ? "https://open.spotify.com/oembed?url=\(trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed)"
                : nil
            if let oeURL, let oe = URL(string: oeURL),
               let (data, _) = try? await URLSession.shared.data(from: oe),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let t = obj["title"] as? String { title = cleanName(t) }
                thumb = obj["thumbnail_url"] as? String
            }
            var a = LinkAnalysis(title: title, artist: artist, artworkURLString: thumb,
                                 sourceName: host.contains("spotify.") ? "Spotify" : "Apple Music",
                                 note: "This platform does not allow downloading. Search the song in Melodia to play it, or paste a direct MP3/M4A link to download.")
            await enrich(&a)
            return a
        }

        // 4) Audius — free platform; downloadable when the artist allows it.
        if host.contains("audius.") {
            var comps = URLComponents(string: "https://discoveryprovider.audius.co/v1/resolve")!
            comps.queryItems = [URLQueryItem(name: "url", value: trimmed),
                                URLQueryItem(name: "app_name", value: "Melodia")]
            if let api = comps.url,
               let (data, _) = try? await URLSession.shared.data(from: api),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let d = obj["data"] as? [String: Any],
               let tid = d["id"] as? String {
                let title = d["title"] as? String ?? "Audius song"
                let user = (d["user"] as? [String: Any])?["name"] as? String ?? "Unknown Artist"
                let art = (d["artwork"] as? [String: Any])?["480x480"] as? String
                let downloadable = (d["is_downloadable"] as? Bool) ?? false
                var a = LinkAnalysis(
                    title: title, artist: user, artworkURLString: art,
                    downloadURLString: downloadable
                        ? "https://discoveryprovider.audius.co/v1/tracks/\(tid)/download?app_name=Melodia"
                        : nil,
                    sourceFormat: "mp3", sourceName: "Audius",
                    note: downloadable ? nil
                        : "The artist did not enable downloads for this Audius song. You can still play it from Search → Free Full.")
                await enrich(&a)
                if art != nil { a.artworkURLString = art }
                return a
            }
            throw URLError(.badServerResponse)
        }

        // 5) Any other page: OpenGraph title/cover + a direct audio link
        //    embedded in the page, when the site itself offers one.
        var req = URLRequest(url: url); req.timeoutInterval = 20
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: req)
        let mime = response.mimeType ?? ""
        if mime.hasPrefix("audio/") {
            let base = url.lastPathComponent.isEmpty ? "Song" : url.lastPathComponent
            let parts = splitArtistTitle((base as NSString).deletingPathExtension)
            var a = LinkAnalysis(title: parts.title, artist: parts.artist ?? "Unknown Artist",
                                 downloadURLString: trimmed,
                                 sourceFormat: mime.contains("mp4") ? "m4a" : "mp3",
                                 sourceName: "Direct audio link")
            await enrich(&a)
            return a
        }
        let html = String(data: data, encoding: .utf8) ?? ""
        func meta(_ property: String) -> String? {
            let pattern = "<meta[^>]+(?:property|name)=\"\(property)\"[^>]+content=\"([^\"]+)\""
            guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let r = Range(m.range(at: 1), in: html) else { return nil }
            return String(html[r])
        }
        let pageTitle = meta("og:title") ?? "Song"
        let parts = splitArtistTitle(pageTitle)
        var audioLink: String? = nil
        let audioPattern = "https?://[^\"'\\s<>]+\\.(?:mp3|m4a|aac|wav|flac|ogg)(?:\\?[^\"'\\s<>]*)?"
        if let re = try? NSRegularExpression(pattern: audioPattern, options: .caseInsensitive),
           let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let r = Range(m.range, in: html) {
            audioLink = String(html[r])
        }
        var a = LinkAnalysis(
            title: parts.title, artist: parts.artist ?? "Unknown Artist",
            artworkURLString: meta("og:image"),
            downloadURLString: audioLink,
            sourceFormat: audioLink.flatMap { URL(string: $0)?.pathExtension.lowercased() } ?? "mp3",
            sourceName: host,
            note: audioLink == nil
                ? "No downloadable audio file was offered by this page. Paste a direct MP3/M4A link, or an Audius link with downloads enabled."
                : nil)
        await enrich(&a)
        return a
    }
}

struct DownloadView: View {
    @EnvironmentObject var store: MusicStore
    @EnvironmentObject var player: Player
    @State private var link = ""
    @State private var analyzing = false
    @State private var analysis: LinkAnalysis? = nil
    @State private var editTitle = ""
    @State private var editArtist = ""
    @State private var format = "Original"
    @State private var quality = "High"
    @State private var errorText: String? = nil
    @State private var recentLinks: [String] = UserDefaults.standard.stringArray(forKey: "melodia.recentLinks") ?? []
    @State private var savedToLibrary = false

    var activeDownloads: [Track] {
        store.tracks.filter { store.downloadProgress[$0.id] != nil }
    }
    var completedDownloads: [Track] {
        store.songsNewestFirst.filter { $0.localFileName != nil }
    }
    var totalSize: Int64 { completedDownloads.compactMap { $0.fileSize }.reduce(0, +) }

    func fmtSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Paste a link
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Paste a song link")
                            .font(.headline)
                        HStack(spacing: 8) {
                            TextField("MP3 / M4A / Audius link…", text: $link)
                                .textFieldStyle(.roundedBorder)
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                                .keyboardType(.URL)
                            Button {
                                if let pasted = UIPasteboard.general.string {
                                    link = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                                    Task { await analyze() }
                                }
                            } label: {
                                Label("Paste", systemImage: "doc.on.clipboard")
                            }
                            .buttonStyle(.bordered)
                        }
                        Button {
                            Task { await analyze() }
                        } label: {
                            HStack {
                                if analyzing { ProgressView() }
                                Text(analyzing ? "Analyzing…" : "Analyze link")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color(red: 0.98, green: 0.18, blue: 0.28))
                        .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty || analyzing)
                        Text("Direct MP3/M4A links and Audius songs with downloads enabled save into Songs with their real cover, ready offline. YouTube, Spotify and Apple Music links show the song and cover, but those platforms do not allow downloading.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(16).liquidGlass(radius: 22)

                    if let dlError = store.downloadError {
                        Label(dlError, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline).foregroundStyle(.orange)
                            .padding(14).liquidGlass(radius: 18)
                    }
                    if let errorText {
                        Label(errorText, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline).foregroundStyle(.orange)
                            .padding(14).liquidGlass(radius: 18)
                    }

                    if let a = analysis { analysisCard(a) }

                    if !recentLinks.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Recent links").font(.headline)
                            ForEach(recentLinks, id: \.self) { r in
                                Button {
                                    link = r
                                    Task { await analyze() }
                                } label: {
                                    HStack {
                                        Image(systemName: "link").foregroundStyle(.pink)
                                        Text(r).font(.caption).lineLimit(1)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(16).liquidGlass(radius: 22)
                    }

                    if !activeDownloads.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Downloading").font(.headline)
                            ForEach(activeDownloads) { t in
                                HStack(spacing: 12) {
                                    Artwork(track: t, size: 44)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(t.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                        ProgressView(value: store.downloadProgress[t.id] ?? 0)
                                    }
                                    Text("\(Int((store.downloadProgress[t.id] ?? 0) * 100))%")
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(16).liquidGlass(radius: 22)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Downloaded songs").font(.headline)
                            Spacer()
                            Text("\(completedDownloads.count) • \(fmtSize(totalSize))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if completedDownloads.isEmpty {
                            Text("Songs you download appear here and in Songs, and play without internet.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        } else {
                            ForEach(completedDownloads) { t in
                                TrackRow(track: t, queue: completedDownloads)
                            }
                        }
                    }
                    .padding(16).liquidGlass(radius: 22)
                }
                .padding(16)
                .padding(.bottom, 90)
            }
            .navigationTitle("Download")
            .navigationBarTitleDisplayMode(.large)
        }
    }

    @ViewBuilder func analysisCard(_ a: LinkAnalysis) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                AsyncImage(url: a.artworkURLString.flatMap(URL.init)) { img in
                    img.resizable().scaledToFill()
                } placeholder: {
                    LinearGradient(colors: [.pink, .purple],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                        .overlay(Image(systemName: "music.note").foregroundStyle(.white))
                }
                .frame(width: 84, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(a.title).font(.headline).lineLimit(2)
                    Text(a.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    if let album = a.album {
                        Text(album).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                    }
                    HStack(spacing: 6) {
                        Text(a.sourceName)
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Capsule().fill(Color.pink.opacity(0.16)))
                            .foregroundStyle(.pink)
                        if let size = a.fileSize {
                            Text(fmtSize(size)).font(.caption2).foregroundStyle(.secondary)
                        }
                        // Play first, Download directly under it — always both.
            Button {
                let t = analysisTrack(a)
                player.play(t, queue: [t])
            } label: {
                Label("Play", systemImage: "play.circle.fill")
                    .fontWeight(.semibold).frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.98, green: 0.18, blue: 0.28))

            if a.downloadURLString != nil {
                TextField("Title", text: $editTitle).textFieldStyle(.roundedBorder)
                TextField("Artist", text: $editArtist).textFieldStyle(.roundedBorder)
                Picker("Format", selection: $format) {
                    Text("Original (\(a.sourceFormat.uppercased()))").tag("Original")
                    if a.sourceFormat != "m4a" { Text("M4A").tag("M4A") }
                    if a.sourceFormat != "mp3" { Text("MP3").tag("MP3") }
                }
                .pickerStyle(.segmented)
                Picker("Quality", selection: $quality) {
                    Text("Standard").tag("Standard")
                    Text("High").tag("High")
                    Text("Best").tag("Best")
                }
                .pickerStyle(.segmented)
                Button {
                    startDownload(a)
                } label: {
                    Label("Download", systemImage: "arrow.down.circle.fill")
                        .fontWeight(.bold).frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                Text("Saves into Songs with its real cover, ready offline.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Button {
                    _ = store.addCatalogTrack(analysisTrack(a))
                    savedToLibrary = true
                } label: {
                    Label(savedToLibrary ? "Saved to Library" : "Download",
                          systemImage: savedToLibrary ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                        .fontWeight(.bold).frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(savedToLibrary)
                Text("This platform does not allow file downloading, so Download saves the song to your Library to play inside Melodia anytime.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16).liquidGlass(radius: 22)
    }

    func analysisTrack(_ a: LinkAnalysis) -> Track {
        if let vid = a.youtubeID {
            return Track(title: a.title, artist: a.artist,
                         urlString: "https://www.youtube.com/watch?v=\(vid)",
                         hue: Double(abs(a.title.hashValue) % 100) / 100.0,
                         album: a.album, artworkURLString: a.artworkURLString,
                         youtubeID: vid, genre: a.genre, year: a.year)
        }
        return Track(title: a.title, artist: a.artist,
                     urlString: a.downloadURLString ?? "",
                     hue: Double(abs(a.title.hashValue) % 100) / 100.0,
                     album: a.album, artworkURLString: a.artworkURLString,
                     genre: a.genre, year: a.year)
    }

    func analyze() async {
        let raw = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        analyzing = true
        errorText = nil
        defer { analyzing = false }
        do {
            let a = try await LinkAnalyzer.analyze(raw)
            analysis = a
            savedToLibrary = false
            editTitle = a.title
            editArtist = a.artist
            format = "Original"
            recentLinks.removeAll { $0 == raw }
            recentLinks.insert(raw, at: 0)
            recentLinks = Array(recentLinks.prefix(6))
            UserDefaults.standard.set(recentLinks, forKey: "melodia.recentLinks")
        } catch {
            analysis = nil
            errorText = "Could not analyze this link. Check it and your connection, then try again."
        }
    }

    func startDownload(_ a: LinkAnalysis) {
        guard let dl = a.downloadURLString else { return }
        let title = editTitle.trimmingCharacters(in: .whitespaces).isEmpty ? a.title : editTitle
        let artist = editArtist.trimmingCharacters(in: .whitespaces).isEmpty ? a.artist : editArtist
        let track = Track(title: title, artist: artist, urlString: dl,
                          hue: Double(abs(title.hashValue) % 100) / 100.0,
                          album: a.album, artworkURLString: a.artworkURLString,
                          genre: a.genre, year: a.year, addedAt: Date())
        store.downloadLinkTrack(track, format: format, quality: quality)
        analysis = nil
        link = ""
    }
}

struct MarqueeText: View {
    let text: String
    var font: Font = .title2.bold()
    @State private var offset: CGFloat = 0
    var body: some View {
        GeometryReader { geo in
            let width = (text as NSString).size(withAttributes: [.font: UIFont.preferredFont(forTextStyle: .title2)]).width
            if width <= geo.size.width {
                Text(text).font(font).foregroundStyle(.white).lineLimit(1)
                    .frame(width: geo.size.width, alignment: .leading)
            } else {
                Text(text).font(font).foregroundStyle(.white).lineLimit(1)
                    .offset(x: offset)
                    .onAppear {
                        offset = 0
                        withAnimation(.linear(duration: Double(width / 45)).delay(1.2).repeatForever(autoreverses: true)) {
                            offset = -(width - geo.size.width + 12)
                        }
                    }
            }
        }.frame(height: 34).clipped()
    }
}

struct VolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView(frame: .zero); v.showsRouteButton = false; return v
    }
    func updateUIView(_ v: MPVolumeView, context: Context) {}
}
struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView(frame: .zero)
        v.tintColor = .white; v.activeTintColor = .systemPink; return v
    }
    func updateUIView(_ v: AVRoutePickerView, context: Context) {}
}

struct YouTubePlayerView: UIViewRepresentable {
    @EnvironmentObject var player: Player
    let videoID: String

    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

    final class Coordinator: NSObject, WKScriptMessageHandler {
        weak var player: Player?
        var loadedID: String? = nil
        init(player: Player) { self.player = player }
        func userContentController(_ controller: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            let state = (body["state"] as? NSNumber)?.intValue ?? -2
            let time = (body["time"] as? NSNumber)?.doubleValue ?? -1
            let duration = (body["duration"] as? NSNumber)?.doubleValue ?? 0
            DispatchQueue.main.async { [weak self] in
                self?.player?.handleYouTube(state: state, time: time, duration: duration)
            }
        }
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(context.coordinator, name: "melodia")
        let web = WKWebView(frame: .zero, configuration: config)
        web.scrollView.isScrollEnabled = false
        web.isOpaque = false
        web.backgroundColor = .clear
        player.webView = web
        load(web)
        context.coordinator.loadedID = videoID
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        player.webView = web
        context.coordinator.player = player
        if context.coordinator.loadedID != videoID {
            load(web)
            context.coordinator.loadedID = videoID
        }
    }

    private func load(_ web: WKWebView) {
        // Official IFrame player with its chrome disabled; Melodia's own
        // artwork and controls are the only interface the user sees.
        // State/time are reported back so progress, seek, next/previous
        // and Now Playing stay in sync.
        let html = """
        <html><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>html,body{margin:0;background:#000;height:100%}#p{width:100%;height:100%}</style>
        <script src="https://www.youtube.com/iframe_api"></script></head>
        <body><div id="p"></div><script>
        var melodiaPlayer=null;
        function report(state){
          try{
            var t=melodiaPlayer&&melodiaPlayer.getCurrentTime?melodiaPlayer.getCurrentTime():-1;
            var d=melodiaPlayer&&melodiaPlayer.getDuration?melodiaPlayer.getDuration():0;
            window.webkit.messageHandlers.melodia.postMessage({state:state,time:t,duration:d});
          }catch(e){}
        }
        function onYouTubeIframeAPIReady(){
          melodiaPlayer=new YT.Player('p',{
            host:'https://www.youtube-nocookie.com',
            videoId:'\(videoID)',
            playerVars:{autoplay:1,controls:0,disablekb:1,fs:0,modestbranding:1,
                        rel:0,playsinline:1,iv_load_policy:3},
            events:{
              onReady:function(e){e.target.playVideo();[300,800,1500,2500,4000].forEach(function(ms){setTimeout(function(){try{if(e.target.getPlayerState()!=1)e.target.playVideo();}catch(err){}},ms);});report(-1);
                setInterval(function(){report(e.target.getPlayerState());},500);},
              onStateChange:function(e){report(e.data);if(e.data==5||e.data==-1){setTimeout(function(){try{e.target.playVideo();}catch(err){}},250);}}
            }});
          window.melodiaPlayer=melodiaPlayer;
        }
        </script></body></html>
        """
        web.loadHTMLString(html, baseURL: URL(string: "https://www.youtube-nocookie.com"))
    }
}

// MARK: - Mini player (Liquid Glass)

struct MiniPlayer: View {
    @EnvironmentObject var player: Player
    @EnvironmentObject var store: MusicStore
    var namespace: Namespace.ID

    /// Red dotted equalizer, as in the reference screenshot.
    var redDots: some View {
        TimelineView(.animation(minimumInterval: 1.0/60.0)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 3) {
                ForEach(0..<4, id: \.self) { i in
                    VStack(spacing: 2.5) {
                        ForEach(0..<3, id: \.self) { row in
                            let phase = player.isPlaying
                                ? 0.35 + 0.65 * abs(sin(t * 4.2 + Double(i) * 1.3 + Double(row) * 0.7))
                                : 0.3
                            Circle()
                                .fill(Color(red: 0.98, green: 0.18, blue: 0.28).opacity(phase))
                                .frame(width: 3, height: 3)
                        }
                    }
                    .offset(y: player.isPlaying ? CGFloat(sin(t * 4.2 + Double(i) * 1.3)) * 2.5 : 0)
                }
            }
            .frame(width: 26, height: 18)
        }
    }

    var body: some View {
        if let t = player.current {
            HStack(spacing: 9) {
                Artwork(track: t, size: 36, playing: player.isPlaying)
                    .matchedGeometryEffect(id: "artwork", in: namespace)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(t.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(t.artist)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                redDots
                Button { player.toggle() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 30, height: 36)
                }
                Button { player.next() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 36)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(Color.black.opacity(0.55))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8)
                    )
                    .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
            )
            .environment(\.colorScheme, .dark)
        }
    }
}

// MARK: - Full player

struct FullPlayer: View {
    @EnvironmentObject var player: Player
    @EnvironmentObject var store: MusicStore
    var namespace: Namespace.ID
    var dismiss: () -> Void
    @State private var showLyrics = false
    @State private var showQueue = false
    @State private var showSongSettings = false
    @State private var showEditSong = false
    @State private var dragOffset: CGFloat = 0
    @State private var appeared = false
    @State private var fetchedLyrics: String? = nil
    @State private var lyricsLoading = false
    @State private var bgTop: Color = .black
    @State private var bgBottom: Color = .black

    /// Average colour of the real cover -> harmonious background.
    func extractCoverColors() async {
        guard let t = player.current else { return }
        var image: UIImage? = nil
        if let name = t.artworkFileName {
            image = ArtworkCache.image(named: name)
        }
        if image == nil, let urlStr = t.artworkURLString, let url = URL(string: urlStr),
           let (data, _) = try? await URLSession.shared.data(from: url) {
            image = UIImage(data: data)
        }
        guard let image, player.current?.id == t.id else {
            // No cover: fall back to the track's own hue family.
            bgTop = Color(hue: t.hue, saturation: 0.55, brightness: 0.40)
            bgBottom = Color(hue: t.hue, saturation: 0.65, brightness: 0.20)
            return
        }
        // Downscale to 1x1 to get the average colour, and sample a
        // second point for a gentle two-tone wash.
        func averageColor(of img: UIImage) -> (r: Double, g: Double, b: Double)? {
            let size = CGSize(width: 1, height: 1)
            let renderer = UIGraphicsImageRenderer(size: size)
            let tiny = renderer.image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
            guard let cg = tiny.cgImage,
                  let data = cg.dataProvider?.data,
                  let bytes = CFDataGetBytePtr(data) else { return nil }
            return (Double(bytes[0]) / 255, Double(bytes[1]) / 255, Double(bytes[2]) / 255)
        }
        guard let avg = averageColor(of: image) else { return }
        func shade(_ f: Double) -> Color {
            Color(red: min(1, avg.r * f), green: min(1, avg.g * f), blue: min(1, avg.b * f))
        }
        withAnimation(.easeInOut(duration: 0.8)) {
            bgTop = shade(0.85)
            bgBottom = shade(0.42)
        }
    }

    func fmt(_ s: Double) -> String {
        guard s.isFinite else { return "0:00" }
        return String(format: "%d:%02d", Int(s) / 60, Int(s) % 60)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // Background extracted from the actual cover colours,
                // darkening toward the bottom like Apple Music.
                LinearGradient(colors: [bgTop, bgBottom, Color.black.opacity(0.97)],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
                    .animation(.easeInOut(duration: 0.8), value: bgTop)
                    .animation(.easeInOut(duration: 0.8), value: bgBottom)
                // Living colour wash drifting behind the cover.
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate
                    RadialGradient(colors: [bgTop.opacity(0.55), .clear],
                                   center: UnitPoint(x: 0.5 + 0.18 * sin(t * 0.35),
                                                     y: 0.32 + 0.10 * cos(t * 0.28)),
                                   startRadius: 20, endRadius: 420)
                        .ignoresSafeArea()
                        .blendMode(.screen)
                }

                if let t = player.current {
                    let artSize = min(geo.size.width - 56, geo.size.height * 0.38, 340)
                    VStack(spacing: 0) {
                        Capsule().fill(.white.opacity(0.45)).frame(width: 40, height: 5)
                            .padding(.top, 10).padding(.bottom, 18)

                        Artwork(track: t, size: artSize, playing: player.isPlaying)
                                .matchedGeometryEffect(id: "artwork", in: namespace)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .scaleEffect((player.isPlaying ? 1.0 : 0.9) * (appeared ? 1 : 0.75))
                                .opacity(appeared ? 1 : 0)
                                .animation(.spring(response: 0.6, dampingFraction: 0.78),
                                           value: player.isPlaying)
                                .onTapGesture(count: 2) { store.toggleFavorite(t) }

                        // Title / artist left, favorite right — Apple Music style.
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(t.title)
                                    .font(.system(size: 21, weight: .bold))
                                    .foregroundStyle(.white).lineLimit(1)
                                Text(t.artist)
                                    .font(.system(size: 17))
                                    .foregroundStyle(.white.opacity(0.62)).lineLimit(1)
                            }
                            Spacer()
                            Button { store.toggleFavorite(t) } label: {
                                Image(systemName: store.favorites.contains(t.id) ? "heart.fill" : "heart")
                                    .font(.system(size: 20, weight: .medium))
                                    .foregroundStyle(store.favorites.contains(t.id) ? .pink : .white.opacity(0.85))
                                    .frame(width: 40, height: 40)
                                    .background(Circle().fill(.white.opacity(0.14)))
                            }
                        }
                        .padding(.top, 24)

                        Spacer(minLength: 22)

                        // Progress
                        VStack(spacing: 3) {
                            Slider(value: Binding(
                                get: { player.progress },
                                set: { player.seek(to: $0) }),
                                   in: 0...max(player.duration, 1))
                                .tint(.white)
                            HStack {
                                Text(fmt(player.progress))
                                Spacer()
                                Text("-" + fmt(max(player.duration - player.progress, 0)))
                            }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.65))
                        }
                        .padding(.top, 6)

                        // Main controls: plain, large, centred.
                        HStack(spacing: 0) {
                            Button { player.shuffle.toggle() } label: {
                                Image(systemName: "shuffle")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(player.shuffle ? .pink : .white.opacity(0.75))
                                    .frame(width: 48, height: 48)
                            }
                            Spacer()
                            Button { player.previous() } label: {
                                Image(systemName: "backward.fill")
                                    .font(.system(size: 34))
                                    .frame(width: 56, height: 56)
                            }
                            Spacer()
                            Button { player.toggle() } label: {
                                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 52))
                                    .contentTransition(.symbolEffect(.replace))
                                    .scaleEffect(player.isPlaying ? 1.0 : 0.94)
                                    .animation(.spring(response: 0.35, dampingFraction: 0.6),
                                               value: player.isPlaying)
                                    .frame(width: 72, height: 72)
                            }
                            Spacer()
                            Button { player.next() } label: {
                                Image(systemName: "forward.fill")
                                    .font(.system(size: 34))
                                    .frame(width: 56, height: 56)
                            }
                            Spacer()
                            Button {
                                player.repeatMode = player.repeatMode == .off ? .all
                                    : (player.repeatMode == .all ? .one : .off)
                            } label: {
                                Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(player.repeatMode == .off ? .white.opacity(0.75) : .pink)
                                    .frame(width: 48, height: 48)
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.top, 20)

                        // Volume
                        HStack(spacing: 12) {
                            Image(systemName: "speaker.fill")
                                .font(.caption).foregroundStyle(.white.opacity(0.6))
                            VolumeSlider().frame(height: 28)
                            Image(systemName: "speaker.wave.3.fill")
                                .font(.caption).foregroundStyle(.white.opacity(0.6))
                        }
                        .padding(.top, 24)

                        Spacer(minLength: 20)

                        // Bottom actions — every one works: lyrics sheet,
                        // real AirPlay route picker, queue sheet.
                        HStack(spacing: 0) {
                            bottomButton(icon: "quote.bubble", label: "Lyrics") {
                                showLyrics = true
                            }
                            Spacer()
                            HStack(spacing: 5) {
                                RoutePicker().frame(width: 22, height: 20)
                                Text("AirPlay").font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.90))
                            }
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .liquidGlass(radius: 999)
                            Spacer()
                            bottomButton(icon: "list.bullet", label: "Queue") {
                                showQueue = true
                            }
                            Spacer()
                            bottomButton(icon: "slider.horizontal.3", label: "Settings") {
                                showSongSettings = true
                            }
                        }
                        .padding(.bottom, 22)
                    }
                    .padding(.horizontal, 28)
                    .offset(y: dragOffset)
                    .gesture(
                        DragGesture()
                            .onChanged { v in
                                if v.translation.height > 0 { dragOffset = v.translation.height }
                            }
                            .onEnded { v in
                                if v.translation.height > 130 { dismiss() }
                                withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
                                    dragOffset = 0
                                }
                            }
                    )
                }
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.65, dampingFraction: 0.8)) { appeared = true }
        }
        .task(id: (player.current?.id.uuidString ?? "") + (player.current?.artworkFileName ?? "") + (player.current?.artworkURLString ?? "")) {
            await extractCoverColors()
        }
        .sheet(isPresented: $showLyrics) { lyricsSheet }
        .sheet(isPresented: $showQueue) { queueSheet }
        .sheet(isPresented: $showSongSettings) { songSettingsSheet }
        .sheet(isPresented: $showEditSong) {
            if let t = player.current { EditTrackView(track: t) }
        }
    }

    func bottomButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                Text(label).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.90))
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
            .liquidGlass(radius: 999)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: Song settings (edit, playlists, download, share, delete)
    @ViewBuilder var songSettingsSheet: some View {
        NavigationStack {
            List {
                if let t = player.current {
                    Section {
                        HStack(spacing: 12) {
                            Artwork(track: t, size: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(t.title).font(.headline).lineLimit(1)
                                Text(t.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    Section {
                        Button {
                            showSongSettings = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showEditSong = true }
                        } label: { Label("Edit Title, Artist & Cover", systemImage: "pencil") }
                        Button { store.toggleFavorite(t) } label: {
                            Label(store.favorites.contains(t.id) ? "Remove from Favorites" : "Add to Favorites",
                                  systemImage: store.favorites.contains(t.id) ? "heart.fill" : "heart")
                        }
                    }
                    Section("Add to Playlist") {
                        if store.playlists.isEmpty {
                            Text("No playlists yet").foregroundStyle(.secondary)
                        }
                        ForEach(store.playlists) { pl in
                            Button {
                                let saved = store.addCatalogTrack(t)
                                if let i = store.playlists.firstIndex(where: { $0.id == pl.id }),
                                   !store.playlists[i].trackIDs.contains(saved.id) {
                                    store.playlists[i].trackIDs.insert(saved.id, at: 0); store.save()
                                }
                                showSongSettings = false
                            } label: { Label(pl.name, systemImage: "list.bullet") }
                        }
                    }
                    Section {
                        if t.localFileName != nil {
                            Label("Downloaded • Offline", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Button(role: .destructive) {
                                store.removeDownload(t); showSongSettings = false
                            } label: { Label("Remove Download", systemImage: "trash.slash") }
                        } else if store.downloadProgress[t.id] != nil {
                            HStack {
                                ProgressView(value: store.downloadProgress[t.id] ?? 0)
                                Text("Downloading…")
                            }
                        } else {
                            Button {
                                if !t.isPreview && t.youtubeID == nil && !t.urlString.isEmpty {
                                    store.downloadTrack(t)
                                } else {
                                    _ = store.addCatalogTrack(t)
                                    player.notice = "Saved to your Library. This source does not allow file downloading, so the song plays inside Melodia; direct MP3/M4A and Free Full songs download for offline."
                                }
                                showSongSettings = false
                            } label: { Label("Download", systemImage: "arrow.down.circle.fill") }
                        }
                        ShareLink(item: "\(t.title) — \(t.artist)\n\(t.urlString)") {
                            Label("Share Song", systemImage: "square.and.arrow.up")
                        }
                    }
                    if store.tracks.contains(where: { $0.id == t.id }) {
                        Section {
                            Button(role: .destructive) {
                                store.deleteTrack(t); showSongSettings = false; dismiss()
                            } label: { Label("Delete from Library", systemImage: "trash") }
                        }
                    }
                }
            }
            .navigationTitle("Song Settings")
            .toolbar {
                Button("Done") { showSongSettings = false }
            }
        }
        .presentationBackground(.ultraThinMaterial)
        .presentationDetents([.medium, .large])
    }

    // MARK: Lyrics sheet (embedded lyrics, else fetched from LRCLIB)
    @ViewBuilder var lyricsSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if let t = player.current {
                        Text(t.title).font(.title3.bold())
                        Text(t.artist).font(.subheadline).foregroundStyle(.secondary)
                        if !t.lyrics.isEmpty {
                            Text(t.lyrics).font(.title3.weight(.semibold))
                                .multilineTextAlignment(.center)
                        } else if lyricsLoading {
                            ProgressView("Finding lyrics…").padding(.top, 30)
                        } else if let fetchedLyrics, !fetchedLyrics.isEmpty {
                            Text(fetchedLyrics).font(.title3.weight(.semibold))
                                .multilineTextAlignment(.center)
                        } else {
                            ContentUnavailableView("No lyrics found",
                                systemImage: "quote.bubble",
                                description: Text("Lyrics are not available for this song yet."))
                            Button("Try Again") { Task { await fetchLyrics() } }
                                .buttonStyle(.borderedProminent).tint(.pink)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(24)
            }
            .navigationTitle("Lyrics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done") { showLyrics = false }
            }
            .task { await fetchLyrics() }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    func fetchLyrics() async {
        guard let t = player.current, t.lyrics.isEmpty else { return }
        lyricsLoading = true
        defer { lyricsLoading = false }
        var cleanTitle = t.title
        for junk in ["(Official Audio)", "(Official Video)", "[Official Audio]",
                     "(official audio)", "(Audio Officiel)", "(Lyrics)", "(Paroles)",
                     "Official Audio", "Official Video"] {
            cleanTitle = cleanTitle.replacingOccurrences(of: junk, with: "")
        }
        cleanTitle = cleanTitle.trimmingCharacters(in: .whitespaces)
        var comps = URLComponents(string: "https://lrclib.net/api/get")!
        comps.queryItems = [URLQueryItem(name: "artist_name", value: t.artist),
                            URLQueryItem(name: "track_name", value: cleanTitle)]
        struct LRCLib: Decodable { var plainLyrics: String?; var syncedLyrics: String? }
        if let url = comps.url,
           let (data, _) = try? await URLSession.shared.data(from: url),
           let resp = try? JSONDecoder().decode(LRCLib.self, from: data) {
            if let plain = resp.plainLyrics, !plain.isEmpty {
                fetchedLyrics = plain
            } else if let synced = resp.syncedLyrics {
                fetchedLyrics = synced
                    .replacingOccurrences(of: #"\[\d+:\d+\.\d+\]\s*"#,
                                          with: "", options: .regularExpression)
            }
        }
    }

    // MARK: Queue sheet (tap any song to play it)
    @ViewBuilder var queueSheet: some View {
        NavigationStack {
            List {
                Section("Now Playing") {
                    if let t = player.current {
                        queueRow(t, isCurrent: true)
                    }
                }
                Section("Up Next") {
                    ForEach(player.queue.filter { $0.id != player.current?.id }) { q in
                        queueRow(q, isCurrent: false)
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done") { showQueue = false }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    func queueRow(_ q: Track, isCurrent: Bool) -> some View {
        HStack(spacing: 11) {
            Artwork(track: q, size: 44, playing: isCurrent && player.isPlaying)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(q.title)
                    .font(.system(size: 15, weight: isCurrent ? .semibold : .medium))
                    .foregroundStyle(isCurrent ? Color.pink : .primary).lineLimit(1)
                Text(q.artist).font(.system(size: 13))
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if isCurrent { Equalizer(playing: player.isPlaying) }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { player.play(q, queue: player.queue) }
    }
}
