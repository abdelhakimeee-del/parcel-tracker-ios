import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import UIKit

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
}

// MARK: - Store

final class MusicStore: ObservableObject {
    @Published var tracks: [Track] = [] { didSet { save() } }
    @Published var playlists: [Playlist] = [] { didSet { save() } }
    @Published var favorites: Set<UUID> = [] { didSet { save() } }
    @Published var recent: [UUID] = [] { didSet { save() } }
    @Published var playCounts: [String: Int] = [:] { didSet { save() } }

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

            // Metadata from the copied file (no security scope needed anymore).
            var title = (originalName as NSString).deletingPathExtension
            var artist = "Unknown Artist"
            var artworkName: String? = nil
            let asset = AVURLAsset(url: dest)
            if let items = try? await asset.load(.commonMetadata) {
                for item in items {
                    switch item.commonKey {
                    case .commonKeyTitle:
                        if let v = try? await item.load(.stringValue), !v.isEmpty { title = v }
                    case .commonKeyArtist:
                        if let v = try? await item.load(.stringValue), !v.isEmpty { artist = v }
                    case .commonKeyArtwork:
                        if let data = try? await item.load(.dataValue), !data.isEmpty {
                            let name = (destName as NSString).deletingPathExtension + ".artwork.jpg"
                            if (try? data.write(to: MusicStore.musicDirectory.appendingPathComponent(name))) != nil {
                                artworkName = name
                            }
                        }
                    default:
                        break
                    }
                }
            }

            let hue = Double(abs(title.hashValue) % 100) / 100.0
            added.append(Track(title: title, artist: artist, urlString: "",
                               hue: hue, localFileName: destName,
                               artworkFileName: artworkName, fileSize: size))
        }
        if !added.isEmpty {
            tracks.insert(contentsOf: added, at: 0)
        }
        return (added.count, skipped)
    }

    func addTrack(title: String, artist: String, url: String, lyrics: String) {
        let hue = Double(abs(title.hashValue) % 100) / 100.0
        tracks.insert(Track(title: title, artist: artist.isEmpty ? "Unknown Artist" : artist,
                            urlString: url, lyrics: lyrics, hue: hue), at: 0)
    }

    @discardableResult
    func addCatalogTrack(_ t: Track) -> Track {
        if let existing = tracks.first(where: { $0.urlString == t.urlString && !$0.urlString.isEmpty }) {
            return existing
        }
        tracks.insert(t, at: 0)
        save()
        return t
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

    private var avPlayer: AVPlayer?
    private var timer: Timer?
    weak var store: MusicStore?

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    func play(_ track: Track, queue: [Track]) {
        self.queue = queue.isEmpty ? [track] : queue
        start(track)
    }

    private func start(_ track: Track) {
        guard let url = track.playbackURL else { return }
        current = track
        progress = 0
        duration = 0
        avPlayer?.pause()
        avPlayer = AVPlayer(url: url)
        avPlayer?.play()
        withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { isPlaying = true }
        store?.markPlayed(track)
    }

    func toggle() {
        guard avPlayer != nil else { return }
        if isPlaying { avPlayer?.pause() } else { avPlayer?.play() }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { isPlaying.toggle() }
    }

    func next(auto: Bool = false) {
        guard let cur = current, !queue.isEmpty else { return }
        if auto && repeatMode == .one { start(cur); return }
        var idx = queue.firstIndex(of: cur) ?? 0
        if shuffle {
            idx = Int.random(in: 0..<queue.count)
        } else {
            idx += 1
            if idx >= queue.count {
                if auto && repeatMode == .off {
                    isPlaying = false
                    avPlayer?.pause()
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
        avPlayer?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        progress = seconds
    }

    private func tick() {
        guard let p = avPlayer, let item = p.currentItem else { return }
        let d = item.duration.seconds
        if d.isFinite && d > 0 { duration = d }
        progress = p.currentTime().seconds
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
            .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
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
            LinearGradient(colors: [.white.opacity(0.28), .clear],
                           startPoint: .top, endPoint: .center)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous)
            .stroke(.white.opacity(0.35), lineWidth: 0.8))
        .shadow(color: Color(hue: track.hue, saturation: 0.7, brightness: 0.7).opacity(0.45),
                radius: playing ? 16 : 6, y: 5)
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

struct RootView: View {
    @EnvironmentObject var store: MusicStore
    @EnvironmentObject var player: Player
    @State private var tab = 0
    @State private var showPlayer = false
    @Namespace private var artworkNS

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $tab) {
                HomeView().tag(0)
                    .tabItem { Label("Home", systemImage: "play.circle.fill") }
                LibraryView().tag(1)
                    .tabItem { Label("Library", systemImage: "music.note.list") }
                PlaylistsView().tag(2)
                    .tabItem { Label("Playlists", systemImage: "list.bullet.rectangle.fill") }
                FavoritesView().tag(3)
                    .tabItem { Label("Favorites", systemImage: "heart.fill") }
                SearchView().tag(4)
                    .tabItem { Label("Search", systemImage: "magnifyingglass") }
            }
            .animation(.spring(response: 0.4, dampingFraction: 0.85), value: tab)

            if player.current != nil && !showPlayer {
                MiniPlayer(namespace: artworkNS)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 56)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onTapGesture {
                        withAnimation(.spring(response: 0.55, dampingFraction: 0.82)) { showPlayer = true }
                    }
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
    }
}

// MARK: - Rows & cards

struct TrackRow: View {
    @EnvironmentObject var store: MusicStore
    @EnvironmentObject var player: Player
    let track: Track
    var queue: [Track]
    @State private var heartPop = false

    var isCurrent: Bool { player.current?.id == track.id }

    var body: some View {
        HStack(spacing: 12) {
            Artwork(track: track, size: 52, playing: isCurrent && player.isPlaying)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).font(.body.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Color.pink : .primary).lineLimit(1)
                Text(track.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                if track.isExample {
                    Text("Free Example").font(.caption2.weight(.semibold)).foregroundStyle(.pink)
                } else if track.isLocal {
                    Text("From Your Files").font(.caption2.weight(.semibold)).foregroundStyle(.pink)
                }
            }
            Spacer()
            if isCurrent { Equalizer(playing: player.isPlaying) }
            Button {
                store.toggleFavorite(track)
                heartPop = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { heartPop = false }
            } label: {
                Image(systemName: store.favorites.contains(track.id) ? "heart.fill" : "heart")
                    .foregroundStyle(store.favorites.contains(track.id) ? .pink : .secondary)
                    .scaleEffect(heartPop ? 1.45 : 1.0)
                    .animation(.spring(response: 0.3, dampingFraction: 0.45), value: heartPop)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                if isCurrent { player.toggle() } else { player.play(track, queue: queue) }
            }
        }
        .contextMenu {
            Button { player.play(track, queue: queue) } label: { Label("Play", systemImage: "play.fill") }
            Button { store.toggleFavorite(track) } label: { Label("Favorites", systemImage: "heart") }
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

struct BigCard: View {
    @EnvironmentObject var player: Player
    let track: Track
    var queue: [Track]
    @State private var pressed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Artwork(track: track, size: 168,
                    playing: player.current?.id == track.id && player.isPlaying)
            Text(track.title).font(.headline).lineLimit(1)
            Text(track.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: 168)
        .scaleEffect(pressed ? 0.94 : 1.0)
        .animation(.spring(response: 0.35, dampingFraction: 0.6), value: pressed)
        .onTapGesture { player.play(track, queue: queue) }
        .onLongPressGesture(minimumDuration: 0.01, pressing: { pressed = $0 }) {}
    }
}

// MARK: - Screens

struct HomeView: View {
    @EnvironmentObject var store: MusicStore
    @State private var appeared = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    // Listening summary (extra touch)
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Listening Summary").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Text("\(store.totalPlays) Play").font(.title3.bold())
                            if let top = store.topTrack {
                                Text("Most Played: \(top.title)")
                                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                        Image(systemName: "chart.bar.fill")
                            .font(.title).foregroundStyle(.pink)
                    }
                    .padding(18)
                    .liquidGlass(radius: 24)
                    .opacity(appeared ? 1 : 0)
                    .offset(y: appeared ? 0 : 18)

                    if !store.recentTracks.isEmpty {
                        sectionTitle("Recently Played")
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 16) {
                                ForEach(store.recentTracks) { t in
                                    BigCard(track: t, queue: store.recentTracks)
                                }
                            }
                            .padding(.horizontal, 2)
                        }
                    }

                    sectionTitle("Made for You")
                    Text("SDM • Werenoi • TIF • Central Cee — Add their songs from Files or with an MP3 link in Library")
                        .font(.subheadline).foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 16) {
                            ForEach(store.tracks) { t in BigCard(track: t, queue: store.tracks) }
                        }
                        .padding(.horizontal, 2)
                    }

                    sectionTitle("All Songs")
                    ForEach(store.tracks) { t in
                        TrackRow(track: t, queue: store.tracks)
                        Divider().opacity(0.5)
                    }
                }
                .padding(20)
                .padding(.bottom, 90)
            }
            .navigationTitle("Melodia")
            .onAppear {
                withAnimation(.spring(response: 0.7, dampingFraction: 0.85)) { appeared = true }
            }
        }
    }

    func sectionTitle(_ s: String) -> some View {
        Text(s).font(.title2.bold())
    }
}

struct LibraryView: View {
    @EnvironmentObject var store: MusicStore
    @State private var showAdd = false
    @State private var showImporter = false
    @State private var importStatus: String? = nil

    var body: some View {
        NavigationStack {
            TrackList(tracks: store.tracks)
                .navigationTitle("Library")
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button { showImporter = true } label: {
                            Image(systemName: "folder.badge.plus")
                        }
                        Button { showAdd = true } label: { Image(systemName: "plus.circle.fill") }
                    }
                }
                .sheet(isPresented: $showAdd) { AddTrackView().environmentObject(store) }
                .fileImporter(isPresented: $showImporter,
                              allowedContentTypes: AudioImport.types,
                              allowsMultipleSelection: true) { result in
                    handleImport(result) { importStatus = $0 }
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

enum AudioImport {
    static var types: [UTType] {
        var list: [UTType] = [.audio]
        for ext in ["mp3", "m4a", "aac", "wav", "flac", "aiff", "caf"] {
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
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: AudioImport.types,
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls) where !urls.isEmpty:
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
            case .failure:
                importStatus = "Could not open the files. Try again."
            default:
                break
            }
        }
    }
}

struct PlaylistsView: View {
    @EnvironmentObject var store: MusicStore
    @State private var newName = ""
    @State private var showNew = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.playlists) { pl in
                    NavigationLink {
                        PlaylistDetail(playlistID: pl.id)
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                LinearGradient(colors: [.pink, .purple],
                                               startPoint: .topLeading, endPoint: .bottomTrailing)
                                Image(systemName: "music.note.list").foregroundStyle(.white)
                            }
                            .frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            VStack(alignment: .leading) {
                                Text(pl.name).font(.body.weight(.medium))
                                Text("\(pl.trackIDs.count) songs")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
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
}

struct PlaylistDetail: View {
    @EnvironmentObject var store: MusicStore
    let playlistID: UUID
    @State private var showPicker = false

    var playlist: Playlist? { store.playlists.first { $0.id == playlistID } }
    var tracks: [Track] { (playlist?.trackIDs ?? []).compactMap { store.track($0) } }

    var body: some View {
        TrackList(tracks: tracks)
            .navigationTitle(playlist?.name ?? "Playlist")
            .toolbar {
                Button { showPicker = true } label: { Image(systemName: "plus") }
            }
            .sheet(isPresented: $showPicker) {
                NavigationStack {
                    List(store.tracks) { t in
                        Button {
                            if let i = store.playlists.firstIndex(where: { $0.id == playlistID }),
                               !store.playlists[i].trackIDs.contains(t.id) {
                                store.playlists[i].trackIDs.append(t.id)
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
        NavigationStack {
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
        }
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
    var id: Int { trackId }
    var artworkLarge: String? {
        artworkUrl100?.replacingOccurrences(of: "100x100bb", with: "600x600bb")
    }
    func asTrack() -> Track {
        Track(title: trackName, artist: artistName, urlString: previewUrl ?? "",
              hue: Double(abs(trackName.hashValue) % 100) / 100.0,
              album: collectionName, artworkURLString: artworkLarge, isPreview: true)
    }
}

struct CatalogResponse: Decodable { var results: [CatalogSong] }

struct SearchView: View {
    @EnvironmentObject var store: MusicStore
    @EnvironmentObject var player: Player
    @State private var query = ""
    @State private var scope = 0
    @State private var catalog: [CatalogSong] = []
    @State private var searching = false
    @State private var searchError: String? = nil
    @State private var addedIDs: Set<Int> = []

    var libraryResults: [Track] {
        if query.isEmpty { return store.tracks }
        return store.tracks.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
            $0.artist.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Scope", selection: $scope) {
                    Text("Catalog").tag(0)
                    Text("Your Library").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)

                if scope == 1 {
                    TrackList(tracks: libraryResults)
                } else {
                    catalogList
                }
            }
            .navigationTitle("Search")
            .searchable(text: $query, prompt: "Songs, artists, albums")
            .task(id: query) { await searchCatalog() }
            .animation(.spring(response: 0.4, dampingFraction: 0.85), value: catalog.count)
        }
    }

    @ViewBuilder var catalogList: some View {
        if query.trimmingCharacters(in: .whitespaces).isEmpty {
            ContentUnavailableView("Search real songs",
                systemImage: "magnifyingglass",
                description: Text("Find any song, play its official preview, and add it to your library."))
        } else if searching && catalog.isEmpty {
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
            store.playlists[i].trackIDs.append(track.id)
            store.save()
        }
    }

    func searchCatalog() async {
        let term = query.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { catalog = []; return }
        try? await Task.sleep(nanoseconds: 350_000_000)
        if Task.isCancelled { return }
        searching = true
        defer { searching = false }
        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        comps.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "25"),
        ]
        do {
            let (data, _) = try await URLSession.shared.data(from: comps.url!)
            if Task.isCancelled { return }
            catalog = try JSONDecoder().decode(CatalogResponse.self, from: data)
                .results.filter { $0.previewUrl != nil }
            searchError = nil
        } catch {
            if !Task.isCancelled { searchError = "Check your connection and try again." }
        }
    }
}

// MARK: - Mini player (Liquid Glass)

struct MiniPlayer: View {
    @EnvironmentObject var player: Player
    @EnvironmentObject var store: MusicStore
    var namespace: Namespace.ID

    var body: some View {
        if let t = player.current {
            HStack(spacing: 12) {
                Artwork(track: t, size: 46, playing: player.isPlaying)
                    .matchedGeometryEffect(id: "artwork", in: namespace)
                VStack(alignment: .leading, spacing: 1) {
                    Text(t.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(t.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Equalizer(playing: player.isPlaying)
                Button { player.toggle() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .contentTransition(.symbolEffect(.replace))
                }
                Button { player.next() } label: {
                    Image(systemName: "forward.fill").font(.title3)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .liquidGlass(radius: 18)
            .foregroundStyle(.primary)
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
    @State private var dragOffset: CGFloat = 0
    @State private var appeared = false

    func fmt(_ s: Double) -> String {
        guard s.isFinite else { return "0:00" }
        return String(format: "%d:%02d", Int(s) / 60, Int(s) % 60)
    }

    var body: some View {
        ZStack {
            // Living artwork-colour background
            if let t = player.current {
                TimelineView(.animation(minimumInterval: 1.0/60.0)) { ctx in
                    let time = ctx.date.timeIntervalSinceReferenceDate
                    ZStack {
                        LinearGradient(
                            colors: [Color(hue: t.hue, saturation: 0.65, brightness: 0.55),
                                     Color(hue: (t.hue + 0.18).truncatingRemainder(dividingBy: 1),
                                           saturation: 0.8, brightness: 0.3),
                                     .black],
                            startPoint: UnitPoint(x: 0.5 + 0.35 * sin(time * 0.25), y: 0),
                            endPoint: UnitPoint(x: 0.5 + 0.35 * cos(time * 0.2), y: 1))
                        Circle()
                            .fill(RadialGradient(colors: [Color(hue: t.hue, saturation: 0.9, brightness: 0.9).opacity(0.35), .clear],
                                                 center: .center, startRadius: 0, endRadius: 220))
                            .frame(width: 440, height: 440)
                            .offset(x: 90 * sin(time * 0.4), y: -190 + 40 * cos(time * 0.3))
                    }
                }
                .ignoresSafeArea()
            }

            if let t = player.current {
                VStack(spacing: 22) {
                    Capsule().fill(.white.opacity(0.45)).frame(width: 42, height: 5)
                        .padding(.top, 10)

                    Artwork(track: t, size: 300, playing: player.isPlaying)
                        .matchedGeometryEffect(id: "artwork", in: namespace)
                        .scaleEffect((player.isPlaying ? 1.0 : 0.88) * (appeared ? 1 : 0.7))
                        .opacity(appeared ? 1 : 0)
                        .animation(.spring(response: 0.6, dampingFraction: 0.75), value: player.isPlaying)
                        .onTapGesture(count: 2) { store.toggleFavorite(t) }

                    VStack(spacing: 4) {
                        Text(t.title).font(.title2.bold()).foregroundStyle(.white).lineLimit(1)
                        Text(t.artist).font(.title3).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                    }

                    Equalizer(playing: player.isPlaying, color: .white)
                        .scaleEffect(1.6)

                    VStack(spacing: 4) {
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
                        .foregroundStyle(.white.opacity(0.8))
                    }

                    HStack(spacing: 34) {
                        Button {
                            player.shuffle.toggle()
                        } label: {
                            Image(systemName: "shuffle")
                                .foregroundStyle(player.shuffle ? .pink : .white.opacity(0.7))
                        }
                        Button { player.previous() } label: {
                            Image(systemName: "backward.fill").font(.system(size: 34))
                        }
                        Button { player.toggle() } label: {
                            Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 72))
                                .contentTransition(.symbolEffect(.replace))
                                .scaleEffect(player.isPlaying ? 1.0 : 0.94)
                                .animation(.spring(response: 0.35, dampingFraction: 0.6),
                                           value: player.isPlaying)
                        }
                        Button { player.next() } label: {
                            Image(systemName: "forward.fill").font(.system(size: 34))
                        }
                        Button {
                            player.repeatMode = player.repeatMode == .off ? .all
                                : (player.repeatMode == .all ? .one : .off)
                        } label: {
                            Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                                .foregroundStyle(player.repeatMode == .off ? .white.opacity(0.7) : .pink)
                        }
                    }
                    .foregroundStyle(.white)

                    HStack(spacing: 16) {
                        glassButton(icon: store.favorites.contains(t.id) ? "heart.fill" : "heart",
                                    active: store.favorites.contains(t.id)) {
                            store.toggleFavorite(t)
                        }
                        glassButton(icon: "text.quote", active: showLyrics) {
                            withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
                                showLyrics.toggle(); showQueue = false
                            }
                        }
                        glassButton(icon: "list.bullet", active: showQueue) {
                            withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
                                showQueue.toggle(); showLyrics = false
                            }
                        }
                    }

                    if showLyrics {
                        ScrollView {
                            Text(t.lyrics.isEmpty ? "No lyrics for this song" : t.lyrics)
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                                .padding(18)
                        }
                        .frame(maxHeight: 190)
                        .liquidGlass(radius: 24)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    if showQueue {
                        ScrollView {
                            VStack(spacing: 2) {
                                ForEach(player.queue) { q in
                                    HStack(spacing: 10) {
                                        Artwork(track: q, size: 40)
                                        VStack(alignment: .leading) {
                                            Text(q.title)
                                                .foregroundStyle(q.id == t.id ? .pink : .white)
                                                .lineLimit(1)
                                            Text(q.artist).font(.caption)
                                                .foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                                        }
                                        Spacer()
                                        if q.id == t.id { Equalizer(playing: player.isPlaying, color: .white) }
                                    }
                                    .padding(.vertical, 5)
                                    .onTapGesture { player.play(q, queue: player.queue) }
                                }
                            }
                            .padding(14)
                        }
                        .frame(maxHeight: 220)
                        .liquidGlass(radius: 24)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 26)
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
        .onAppear {
            withAnimation(.spring(response: 0.65, dampingFraction: 0.8)) { appeared = true }
        }
    }

    func glassButton(icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(active ? .pink : .white)
                .frame(width: 54, height: 54)
                .liquidGlass(radius: 27)
                .scaleEffect(active ? 1.08 : 1.0)
                .animation(.spring(response: 0.35, dampingFraction: 0.6), value: active)
        }
    }
}
