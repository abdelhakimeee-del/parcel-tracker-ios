import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ArtworkView: View {
    var url: String
    var size: CGFloat = 52
    var radius: CGFloat = 6
    var body: some View {
        AsyncImage(url: URL(string: url)) { phase in
            if let img = phase.image {
                img.resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [sonoraAccent.opacity(0.85), .purple.opacity(0.8)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note").foregroundStyle(.white.opacity(0.9))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
            .stroke(Color.white.opacity(0.28), lineWidth: 0.8))
    }
}

struct TrackRow: View {
    @EnvironmentObject var player: PlayerEngine
    @EnvironmentObject var store: LibraryStore
    var track: Track
    var list: [Track]
    var rank: Int? = nil
    @State private var showPlaylists = false
    @State private var downloading = false

    var body: some View {
        HStack(spacing: 12) {
            if let rank {
                Text("\(rank)").font(.headline).foregroundStyle(.secondary).frame(width: 24)
            }
            ArtworkView(url: track.artwork)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).font(.body).lineLimit(1)
                    .foregroundStyle(player.current?.id == track.id ? sonoraAccent : .primary)
                Text(track.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if track.source == "Full" {
                Text("FULL").font(.caption2.bold()).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(sonoraAccent, in: Capsule())
            }
            Menu {
                Button { store.toggleFavorite(track) } label: {
                    Label(store.isFavorite(track) ? "Remove from Favorites" : "Favorite",
                          systemImage: store.isFavorite(track) ? "heart.fill" : "heart")
                }
                Button { showPlaylists = true } label: { Label("Add to Playlist", systemImage: "text.badge.plus") }
                if track.isFull && track.localFile.isEmpty {
                    Button { download() } label: { Label("Download Offline", systemImage: "arrow.down.circle") }
                }
            } label: {
                if downloading { ProgressView() }
                else { Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 32, height: 32) }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            player.play(track, in: list)
        }
        .sheet(isPresented: $showPlaylists) { AddToPlaylistSheet(track: track).glassSheet() }
    }
    func download() {
        downloading = true
        Task {
            if let t = try? await FileService.download(track) {
                store.downloads.removeAll { $0.id == t.id }
                store.downloads.insert(t, at: 0); store.save()
            }
            downloading = false
        }
    }
}

struct AddToPlaylistSheet: View {
    @EnvironmentObject var store: LibraryStore
    @Environment(\.dismiss) var dismiss
    var track: Track
    @State private var newName = ""
    var body: some View {
        NavigationStack {
            List {
                Section("New Playlist") {
                    HStack {
                        TextField("Name", text: $newName)
                        Button("Create") {
                            store.createPlaylist(name: newName)
                            if let p = store.playlists.last { store.add(track, to: p.id) }
                            dismiss()
                        }
                    }
                }
                Section("Playlists") {
                    ForEach(store.playlists) { p in
                        Button(p.name) { store.add(track, to: p.id); dismiss() }
                    }
                }
            }
            .navigationTitle("Add to Playlist")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

struct SectionHeader: View {
    var title: String
    var body: some View {
        Text(title).font(.title2.bold()).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal).padding(.top, 18).padding(.bottom, 6)
    }
}

struct TrackCarousel: View {
    var tracks: [Track]
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(tracks) { t in
                    VStack(alignment: .leading, spacing: 6) {
                        ArtworkView(url: t.artwork, size: 150, radius: 14)
                        Text(t.title).font(.subheadline).lineLimit(1).frame(width: 150, alignment: .leading)
                        Text(t.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            .frame(width: 150, alignment: .leading)
                    }
                    .padding(10).liquidGlass(cornerRadius: 20, interactive: true)
                    .modifier(PlayOnTap(track: t, list: tracks))
                }
            }.padding(.horizontal)
        }
    }
}

struct PlayOnTap: ViewModifier {
    @EnvironmentObject var player: PlayerEngine
    var track: Track; var list: [Track]
    func body(content: Content) -> some View {
        content.contentShape(Rectangle()).onTapGesture { player.play(track, in: list) }
    }
}

struct AlbumCard: View {
    var album: AlbumItem
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ArtworkView(url: album.artwork, size: 150, radius: 14)
            Text(album.title).font(.subheadline).lineLimit(1).frame(width: 150, alignment: .leading)
            Text(album.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                .frame(width: 150, alignment: .leading)
        }
        .padding(10).liquidGlass(cornerRadius: 20, interactive: true)
    }
}

struct AlbumDetailView: View {
    var album: AlbumItem
    @State private var tracks: [Track] = []
    @State private var loading = true
    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    ArtworkView(url: album.artwork, size: 220, radius: 12)
                    Text(album.title).font(.title3.bold()).multilineTextAlignment(.center)
                    Text(album.artist).foregroundStyle(sonoraAccent)
                    if !album.genre.isEmpty { Text(album.genre).font(.caption).foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity).listRowSeparator(.hidden)
            }
            Section {
                if loading { HStack { Spacer(); ProgressView(); Spacer() } }
                else if tracks.isEmpty { Text("No playable previews found for this album.").foregroundStyle(.secondary) }
                ForEach(tracks) { t in TrackRow(track: t, list: tracks) }
            }
        }
        .listStyle(.plain)
        .navigationTitle(album.title).navigationBarTitleDisplayMode(.inline)
        .task { tracks = await Catalog.albumTracks(collectionID: album.id); loading = false }
    }
}

struct ArtistDetailView: View {
    var artist: ArtistItem
    @State private var tracks: [Track] = []
    @State private var albums: [AlbumItem] = []
    var body: some View {
        ScrollView {
            VStack(alignment: .leading) {
                Text(artist.name).font(.largeTitle.bold()).padding(.horizontal)
                if !artist.genre.isEmpty {
                    Text(artist.genre).foregroundStyle(.secondary).padding(.horizontal)
                }
                SectionHeader(title: "Top Songs")
                ForEach(tracks) { t in TrackRow(track: t, list: tracks).padding(.horizontal, 4) }
                SectionHeader(title: "Albums")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 14) {
                        ForEach(albums) { a in NavigationLink { AlbumDetailView(album: a) } label: { AlbumCard(album: a) } }
                    }.padding(.horizontal)
                }
                Spacer(minLength: 90)
            }
        }
        .navigationTitle(artist.name).navigationBarTitleDisplayMode(.inline)
        .task {
            tracks = await Catalog.searchSongs(artist.name)
            albums = await Catalog.searchAlbums(artist.name)
        }
    }
}

// MARK: - Home

struct HomeView: View {
    @EnvironmentObject var store: LibraryStore
    @State private var top: [Track] = []
    @State private var full: [Track] = []
    @State private var loading = true
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Listen Now").font(.largeTitle.bold()).padding(.horizontal).padding(.top, 8)
                    if loading && top.isEmpty {
                        HStack { Spacer(); ProgressView().padding(40); Spacer() }
                    }
                    if !top.isEmpty {
                        SectionHeader(title: "Top Picks")
                        TrackCarousel(tracks: Array(top.prefix(8)))
                        SectionHeader(title: "Top Songs")
                        ForEach(top.indices, id: \.self) { i in
                            TrackRow(track: top[i], list: top, rank: i + 1).padding(.horizontal, 4)
                        }
                    }
                    if !store.recents.isEmpty {
                        SectionHeader(title: "Recently Played")
                        TrackCarousel(tracks: store.recents)
                    }
                    if !store.playlists.isEmpty {
                        SectionHeader(title: "Your Playlists")
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 14) {
                                ForEach(store.playlists) { p in
                                    NavigationLink { PlaylistDetailView(playlistID: p.id) } label: {
                                        VStack(alignment: .leading, spacing: 6) {
                                            ArtworkView(url: p.cover, size: 150, radius: 14)
                                            Text(p.name).font(.subheadline).lineLimit(1)
                                                .frame(width: 150, alignment: .leading)
                                            Text("\(p.tracks.count) songs").font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        .padding(10).liquidGlass(cornerRadius: 20, interactive: true)
                                    }.buttonStyle(.plain)
                                }
                            }.padding(.horizontal)
                        }
                    }
                    if !full.isEmpty {
                        SectionHeader(title: "Trending Full Tracks")
                        ForEach(full.prefix(10)) { t in TrackRow(track: t, list: full).padding(.horizontal, 4) }
                    }
                    Spacer(minLength: 100)
                }
            }
            .navigationBarHidden(true)
            .refreshable { await load() }
            .task { if top.isEmpty { await load() } }
        }
    }
    func load() async {
        async let a = Catalog.topSongs()
        async let b = Catalog.trendingFull()
        top = await a; full = await b; loading = false
    }
}

// MARK: - New (Browse)

struct NewView: View {
    @State private var albums: [AlbumItem] = []
    @State private var songs: [Track] = []
    @State private var genreTracks: [Track] = []
    @State private var genreName = ""
    let genres: [(String, Color)] = [
        ("Arabic", .green), ("French", .blue), ("Pop", .pink), ("Hip-Hop/Rap", .orange),
        ("Electronic", .purple), ("R&B", .red), ("Rock", .gray), ("Latin", .yellow),
        ("Chill & Lo-Fi", .teal), ("Indie", .indigo), ("Jazz", .brown), ("Fitness", .mint)
    ]
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text("New").font(.largeTitle.bold()).padding(.horizontal).padding(.top, 8)
                    if let hero = albums.first {
                        NavigationLink { AlbumDetailView(album: hero) } label: {
                            ZStack(alignment: .bottomLeading) {
                                AsyncImage(url: URL(string: hero.artwork)) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: { Color.secondary.opacity(0.3) }
                                .frame(height: 240).clipped()
                                LinearGradient(colors: [.clear, .black.opacity(0.75)],
                                               startPoint: .center, endPoint: .bottom)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("FEATURED ALBUM").font(.caption.bold()).foregroundStyle(.white.opacity(0.85))
                                    Text(hero.title).font(.title2.bold()).foregroundStyle(.white).lineLimit(2)
                                    Text(hero.artist).foregroundStyle(.white.opacity(0.9))
                                }.padding()
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .stroke(LinearGradient(colors: [.white.opacity(0.8), .white.opacity(0.15)],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
                            .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
                            .padding(.horizontal)
                        }.buttonStyle(.plain)
                    }
                    SectionHeader(title: "Top Albums")
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 14) {
                            ForEach(albums) { a in
                                NavigationLink { AlbumDetailView(album: a) } label: { AlbumCard(album: a) }
                                    .buttonStyle(.plain)
                            }
                        }.padding(.horizontal)
                    }
                    SectionHeader(title: "Browse by Genre")
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                        ForEach(genres.indices, id: \.self) { gi in
                            let g = genres[gi]
                            Button {
                                genreName = g.0
                                Task { genreTracks = await Catalog.searchSongs(g.0 + " music") }
                            } label: {
                                Text(g.0).font(.headline).foregroundStyle(.white)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding().frame(height: 72)
                                    .background(g.1.gradient, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .fill(LinearGradient(colors: [.white.opacity(0.35), .clear],
                                                             startPoint: .top, endPoint: .center)))
                                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .stroke(Color.white.opacity(0.45), lineWidth: 1))
                                    .shadow(color: g.1.opacity(0.35), radius: 12, y: 6)
                            }
                        }
                    }.padding(.horizontal)
                    if !genreName.isEmpty {
                        SectionHeader(title: genreName)
                        ForEach(genreTracks) { t in TrackRow(track: t, list: genreTracks).padding(.horizontal, 4) }
                    }
                    if !songs.isEmpty {
                        SectionHeader(title: "Top Songs")
                        ForEach(songs.indices, id: \.self) { i in
                            TrackRow(track: songs[i], list: songs, rank: i + 1).padding(.horizontal, 4)
                        }
                    }
                    Spacer(minLength: 100)
                }
            }
            .navigationBarHidden(true)
            .task {
                if albums.isEmpty { albums = await Catalog.topAlbums() }
                if songs.isEmpty { songs = await Catalog.topSongs() }
            }
        }
    }
}

// MARK: - Search

struct SearchView: View {
    @EnvironmentObject var store: LibraryStore
    @State private var query = ""
    @State private var scope = 0
    @State private var songs: [Track] = []
    @State private var full: [Track] = []
    @State private var albums: [AlbumItem] = []
    @State private var artists: [ArtistItem] = []
    @State private var searching = false
    let scopes = ["Top Results", "Songs", "Full Tracks", "Albums", "Artists", "Your Library"]
    var libraryMatches: [Track] {
        store.allLibraryTracks.filter {
            query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
                || $0.artist.localizedCaseInsensitiveContains(query)
        }
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Search").font(.largeTitle.bold()).padding(.horizontal).padding(.top, 8)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(scopes.indices, id: \.self) { i in
                                let s = scopes[i]
                                Button(s) { scope = i }
                                    .font(.subheadline.bold())
                                    .padding(.horizontal, 16).padding(.vertical, 9)
                                    .foregroundStyle(scope == i ? .white : .primary)
                                    .liquidGlassCapsule(tint: scope == i ? sonoraAccent : nil, interactive: true)
                            }
                        }.padding(.horizontal)
                    }.padding(.vertical, 8)

                    if query.isEmpty {
                        if !store.searchHistory.isEmpty {
                            SectionHeader(title: "Recent Searches")
                            ForEach(store.searchHistory, id: \.self) { h in
                                Button { query = h; Task { await search() } } label: {
                                    HStack {
                                        Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                                        Text(h).foregroundStyle(.primary)
                                        Spacer()
                                    }.padding(.horizontal).padding(.vertical, 8)
                                }
                            }
                            Button("Clear History") { store.searchHistory = []; store.save() }
                                .foregroundStyle(sonoraAccent).padding(.horizontal).padding(.top, 6)
                        } else {
                            Text("Search songs, full tracks, albums and artists.")
                                .foregroundStyle(.secondary).padding()
                        }
                    } else if searching {
                        HStack { Spacer(); ProgressView().padding(30); Spacer() }
                    } else {
                        if scope == 0 || scope == 1 {
                            if !songs.isEmpty { SectionHeader(title: "Songs") }
                            ForEach(songs) { t in TrackRow(track: t, list: songs).padding(.horizontal, 4) }
                        }
                        if scope == 0 || scope == 2 {
                            if !full.isEmpty { SectionHeader(title: "Full Tracks") }
                            ForEach(full) { t in TrackRow(track: t, list: full).padding(.horizontal, 4) }
                        }
                        if scope == 0 || scope == 3 {
                            if !albums.isEmpty { SectionHeader(title: "Albums") }
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 14) {
                                    ForEach(albums) { a in
                                        NavigationLink { AlbumDetailView(album: a) } label: { AlbumCard(album: a) }
                                            .buttonStyle(.plain)
                                    }
                                }.padding(.horizontal)
                            }
                        }
                        if scope == 0 || scope == 4 {
                            if !artists.isEmpty { SectionHeader(title: "Artists") }
                            ForEach(artists) { a in
                                NavigationLink { ArtistDetailView(artist: a) } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "person.fill").foregroundStyle(sonoraAccent)
                                            .frame(width: 52, height: 52).liquidGlassCircle(tint: sonoraAccent)
                                        VStack(alignment: .leading) {
                                            Text(a.name).foregroundStyle(.primary)
                                            if !a.genre.isEmpty {
                                                Text(a.genre).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                    }.padding(.horizontal).padding(.vertical, 6)
                                }
                            }
                        }
                        if scope == 5 {
                            if libraryMatches.isEmpty {
                                Text("Nothing in your library matches.").foregroundStyle(.secondary).padding()
                            }
                            ForEach(libraryMatches) { t in TrackRow(track: t, list: libraryMatches).padding(.horizontal, 4) }
                        }
                    }
                    Spacer(minLength: 100)
                }
            }
            .navigationBarHidden(true)
            .searchable(text: $query, prompt: "Songs, artists, albums")
            .onSubmit(of: .search) { Task { await search() } }
            .onChange(of: query) { _, new in
                if new.count >= 2 {
                    Task {
                        try? await Task.sleep(nanoseconds: 450_000_000)
                        if query == new { await search() }
                    }
                }
            }
        }
    }
    func search() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard q.count >= 2 else { return }
        searching = true
        store.addSearch(q)
        async let s = Catalog.searchSongs(q)
        async let f = Catalog.searchFull(q)
        async let a = Catalog.searchAlbums(q)
        async let ar = Catalog.searchArtists(q)
        songs = await s; full = Array((await f).prefix(20)); albums = await a; artists = await ar
        searching = false
    }
}
