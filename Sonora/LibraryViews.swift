import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject var store: LibraryStore
    @State private var showNewPlaylist = false
    @State private var newName = ""
    @State private var showSpotify = false
    @State private var showSettings = false
    @State private var showImporter = false
    @State private var importError = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { TrackListView(title: "Favorites", tracks: store.favorites) } label: {
                        Label("Favorites", systemImage: "heart.fill").foregroundStyle(sonoraAccent)
                    }
                    NavigationLink { TrackListView(title: "Downloaded", tracks: store.downloads) } label: {
                        HStack {
                            Label("Downloaded", systemImage: "arrow.down.circle.fill").foregroundStyle(sonoraAccent)
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: store.downloadBytes, countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    NavigationLink { TrackListView(title: "Local Files", tracks: store.localTracks) } label: {
                        Label("Local Files", systemImage: "folder.fill").foregroundStyle(sonoraAccent)
                    }
                    NavigationLink {
                        TrackListView(title: "Songs", tracks: store.allLibraryTracks.sorted { $0.title < $1.title })
                    } label: { Label("Songs", systemImage: "music.note").foregroundStyle(sonoraAccent) }
                    NavigationLink { LibraryAlbumsView() } label: {
                        Label("Albums", systemImage: "square.stack.fill").foregroundStyle(sonoraAccent)
                    }
                    NavigationLink { LibraryArtistsView() } label: {
                        Label("Artists", systemImage: "person.2.fill").foregroundStyle(sonoraAccent)
                    }
                }
                Section("Playlists") {
                    ForEach(store.playlists) { p in
                        NavigationLink { PlaylistDetailView(playlistID: p.id) } label: {
                            HStack(spacing: 12) {
                                ArtworkView(url: p.cover)
                                VStack(alignment: .leading) {
                                    Text(p.name)
                                    Text("\(p.tracks.count) songs").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .onDelete { idx in store.playlists.remove(atOffsets: idx); store.save() }
                    .onMove { from, to in store.playlists.move(fromOffsets: from, toOffset: to); store.save() }
                }
                Section {
                    Button { showSpotify = true } label: {
                        Label("Import from Spotify", systemImage: "square.and.arrow.down")
                    }
                    Button { showImporter = true } label: {
                        Label("Import Local Files", systemImage: "folder.badge.plus")
                    }
                }
                if !importError.isEmpty {
                    Section { Text(importError).foregroundStyle(.red).font(.footnote) }
                }
                Section { Spacer(minLength: 70).listRowBackground(Color.clear) }
            }
            .navigationTitle("Library")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    Button { showNewPlaylist = true } label: { Image(systemName: "plus") }
                }
            }
            .alert("New Playlist", isPresented: $showNewPlaylist) {
                TextField("Name", text: $newName)
                Button("Create") { store.createPlaylist(name: newName); newName = "" }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(isPresented: $showSpotify) { SpotifyImportSheet() }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.audio],
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    for url in urls {
                        do {
                            let t = try FileService.importLocal(url)
                            store.localTracks.insert(t, at: 0)
                        } catch { importError = "Could not import \(url.lastPathComponent)." }
                    }
                    store.save()
                case .failure:
                    importError = "Import cancelled or failed."
                }
            }
        }
    }
}

struct TrackListView: View {
    var title: String
    var tracks: [Track]
    var body: some View {
        List {
            if tracks.isEmpty {
                Text("Nothing here yet.").foregroundStyle(.secondary)
            }
            ForEach(tracks) { t in TrackRow(track: t, list: tracks) }
            Section { Spacer(minLength: 70).listRowBackground(Color.clear) }
        }
        .listStyle(.plain)
        .navigationTitle(title)
    }
}

struct LibraryAlbumsView: View {
    @EnvironmentObject var store: LibraryStore
    var albums: [AlbumItem] {
        var seen = Set<String>(); var out: [AlbumItem] = []
        for t in store.allLibraryTracks where !t.album.isEmpty {
            let key = t.album + "|" + t.artist
            if seen.insert(key).inserted {
                out.append(AlbumItem(id: key, title: t.album, artist: t.artist, artwork: t.artwork))
            }
        }
        return out.sorted { $0.title < $1.title }
    }
    var body: some View {
        List(albums) { a in
            HStack(spacing: 12) {
                ArtworkView(url: a.artwork)
                VStack(alignment: .leading) {
                    Text(a.title); Text(a.artist).font(.caption).foregroundStyle(.secondary)
                }
            }
        }.navigationTitle("Albums")
    }
}

struct LibraryArtistsView: View {
    @EnvironmentObject var store: LibraryStore
    var artists: [String] {
        Array(Set(store.allLibraryTracks.map { $0.artist })).sorted()
    }
    var body: some View {
        List(artists, id: \.self) { name in
            NavigationLink {
                TrackListView(title: name, tracks: store.allLibraryTracks.filter { $0.artist == name })
            } label: { Label(name, systemImage: "person.fill") }
        }.navigationTitle("Artists")
    }
}

struct PlaylistDetailView: View {
    @EnvironmentObject var store: LibraryStore
    @EnvironmentObject var player: PlayerEngine
    var playlistID: String
    @State private var renaming = false
    @State private var newName = ""
    @State private var resyncing = false
    @State private var message = ""
    var playlist: Playlist? { store.playlists.first { $0.id == playlistID } }

    var body: some View {
        Group {
            if let p = playlist {
                List {
                    Section {
                        VStack(spacing: 10) {
                            ArtworkView(url: p.cover, size: 220, radius: 12)
                            Text(p.name).font(.title3.bold()).multilineTextAlignment(.center)
                            Text("\(p.tracks.count) songs").font(.caption).foregroundStyle(.secondary)
                            HStack(spacing: 14) {
                                Button {
                                    if let first = p.tracks.first { player.play(first, in: p.tracks) }
                                } label: {
                                    Label("Play", systemImage: "play.fill")
                                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                                        .background(sonoraAccent, in: RoundedRectangle(cornerRadius: 10))
                                        .foregroundStyle(.white).font(.headline)
                                }
                                Button {
                                    player.shuffle = true
                                    if let r = p.tracks.randomElement() { player.play(r, in: p.tracks) }
                                } label: {
                                    Label("Shuffle", systemImage: "shuffle")
                                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                                        .background(Color.secondary.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
                                        .foregroundStyle(sonoraAccent).font(.headline)
                                }
                            }
                        }.frame(maxWidth: .infinity).listRowSeparator(.hidden)
                    }
                    Section {
                        ForEach(p.tracks) { t in TrackRow(track: t, list: p.tracks) }
                        .onDelete { idx in
                            if let i = store.playlists.firstIndex(where: { $0.id == playlistID }) {
                                store.playlists[i].tracks.remove(atOffsets: idx); store.save()
                            }
                        }
                        .onMove { from, to in
                            if let i = store.playlists.firstIndex(where: { $0.id == playlistID }) {
                                store.playlists[i].tracks.move(fromOffsets: from, toOffset: to); store.save()
                            }
                        }
                    }
                    if !p.spotifyURL.isEmpty {
                        Section {
                            Button { resync(p) } label: {
                                HStack {
                                    Label("Re-sync from Spotify", systemImage: "arrow.triangle.2.circlepath")
                                    if resyncing { Spacer(); ProgressView() }
                                }
                            }.disabled(resyncing)
                        }
                    }
                    if !message.isEmpty { Section { Text(message).font(.footnote).foregroundStyle(.secondary) } }
                    Section { Spacer(minLength: 70).listRowBackground(Color.clear) }
                }
                .listStyle(.plain)
                .navigationTitle(p.name).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button { newName = p.name; renaming = true } label: {
                                Label("Rename", systemImage: "pencil")
                            }
                            EditButton()
                        } label: { Image(systemName: "ellipsis.circle") }
                    }
                }
                .alert("Rename Playlist", isPresented: $renaming) {
                    TextField("Name", text: $newName)
                    Button("Save") {
                        if let i = store.playlists.firstIndex(where: { $0.id == playlistID }) {
                            store.playlists[i].name = newName; store.save()
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                }
            } else {
                Text("Playlist not found.").foregroundStyle(.secondary)
            }
        }
    }
    func resync(_ p: Playlist) {
        resyncing = true; message = ""
        Task {
            do {
                let fresh = try await SpotifyImport.importPublic(url: p.spotifyURL)
                if let i = store.playlists.firstIndex(where: { $0.id == playlistID }) {
                    store.playlists[i].tracks = fresh.tracks
                    store.playlists[i].cover = fresh.cover
                    store.save()
                }
                message = "Re-synced \(fresh.tracks.count) tracks."
            } catch {
                message = "Re-sync failed. Check the link is public."
            }
            resyncing = false
        }
    }
}

struct SpotifyImportSheet: View {
    @EnvironmentObject var store: LibraryStore
    @Environment(\.dismiss) var dismiss
    @State private var link = ""
    @State private var working = false
    @State private var message = ""
    var body: some View {
        NavigationStack {
            Form {
                Section("Public Spotify link") {
                    TextField("open.spotify.com/playlist/… or album/…", text: $link)
                        .autocapitalization(.none).autocorrectionDisabled()
                    Text("No login needed for public playlists and albums. Track details are matched to playable previews and lyrics automatically.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Button { run() } label: {
                        HStack {
                            Text(working ? "Importing…" : "Import")
                            if working { Spacer(); ProgressView() }
                        }
                    }.disabled(working || link.isEmpty)
                }
                if !message.isEmpty { Section { Text(message).font(.footnote) } }
            }
            .navigationTitle("Import from Spotify")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }
    func run() {
        working = true; message = ""
        Task {
            do {
                let p = try await SpotifyImport.importPublic(url: link)
                store.playlists.append(p); store.save()
                message = "Imported “\(p.name)” with \(p.tracks.count) tracks."
                working = false
                try? await Task.sleep(nanoseconds: 700_000_000)
                dismiss()
            } catch {
                message = "Import failed. Make sure the playlist or album is public and the link is complete."
                working = false
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var store: LibraryStore
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section("Appearance") {
                    Picker("Theme", selection: $store.appearance) {
                        Text("System").tag(0); Text("Light").tag(1); Text("Dark").tag(2)
                    }.pickerStyle(.segmented)
                }
                Section("Spotify (optional)") {
                    TextField("Client ID", text: $store.spotifyClientID)
                        .autocapitalization(.none).autocorrectionDisabled()
                    SecureField("Client Secret", text: $store.spotifyClientSecret)
                    Text("Only needed for very large playlists over 100 tracks. Public import works without it.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("About") {
                    LabeledContent("App", value: "Sonora")
                    LabeledContent("Sources", value: "iTunes previews · Audius full tracks · LRCLIB lyrics")
                    Text("Full songs come from Audius and your own files. Catalog songs play as previews.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
