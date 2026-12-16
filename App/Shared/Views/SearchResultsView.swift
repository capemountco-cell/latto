import SwiftUI
import LattoCore

enum ResultFilter: String, CaseIterable, Identifiable {
    case all = "All", playable = "Will play", video = "Video", uhd = "4K", fhd = "1080p", hd = "720p"
    var id: String { rawValue }
}

enum ResultSort: String, CaseIterable, Identifiable {
    case relevance = "Best match", playable = "Most playable", seeders = "Most seeders", size = "Largest", smallest = "Smallest", newest = "Newest"
    var id: String { rawValue }
}

struct SearchResultsView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let initialQuery: String
    @State private var query = ""
    @State private var results: [SearchResult] = []
    @State private var openedID: SearchResult.ID?
    @State private var opened: [String: Date] = OpenedResults.all()
    @State private var errors: [String] = []
    @State private var loading = false
    @State private var filter: ResultFilter = .all
    @State private var sort: ResultSort = .relevance
    @State private var answer: SearchAnswer?
    @State private var exactIDs: Set<String> = []
    @State private var searchedFor = ""
    @StateObject private var playability = PlayabilityService()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            AuroraBackdrop(intensity: 0.35)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12, pinnedViews: []) {
                    topBar
                    SearchField(text: $query) { Task { await run(query) } }
                    filters
                    if let answer, !loading { answerCard(answer) }
                    if loading {
                        loadingState
                    } else if visible.isEmpty {
                        emptyState
                    } else {
                        HStack {
                            Text(countLine)
                            Spacer()
                            Text(sourcesLine).lineLimit(1)
                        }
                        .font(.lattoCaption)
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.top, 4)
                        ForEach(visible) { r in
                            ResultRow(result: r, isBestMatch: exactIDs.contains(r.id), openedNote: openedNote(r), isLatest: openedID == r.id,
                                      playability: playability.score(r), checking: playability.isPending(r)) { play(r) }
                                .contextMenu { menu(for: r) }
                        }
                    }
                    if !errors.isEmpty && !loading { errorNotes }
                    Color.clear.frame(height: 24)
                }
                .animation(.easeInOut(duration: 0.3), value: playability.live.count)
                .padding(.horizontal, 20)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await run(searchedFor) }
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .onAppear { playability.refreshOutcomes() }
        .task {
            if searchedFor.isEmpty {
                query = initialQuery
                await run(initialQuery)
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            GlassIconButton(systemName: "chevron.left", label: "Back") { dismiss() }
            VStack(alignment: .leading, spacing: 2) {
                Eyebrow(text: "Results")
                Text(searchedFor.isEmpty ? initialQuery : searchedFor)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            Spacer()
            Menu {
                Picker("Sort", selection: $sort) {
                    ForEach(ResultSort.allCases) { Text($0.rawValue).tag($0) }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Material.ultraThinMaterial.opacity(0.7), in: Circle())
                    .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 1))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityLabel("Sort results")
        }
        .padding(.top, 8)
    }

    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ResultFilter.allCases) { f in
                    Chip(title: f.rawValue, isOn: filter == f) { filter = f }
                }
            }
        }
        .scrollClipDisabled()
    }

    private func answerCard(_ a: SearchAnswer) -> some View {
        HStack(spacing: 14) {
            if let p = a.posterURL, let u = URL(string: p) {
                AsyncImage(url: u) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() } else { Color.white.opacity(0.06) }
                }
                .frame(width: 48, height: 68)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Eyebrow(text: a.heading)
                Text(a.title).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                if !a.detail.isEmpty {
                    Text(a.detail).font(.lattoCaption).foregroundStyle(Theme.textTertiary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            if let best = visible.filter({ exactIDs.contains($0.id) }).max(by: { playability.score($0).score < playability.score($1).score }) {
                Button { play(best) } label: { Label("Play", systemImage: "play.fill") }
                    .buttonStyle(PillButtonStyle(variant: .primary, size: .sm, fullWidth: false))
                    .accessibilityLabel("Play the best match")
            }
        }
        .padding(14)
        .glassPanel(radius: 20)
    }

    private var loadingState: some View {
        VStack(spacing: 18) {
            ProgressView().tint(.white).scaleEffect(1.2)
            Text("Working out what you mean, then searching ext.to, TPB, Torrents-CSV and Nyaa…")
                .font(.lattoBody)
                .foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "sparkle.magnifyingglass")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.white.opacity(0.8))
                .frame(width: 64, height: 64)
                .glassPanel(radius: 18)
            Text(results.isEmpty ? "No results" : "Nothing matches this filter")
                .font(.lattoTitle).foregroundStyle(.white)
            Text(results.isEmpty ? "Try fewer words, or check the spelling." : "Switch back to All to see every result.")
                .font(.lattoBody).foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
            if !results.isEmpty {
                Button("Show all results") { filter = .all }
                    .buttonStyle(PillButtonStyle(variant: .secondary, size: .md, fullWidth: false))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private var errorNotes: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(errors, id: \.self) { e in
                Label(e, systemImage: "exclamationmark.triangle")
                    .font(.lattoCaption)
                    .foregroundStyle(Theme.textTertiary)
            }
            if errors.contains(where: { $0.contains("ext.to") }) {
                Button("Open ext.to") { model.tab = .browse }
                    .buttonStyle(PillButtonStyle(variant: .secondary, size: .sm, fullWidth: false))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel(radius: 20)
    }

    @ViewBuilder
    private func menu(for r: SearchResult) -> some View {
        if let m = r.magnet {
            Button { copy(m) } label: { Label("Copy magnet link", systemImage: "doc.on.doc") }
            if let link = try? MagnetLink(string: m) {
                Button { library.addFavorite(magnet: link, title: r.name, sizeBytes: r.sizeBytes); model.show("Added to favorites") } label: {
                    Label("Add to favorites", systemImage: "heart")
                }
            }
        }
        if let d = r.detailURL, let u = URL(string: d) {
            Link(destination: u) { Label("Open details page", systemImage: "safari") }
        }
    }

    /// "24 results · 15 will play", or "Checking seeders…" while the trackers answer.
    private var countLine: String {
        let n = "\(visible.count) result\(visible.count == 1 ? "" : "s")"
        if playability.checking { return n + " · checking seeders…" }
        let good = visible.filter { playability.score($0).tier >= .likely }.count
        return n + " · \(good) will play"
    }

    private var sourcesLine: String {
        Set(results.flatMap { $0.source.components(separatedBy: ", ") }).sorted().joined(separator: " · ")
    }

    private var visible: [SearchResult] {
        let filtered = results.filter { r in
            switch filter {
            case .all: return true
            case .playable: return playability.score(r).tier >= .likely
            case .video: return ReleaseInfo.isLikelyVideo(r.name)
            case .uhd: return r.quality == "4K"
            case .fhd: return r.quality == "1080p"
            case .hd: return r.quality == "720p"
            }
        }
        switch sort {
        case .relevance:
            // "Plays now" first, then the rest in search order, and results no one is
            // seeding at the bottom.
            let tiers = filtered.map { playability.score($0).tier }
            let pick = { (keep: (Playability.Tier) -> Bool) in zip(filtered, tiers).filter { keep($0.1) }.map(\.0) }
            return pick { $0 == .great } + pick { $0 == .likely || $0 == .slow } + pick { $0 == .dead }
        case .playable:
            return filtered.enumerated().sorted { a, b in
                let x = playability.score(a.element).score, y = playability.score(b.element).score
                return x != y ? x > y : a.offset < b.offset
            }.map(\.element)
        case .seeders: return filtered.sorted { $0.seeders > $1.seeders }
        case .size: return filtered.sorted { $0.sizeBytes > $1.sizeBytes }
        case .smallest: return filtered.sorted { ($0.sizeBytes == 0 ? .max : $0.sizeBytes) < ($1.sizeBytes == 0 ? .max : $1.sizeBytes) }
        case .newest: return filtered.sorted { ($0.addedUnix ?? 0) > ($1.addedUnix ?? 0) }
        }
    }

    private func run(_ q: String) async {
        let t = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if model.openPasted(t) { return }
        searchedFor = t
        library.addRecentSearch(t)
        loading = true
        let outcome = await model.search.search(t)
        results = outcome.results
        errors = outcome.errors
        answer = outcome.answer
        exactIDs = outcome.exactIDs
        loading = false
        await playability.check(results)
    }

    /// "Watched 40%", "Watched", "Opened 2 h ago": nil for a result never opened.
    private func openedNote(_ r: SearchResult) -> String? {
        let key = (r.infoHash ?? r.id).lowercased()
        let item = r.infoHash.flatMap { library.item($0.lowercased()) }
        let when = [opened[key], item?.lastPlayedAt].compactMap { $0 }.max()
        guard item != nil || when != nil else { return nil }
        if let item, item.progress > 0.92 { return "Watched" }
        if let item, item.progress > 0.01 { return "Watched \(Int(item.progress * 100))%" }
        guard let when else { return "Opened" }
        let mins = Int(-when.timeIntervalSinceNow / 60)
        if mins < 2 { return "Opened just now" }
        if mins < 60 { return "Opened \(mins) min ago" }
        if mins < 60 * 24 { return "Opened \(mins / 60) h ago" }
        let days = mins / (60 * 24)
        return days == 1 ? "Opened yesterday" : "Opened \(days) days ago"
    }

    private func play(_ r: SearchResult) {
        Haptics.tap()
        openedID = r.id
        OpenedResults.mark(r.infoHash ?? r.id)
        opened = OpenedResults.all()
        Task { await model.play(result: r) }
    }

    private func copy(_ s: String) {
        #if os(iOS)
        UIPasteboard.general.string = s
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        #endif
        model.show("Magnet link copied")
    }
}
