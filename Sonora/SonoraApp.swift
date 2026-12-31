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
            HomeView()
                .tabItem { Label("Home", systemImage: "house.fill") }.tag(0)
            NewView()
                .tabItem { Label("New", systemImage: "square.grid.2x2.fill") }.tag(1)
            LibraryView()
                .tabItem { Label("Library", systemImage: "music.note.list") }.tag(2)
            SearchView()
                .tabItem { Label("Search", systemImage: "magnifyingglass") }.tag(3)
        }
        .overlay(alignment: .bottom) {
            MiniPlayerBar()
                .padding(.bottom, 52)
        }
        .sheet(isPresented: $player.showFull) { NowPlayingView() }
    }
}
