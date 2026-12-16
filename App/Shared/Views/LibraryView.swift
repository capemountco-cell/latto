import SwiftUI
import LattoCore

enum LibrarySegment: String, CaseIterable, Identifiable {
    case continueWatching = "Continue", favorites = "Favorites", history = "History"
    var id: String { rawValue }
}

struct LibraryView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var library: LibraryStore
    @State private var segment: LibrarySegment = .continueWatching
    @State private var confirmClear = false

    private var items: [LibraryItem] {
        switch segment {
        case .continueWatching: return library.continueWatching
        case .favorites: return library.favorites
        case .history: return library.history
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Eyebrow(text: "Saved on this device")
                        Text("Library").font(.system(size: 34, weight: .semibold)).foregroundStyle(.white)
                    }
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.top, 8)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(LibrarySegment.allCases) { s in
                                Chip(title: s.rawValue, isOn: segment == s) { segment = s }
                            }
                        }
                        .padding(.horizontal, Theme.pagePadding)
                    }
                    if items.isEmpty {
                        empty
                    } else {
                        ScrollViewReader { proxy in
                        List {
                            ForEach(items) { item in
                                LibraryRow(item: item) { model.play(item: item) }
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 6, leading: Theme.pagePadding, bottom: 6, trailing: Theme.pagePadding))
                                    .swipeActions(edge: .trailing) {
                                        Button(role: .destructive) { library.remove(item.id) } label: { Label("Remove", systemImage: "trash") }
                                        Button { library.toggleFavorite(item.id) } label: {
                                            Label(item.isFavorite ? "Unfavorite" : "Favorite", systemImage: item.isFavorite ? "heart.slash" : "heart")
                                        }
                                        .tint(Theme.accent)
                                    }
                                    .contextMenu {
                                        Button { library.toggleFavorite(item.id) } label: {
                                            Label(item.isFavorite ? "Remove from favorites" : "Add to favorites", systemImage: "heart")
                                        }
                                        Button(role: .destructive) { library.remove(item.id) } label: { Label("Remove", systemImage: "trash") }
                                    }
                            }
                            if segment == .history {
                                Button("Clear history") { confirmClear = true }
                                    .buttonStyle(PillButtonStyle(variant: .secondary, size: .md))
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 16, leading: Theme.pagePadding, bottom: 24, trailing: Theme.pagePadding))
                            }
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        // Each tab starts at its newest item instead of keeping the last tab's scroll offset.
                        .id(segment)
                        .onChange(of: items.first?.id) { _, first in
                            if let first { withAnimation { proxy.scrollTo(first, anchor: .top) } }
                        }
                        }
                    }
                }
            }
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #endif
            .confirmationDialog("Clear history? Favorites are kept.", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear history", role: .destructive) { library.clearHistory() }
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: segment == .favorites ? "heart" : "play.rectangle")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.white.opacity(0.8))
                .frame(width: 64, height: 64)
                .glassPanel(radius: 18)
            Text(segment == .favorites ? "No favorites yet" : "Nothing here yet")
                .font(.lattoTitle).foregroundStyle(.white)
            Text(segment == .favorites ? "Long-press a search result to save it here." : "Everything you stream shows up here so you can pick up where you left off.")
                .font(.lattoBody).foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            Button("Find something to watch") { model.tab = .home }
                .buttonStyle(PillButtonStyle(size: .md, fullWidth: false))
                .padding(.top, 6)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Theme.pagePadding)
    }
}

struct LibraryRow: View {
    let item: LibraryItem
    let onPlay: () -> Void

    var body: some View {
        Button(action: onPlay) {
            HStack(spacing: 14) {
                PosterImage(url: item.posterURL, title: item.title)
                    .frame(width: 64, height: 88)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 6) {
                        Text(item.title)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if item.isFavorite {
                            Image(systemName: "heart.fill").font(.system(size: 11)).foregroundStyle(Theme.accent2)
                        }
                    }
                    Text(detail)
                        .font(.lattoCaption)
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                    if item.progress > 0 {
                        ProgressView(value: item.progress).tint(.white)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 44, height: 44)
                    .background(Color.white, in: Circle())
            }
            .padding(12)
            .glassPanel(radius: 20)
            .contentShape(RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(PressableStyle())
    }

    private var detail: String {
        var parts: [String] = []
        if let size = item.sizeBytes, size > 0 { parts.append(ByteFormat.string(size)) }
        parts.append(item.lastPlayedAt.formatted(.relative(presentation: .named)))
        if item.isInProgress, item.duration > 0 { parts.append("\(Int((item.duration - item.position) / 60)) min left") }
        return parts.joined(separator: " · ")
    }
}
