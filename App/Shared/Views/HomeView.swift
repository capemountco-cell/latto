import SwiftUI
import LattoCore

struct SearchQuery: Hashable { let text: String }

struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var library: LibraryStore
    @State private var query = ""
    @State private var path: [SearchQuery] = []
    @State private var showMagnetSheet = false
    @StateObject private var clipboard = ClipboardMagnet()
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    /// The Mac app stays visible while you copy in a browser, so check now and then.
    private let clipTimer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()
    #endif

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
                        Color.clear.frame(height: 96)
                    }
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.top, 12)
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                if clipboard.available {
                    footer.transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationDestination(for: SearchQuery.self) { q in
                SearchResultsView(initialQuery: q.text)
            }
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #endif
            .sheet(isPresented: $showMagnetSheet) { MagnetEntrySheet() }
            .animation(.easeOut(duration: 0.2), value: clipboard.available)
            .onAppear { clipboard.refresh() }
            .onChange(of: scenePhase) { _, phase in if phase == .active { clipboard.refresh() } }
            #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in clipboard.refresh() }
            #else
            .onReceive(clipTimer) { _ in clipboard.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in clipboard.refresh() }
            #endif
            .task {
                // Test hook: LATTO_AUTOSEARCH opens a search at launch (used by CI screenshots).
                if let q = ProcessInfo.processInfo.environment["LATTO_AUTOSEARCH"], path.isEmpty {
                    path = [SearchQuery(text: q)]
                }
            }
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

    private var footer: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black.opacity(0.9)], startPoint: .top, endPoint: .bottom).frame(height: 28)
            Button {
                Haptics.tap()
                if let magnet = clipboard.take(), model.openPasted(magnet) { return }
                model.show("The clipboard doesn't have a magnet link")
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
