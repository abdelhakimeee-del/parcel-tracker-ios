import SwiftUI
import AVFoundation
import UIKit

// Lawful downloads only: direct audio file links and Audius/full-track links
// the user has rights to. No YouTube/Spotify/Apple Music ripping or DRM bypass.

@MainActor
final class LinkDownloader: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var progress: Double = 0
    @Published var working = false
    @Published var message = ""
    private var continuation: CheckedContinuation<URL, Error>?
    private var session: URLSession?

    func download(from url: URL) async throws -> URL {
        working = true; progress = 0; message = ""
        defer { working = false }
        let cfg = URLSessionConfiguration.default
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        session = s
        return try await withCheckedThrowingContinuation { cont in
            continuation = cont
            s.downloadTask(with: url).resume()
        }
    }
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let p = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor in self.progress = p }
    }
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonora-dl-\(UUID().uuidString)")
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            Task { @MainActor in self.continuation?.resume(returning: dest); self.continuation = nil }
        } catch {
            Task { @MainActor in self.continuation?.resume(throwing: error); self.continuation = nil }
        }
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        Task { @MainActor in self.continuation?.resume(throwing: error); self.continuation = nil }
    }
}

struct DownloadView: View {
    @EnvironmentObject var store: LibraryStore
    @StateObject private var downloader = LinkDownloader()
    @State private var link = ""
    @State private var format = 0 // 0 Original, 1 M4A
    @State private var query = ""
    @State private var results: [Track] = []
    @State private var searching = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Download").font(.largeTitle.bold()).padding(.horizontal).padding(.top, 8)

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Download from a link").font(.headline)
                        HStack(spacing: 10) {
                            Image(systemName: "link").foregroundStyle(sonoraAccent)
                            TextField("Paste a direct audio link…", text: $link)
                                .autocapitalization(.none).autocorrectionDisabled()
                                .keyboardType(.URL)
                            if !link.isEmpty {
                                Button { link = "" } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 13)
                        .liquidGlassCapsule(interactive: true)

                        Picker("Format", selection: $format) {
                            Text("Original").tag(0)
                            Text("M4A").tag(1)
                        }
                        .pickerStyle(.segmented)

                        Button { Task { await runDownload() } } label: {
                            HStack {
                                Image(systemName: "arrow.down.circle.fill")
                                Text(downloader.working ? "Downloading…" : "Download Song")
                                if downloader.working { Spacer(); ProgressView() }
                            }
                            .font(.headline).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).padding(.vertical, 13)
                            .liquidGlassCapsule(tint: sonoraAccent, interactive: true)
                        }
                        .disabled(downloader.working || link.trimmingCharacters(in: .whitespaces).isEmpty)

                        if downloader.working {
                            ProgressView(value: downloader.progress)
                                .tint(sonoraAccent)
                            Text("\(Int(downloader.progress * 100))%")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if !downloader.message.isEmpty {
                            Text(downloader.message).font(.footnote).foregroundStyle(.secondary)
                        }
                        Text("Direct audio links (MP3, M4A, AAC, WAV, FLAC) and Audius full-track links you have rights to. Saved to Library → Downloaded and playable offline. M4A converts when iOS can; otherwise the original format is kept and labelled.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(16).liquidGlass(cornerRadius: 24)
                    .padding(.horizontal)

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Search full songs").font(.headline)
                        HStack(spacing: 10) {
                            Image(systemName: "magnifyingglass").foregroundStyle(sonoraAccent)
                            TextField("Search full tracks to stream or download…", text: $query)
                                .autocorrectionDisabled()
                                .onSubmit { Task { await search() } }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 13)
                        .liquidGlassCapsule(interactive: true)
                        if searching { HStack { Spacer(); ProgressView(); Spacer() } }
                        ForEach(results) { t in TrackRow(track: t, list: results) }
                        if !results.isEmpty {
                            Text("Tap to stream the full song in Sonora. Use ⋯ → Download Offline to save it.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .padding(16).liquidGlass(cornerRadius: 24)
                    .padding(.horizontal)

                    if !store.downloads.isEmpty {
                        SectionHeader(title: "Downloaded")
                        ForEach(store.downloads) { t in
                            TrackRow(track: t, list: store.downloads).padding(.horizontal, 4)
                        }
                    }
                    Spacer(minLength: 120)
                }
            }
            .navigationBarHidden(true)
        }
    }

    func search() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard q.count >= 2 else { return }
        searching = true
        results = await Catalog.searchFull(q)
        searching = false
    }

    func runDownload() async {
        let raw = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw), let host = url.host?.lowercased() else {
            downloader.message = "That link doesn't look valid."
            return
        }
        let blocked = ["youtube.com", "youtu.be", "music.youtube.com",
                       "open.spotify.com", "music.apple.com"]
        if blocked.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            downloader.message = "Sonora can't download from YouTube, Spotify or Apple Music. Paste a direct audio file link or an Audius full-track link instead — or import a Spotify playlist in Library to stream previews."
            return
        }
        let exts = ["mp3", "m4a", "aac", "wav", "flac", "ogg", "opus"]
        let isAudius = host.contains("audius.co")
        guard exts.contains(url.pathExtension.lowercased()) || isAudius else {
            downloader.message = "Paste a direct audio file link ending in .mp3, .m4a, .aac, .wav or .flac, or an Audius stream link."
            return
        }
        do {
            let tmp = try await downloader.download(from: url)
            var ext = url.pathExtension.lowercased()
            if ext.isEmpty { ext = "mp3" }
            var finalURL = tmp
            var note = "Saved in original format (\(ext.uppercased()))."
            if format == 1 && ext != "m4a" {
                if let converted = await convertToM4A(tmp) {
                    finalURL = converted; ext = "m4a"
                    note = "Converted to M4A and saved."
                } else {
                    note = "M4A conversion isn't possible for this file on iOS, so the original format (\(ext.uppercased())) was kept."
                }
            }
            let name = "dl-link-\(UUID().uuidString).\(ext)"
            let dest = FileService.docs.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: finalURL, to: dest)
            let asset = AVURLAsset(url: dest)
            let dur = CMTimeGetSeconds(asset.duration)
            var title = url.deletingPathExtension().lastPathComponent
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
            if title.isEmpty || isAudius { title = "Downloaded Song" }
            var artist = "Downloaded"
            for item in asset.metadata {
                if item.commonKey == .commonKeyTitle, let v = item.stringValue, !v.isEmpty { title = v }
                if item.commonKey == .commonKeyArtist, let v = item.stringValue, !v.isEmpty { artist = v }
            }
            let track = Track(id: "dl-\(name)", title: title, artist: artist, album: "Downloads",
                              duration: dur.isFinite ? dur : 0, source: "Downloaded", localFile: name)
            store.downloads.removeAll { $0.id == track.id }
            store.downloads.insert(track, at: 0)
            store.save()
            downloader.message = "Done. \(note) Find it in Library → Downloaded."
            link = ""
        } catch {
            downloader.message = "Download failed. Check the link opens an audio file directly."
        }
    }

    func convertToM4A(_ input: URL) async -> URL? {
        let asset = AVURLAsset(url: input)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            return nil
        }
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonora-\(UUID().uuidString).m4a")
        session.outputURL = out
        session.outputFileType = .m4a
        await session.export()
        return session.status == .completed ? out : nil
    }
}
