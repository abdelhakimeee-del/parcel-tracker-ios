import SwiftUI
import UIKit
import AVKit
import MediaPlayer

struct MiniPlayerBar: View {
    @EnvironmentObject var player: PlayerEngine
    var body: some View {
        if let t = player.current {
            VStack(spacing: 0) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.secondary.opacity(0.25))
                        Rectangle().fill(sonoraAccent)
                            .frame(width: geo.size.width * progress)
                    }
                }.frame(height: 2)
                HStack(spacing: 12) {
                    ArtworkView(url: t.artwork, size: 44, radius: 6)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(t.title).font(.subheadline.bold()).lineLimit(1)
                        Text(t.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button { player.toggle() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3).foregroundStyle(.primary).frame(width: 42, height: 42)
                            .liquidGlassCircle()
                    }
                    Button { player.next() } label: {
                        Image(systemName: "forward.fill")
                            .font(.body).foregroundStyle(.primary).frame(width: 38, height: 38)
                            .liquidGlassCircle()
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .liquidGlass(cornerRadius: 24, interactive: true)
            .gesture(DragGesture(minimumDistance: 24).onEnded { v in
                if v.translation.width < -40 { player.next() }
                else if v.translation.width > 40 { player.previous() }
                else if v.translation.height < -30 { player.showFull = true }
            })
            .onTapGesture { player.showFull = true }
        }
    }
    var progress: CGFloat {
        guard player.duration > 0 else { return 0 }
        return min(1, max(0, CGFloat(player.currentTime / player.duration)))
    }
}

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = UIColor.label
        v.activeTintColor = UIColor(red: 250/255, green: 45/255, blue: 72/255, alpha: 1)
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct VolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView()
        v.showsRouteButton = false
        return v
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

struct NowPlayingView: View {
    @EnvironmentObject var player: PlayerEngine
    @EnvironmentObject var store: LibraryStore
    @Environment(\.dismiss) var dismiss
    @State private var showLyrics = false
    @State private var showQueue = false
    @State private var scrubbing: Double? = nil

    var body: some View {
        ZStack {
            backdrop
            if let t = player.current {
                VStack(spacing: 18) {
                    Capsule().fill(.secondary.opacity(0.5)).frame(width: 40, height: 5).padding(.top, 10)
                    Spacer(minLength: 4)
                    ArtworkView(url: t.artwork, size: 300, radius: 22)
                        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(LinearGradient(colors: [.white.opacity(0.7), .white.opacity(0.1)],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
                        .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
                        .scaleEffect(player.isPlaying ? 1 : 0.92)
                        .animation(.spring(response: 0.45, dampingFraction: 0.8), value: player.isPlaying)
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(t.title).font(.title3.bold()).lineLimit(2)
                            Text(t.artist).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button { store.toggleFavorite(t) } label: {
                            Image(systemName: store.isFavorite(t) ? "heart.fill" : "heart")
                                .foregroundStyle(store.isFavorite(t) ? sonoraAccent : Color.primary)
                                .font(.title3).frame(width: 46, height: 46)
                                .liquidGlassCircle()
                        }
                    }.padding(.horizontal, 28)

                    VStack(spacing: 4) {
                        Slider(value: Binding(
                            get: { scrubbing ?? player.currentTime },
                            set: { scrubbing = $0 }
                        ), in: 0...max(player.duration, 1)) { editing in
                            if !editing, let s = scrubbing { player.seek(to: s); scrubbing = nil }
                        }.tint(.primary)
                        HStack {
                            Text(formatTime(scrubbing ?? player.currentTime))
                            Spacer()
                            Text("-" + formatTime(max(0, player.duration - (scrubbing ?? player.currentTime))))
                        }.font(.caption).foregroundStyle(.secondary)
                    }.padding(.horizontal, 28)

                    HStack(spacing: 22) {
                        Button { player.previous() } label: {
                            Image(systemName: "backward.fill").font(.title2)
                                .frame(width: 58, height: 58).liquidGlassCircle()
                        }
                        Button { player.toggle() } label: {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 36, weight: .semibold))
                                .frame(width: 78, height: 78)
                                .liquidGlassCircle(tint: sonoraAccent)
                        }
                        Button { player.next() } label: {
                            Image(systemName: "forward.fill").font(.title2)
                                .frame(width: 58, height: 58).liquidGlassCircle()
                        }
                    }.foregroundStyle(.primary)

                    HStack(spacing: 10) {
                        Image(systemName: "speaker.fill").foregroundStyle(.secondary).font(.caption)
                        VolumeSlider().frame(height: 30)
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary).font(.caption)
                    }.padding(.horizontal, 18).padding(.vertical, 6)
                        .liquidGlassCapsule().padding(.horizontal, 22)

                    HStack(spacing: 26) {
                        Button { player.shuffle.toggle() } label: {
                            Image(systemName: "shuffle")
                                .foregroundStyle(player.shuffle ? sonoraAccent : Color.secondary)
                        }
                        Button { showLyrics = true } label: {
                            Image(systemName: "quote.bubble").foregroundStyle(.secondary)
                        }
                        AirPlayButton().frame(width: 28, height: 28)
                        Button { showQueue = true } label: {
                            Image(systemName: "list.bullet").foregroundStyle(.secondary)
                        }
                        Button { player.repeatMode = (player.repeatMode + 1) % 3 } label: {
                            Image(systemName: player.repeatMode == 2 ? "repeat.1" : "repeat")
                                .foregroundStyle(player.repeatMode == 0 ? Color.secondary : sonoraAccent)
                        }
                    }.font(.title3).padding(.horizontal, 22).padding(.vertical, 12)
                        .liquidGlassCapsule(interactive: true)

                    Text(t.isFull ? "Full track · \(t.source)" : "Preview · \(t.source)")
                        .font(.caption2.bold()).foregroundStyle(.secondary)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .liquidGlassCapsule()
                    Spacer(minLength: 10)
                }
            } else {
                Text("Nothing playing").foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $showLyrics) { LyricsView().glassSheet() }
        .sheet(isPresented: $showQueue) { QueueView().glassSheet() }
        .gesture(DragGesture(minimumDistance: 40).onEnded { v in
            if v.translation.height > 90 { dismiss() }
        })
    }

    var backdrop: some View {
        Group {
            if let t = player.current, !t.artwork.isEmpty {
                AsyncImage(url: URL(string: t.artwork)) { img in
                    img.resizable().scaledToFill()
                } placeholder: { Color.black }
                .ignoresSafeArea()
                .blur(radius: 60)
                .overlay(Color.black.opacity(0.35).ignoresSafeArea())
                .animation(.easeInOut(duration: 0.8), value: t.id)
            } else {
                Color(.systemBackground).ignoresSafeArea()
            }
        }
    }
}

struct LyricsView: View {
    @EnvironmentObject var player: PlayerEngine
    @State private var lines: [LyricLine] = []
    @State private var loading = true
    var activeIndex: Int {
        var idx = -1
        for (i, l) in lines.enumerated() where l.time >= 0 && l.time <= player.currentTime { idx = i }
        return idx
    }
    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    ProgressView("Loading lyrics…")
                } else if lines.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "quote.bubble").font(.largeTitle).foregroundStyle(.secondary)
                        Text("No lyrics found for this track.").foregroundStyle(.secondary)
                    }
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 16) {
                                ForEach(lines.indices, id: \.self) { i in
                                    let line = lines[i]
                                    Text(line.text)
                                        .font(.title3.bold())
                                        .foregroundStyle(i == activeIndex ? Color.primary : Color.secondary.opacity(0.55))
                                        .scaleEffect(i == activeIndex ? 1.03 : 1, anchor: .leading)
                                        .blur(radius: i == activeIndex ? 0 : 0.4)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .id(i)
                                        .onTapGesture { if line.time >= 0 { player.seek(to: line.time) } }
                                }
                            }.padding(24)
                        }
                        .onChange(of: activeIndex) { _, idx in
                            if idx >= 0 { withAnimation(.easeInOut(duration: 0.4)) { proxy.scrollTo(idx, anchor: .center) } }
                        }
                    }
                }
            }
            .navigationTitle("Lyrics").navigationBarTitleDisplayMode(.inline)
            .task {
                if let t = player.current { lines = await LyricsService.fetch(t) }
                loading = false
            }
        }
    }
}

struct QueueView: View {
    @EnvironmentObject var player: PlayerEngine
    var body: some View {
        NavigationStack {
            List {
                if let t = player.current {
                    Section("Now Playing") { TrackRow(track: t, list: player.queue) }
                }
                Section("Up Next") {
                    ForEach(player.queue.indices, id: \.self) { i in
                        if i != player.index { TrackRow(track: player.queue[i], list: player.queue) }
                    }
                    .onMove { from, to in player.moveQueue(from: from, to: to) }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Up Next")
            .toolbar { EditButton() }
        }
    }
}
