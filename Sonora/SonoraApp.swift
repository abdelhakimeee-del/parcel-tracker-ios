import SwiftUI

@main
struct SonoraApp: App {
    @StateObject private var store = LibraryStore()
    @StateObject private var player = PlayerEngine()
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(player)
                .tint(sonoraAccent)
                .preferredColorScheme(store.appearance == 1 ? .light : store.appearance == 2 ? .dark : nil)
                .onAppear {
                    let s = store
                    player.onPlayTrack = { [weak s] t in s?.addRecent(t) }
                }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var player: PlayerEngine
    @State private var tab = 0
    var body: some View {
        TabView(selection: $tab) {
            HomeView().tag(0)
            DownloadView().tag(1)
            LibraryView().tag(2)
            SearchView().tag(3)
        }
        .toolbar(.hidden, for: .tabBar)
        .overlay(alignment: .bottom) {
            VStack(spacing: 10) {
                MiniPlayerBar()
                GlassTabBar(tab: $tab)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 6)
        }
        .sheet(isPresented: $player.showFull) { NowPlayingView().glassSheet() }
    }
}

struct GlassTabBar: View {
    @Binding var tab: Int
    let items: [(String, String)] = [
        ("Home", "house.fill"),
        ("Download", "arrow.down.circle.fill"),
        ("Library", "music.note.list"),
        ("Search", "magnifyingglass")
    ]
    var body: some View {
        HStack(spacing: 4) {
            ForEach(items.indices, id: \.self) { i in
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { tab = i }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: items[i].1).font(.system(size: 19, weight: .semibold))
                        Text(items[i].0).font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(tab == i ? sonoraAccent : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background {
                        if tab == i {
                            Capsule().fill(sonoraAccent.opacity(0.16))
                                .overlay(Capsule().stroke(Color.white.opacity(0.35), lineWidth: 0.8))
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .liquidGlassCapsule(interactive: true)
    }
}
