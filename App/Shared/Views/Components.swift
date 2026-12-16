import SwiftUI
import LattoCore

/// Big glass search field (56pt) used on Home and the results header.
struct SearchField: View {
    @Binding var text: String
    var placeholder = "Search torrents or paste a magnet"
    var autofocus = false
    let onSubmit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
            TextField("", text: $text, prompt: Text(placeholder).foregroundColor(Theme.textTertiary))
                .textFieldStyle(.plain)
                .focusEffectDisabled()
                .font(.system(size: 17))
                .foregroundStyle(.white)
                .focused($focused)
                .submitLabel(.search)
                .onSubmit(onSubmit)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, text.isEmpty ? 20 : 6)
        .frame(minHeight: 56)
        .background(Color.white.opacity(0.07), in: Capsule())
        .overlay(Capsule().strokeBorder(focused ? Color.white.opacity(0.35) : Theme.hairline, lineWidth: 1))
        .onAppear { if autofocus { focused = true } }
    }
}

/// Poster card for featured / library shelves.
struct PosterCard: View {
    let title: String
    let subtitle: String?
    let posterURL: String?
    var progress: Double?
    var width: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .bottom) {
                PosterImage(url: posterURL, title: title)
                    .frame(width: width, height: width * 1.45)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
                if let progress, progress > 0 {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.2))
                            Capsule().fill(Color.white).frame(width: g.size.width * progress)
                        }
                    }
                    .frame(height: 4)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
            }
            .frame(width: width, alignment: .leading)
        }
        .contentShape(Rectangle())
    }
}

struct PosterImage: View {
    let url: String?
    let title: String

    var body: some View {
        ZStack {
            LinearGradient(colors: [Theme.accent.opacity(0.55), Theme.accent2.opacity(0.35), .black], startPoint: .topLeading, endPoint: .bottomTrailing)
            Text(initials)
                .font(.system(size: 34, weight: .black))
                .foregroundStyle(.white.opacity(0.85))
            if let url, let u = URL(string: url) {
                AsyncImage(url: u) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() }
                }
            }
        }
        .clipped()
    }

    private var initials: String {
        title.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).prefix(2).map { String($0.prefix(1)).uppercased() }.joined()
    }
}

/// One search result.
struct ResultRow: View {
    let result: SearchResult
    var isBestMatch = false
    /// "Watched 40%", "Opened 2 h ago"… for results opened before; nil if never.
    var openedNote: String? = nil
    /// The one opened most recently in this search.
    var isLatest = false
    /// Will it play: score, label and reasons. nil hides the badge.
    var playability: Playability? = nil
    /// The live swarm check for this row hasn't answered yet.
    var checking = false
    let onPlay: () -> Void

    var body: some View {
        Button(action: onPlay) { EmptyView() }
            .buttonStyle(ResultRowStyle(result: result, isBestMatch: isBestMatch, openedNote: openedNote, isLatest: isLatest,
                                        playability: playability, checking: checking))
            .accessibilityLabel("\(result.name), \(ByteFormat.string(result.sizeBytes))\(playability.map { ", \($0.label), score \($0.score), \($0.detail)" } ?? ", \(result.seeders) seeders")\(openedNote.map { ", \($0)" } ?? "")")
            .accessibilityHint("Starts streaming")
    }
}

/// Draws the whole row so a press can colour it, not just dim it.
/// Pressed: yellow fill and outline while the finger is down. Opened before: a white
/// outline, a white "Opened …" / "Watched …" tag and a dimmer title, like a visited link.
struct ResultRowStyle: ButtonStyle {
    let result: SearchResult
    let isBestMatch: Bool
    let openedNote: String?
    let isLatest: Bool
    var playability: Playability? = nil
    var checking = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let visited = openedNote != nil || isLatest
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let border: Color = pressed ? Theme.pressed : visited ? Color.white.opacity(isLatest ? 0.95 : 0.55) : Theme.hairline
        // "Plays now" rows are bold; the rest are lighter so the playable ones stand out.
        let strong = playability.map { $0.tier == .great } ?? true
        return HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    if let playability { PlayabilityBadge(value: playability, checking: checking, strong: strong) }
                    if visited {
                        Label(openedNote ?? "Opened just now", systemImage: isLatest ? "play.circle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    } else if isBestMatch {
                        Label("Best match", systemImage: "checkmark.seal.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .lineLimit(1)
                    }
                }
                Text(result.name)
                    .font(.system(size: strong ? 16 : 15, weight: strong ? .bold : .regular))
                    .foregroundStyle(pressed ? Theme.pressed : visited ? Color.white.opacity(0.62) : strong ? .white : Color.white.opacity(0.7))
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                FlowTags(result: result, liveSeeders: playability?.isLive == true ? playability?.seeders : nil)
                    .opacity(visited && !pressed ? 0.75 : strong ? 1 : 0.7)
                if let playability, !playability.detail.isEmpty {
                    Text(checking ? "Checking who's seeding now… · " + playability.detail : playability.detail)
                        .font(.lattoCaption)
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(2)
                }
            }
            Image(systemName: visited && !pressed ? "arrow.counterclockwise" : "play.fill")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(pressed ? .black : visited ? .white : .black)
                .frame(width: 48, height: 48)
                .background(pressed ? Theme.pressed : visited ? Color.white.opacity(0.14) : Color.white, in: Circle())
                .overlay(Circle().strokeBorder(visited && !pressed ? Color.white.opacity(0.6) : .clear, lineWidth: 1.5))
                .accessibilityHidden(true)
        }
        .padding(16)
        .background(pressed ? Theme.pressed.opacity(0.22) : visited ? Color.white.opacity(isLatest ? 0.09 : 0.06) : strong ? Theme.surfaceStrong : Color.white.opacity(0.03), in: shape)
        .overlay(shape.strokeBorder(border, lineWidth: visited || pressed ? 1.5 : 1))
        .overlay(shape.inset(by: -3).strokeBorder(Theme.pressed.opacity(pressed ? 0.25 : 0), lineWidth: 3))
        .contentShape(shape)
        .scaleEffect(pressed ? 0.98 : 1)
        .animation(.easeOut(duration: 0.12), value: pressed)
        .animation(.easeOut(duration: 0.2), value: visited)
    }
}

struct FlowTags: View {
    let result: SearchResult
    /// Seeders counted by the trackers just now; replaces the site's count when known.
    var liveSeeders: Int? = nil
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { tags }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) { primaryTags }
                Tag(text: result.source, systemImage: "antenna.radiowaves.left.and.right")
            }
        }
    }

    @ViewBuilder private var primaryTags: some View {
        if let q = result.quality { Tag(text: q, tint: .white) }
        if result.sizeBytes > 0 { Tag(text: ByteFormat.string(result.sizeBytes)) }
        let seeders = liveSeeders ?? result.seeders
        Tag(text: "\(seeders)", systemImage: "arrow.up", tint: seeders > 0 ? Theme.success : Theme.textTertiary)
    }

    @ViewBuilder private var tags: some View {
        primaryTags
        Tag(text: result.source, systemImage: "antenna.radiowaves.left.and.right")
    }
}

/// "Plays now · 92" with a four-bar meter, coloured by how likely it is to play.
struct PlayabilityBadge: View {
    let value: Playability
    var checking = false
    /// Bold for "Plays now"; lighter for everything else.
    var strong = true

    static func color(_ tier: Playability.Tier) -> Color {
        switch tier {
        case .great: return Theme.success
        case .likely: return Theme.accent
        case .slow: return Theme.warning
        case .dead: return Theme.danger
        }
    }

    var body: some View {
        // While the trackers are asked, show the estimate from the site's count, dimmed.
        let tint = Self.color(value.tier).opacity(checking ? 0.6 : 1)
        let bars = value.tier.rawValue + 1
        HStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<4, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(i < bars ? tint : Color.white.opacity(0.18))
                        .frame(width: 3, height: CGFloat(5 + i * 3))
                }
            }
            .frame(height: 14, alignment: .bottom)
            Text("\(value.label) · \(value.score)")
                .font(.system(size: 12, weight: strong ? .bold : .medium))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(tint.opacity(strong ? 0.2 : 0.08), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(strong ? 0.5 : 0.25), lineWidth: 1))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(value.label), \(value.score) out of 100\(checking ? ", checking seeders" : "")")
    }
}

/// Press feedback for cards and rows: a yellow tint and outline while the finger is down.
struct PressableStyle: ButtonStyle {
    var radius: CGFloat = 20
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return configuration.label
            .overlay(shape.fill(Theme.pressed.opacity(configuration.isPressed ? 0.16 : 0)).allowsHitTesting(false))
            .overlay(shape.strokeBorder(Theme.pressed, lineWidth: 1.5).opacity(configuration.isPressed ? 1 : 0).allowsHitTesting(false))
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct SectionHeader: View {
    let title: String
    var action: (title: String, run: () -> Void)?
    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
            Spacer()
            if let action {
                Button(action.title, action: action.run)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(minHeight: 44)
                    .buttonStyle(.plain)
            }
        }
    }
}

/// Paste or type a magnet link / info-hash.
struct MagnetEntrySheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var invalid = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Capsule().fill(Color.white.opacity(0.15)).frame(width: 40, height: 4).frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 8) {
                Text("Stream a magnet link").font(.lattoTitle).foregroundStyle(.white)
                Text("Paste a magnet: link or a 40-character info-hash.")
                    .font(.lattoBody).foregroundStyle(Theme.textTertiary)
            }
            TextField("", text: $text, prompt: Text("magnet:?xt=urn:btih:…").foregroundColor(Theme.textTertiary), axis: .vertical)
                .textFieldStyle(.plain)
                .focusEffectDisabled()
                .font(.system(size: 15, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(3...6)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .padding(16)
                .glassPanel(radius: 18)
            if invalid {
                Text("That doesn't look like a magnet link or info-hash.")
                    .font(.lattoCaption).foregroundStyle(Theme.danger)
            }
            Spacer(minLength: 0)
            VStack(spacing: 10) {
                Button("Stream") {
                    if model.openPasted(text) { dismiss() } else { invalid = true }
                }
                .buttonStyle(PillButtonStyle())
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel") { dismiss() }
                    .buttonStyle(PillButtonStyle(variant: .secondary))
            }
        }
        .padding(24)
        .background(Color(white: 0.04).ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationCornerRadius(Theme.sheetRadius)
        .onAppear {
            #if os(iOS)
            // Only read when there's text: reading makes iOS ask "Allow Paste?".
            if UIPasteboard.general.hasStrings, let s = UIPasteboard.general.string, MagnetLink.parse(userInput: s) != nil { text = s }
            #else
            if let s = NSPasteboard.general.string(forType: .string), MagnetLink.parse(userInput: s) != nil { text = s }
            #endif
        }
    }
}
