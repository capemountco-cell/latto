import SwiftUI
import LattoCore

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var library: LibraryStore
    @AppStorage("cacheLimitGB") private var cacheLimitGB = 8
    @AppStorage("preferVLC") private var preferVLC = false
    @AppStorage("showAdultResults") private var showAdult = false
    @State private var cacheBytes: Int64 = 0
    @State private var confirmClearCache = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        VStack(alignment: .leading, spacing: 6) {
                            Eyebrow(text: "Latto \(Config.appVersion)")
                            Text("Settings").font(.system(size: 34, weight: .semibold)).foregroundStyle(.white)
                        }
                        group("Search sources") {
                            ForEach(SourceID.allCases) { s in SourceToggle(source: s) }
                            ToggleRow(title: "Show adult results", subtitle: "Off: adult scene releases are hidden, so a search for a film doesn't fill up with performers who share its name.", isOn: $showAdult)
                        }
                        group("Playback") {
                            ToggleRow(title: "Always use VLC player", subtitle: "Plays every format, but without AirPlay or Picture in Picture. Off: MP4, MOV and MKV use Apple's player, which can AirPlay.", isOn: $preferVLC)
                                .disabled(!VLCAvailability.isAvailable)
                        }
                        group("Storage") {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Stream cache").font(.lattoHeadline).foregroundStyle(.white)
                                    Text("\(ByteFormat.string(cacheBytes)) used").font(.lattoCaption).foregroundStyle(Theme.textTertiary)
                                }
                                Spacer()
                                Picker("Limit", selection: $cacheLimitGB) {
                                    ForEach([2, 4, 8, 16, 32], id: \.self) { Text("\($0) GB").tag($0) }
                                }
                                .pickerStyle(.menu)
                                .frame(minHeight: 44)
                            }
                            .padding(16)
                            Divider().overlay(Theme.hairline)
                            Button("Clear cache") { confirmClearCache = true }
                                .buttonStyle(PillButtonStyle(variant: .secondary, size: .md))
                                .padding(16)
                        }
                        group("History") {
                            Button("Clear recent searches") { library.clearRecentSearches(); model.show("Recent searches cleared") }
                                .buttonStyle(PillButtonStyle(variant: .secondary, size: .md))
                                .padding(16)
                        }
                        group("About") {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Latto is a BitTorrent client built for streaming. It talks to peers and web seeds directly from your device, downloads the pieces right after the play-head first, and hands them to the player through a private local server. Nothing is uploaded from your device.")
                                Text("Only stream content you have the right to watch.")
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                            .font(.lattoCaption)
                            .foregroundStyle(Theme.textTertiary)
                            .padding(16)
                        }
                    }
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.vertical, 8)
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
                }
            }
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #endif
            .onAppear(perform: refreshCache)
            .onChange(of: cacheLimitGB) { _, gb in
                TorrentEngine.shared.cacheLimit = Int64(gb) * 1_073_741_824
            }
            .confirmationDialog("Delete all cached video data?", isPresented: $confirmClearCache, titleVisibility: .visible) {
                Button("Clear cache", role: .destructive) {
                    TorrentEngine.shared.clearCache()
                    refreshCache()
                    model.show("Cache cleared")
                }
            }
        }
    }

    private func refreshCache() {
        Task.detached {
            let size = TorrentEngine.shared.cacheSize()
            await MainActor.run { cacheBytes = size }
        }
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Eyebrow(text: title)
            VStack(alignment: .leading, spacing: 0) { content() }
                .glassPanel(radius: 20)
        }
    }
}

struct SourceToggle: View {
    let source: SourceID
    @AppStorage private var on: Bool

    init(source: SourceID) {
        self.source = source
        _on = AppStorage(wrappedValue: true, source.settingsKey)
    }

    var body: some View {
        ToggleRow(title: source.rawValue, subtitle: source.subtitle, isOn: $on)
    }
}

struct ToggleRow: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.lattoHeadline).foregroundStyle(.white)
                Text(subtitle).font(.lattoCaption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(Theme.accent)
        .padding(16)
        .frame(minHeight: 60)
    }
}
