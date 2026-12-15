import SwiftUI
import LattoCore

struct SearchQuery: Hashable { let text: String }

struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var library: LibraryStore
    @State private var query = ""
    @State private var path: [SearchQuery] = []
    @State private var showMagnetSheet = false

    var body: some View {
        NavigationStack(path: $path) {
            ZStack(alignment: .bottom) {
                AuroraBackdrop()
                ScrollView {
                    VStack(alignment: .leading, spacing: 32) {
                        header
                        hero
                        VStack(alignment: .leading, spacing: 14) {
                            SearchField(text: $query, onSubmit: submit)
                            if !library.recentSearches.isEmpty { recentChips }
                        }
                        if !library.continueWatching.isEmpty { continueShelf }
                        if !model.featured.isEmpty { featuredShelf }
                        howItWorks
                        Color.clear.frame(height: 96)
                    }
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.top, 12)
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                footer
            }
            .navigationDestination(for: SearchQuery.self) { q in
                SearchResultsView(initialQuery: q.text)
            }
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #endif
            .sheet(isPresented: $showMagnetSheet) { MagnetEntrySheet() }
        }
    }

    private var header: some View {
        HStack {
            Wordmark()
            Spacer()
            GlassIconButton(systemName: "link", label: "Stream a magnet link") { showMagnetSheet = true }
        }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 14) {
            Eyebrow(text: "No plugins · No installs")
            (Text("Stream any\ntorrent in\n") + Text("one tap.").foregroundColor(.white.opacity(0.7)))
                .font(.lattoHero)
                .tracking(-0.8)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.6), radius: 20, y: 2)
                .fixedSize(horizontal: false, vertical: true)
            Text("Search every source at once, tap a result, and it starts playing while it downloads.")
                .font(.lattoBody)
                .lineSpacing(3)
                .foregroundStyle(.white.opacity(0.75))
                .frame(maxWidth: 340, alignment: .leading)
        }
    }

    private var recentChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(library.recentSearches, id: \.self) { s in
                    Chip(title: s, systemImage: "clock.arrow.circlepath", isOn: false) { search(s) }
                }
            }
        }
        .scrollClipDisabled()
    }

    private var continueShelf: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "Continue watching", action: (title: "See all", run: { model.tab = .library }))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(library.continueWatching) { item in
                        Button { model.play(item: item) } label: {
                            PosterCard(title: item.title, subtitle: remaining(item), posterURL: item.posterURL, progress: item.progress)
                        }
                        .buttonStyle(PressableStyle())
                    }
                }
            }
            .scrollClipDisabled()
        }
    }

    private var featuredShelf: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "Open movies")
            Text("Free Blender films, the same ones WebTorrent demos. Try one to see streaming in action.")
                .font(.lattoCaption)
                .foregroundStyle(Theme.textTertiary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(model.featured) { f in
                        Button {
                            if let m = try? MagnetLink(string: f.magnet) {
                                Haptics.tap()
                                model.play(magnet: m, title: f.title, posterURL: f.posterURL, sizeBytes: f.sizeBytes)
                            }
                        } label: {
                            PosterCard(title: f.title, subtitle: f.subtitle, posterURL: f.posterURL)
                        }
                        .buttonStyle(PressableStyle())
                    }
                }
            }
            .scrollClipDisabled()
        }
    }

    private var howItWorks: some View {
        VStack(alignment: .leading, spacing: 0) {
            step("magnifyingglass", "Search", "ext.to, TPB, Torrents-CSV and Nyaa together, best-seeded first.")
            Divider().overlay(Theme.hairline)
            step("bolt.fill", "Tap", "Latto connects to peers and fetches the pieces you're about to watch first.")
            Divider().overlay(Theme.hairline)
            step("play.fill", "Watch", "Playback starts in seconds. MKV and AVI play too.")
        }
        .glassPanel()
    }

    private func step(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.lattoHeadline).foregroundStyle(.white)
                Text(text).font(.lattoCaption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black.opacity(0.9)], startPoint: .top, endPoint: .bottom).frame(height: 28)
            Button {
                Haptics.tap()
                #if os(iOS)
                let clip = UIPasteboard.general.string
                #else
                let clip = NSPasteboard.general.string(forType: .string)
                #endif
                if !model.openPasted(clip) { showMagnetSheet = true }
            } label: {
                Label("Paste magnet link", systemImage: "doc.on.clipboard")
            }
            .buttonStyle(PillButtonStyle())
            .padding(.horizontal, Theme.pagePadding)
            .padding(.bottom, 12)
            .background(Color.black.opacity(0.9))
            .frame(maxWidth: 760)
        }
    }

    private func remaining(_ item: LibraryItem) -> String {
        guard item.duration > 0 else { return "Resume" }
        let left = Int(max(0, item.duration - item.position) / 60)
        return left > 0 ? "\(left) min left" : "Almost done"
    }

    private func submit() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        if model.openPasted(q) { query = ""; return }
        search(q)
    }

    private func search(_ q: String) {
        library.addRecentSearch(q)
        path.append(SearchQuery(text: q))
    }
}
